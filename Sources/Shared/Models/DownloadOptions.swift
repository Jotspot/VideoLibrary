import Foundation

// Download choices and yt-dlp errors shared by the Mac and iOS apps.
// (Moved out of YtDlpService.swift so iOS can use them without the Mac's subprocess code.)

enum YtDlpError: Error, LocalizedError {
    case binaryNotFound
    case ffmpegNotFound
    case outputDirectoryUnavailable(String)
    case cookieCacheUnavailable(String)
    case youtubeAuthenticationRequired
    case nonZeroExit(Int32, String)
    case invalidOutput

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            "yt-dlp not found. Install via: brew install yt-dlp"
        case .ffmpegNotFound:
            "ffmpeg not found. Install via: brew install ffmpeg"
        case .outputDirectoryUnavailable(let path):
            "The selected library folder is unavailable or not writable: \(path)"
        case .cookieCacheUnavailable(let path):
            "Could not create the cookie cache at: \(path)"
        case .youtubeAuthenticationRequired:
            "YouTube requires sign-in verification. Choose the browser where you are signed in under Browser Cookies, then retry."
        case .nonZeroExit(let code, let output):
            "yt-dlp exited with code \(code). Output: \(output)"
        case .invalidOutput:
            "Failed to parse yt-dlp output."
        }
    }
}

enum BrowserCookieSource: String, CaseIterable, Identifiable, Sendable {
    case none
    case safari
    case chrome
    case firefox
    case brave
    case edge
    case chromium
    case opera
    case vivaldi

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "None"
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .firefox: "Firefox"
        case .brave: "Brave"
        case .edge: "Microsoft Edge"
        case .chromium: "Chromium"
        case .opera: "Opera"
        case .vivaldi: "Vivaldi"
        }
    }

    var ytdlpValue: String? {
        self == .none ? nil : rawValue
    }
}

enum DownloadResolution: String, CaseIterable, Identifiable, Sendable {
    case best
    case p2160
    case p1440
    case p1080
    case p720
    case p480

    var id: String { rawValue }

    var label: String {
        switch self {
        case .best: "Best Available"
        case .p2160: "2160p"
        case .p1440: "1440p"
        case .p1080: "1080p"
        case .p720: "720p"
        case .p480: "480p"
        }
    }

    var maxHeight: Int? {
        switch self {
        case .best: nil
        case .p2160: 2160
        case .p1440: 1440
        case .p1080: 1080
        case .p720: 720
        case .p480: 480
        }
    }
}

enum DownloadQuality: String, CaseIterable, Identifiable, Sendable {
    case best
    case balanced
    case smallerFile

    var id: String { rawValue }

    var label: String {
        switch self {
        case .best: "Best"
        case .balanced: "Balanced"
        case .smallerFile: "Smaller File"
        }
    }

    var helpText: String {
        switch self {
        case .best:
            "Uses the best H.264 MP4 stream within the selected resolution."
        case .balanced:
            "Prefers 30 fps H.264 MP4 when available to keep downloads smaller."
        case .smallerFile:
            "Prefers 30 fps and caps best-available downloads at 720p."
        }
    }
}

/// yt-dlp `--format` strings shared by both apps, so the Mac and the iPhone
/// pick the same H.264 + AAC streams (playable by AVFoundation without ffmpeg).
enum FormatSelector {
    static func maxHeight(resolution: DownloadResolution, quality: DownloadQuality) -> Int? {
        guard quality == .smallerFile else { return resolution.maxHeight }
        return min(resolution.maxHeight ?? 720, 720)
    }

    /// yt-dlp's format sort (`-S`), applied before the selector: the largest
    /// short side up to the chosen size (`res` is min(width, height), so
    /// portrait videos and Shorts get their full size), then 30 fps over 60
    /// at that size unless Best Quality is chosen. A `[height<=]` + `[fps<=30]`
    /// filter instead picked 480p for 60 fps and vertical videos.
    static func sort(resolution: DownloadResolution, quality: DownloadQuality) -> [String] {
        var fields: [String] = []
        if let maxHeight = maxHeight(resolution: resolution, quality: quality) {
            fields.append("res:\(maxHeight)")
        } else {
            fields.append("res")
        }
        if quality != .best { fields.append("fps:30") }
        return fields
    }

    /// Codec and container choices only; the size comes from `sort`.
    static func video(resolution: DownloadResolution, quality: DownloadQuality) -> String {
        let preferredAudio = quality == .smallerFile
            ? "bestaudio[ext=m4a][abr<=128]"
            : "bestaudio[ext=m4a]"
        let fallbackAudio = "bestaudio[ext=m4a]"

        let video = "bestvideo[vcodec^=avc1][ext=mp4]"
        let looseVideo = "bestvideo[vcodec^=avc1]"
        let single = "best[ext=mp4][vcodec^=avc1]"
        let looseSingle = "best[vcodec^=avc1]"
        // Some sites label H.264 "h264", not "avc1" (TikTok).
        let h264 = "[vcodec~='^(avc|h264)']"

        return orderedUnique([
            "\(video)+\(preferredAudio)",
            "\(video)+\(fallbackAudio)",
            single,
            "\(looseVideo)+bestaudio",
            looseSingle,
            "best\(h264)",
            "bestvideo\(h264)+bestaudio"
        ]).joined(separator: "/")
    }

    /// AAC audio only (the iPhone has no MP3 encoder; the Music tab reads M4A).
    static let audioOnly = "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]"

    /// A result well below what was asked for (YouTube's SABR experiment
    /// leaves only 360p format 18). Same rule as the Mac's DownloadOutcome.isLow.
    static func isLow(shortSide: Int?, resolution: DownloadResolution) -> Bool {
        guard let shortSide else { return false }
        let wanted = resolution.maxHeight ?? 1080
        return shortSide < min(wanted, 720) * 2 / 3
    }

    static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
