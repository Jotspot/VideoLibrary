import Foundation

/// Resolution badges and low-quality detection, read from a video's .info.json.
enum VideoQuality {
    struct Info: Sendable {
        let width: Int
        let height: Int
        let formatID: String?
        /// The short side, so vertical videos aren't flagged as low resolution.
        var shortSide: Int { min(width > 0 ? width : height, height) }
    }

    static func read(infoJSONPath path: String) -> Info? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return Info(width: json["width"] as? Int ?? 0,
                    height: json["height"] as? Int ?? 0,
                    formatID: json["format_id"] as? String)
    }

    static func resolutionLabel(shortSide: Int) -> String? {
        switch shortSide {
        case ..<1: nil
        case 2000...: "4K"
        case 1400...: "1440p"
        case 1000...: "1080p"
        case 700...: "720p"
        case 460...: "480p"
        case 340...: "360p"
        default: "\(shortSide)p"
        }
    }

    /// The badge for an item: "MP3"/"M4A" for audio, else its resolution.
    static func label(for item: VideoItem, info: Info?) -> String? {
        let ext = (item.videoFilePath as NSString?)?.pathExtension.lowercased()
        if ext == "mp3" { return "MP3" }
        if ext == "m4a" { return "M4A" }
        return info.flatMap { resolutionLabel(shortSide: $0.shortSide) }
    }
}
