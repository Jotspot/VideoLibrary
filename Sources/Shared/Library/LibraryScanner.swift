import Foundation

/// Keeps a library index in step with the files on disk. Shared by the Mac and
/// iOS apps (a library can be filled by either, or copied in through Finder/Files).
enum LibraryScanner {
    /// Returns updated items if any downloaded video's file had moved.
    static func repairMissingFileReferences(in items: [VideoItem], root: URL) -> [VideoItem]? {
        func missing(_ item: VideoItem) -> Bool {
            item.status == .downloaded
                && !item.ytdlpID.hasPrefix("local-")
                && (item.videoFilePath == nil || !FileManager.default.fileExists(atPath: item.videoFilePath ?? ""))
        }
        guard items.contains(where: missing) else { return nil }
        var repaired = items
        var didRepair = false
        for index in repaired.indices where missing(repaired[index]) {
            let references = DownloadedFileLocator.find(in: root, for: repaired[index])
            guard let videoPath = references.video else { continue }
            repaired[index].videoFilePath = videoPath
            repaired[index].thumbnailPath = references.thumbnail
            repaired[index].subtitlePaths = references.subtitles
            repaired[index].infoJSONPath = references.infoJSON
            let attrs = try? FileManager.default.attributesOfItem(atPath: videoPath)
            repaired[index].videoFileSize = (attrs?[.size] as? NSNumber)?.int64Value
            didRepair = true
        }
        return didRepair ? repaired : nil
    }

    /// Downloads on disk (found by their .info.json) that library.json doesn't know about.
    static func indexDownloadedFiles(existing items: [VideoItem], root: URL) -> [VideoItem] {
        var existingIDs = Set(items.map(\.ytdlpID))
        var found: [VideoItem] = []
        for infoJSONPath in DownloadedFileLocator.infoJSONFiles(in: root) {
            guard let item = DiskVideoInfo.read(from: URL(fileURLWithPath: infoJSONPath))?.videoItem(),
                  !existingIDs.contains(item.ytdlpID) else { continue }
            let references = DownloadedFileLocator.references(nearInfoJSONPath: infoJSONPath)
            guard let videoPath = references.video else { continue }
            var completedItem = item
            completedItem.videoFilePath = videoPath
            completedItem.thumbnailPath = references.thumbnail
            completedItem.subtitlePaths = references.subtitles
            completedItem.infoJSONPath = references.infoJSON ?? infoJSONPath
            let attrs = try? FileManager.default.attributesOfItem(atPath: videoPath)
            completedItem.videoFileSize = (attrs?[.size] as? NSNumber)?.int64Value
            found.append(completedItem)
            existingIDs.insert(completedItem.ytdlpID)
        }
        return found
    }
}
