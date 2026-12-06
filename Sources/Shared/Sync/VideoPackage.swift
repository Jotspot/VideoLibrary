import Foundation

/// A `.vlvideo` file: one video with its thumbnail, captions, .info.json and
/// library entry (including watch progress), for AirDrop between the apps.
///
/// Layout: `VLVIDEO1`, an 8-byte big-endian manifest length, the manifest
/// JSON, then each file's bytes in manifest order. Every path is relative and
/// checked with `SyncPath` on import, so a package can only add files inside
/// the receiving library.
enum VideoPackage {
    static let fileExtension = "vlvideo"
    static let typeIdentifier = "com.videolibrary.vlvideo"
    private static let magic = Data("VLVIDEO1".utf8)

    struct Manifest: Codable {
        struct File: Codable {
            var path: String
            var size: Int64
        }
        var version = 1
        /// Paths in the item are relative to the library root.
        var item: VideoItem
        var files: [File]
    }

    enum Failure: Error, LocalizedError {
        case notAPackage, badPath(String), truncated, noVideo
        var errorDescription: String? {
            switch self {
            case .notAPackage: "This isn't a VideoLibrary video file."
            case .badPath(let path): "The video file contains an unsafe path (\(path))."
            case .truncated: "The video file is incomplete."
            case .noVideo: "The package has no video in it."
            }
        }
    }

    /// Writes `item` (stored in the library at `root`) to a package at `destination`.
    static func write(_ item: VideoItem, root: URL, to destination: URL) throws {
        let absolute = ([item.videoFilePath, item.infoJSONPath, item.thumbnailPath].compactMap { $0 }
            + item.subtitlePaths.values.sorted())
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard let video = item.videoFilePath, absolute.first == video else { throw Failure.noVideo }

        var files: [Manifest.File] = []
        var sources: [URL] = []
        for path in absolute {
            // Linked imports outside the library travel under their file name.
            let relative = LibraryPaths.relativize(path, root: root.path) ?? URL(fileURLWithPath: path).lastPathComponent
            files.append(.init(path: relative, size: fileSize(path)))
            sources.append(URL(fileURLWithPath: path))
        }
        func relative(_ path: String?) -> String? {
            guard let path, let index = absolute.firstIndex(of: path) else { return nil }
            return files[index].path
        }
        var portable = item
        portable.videoFilePath = relative(item.videoFilePath)
        portable.infoJSONPath = relative(item.infoJSONPath)
        portable.thumbnailPath = relative(item.thumbnailPath)
        portable.subtitlePaths = item.subtitlePaths.compactMapValues { relative($0) }

        let manifest = try JSONEncoder().encode(Manifest(item: portable, files: files))
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        var length = UInt64(manifest.count).bigEndian
        try out.write(contentsOf: Data(bytes: &length, count: 8))
        try out.write(contentsOf: manifest)
        for source in sources {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk)
            }
        }
    }

    /// Reads a package's manifest without unpacking it.
    static func manifest(of package: URL) throws -> Manifest {
        let input = try FileHandle(forReadingFrom: package)
        defer { try? input.close() }
        return try readManifest(input)
    }

    /// Unpacks into the library at `root` and returns the entry with absolute
    /// paths. Files already there (same video) are replaced.
    static func unpack(_ package: URL, into root: URL) throws -> VideoItem {
        let input = try FileHandle(forReadingFrom: package)
        defer { try? input.close() }
        let manifest = try readManifest(input)

        var destinations: [String: URL] = [:]
        for file in manifest.files {
            guard let url = SyncPath.resolve(file.path, in: root), file.size >= 0 else { throw Failure.badPath(file.path) }
            destinations[file.path] = url
        }
        for file in manifest.files {
            let destination = destinations[file.path]!
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let partial = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).vlvideo-part")
            FileManager.default.createFile(atPath: partial.path, contents: nil)
            let out = try FileHandle(forWritingTo: partial)
            var remaining = file.size
            do {
                while remaining > 0 {
                    guard let chunk = try input.read(upToCount: Int(min(remaining, 4 << 20))), !chunk.isEmpty else {
                        throw Failure.truncated
                    }
                    try out.write(contentsOf: chunk)
                    remaining -= Int64(chunk.count)
                }
                try out.close()
            } catch {
                try? out.close()
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partial, to: destination)
        }

        var item = manifest.item
        func absolute(_ relative: String?) -> String? { relative.flatMap { destinations[$0]?.path } }
        item.videoFilePath = absolute(item.videoFilePath)
        item.infoJSONPath = absolute(item.infoJSONPath)
        item.thumbnailPath = absolute(item.thumbnailPath)
        item.subtitlePaths = item.subtitlePaths.compactMapValues { absolute($0) }
        guard item.videoFilePath != nil else { throw Failure.noVideo }
        item.status = .downloaded
        return item
    }

    private static func readManifest(_ input: FileHandle) throws -> Manifest {
        guard let header = try input.read(upToCount: 16), header.count == 16, header.prefix(8) == magic else {
            throw Failure.notAPackage
        }
        let length = header.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length > 0, length < 16 << 20,
              let data = try input.read(upToCount: Int(length)), data.count == Int(length) else { throw Failure.truncated }
        return try JSONDecoder().decode(Manifest.self, from: data)
    }

    private static func fileSize(_ path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int64) ?? 0
    }
}

extension VideoPackage {
    /// A file name for the package: the video's title, made safe.
    static func fileName(for item: VideoItem) -> String {
        let cleaned = item.title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? item.ytdlpID : String(cleaned.prefix(120))) + "." + fileExtension
    }

    /// Writes a package into a fresh temporary folder and returns its URL.
    static func makeTemporaryPackage(for item: VideoItem, root: URL) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("vlvideo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName(for: item))
        try write(item, root: root, to: url)
        return url
    }

    /// Merges a received entry into an existing one: the receiver keeps its
    /// identity and date added; the newer watch position wins.
    static func merge(received: VideoItem, into existing: VideoItem?) -> VideoItem {
        guard let existing else { return received }
        var item = received
        item.id = existing.id
        item.dateAdded = existing.dateAdded
        let winner = SyncMerge.newer(
            local: ProgressStamp(ytdlpID: existing.ytdlpID, seconds: existing.watchProgress, updatedAt: existing.watchProgressUpdatedAt),
            remote: ProgressStamp(ytdlpID: received.ytdlpID, seconds: received.watchProgress, updatedAt: received.watchProgressUpdatedAt))
        item.watchProgress = winner.seconds
        item.watchProgressUpdatedAt = winner.updatedAt
        return item
    }
}
