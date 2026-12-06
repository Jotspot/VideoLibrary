import Foundation
import Observation

/// The iPhone's libraries: the built-in one plus any folder picked in Files
/// (another folder on the phone, iCloud Drive, or a USB drive on an adapter).
/// Same layout as the Mac, so a drive filled by either opens on the other.
/// Folders outside the app are remembered as security-scoped bookmarks.
@Observable
@MainActor
final class PhoneLibraries {
    struct Location: Codable, Identifiable, Equatable {
        var id = UUID()
        var name: String
        /// nil for the built-in library.
        var bookmark: Data?
        var isBuiltIn: Bool { bookmark == nil }
    }

    private(set) var locations: [Location]
    private(set) var currentID: UUID
    /// Libraries whose folder can't be reached right now (drive unplugged).
    private(set) var unavailable: Set<UUID> = []

    @ObservationIgnored private let store: PhoneLibraryStore
    @ObservationIgnored private var accessing: URL?

    static let builtInID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let key = "phoneLibraries"
    private static let currentKey = "phoneLibraryCurrent"

    init(store: PhoneLibraryStore) {
        self.store = store
        var saved = (UserDefaults.standard.data(forKey: Self.key))
            .flatMap { try? JSONDecoder().decode([Location].self, from: $0) } ?? []
        if !saved.contains(where: \.isBuiltIn) {
            saved.insert(Location(id: Self.builtInID, name: "On My iPhone", bookmark: nil), at: 0)
        }
        locations = saved
        currentID = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:)) ?? Self.builtInID
        refreshAvailability()
        if currentID != Self.builtInID, !open(currentID) { _ = open(Self.builtInID) }
    }

    var current: Location { locations.first { $0.id == currentID } ?? locations[0] }

    // MARK: Folders

    func url(of location: Location) -> URL? {
        guard let bookmark = location.bookmark else { return PhoneLibraryStore.defaultRoot }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else { return nil }
        if stale, url.startAccessingSecurityScopedResource() {
            defer { url.stopAccessingSecurityScopedResource() }
            if let fresh = try? url.bookmarkData(), let index = locations.firstIndex(where: { $0.id == location.id }) {
                locations[index].bookmark = fresh
                persist()
            }
        }
        return url
    }

    /// Adds a folder picked in Files and opens it.
    @discardableResult
    func add(folder: URL) throws -> Location {
        guard folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { folder.stopAccessingSecurityScopedResource() }
        let bookmark = try folder.bookmarkData()
        if let existing = locations.first(where: { url(of: $0)?.standardizedFileURL == folder.standardizedFileURL && !$0.isBuiltIn }) {
            _ = open(existing.id)
            return existing
        }
        let location = Location(name: folder.lastPathComponent, bookmark: bookmark)
        locations.append(location)
        persist()
        _ = open(location.id)
        return location
    }

    func remove(_ location: Location) {
        guard !location.isBuiltIn else { return }
        locations.removeAll { $0.id == location.id }
        persist()
        if currentID == location.id { _ = open(Self.builtInID) }
    }

    func rename(_ location: Location, to name: String) {
        guard let index = locations.firstIndex(where: { $0.id == location.id }) else { return }
        locations[index].name = name.trimmingCharacters(in: .whitespaces).isEmpty ? locations[index].name : name
        persist()
    }

    /// Switches the app to a library. Returns false if its folder can't be reached.
    @discardableResult
    func open(_ id: UUID) -> Bool {
        guard let location = locations.first(where: { $0.id == id }), let url = url(of: location) else {
            unavailable.insert(id)
            return false
        }
        if !location.isBuiltIn {
            guard url.startAccessingSecurityScopedResource() else { unavailable.insert(id); return false }
            guard FileManager.default.fileExists(atPath: url.path) else {
                url.stopAccessingSecurityScopedResource()
                unavailable.insert(id)
                return false
            }
        }
        accessing?.stopAccessingSecurityScopedResource()
        accessing = location.isBuiltIn ? nil : url
        unavailable.remove(id)
        currentID = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.currentKey)
        store.switchRoot(to: url)
        return true
    }

    /// iOS has no mount notifications for apps: check when the app becomes
    /// active and while the library list is on screen.
    func refreshAvailability() {
        var missing: Set<UUID> = []
        for location in locations where !location.isBuiltIn {
            guard let url = url(of: location) else { missing.insert(location.id); continue }
            let ok = location.id == currentID || url.startAccessingSecurityScopedResource()
            if ok {
                if !FileManager.default.fileExists(atPath: url.path) { missing.insert(location.id) }
                if location.id != currentID { url.stopAccessingSecurityScopedResource() }
            } else {
                missing.insert(location.id)
            }
        }
        unavailable = missing
        if missing.contains(currentID) { _ = open(Self.builtInID) }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(locations) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    // MARK: Copying between libraries

    /// Copies videos (with captions, thumbnail and .info.json) into another
    /// library and adds them to its index, merged by yt-dlp id so ids, dates
    /// and watch positions are kept. Files already there are left alone.
    func copy(_ items: [VideoItem], to target: Location, progress: @escaping @MainActor (Int) -> Void) async throws {
        guard let targetURL = url(of: target) else { throw CocoaError(.fileNoSuchFile) }
        let sourceRoot = store.root
        let scoped = !target.isBuiltIn && target.id != currentID && targetURL.startAccessingSecurityScopedResource()
        defer { if scoped { targetURL.stopAccessingSecurityScopedResource() } }
        try await Task.detached(priority: .userInitiated) {
            try LibraryTransfer.copy(items, from: sourceRoot, to: targetURL) { count in
                Task { @MainActor in progress(count) }
            }
        }.value
    }
}

/// File work for copying between libraries (off the main thread).
enum LibraryTransfer {
    static func copy(_ items: [VideoItem], from sourceRoot: URL, to targetRoot: URL,
                     progress: (Int) -> Void) throws {
        let manager = FileManager.default
        let index = targetRoot.appendingPathComponent(".VideoLibrary/library.json")
        var existing = LibraryCodec.readItems(at: index)
        for (count, item) in items.enumerated() {
            var copied = item
            func move(_ path: String?) throws -> String? {
                guard let path, manager.fileExists(atPath: path) else { return nil }
                let relative = LibraryPaths.relativize(path, root: sourceRoot.path) ?? URL(fileURLWithPath: path).lastPathComponent
                guard let destination = SyncPath.resolve(relative, in: targetRoot) else { return nil }
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !manager.fileExists(atPath: destination.path) {
                    let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).copy-part")
                    try? manager.removeItem(at: partial)
                    try manager.copyItem(at: URL(fileURLWithPath: path), to: partial)
                    try manager.moveItem(at: partial, to: destination)
                }
                return destination.path
            }
            copied.videoFilePath = try move(item.videoFilePath)
            guard copied.videoFilePath != nil else { continue }
            copied.infoJSONPath = try move(item.infoJSONPath)
            copied.thumbnailPath = try move(item.thumbnailPath)
            copied.subtitlePaths = try item.subtitlePaths.compactMapValues { try move($0) }
            if let at = existing.firstIndex(where: { $0.ytdlpID == item.ytdlpID }) {
                existing[at] = VideoPackage.merge(received: copied, into: existing[at])
            } else {
                existing.append(copied)
            }
            try manager.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LibraryCodec.encode(existing).write(to: index, options: .atomic)
            progress(count + 1)
        }
    }
}
