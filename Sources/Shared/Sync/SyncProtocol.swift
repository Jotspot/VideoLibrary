import Foundation

// Messages between the iPhone (client) and the Mac (host) over a
// `PeerConnection`. Paths are always relative to a library's root, in the
// shared on-disk layout (`<uploader>/<title> [<id>].<ext>`).

enum SyncService {
    /// Bonjour type. Browsed and advertised with peer-to-peer (AWDL) allowed,
    /// so it works on different Wi-Fi networks or none.
    static let bonjourType = "_vlsync._tcp"
    /// The iPhone app listens here (loopback only) for the Mac's USB connections.
    static let usbPort: UInt16 = 47816
    /// TXT record key holding the Mac's sync ID.
    static let txtDeviceID = "id"
    /// Bytes per data frame for file transfers.
    static let chunkSize = 4 << 20
    /// Data frames sent before waiting for the network to take them (pipelining).
    static let framesInFlight = 6
}

struct SyncLibrary: Codable, Sendable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var available: Bool
    var isCurrent: Bool
    var isExternal: Bool
    var itemCount: Int
}

/// One video in a Mac library, as the phone sees it.
struct SyncCatalogEntry: Codable, Sendable, Identifiable, Equatable {
    var ytdlpID: String
    var title: String
    var uploader: String
    var duration: TimeInterval
    var uploadDate: Date?
    var dateAdded: Date
    var progress: TimeInterval
    var progressUpdatedAt: Date?
    /// The video, info JSON, thumbnail and captions, relative to the library root.
    var files: [String]
    var totalSize: Int64
    /// Chosen for this phone by the device's `SyncSelection`.
    var selected: Bool

    var id: String { ytdlpID }
}

/// The Mac's music collection, as the phone mirrors it.
struct SyncMusicCatalog: Codable, Sendable, Equatable {
    struct Song: Codable, Sendable, Equatable, Identifiable {
        var id: UUID
        /// "<added folder name>/<path inside it>": where the phone keeps it.
        var relativePath: String
        var size: Int64
        var modified: Date?
        var liked: Bool
    }
    struct Playlist: Codable, Sendable, Equatable, Identifiable {
        enum Kind: String, Codable, Sendable { case folder, playlist }
        /// The Mac's folder (source) or playlist id.
        var id: UUID
        var name: String
        var kind: Kind
        var songIDs: [UUID]
    }
    var songs: [Song] = []
    var playlists: [Playlist] = []
}

struct ProgressStamp: Codable, Sendable, Equatable {
    var ytdlpID: String
    var seconds: TimeInterval
    var updatedAt: Date?
}

enum SyncRequest: Codable, Sendable {
    /// Pairing mode only: asks the Mac for a long-term key.
    case pair
    case libraries
    case catalog(libraryID: UUID)
    case pushProgress(libraryID: UUID, stamps: [ProgressStamp])
    case getSelection(libraryID: UUID)
    case setSelection(libraryID: UUID, selection: SyncSelection)
    /// Followed by the file as data frames from the Mac.
    case download(libraryID: UUID, path: String, offset: Int64)
    /// Followed by `size - offset` bytes of data frames from the phone.
    case upload(libraryID: UUID, path: String, size: Int64, offset: Int64)
    /// After uploading a video's files: index it on the Mac.
    case addToLibrary(libraryID: UUID, infoJSONPath: String, progress: ProgressStamp?)
    /// Asks for the Mac's saved sign-in for these sites ("youtube", "nebula").
    /// The Mac asks its user first; the cookies travel only inside the paired, encrypted channel.
    case signIn(services: [String])
    /// The Mac's music for this library (or its app-wide collection).
    case musicCatalog(libraryID: UUID)
    /// Followed by the song file as data frames. By id, so no path is ever trusted.
    case downloadSong(libraryID: UUID, songID: UUID, offset: Int64)
    /// The Mac reads its YouTube feed ("subscriptions" / "recommended") or
    /// searches, with its own sign-in, and sends the list. No cookies leave the Mac.
    case suggestions(feed: String, query: String?, limit: Int)
}

enum SyncReply: Codable, Sendable {
    case paired(key: Data, hostID: String, hostName: String)
    case libraries([SyncLibrary])
    case catalog([SyncCatalogEntry])
    case selection(SyncSelection)
    /// Before a download's data: the file's full size.
    case fileHeader(size: Int64)
    /// For an upload: how much the Mac already has (resume point).
    case uploadReady(offset: Int64)
    /// Netscape cookies for the services asked for (empty when the Mac has none).
    case signIn(netscapeText: String, services: [String])
    case music(SyncMusicCatalog)
    case suggestions([SuggestedVideo])
    case ok
    case failure(SyncFailure)
}

struct SyncFailure: Codable, Sendable, Error, Equatable, LocalizedError {
    enum Code: String, Codable, Sendable {
        case libraryOffline, notFound, badPath, notPaired, diskFull, declined, other
    }
    var code: Code
    var message: String
    var errorDescription: String? { message }
}

/// Paths sent over sync are relative and may only point inside a library.
enum SyncPath {
    /// The absolute file for `relative` under `root`, or nil if it would escape
    /// the root, touch the app's own `.VideoLibrary` folder, or is absolute.
    static func resolve(_ relative: String, in root: URL) -> URL? {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0") else { return nil }
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.first.map({ !$0.hasPrefix(".") }) == true else { return nil }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = base.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path.hasPrefix(base.path + "/") else { return nil }
        return candidate
    }

    static func relative(_ path: String, to root: URL) -> String? {
        LibraryPaths.relativize(path, root: root.path)
    }
}
