import SwiftUI

/// Settings › Storage: where the space goes (videos, music, partial
/// downloads, caches, yt-dlp updates, logs, the app itself) and buttons to
/// clear what can be cleared.
struct StorageSettingsView: View {
    @Environment(PhoneLibraryStore.self) private var library
    @Environment(PhoneDownloadManager.self) private var downloads
    @State private var usage: Usage?
    @State private var confirm: Clearable?

    struct Usage: Sendable {
        var videos: Int64 = 0
        var downloadedMusic: Int64 = 0
        var macMusic: Int64 = 0
        var partial: Int64 = 0
        var caches: Int64 = 0
        var updates: Int64 = 0
        var logs: Int64 = 0
        var app: Int64 = 0
        var free: Int64 = 0

        var data: Int64 { videos + downloadedMusic + macMusic + partial + caches + updates + logs }
    }

    enum Clearable: String, Identifiable {
        case partial, caches, logs
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section {
                if let usage {
                    UsageBar(usage: usage).padding(.vertical, 6)
                } else {
                    HStack { ProgressView(); Text("Measuring…").foregroundStyle(.secondary) }
                }
            } footer: {
                Text("In iPhone Settings › General › iPhone Storage, “App Size” is the app itself (yt-dlp and the Python it runs on), and “Documents & Data” is everything below: your videos, music and caches.")
            }

            Section {
                NavigationLink { StorageView() } label: {
                    row("Videos", "film", Color.blue, \.videos)
                }
                NavigationLink { OptimizeStorageView() } label: {
                    Label { Text("Optimize Storage") } icon: { Image(systemName: "wand.and.sparkles").foregroundStyle(Color.green) }
                }
                row("Downloaded Music", "music.note", Color.pink, \.downloadedMusic)
                row("Music from the Mac", "desktopcomputer", Color.purple, \.macMusic)
            } header: {
                Text("Your Content")
            } footer: {
                Text("Tap Videos to clear watched videos, old ones or whole channels; Optimize Storage shrinks videos without deleting them. Music from the Mac follows Settings › Mac Sync.")
            }

