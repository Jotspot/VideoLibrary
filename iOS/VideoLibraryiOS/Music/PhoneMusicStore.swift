import Foundation
import Observation

/// Music on the iPhone: "Downloaded Music" (audio-only downloads, in the
/// app's Documents so it shows in Files) plus any folders picked in Files.
/// Same models and scanner as the Mac (`MusicLibraryFile`, `MusicScanner`);
/// song files are never moved or changed.
@Observable
@MainActor
final class PhoneMusicStore {
    private(set) var file = MusicLibraryFile()
    private(set) var isScanning = false
    private(set) var scanStatus = ""

    @ObservationIgnored private var bookmarks: [UUID: Data] = [:]
    @ObservationIgnored private var rescanAgain = false

    static let downloadedSourceID = UUID(uuidString: "00000000-0000-0000-0000-00000000D0D0")!
    static let macSourceID = UUID(uuidString: "00000000-0000-0000-0000-0000000AC5AC")!

    /// Music synced from the Mac, in the Mac's folder layout.
    nonisolated static var macFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Music/From Mac", isDirectory: true)
    }

    nonisolated static var downloadedFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Music/Downloaded Music", isDirectory: true)
    }
    private static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Music", isDirectory: true)
    }
    private static var indexURL: URL { supportFolder.appendingPathComponent("music.json") }
    private static var bookmarksURL: URL { supportFolder.appendingPathComponent("music-folders.json") }
    static var artworkFolder: URL { supportFolder.appendingPathComponent("artwork", isDirectory: true) }

    static let songsDownloaded = Notification.Name("PhoneMusicSongsDownloaded")

    var songs: [Song] { file.tracks }
    var sources: [MusicSource] { file.sources }

    init() {
        try? FileManager.default.createDirectory(at: Self.downloadedFolder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.artworkFolder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.indexURL), let saved = try? JSONDecoder().decode(MusicLibraryFile.self, from: data) {
            file = saved
        }
        if let data = try? Data(contentsOf: Self.bookmarksURL),
           let saved = try? JSONDecoder().decode([UUID: Data].self, from: data) {
            bookmarks = saved
        }
        if !file.sources.contains(where: { $0.id == Self.downloadedSourceID }) {
            file.sources.insert(MusicSource(id: Self.downloadedSourceID, name: "Downloaded Music",
                                            path: Self.downloadedFolder.path), at: 0)
        }
        NotificationCenter.default.addObserver(forName: Self.songsDownloaded, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.rescan()
                }
            }
        }
    }

    // MARK: Folders

    func addFolder(_ url: URL) async throws {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { url.stopAccessingSecurityScopedResource() }
        let source = MusicSource(id: UUID(), name: url.lastPathComponent, path: url.path)
        bookmarks[source.id] = try url.bookmarkData()
        file.sources.append(source)
        persist()
        await rescan()
    }

    var playlists: [MusicPlaylist] { file.playlists }

    func tracks(in playlist: MusicPlaylist) -> [Song] {
        let byID = Dictionary(file.tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return playlist.trackIDs.compactMap { byID[$0] }
    }

    /// Whether a playlist mirrors one on the Mac (replaced at each sync).
    func isFromMac(_ playlist: MusicPlaylist) -> Bool { macPlaylistIDs.contains(playlist.id) }

    private var macPlaylistIDs: Set<UUID> {
        get { Set((UserDefaults.standard.stringArray(forKey: "musicMacPlaylists") ?? []).compactMap(UUID.init(uuidString:))) }
        set { UserDefaults.standard.set(newValue.map(\.uuidString), forKey: "musicMacPlaylists") }
    }

    /// After a music sync: the Mac's playlists (with the Mac's ids, songs as
    /// file paths here) replace the ones synced before; songs liked on the
    /// Mac are liked here too.
    func applyFromMac(playlists: [(id: UUID, name: String, paths: [String])], likedPaths: Set<String>) async {
        let hasMacFolder = FileManager.default.fileExists(atPath: Self.macFolder.path)
        if hasMacFolder, !file.sources.contains(where: { $0.id == Self.macSourceID }) {
            file.sources.insert(MusicSource(id: Self.macSourceID, name: "From Mac", path: Self.macFolder.path),
                                at: min(1, file.sources.count))
        }
        let previous = macPlaylistIDs
        file.playlists.removeAll { previous.contains($0.id) }
        for playlist in playlists {
            file.playlists.append(MusicPlaylist(id: playlist.id, name: playlist.name, trackIDs: [],
                                                dateCreated: Date(), pendingPaths: playlist.paths))
        }
        macPlaylistIDs = Set(playlists.map(\.id))
        pendingLikes.formUnion(likedPaths)
        persist()
        await rescan()
    }

    @ObservationIgnored private var pendingLikes = Set<String>()

    /// One spelling per file: symlinks resolved (/var → /private/var) and
    /// "." / ".." removed.
    nonisolated static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    func remove(_ source: MusicSource) {
        guard source.id != Self.downloadedSourceID, source.id != Self.macSourceID else { return }
        file.sources.removeAll { $0.id == source.id }
        file.tracks.removeAll { $0.sourceID == source.id }
        bookmarks[source.id] = nil
        persist()
    }

    /// The folder for a source, with access started for picked folders (caller stops it).
    private func open(_ source: MusicSource) -> (URL, Bool)? {
        if source.id == Self.downloadedSourceID { return (Self.downloadedFolder, false) }
        if source.id == Self.macSourceID { return (Self.macFolder, false) }
        guard let bookmark = bookmarks[source.id] else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        if stale, let fresh = try? url.bookmarkData() { bookmarks[source.id] = fresh }
        return (url, true)
    }

    /// Songs in folders outside the app need access while they play.
    func beginAccess(for song: Song) {
        guard song.sourceID != Self.downloadedSourceID, song.sourceID != Self.macSourceID, let source = sources.first(where: { $0.id == song.sourceID }) else { return }
        _ = open(source)   // kept open for the session; iOS releases it when the app quits
    }

    // MARK: Scanning

    /// Reads every source; unchanged files (same path and date) keep their
    /// identity, play counts and likes, as on the Mac.
    func rescan() async {
        guard !isScanning else { rescanAgain = true; return }
        isScanning = true
        defer {
            isScanning = false
            scanStatus = ""
            if rescanAgain { rescanAgain = false; Task { await rescan() } }
        }
        let known = Dictionary(file.tracks.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var updated: [Song] = []
        for source in file.sources {
            guard let (folder, scoped) = open(source) else {
                updated += file.tracks.filter { $0.sourceID == source.id }   // drive not connected
                continue
            }
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            if let index = file.sources.firstIndex(where: { $0.id == source.id }) { file.sources[index].path = folder.path }
            scanStatus = "Scanning \(source.name)…"
            let files = await Task.detached { MusicScanner.audioFiles(in: folder) }.value
            var toScan: [URL] = []
            for url in files {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if var song = known[url.path], song.fileModified == modified {
                    song.sourceID = source.id
                    updated.append(song)
                } else {
                    toScan.append(url)
                }
            }
            for scanned in await MusicScanner.scan(toScan, artworkDirectory: Self.artworkFolder) {
                let previous = known[scanned.path]
                var song = Song(id: previous?.id ?? UUID(), path: scanned.path, sourceID: source.id,
                                title: scanned.title, artist: scanned.artist, album: scanned.album,
                                albumArtist: scanned.albumArtist, trackNumber: scanned.trackNumber,
                                discNumber: scanned.discNumber, genre: scanned.genre, year: scanned.year,
                                duration: scanned.duration, artworkFile: scanned.artworkFile,
                                dateAdded: previous?.dateAdded ?? Date(), fileModified: scanned.fileModified)
                song.playCount = previous?.playCount ?? 0
                song.lastPlayed = previous?.lastPlayed
                song.isLiked = previous?.isLiked
                updated.append(song)
            }
        }
        // Songs waiting to join playlists (downloads, the Mac's playlists).
        // Compared as canonical paths: on a device the same file can be
        // /private/var/mobile/… (sync) or /var/mobile/… (the folder scan).
        let idByPath = Dictionary(updated.map { (Self.canonical($0.path), $0.id) }, uniquingKeysWith: { a, _ in a })
        for index in file.playlists.indices {
            guard let pending = file.playlists[index].pendingPaths, !pending.isEmpty else { continue }
            let found = pending.compactMap { idByPath[Self.canonical($0)] }
            file.playlists[index].trackIDs += found.filter { !file.playlists[index].trackIDs.contains($0) }
            let left = pending.filter { idByPath[Self.canonical($0)] == nil && FileManager.default.fileExists(atPath: $0) }
            file.playlists[index].pendingPaths = left.isEmpty ? nil : left
        }
        let likes = Set(pendingLikes.map(Self.canonical))
        for index in updated.indices where likes.contains(Self.canonical(updated[index].path)) {
            updated[index].isLiked = true
        }
        let scanned = Set(updated.map { Self.canonical($0.path) })
        pendingLikes = pendingLikes.filter { !scanned.contains(Self.canonical($0)) }
        file.tracks = updated
        persist()
    }

    // MARK: Changes

    func toggleLike(_ song: Song) {
        guard let index = file.tracks.firstIndex(where: { $0.id == song.id }) else { return }
        file.tracks[index].isLiked = !(file.tracks[index].liked)
        persist()
    }

    func recordPlay(_ song: Song) {
        guard let index = file.tracks.firstIndex(where: { $0.id == song.id }) else { return }
        file.tracks[index].playCount += 1
        file.tracks[index].lastPlayed = Date()
        persist()
    }

    func artworkURL(for song: Song) -> URL? {
        song.artworkFile.map { Self.artworkFolder.appendingPathComponent($0) }
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: Self.supportFolder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(file) { try? data.write(to: Self.indexURL, options: .atomic) }
        if let data = try? JSONEncoder().encode(bookmarks) { try? data.write(to: Self.bookmarksURL, options: .atomic) }
    }
}
