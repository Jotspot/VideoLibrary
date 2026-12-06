import Foundation

/// The fields the apps read from a yt-dlp `.info.json` to rebuild a library
/// entry for a video found on disk (one missing from library.json, or one
/// received from another device).
struct DiskVideoInfo: Decodable, Sendable {
    let id: String
    let title: String
    let uploader: String?
    let uploader_id: String?
    let upload_date: String?
    let duration: Double?
    let description: String?
    let tags: [String]?
    let view_count: Int?
    let like_count: Int?

    static func read(from url: URL) -> DiskVideoInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DiskVideoInfo.self, from: data)
    }

    /// yt-dlp's `upload_date` (`yyyyMMdd`) as a date.
    var uploadDate: Date? {
        guard let upload_date, upload_date.count == 8 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        return formatter.date(from: upload_date)
    }

    /// A downloaded library entry with this metadata; file paths are filled in by the caller.
    func videoItem() -> VideoItem {
        VideoItem(
            ytdlpID: id,
            title: title,
            uploader: uploader ?? "Unknown",
            uploaderID: uploader_id ?? id,
            uploadDate: uploadDate,
            duration: duration ?? 0,
            description: description ?? "",
            tags: tags ?? [],
            viewCount: view_count,
            likeCount: like_count,
            status: .downloaded
        )
    }
}
