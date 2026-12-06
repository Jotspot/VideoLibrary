import Foundation

/// Converts between the absolute paths stored in library.json and paths
/// relative to a library's root folder.
///
/// library.json stores absolute paths (the Mac's format). On iOS the app's
/// container moves between installs, and libraries move between machines and
/// drives, so paths are rebased onto the current root when a library loads.
/// Sync always sends root-relative paths.
enum LibraryPaths {
    /// Folders inside a library root that hold app data rather than uploader folders.
    static let appFolders: Set<String> = [".VideoLibrary", "Imported"]

    /// `path` relative to `root`, or nil if it isn't inside it.
    static func relativize(_ path: String, root: String) -> String? {
        let root = normalized(root)
        let path = normalized(path)
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count + 1))
    }

    static func absolutize(_ relative: String, root: String) -> String {
        normalized(root) + "/" + relative
    }

    /// Rewrites `path` from whatever root it was saved under onto `root`.
    /// Paths already under `root` are returned unchanged. Otherwise the part
    /// after the old root is found by its shape: `<uploader>/<file>` for
    /// downloads, or one of `appFolders` for app data and imports.
    static func rebase(_ path: String, onto root: String) -> String {
        if relativize(path, root: root) != nil { return path }
        guard let tail = libraryTail(of: path) else { return path }
        return absolutize(tail, root: root)
    }

    /// The root-relative part of a path saved under some other library root.
    static func libraryTail(of path: String) -> String? {
        let components = normalized(path).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // App data and imports: the last occurrence of a known app folder.
        if let index = components.lastIndex(where: { appFolders.contains($0) }) {
            return components[index...].joined(separator: "/")
        }
        // Downloads: <uploader>/<title> [<id>].<ext>, i.e. the last two components.
        guard components.count >= 2 else { return nil }
        return components.suffix(2).joined(separator: "/")
    }

    /// Every stored path of `item` rebased onto `root`. A path is only rewritten
    /// when the file isn't where it says: imported videos can be linked files
    /// outside the library (`local-` items), and those must keep their real path.
    static func rebase(_ item: VideoItem, onto root: String,
                       fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> VideoItem {
        func move(_ path: String) -> String {
            fileExists(path) ? path : rebase(path, onto: root)
        }
        var item = item
        item.videoFilePath = item.videoFilePath.map(move)
        item.thumbnailPath = item.thumbnailPath.map(move)
        item.infoJSONPath = item.infoJSONPath.map(move)
        item.subtitlePaths = item.subtitlePaths.mapValues(move)
        return item
    }

    private static func normalized(_ path: String) -> String {
        var path = (path as NSString).standardizingPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
