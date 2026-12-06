import Foundation
import Observation

/// The iPhone's library: the same on-disk format as the Mac
/// (`{root}/.VideoLibrary/library.json` + `<uploader>/<title> [<id>].*`),
/// read and written through the shared LibraryCodec.
@Observable
@MainActor
final class PhoneLibraryStore {
    private(set) var items: [VideoItem] = []
    /// "1080p", "4K"… per video, read from its .info.json (like the Mac's badges).
    private(set) var resolutionLabels: [UUID: String] = [:]
    private(set) var root: URL

    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// The built-in library, inside the app's Documents folder so it shows in the Files app.
    nonisolated static var defaultRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoLibrary", isDirectory: true)
    }

    init(root: URL = PhoneLibraryStore.defaultRoot) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    /// Opens another library folder (PhoneLibraries handles access to it).
    func switchRoot(to url: URL) {
        guard url.standardizedFileURL != root.standardizedFileURL else { return }
        saveTask?.cancel()
        if !items.isEmpty, let data = try? LibraryCodec.encode(items) { try? data.write(to: indexURL, options: .atomic) }
        root = url
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    var indexURL: URL {
        root.appendingPathComponent(".VideoLibrary", isDirectory: true)
            .appendingPathComponent("library.json")
    }

    // MARK: Loading and saving

    func load() {
        items = []
        if let data = try? Data(contentsOf: indexURL) {
            do {
                // Stored paths may come from an older install (the container moves)
                // or from another device; point them at this root.
                items = try LibraryCodec.decodeItems(data).items
                    .map { LibraryPaths.rebase($0, onto: root.path) }
            } catch {
                LibraryCodec.preserveUnreadableFile(at: indexURL)
            }
        }
        reconcileWithDisk()
        scanQuality()
    }

    /// Picks up videos copied into the folder (Files app, a drive, the Mac) and
    /// repairs moved files, like the Mac's reconcile step.
    private func reconcileWithDisk() {
        let snapshot = items
        let root = root
        Task.detached(priority: .utility) {
            let repaired = LibraryScanner.repairMissingFileReferences(in: snapshot, root: root)
            let base = repaired ?? snapshot
            let found = LibraryScanner.indexDownloadedFiles(existing: base, root: root)
            guard repaired != nil || !found.isEmpty else { return }
            await MainActor.run {
                guard self.root == root else { return }
                // Merge onto the current items in case something changed meanwhile.
                var byID = Dictionary(uniqueKeysWithValues: self.items.map { ($0.ytdlpID, $0) })
                for item in base where byID[item.ytdlpID] != nil {
                    var current = byID[item.ytdlpID]!
                    current.videoFilePath = item.videoFilePath
                    current.thumbnailPath = item.thumbnailPath
                    current.subtitlePaths = item.subtitlePaths
                    current.infoJSONPath = item.infoJSONPath
                    current.videoFileSize = item.videoFileSize
                    byID[item.ytdlpID] = current
                }
                self.items = self.items.map { byID[$0.ytdlpID] ?? $0 } + found
                self.save()
                self.scanQuality()
            }
        }
    }

    func save() {
        saveTask?.cancel()
        let items = items
        let url = indexURL
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            do {
                let data = try LibraryCodec.encode(items)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {}
        }
    }

    private func scanQuality() {
        let snapshot = items
        Task.detached(priority: .utility) {
            var labels: [UUID: String] = [:]
            for item in snapshot {
                let info = item.infoJSONPath.flatMap(VideoQuality.read(infoJSONPath:))
                if let label = VideoQuality.label(for: item, info: info) { labels[item.id] = label }
            }
            await MainActor.run { self.resolutionLabels = labels }
        }
    }

    // MARK: Changes

    /// Adds a downloaded video, or replaces the entry with the same yt-dlp id
    /// while keeping its identity, date added and watch position (as on the Mac).
    func upsert(_ item: VideoItem) {
        if let index = items.firstIndex(where: { $0.ytdlpID == item.ytdlpID }) {
            var merged = item
            merged.id = items[index].id
            merged.dateAdded = items[index].dateAdded
            merged.watchProgress = items[index].watchProgress
            merged.watchProgressUpdatedAt = items[index].watchProgressUpdatedAt
            items[index] = merged
        } else {
            items.append(item)
        }
        save()
        scanQuality()
    }

    func updateWatchProgress(for itemID: UUID, seconds: TimeInterval) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let progress = max(0, seconds)
        guard abs(items[index].watchProgress - progress) >= 1 else { return }
        items[index].watchProgress = progress
        items[index].watchProgressUpdatedAt = Date()
        save()
    }

    /// Watch positions from the Mac, with their original timestamps.
    func applySyncedProgress(_ stamps: [ProgressStamp]) {
        guard !stamps.isEmpty else { return }
        for stamp in stamps {
            guard let index = items.firstIndex(where: { $0.ytdlpID == stamp.ytdlpID }) else { continue }
            items[index].watchProgress = max(0, stamp.seconds)
            items[index].watchProgressUpdatedAt = stamp.updatedAt ?? Date()
        }
        save()
    }

    /// Adds a video just received from the Mac. Metadata comes from its
    /// .info.json when there is one, else from the Mac's catalog entry.
    func addSyncedVideo(entry: SyncCatalogEntry, videoPath: String) {
        let references = DownloadedFileLocator.references(nearVideoPath: videoPath)
        var item = references.infoJSON
            .flatMap { DiskVideoInfo.read(from: URL(fileURLWithPath: $0))?.videoItem() }
            ?? VideoItem(ytdlpID: entry.ytdlpID, title: entry.title, uploader: entry.uploader,
                         uploaderID: entry.uploader, uploadDate: entry.uploadDate, duration: entry.duration,
                         description: "", tags: [], viewCount: nil, likeCount: nil, status: .downloaded)
        item.ytdlpID = entry.ytdlpID
        item.videoFilePath = videoPath
        item.thumbnailPath = references.thumbnail
        item.subtitlePaths = references.subtitles
        item.infoJSONPath = references.infoJSON
        item.videoFileSize = (try? FileManager.default.attributesOfItem(atPath: videoPath)[.size] as? Int64) ?? nil
        item.status = .downloaded
        item.dateAdded = entry.dateAdded
        item.watchProgress = entry.progress
        item.watchProgressUpdatedAt = entry.progressUpdatedAt
        if let index = items.firstIndex(where: { $0.ytdlpID == item.ytdlpID }) {
            item.id = items[index].id
            items[index] = item
        } else {
            items.append(item)
        }
        save()
        scanQuality()
    }

    /// Adds a received `.vlvideo` (AirDrop, Files). Same video: newest position wins.
    func importVideoPackage(_ url: URL) async throws -> VideoItem {
        let root = root
        let item = try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try VideoPackage.unpack(url, into: root)
        }.value
        let index = items.firstIndex { $0.ytdlpID == item.ytdlpID }
        let merged = VideoPackage.merge(received: item, into: index.map { items[$0] })
        if let index { items[index] = merged } else { items.append(merged) }
        save()
        scanQuality()
        // Files opened from AirDrop land in Documents/Inbox; don't keep a second copy.
        if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }
        return merged
    }

    /// Removes the entry and its files. Only files inside this library are
    /// deleted; a linked import's own file is never touched.
    func delete(_ item: VideoItem) {
        delete([item])
    }

    /// Removes the videos' files (only those inside the library) and entries, saving once.
    func delete(_ chosen: [VideoItem]) {
        let ids = Set(chosen.map(\.id))
        for item in chosen { removeFiles(of: item) }
        items.removeAll { ids.contains($0.id) }
        for id in ids { resolutionLabels[id] = nil }
        save()
        NotificationCenter.default.post(name: Self.itemsRemoved, object: ids)
    }

    /// Posted with the removed items' ids (`Set<UUID>`).
    nonisolated static let itemsRemoved = Notification.Name("PhoneLibraryStore.itemsRemoved")

    private func removeFiles(of item: VideoItem) {
        let paths = [item.videoFilePath, item.thumbnailPath, item.infoJSONPath].compactMap { $0 }
            + Array(item.subtitlePaths.values)
        for path in paths where LibraryPaths.relativize(path, root: root.path) != nil {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    func item(withID id: UUID) -> VideoItem? {
        items.first { $0.id == id }
    }

    // MARK: Browsing

    enum Sort: String, CaseIterable, Identifiable {
        case dateAdded, title, uploader, uploadDate, duration
        var id: String { rawValue }
        var label: String {
            switch self {
            case .dateAdded: "Date Added"
            case .title: "Title"
            case .uploader: "Channel"
            case .uploadDate: "Upload Date"
            case .duration: "Length"
            }
        }
    }

    func visibleItems(search: String, sort: Sort) -> [VideoItem] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let filtered = query.isEmpty ? items : items.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.uploader.localizedCaseInsensitiveContains(query)
        }
        return filtered.sorted { a, b in
            switch sort {
            case .dateAdded: a.dateAdded > b.dateAdded
            case .title: a.title.localizedStandardCompare(b.title) == .orderedAscending
            case .uploader: a.uploader.localizedStandardCompare(b.uploader) == .orderedAscending
            case .uploadDate: (a.uploadDate ?? .distantPast) > (b.uploadDate ?? .distantPast)
            case .duration: a.duration > b.duration
            }
        }
    }
}
