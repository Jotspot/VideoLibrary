import Foundation

/// One song file in a library's music collection.
struct Song: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    /// Absolute path, like VideoItem's paths.
    var path: String
    /// The added folder this file was found in.
    var sourceID: UUID
    var title: String
    var artist: String
    var album: String
    var albumArtist: String
    var trackNumber: Int?
    var discNumber: Int?
    var genre: String
    var year: Int?
    var duration: TimeInterval
    /// File name (in the artwork cache) of the embedded cover, if any.
    var artworkFile: String?
    var dateAdded: Date
    var fileModified: Date?
    var playCount: Int = 0
    var lastPlayed: Date?
    /// Optional so music.json files from before Liked Songs still decode.
    var isLiked: Bool? = nil

    var liked: Bool { isLiked == true }

    var url: URL { URL(fileURLWithPath: path) }

    /// Album artist when tagged, otherwise the track artist.
    var displayAlbumArtist: String { albumArtist.isEmpty ? artist : albumArtist }

    /// Whether the song matches a music search: every word of `query` must
    /// appear in the title, artist, album artist, album, genre or file name (ignoring
    /// case and accents), so "band bravo" finds "Bravo Tune" by Blue Band.
    /// An empty query matches everything.
    func matches(search query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields = [title, artist, albumArtist, album, genre, (path as NSString).lastPathComponent]
        return words.allSatisfy { word in
            fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// Groups tracks into albums.
    var albumKey: String { "\(displayAlbumArtist.lowercased())|\(album.lowercased())" }

    var formattedDuration: String {
        guard duration.isFinite, duration > 0 else { return "--:--" }
        let total = Int(duration)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

extension Array where Element == Song {
    /// The songs matching a music search (all of them for an empty query).
    func matching(search query: String) -> [Song] {
        query.allSatisfy(\.isWhitespace) ? self : filter { $0.matches(search: query) }
    }
}

/// A folder the user added with the + button. Its name doubles as a playlist.
struct MusicSource: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var path: String
}

/// A subfolder (at any depth) of an added folder that holds songs. Each one
/// is a playlist of the songs in it and below it, so a "Music" folder of
/// album or playlist folders becomes one playlist per folder.
struct FolderPlaylist: Identifiable, Hashable, Sendable {
    let sourceID: UUID
    /// Path inside the added folder, e.g. "Rock/Favourites".
    let relativePath: String

    var id: String { "\(sourceID.uuidString)/\(relativePath)" }
    var name: String { (relativePath as NSString).lastPathComponent }
    var depth: Int { relativePath.split(separator: "/").count }
}

/// A playlist the user made in the app.
struct MusicPlaylist: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var trackIDs: [UUID]
    var dateCreated: Date
    /// Downloaded songs waiting to join: file paths that become tracks
    /// once their folder has been scanned (optional so old files decode).
    var pendingPaths: [String]?
}

/// Everything persisted for one library: `.VideoLibrary/music.json`.
struct MusicLibraryFile: Codable, Sendable {
    var sources: [MusicSource] = []
    var tracks: [Song] = []
    var playlists: [MusicPlaylist] = []

    /// The collection in `directory`'s music.json, or an empty one.
    static func read(from directory: URL) -> MusicLibraryFile {
        (try? Data(contentsOf: directory.appendingPathComponent("music.json")))
            .flatMap { try? JSONDecoder().decode(MusicLibraryFile.self, from: $0) }
            ?? MusicLibraryFile()
    }

    /// Queues downloaded files for a playlist (creating it for `.new`).
    mutating func queue(_ paths: [String], for choice: MusicDownloadPlaylist) {
        guard !paths.isEmpty else { return }
        let index: Int
        switch choice {
        case .existing(let id):
            guard let found = playlists.firstIndex(where: { $0.id == id }) else { return }
            index = found
        case .new(let name):
            if let found = playlists.firstIndex(where: { $0.name == name }) {
                index = found
            } else {
                playlists.append(MusicPlaylist(id: UUID(), name: name, trackIDs: [], dateCreated: Date()))
                index = playlists.count - 1
            }
        }
        playlists[index].pendingPaths = (playlists[index].pendingPaths ?? []) + paths
    }

    /// Whether `folder` is an added folder or inside one.
    func covers(_ folder: URL) -> Bool {
        let path = folder.standardizedFileURL.path
        return sources.contains { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }
    }
}

/// An album built from tracks (not stored).
struct MusicAlbum: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let year: Int?
    let artworkFile: String?
    let tracks: [Song]
}

/// The playlist downloaded songs join: an existing one, or a new one.
enum MusicDownloadPlaylist: Sendable, Hashable {
    case existing(UUID)
    case new(String)
}
