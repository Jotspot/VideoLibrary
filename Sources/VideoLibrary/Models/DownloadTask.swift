import Foundation
import Observation

@Observable
final class DownloadTask: Identifiable, @unchecked Sendable {
    let id = UUID()
    var videoItem: VideoItem?
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speed: Double = 0
    var isPlaylist = false
    var completedVideoCount = 0
    var phase: Phase = .fetchingInfo
    /// The site being downloaded from ("YouTube", "Nebula", …), for messages.
    var sourceName = "YouTube"
    /// Shown until yt-dlp reports the real title (e.g. known from Suggestions).
    var placeholderTitle: String?
    /// Set while retrying with the YouTube sign-in after an anonymous attempt.
    var isRetryingWithSignIn = false
    /// Replaces the status line during a fallback step ("Getting the HD
    /// version…").
    var stageNote: String?
    /// Set when the download finished but only in low quality because of
    /// YouTube's SABR streaming; keeps the row in the panel with next steps.
    var qualityNotice: QualityNotice?
    /// A note shown after the download finished (e.g. the playlist link
    /// didn't work, so only one video was saved); stays until dismissed.
    var notice: String?

    static let playlistNotRecognizedNotice = "YouTube didn't recognize the playlist in this link, so only the video was downloaded. The link may be cut off: open the playlist on YouTube, copy the full address (or use Share › Copy link) and try again."
    @ObservationIgnored var operation: Task<Void, Never>?
    /// Starts the same download again (set by LibraryStore.startDownload).
    @ObservationIgnored var retry: (() -> Void)?

    /// Clears progress before another attempt so the previous attempt's
    /// size and percentage don't linger.
    func resetProgress() {
        downloadedBytes = 0
        totalBytes = 0
        speed = 0
    }

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(downloadedBytes) / Double(totalBytes))
    }

    var hasDeterminateProgress: Bool {
        totalBytes > 0
    }

    /// Status line, naming the site ("Contacting Nebula…").
    var statusText: String {
        if let stageNote, canCancel { return stageNote }
        if case .fetchingInfo = phase { return "Contacting \(sourceName)…" }
        return phase.label
    }

    var percentageLabel: String {
        guard hasDeterminateProgress else {
            return downloadedBytes > 0
                ? ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)
                : "Preparing…"
        }
        return String(format: "%.0f%%", progress * 100)
    }

    var title: String {
        if isPlaylist {
            guard let title = videoItem?.title else { return "Fetching playlist info..." }
            return "Playlist: \(title)"
        }
        return videoItem?.title ?? placeholderTitle ?? "Getting video info…"
    }

    var canCancel: Bool {
        switch phase {
        case .fetchingInfo, .downloading, .postProcessing:
            true
        case .cancelling, .complete, .failed:
            false
        }
    }

    func cancel() {
        guard canCancel else { return }
        phase = .cancelling
        operation?.cancel()
    }

    enum QualityNotice: Sendable {
        /// SABR detected and the other YouTube clients didn't get HD.
        case needsSABRAddon
        /// The SABR add-on was tried and didn't get HD either.
        case sabrAddonFailed
        /// yt-dlp couldn't solve YouTube's player challenge (it's out of
        /// date), so the video came out below the chosen resolution.
        case outdatedTools
    }

    enum Phase: Sendable {
        case fetchingInfo
        case downloading
        case postProcessing
        case cancelling
        case complete
        case failed(DownloadFailure)

        var label: String {
            switch self {
            case .fetchingInfo: "Contacting YouTube…"
            case .downloading: "Downloading"
            case .postProcessing: "Processing..."
            case .cancelling: "Cancelling..."
            case .complete: "Complete"
            case .failed(let failure): failure.title
            }
        }
    }

    init(videoItem: VideoItem? = nil) {
        self.videoItem = videoItem
    }
}
