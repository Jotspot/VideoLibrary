import AppIntents
import UIKit

/// Shortcuts action "Download Video": give it a link (or put it in a share-sheet
/// shortcut) and VideoLibrary starts the download. With Settings › Downloads ›
/// Keep Running in the Background on, it runs without opening the app (the
/// silent-audio keep-alive keeps it going); otherwise the app opens.
struct DownloadVideoIntent: AppIntent {
    static let title: LocalizedStringResource = "Download Video"
    static let description = IntentDescription("Downloads a video link with VideoLibrary, using your default quality.")
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Parameter(title: "Link")
    var link: URL

    static var parameterSummary: some ParameterSummary {
        Summary("Download \(\.$link)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if BackgroundKeepAlive.isEnabled, let downloads = PhoneDownloadManager.current {
            downloads.enqueueInBackground(url: link.absoluteString)
            return .result()
        }
        try await continueInForeground(alwaysConfirm: false)
        var components = URLComponents()
        components.scheme = "videolibrary"
        components.host = "download"
        components.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        if let url = components.url { await UIApplication.shared.open(url) }
        return .result()
    }
}

struct VideoLibraryShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: DownloadVideoIntent(),
                    phrases: ["Download a video with \(.applicationName)"],
                    shortTitle: "Download Video",
                    systemImageName: "arrow.down.circle")
    }
}