            Section {
                row("Unfinished Downloads", "arrow.down.circle.dotted", Color.orange, \.partial, clear: .partial)
                row("Caches", "internaldrive", Color.gray, \.caches, clear: .caches)
                row("yt-dlp Updates", "wrench.and.screwdriver", Color.teal, \.updates)
                row("Debug Log", "doc.text", Color.secondary, \.logs, clear: .logs)
                ShareLink(item: DebugLog.fileURL) {
                    Label("Share Debug Log", systemImage: "square.and.arrow.up")
                }
                .disabled((usage?.logs ?? 0) == 0)
            } header: {
                Text("Other")
            } footer: {
                Text("Unfinished downloads still in the Downloads list are kept so they can resume. Caches are rebuilt when needed. The debug log (with sign-in details removed) is also in Files › On My iPhone › VideoLibrary › Logs.")
            }
            Color.clear.frame(height: 40).listRowBackground(Color.clear)   // room above the tab bar
        }
        .navigationTitle("App Storage")
        .onAppear { Task { await measure() } }   // also after returning from Videos
        .refreshable { await measure() }
        .confirmationDialog(title(for: confirm), isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
            if let confirm {
                Button(title(for: confirm), role: .destructive) { clear(confirm) }
            }
        }
    }

    // MARK: Rows

    private func row(_ title: String, _ icon: String, _ color: Color, _ keyPath: KeyPath<Usage, Int64>,
                     clear: Clearable? = nil) -> some View {
        let bytes = usage?[keyPath: keyPath]
        return HStack {
            Label { Text(title) } icon: { Image(systemName: icon).foregroundStyle(color) }
            Spacer()
            Text(bytes.map { $0 == 0 ? "None" : Self.format($0) } ?? "—")
                .foregroundStyle(.secondary).monospacedDigit()
                .contentTransition(.numericText(value: Double(bytes ?? 0)))
                .animation(.snappy, value: bytes)
            if let clear, let bytes, bytes > 0 {
                Button("Clear") { confirm = clear }
                    .buttonStyle(.bordered).controlSize(.small).tint(.red)
            }
        }
    }

    private func title(for what: Clearable?) -> String {
        switch what {
        case .partial: "Delete Unfinished Downloads"
        case .caches: "Clear Caches"
        case .logs: "Clear Debug Log"
        case nil: ""
        }
    }

    static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: Measuring and clearing

    private var tmpFolder: URL { library.root.appendingPathComponent(".VideoLibrary/tmp", isDirectory: true) }

    private static var cacheFolders: [URL] {
        let manager = FileManager.default
        return [manager.urls(for: .cachesDirectory, in: .userDomainMask)[0],
                manager.temporaryDirectory,
                URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cache", isDirectory: true)]
    }

    private func measure() async {
        let root = library.root
        let tmp = tmpFolder
        let updates = YtDlpEngine.updatedPackagesFolder
        usage = await Task.detached(priority: .utility) {
            var usage = Usage()
            usage.partial = Self.size(of: tmp)
            usage.videos = max(0, Self.size(of: root) - usage.partial)
            usage.downloadedMusic = Self.size(of: PhoneMusicStore.downloadedFolder)
            usage.macMusic = Self.size(of: PhoneMusicStore.macFolder)
            usage.caches = Self.cacheFolders.reduce(0) { $0 + Self.size(of: $1) }
            usage.updates = updates.map(Self.size(of:)) ?? 0
            usage.logs = Self.size(of: DebugLog.fileURL.deletingLastPathComponent())
            usage.app = Self.size(of: Bundle.main.bundleURL)
            usage.free = PhoneSyncService.freeSpace(at: root)
            return usage
        }.value
    }

    private func clear(_ what: Clearable) {
        let manager = FileManager.default
        switch what {
        case .partial:
            let keep = Set(downloads.tasks.filter { !$0.phase.isDone || $0.phase == .failed }.map(\.id.uuidString))
            for folder in (try? manager.contentsOfDirectory(at: tmpFolder, includingPropertiesForKeys: nil)) ?? []
            where !keep.contains(folder.lastPathComponent) {
                try? manager.removeItem(at: folder)
            }
        case .caches:
            for folder in Self.cacheFolders {
                for item in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                    try? manager.removeItem(at: item)
                }
            }
        case .logs:
            DebugLog.clear()
        }
        DebugLog.write("Storage: cleared \(what.rawValue)", category: "storage")
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            await measure()
        }
    }

    nonisolated static func size(of url: URL) -> Int64 {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        if !isDirectory.boolValue {
            let values = try? url.resourceValues(forKeys: Set(keys))
            return Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        var total: Int64 = 0
        let enumerator = manager.enumerator(at: url, includingPropertiesForKeys: keys)
        while let file = enumerator?.nextObject() as? URL {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}

/// A stacked bar of what uses the space, like iPhone Storage's.
private struct UsageBar: View {
    let usage: StorageSettingsView.Usage

    var body: some View {
        let parts: [(String, Int64, Color)] = [
            ("Videos", usage.videos, .blue),
            ("Music", usage.downloadedMusic + usage.macMusic, .pink),
            ("Other", usage.partial + usage.caches + usage.updates + usage.logs, .orange),
            ("App", usage.app, .gray)
        ]
        let total = max(1, parts.reduce(0) { $0 + $1.1 })
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(StorageSettingsView.format(usage.data + usage.app)).font(.title2.weight(.semibold))
                    .contentTransition(.numericText(value: Double(usage.data + usage.app)))
                    .animation(.snappy, value: usage.data + usage.app)
                Text("used by VideoLibrary").font(.subheadline).foregroundStyle(.secondary)
                Text("\(StorageSettingsView.format(usage.free)) free on this iPhone")
                    .font(.footnote).foregroundStyle(.tertiary)
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(parts.filter { $0.1 > 0 }, id: \.0) { part in
                        part.2.frame(width: max(3, proxy.size.width * CGFloat(part.1) / CGFloat(total)))
                    }
                }
                .clipShape(.capsule)
            }
            .frame(height: 12)
            HStack(spacing: 14) {
                ForEach(parts, id: \.0) { part in
                    HStack(spacing: 5) {
                        Circle().fill(part.2).frame(width: 8, height: 8)
                        Text(part.0).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
