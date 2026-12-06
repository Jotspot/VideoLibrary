import SwiftUI

@main
struct VideoLibraryApp: App {
    @State private var store: LibraryStore
    @State private var suggestionsStore: YouTubeSuggestionsStore
    @State private var syncHost = SyncHost()
    @AppStorage("playerOpensFullScreen") private var playerOpensFullScreen = false

    init() {
        // Encrypt any plaintext secrets left by older versions before
        // anything reads them.
        SecurityCheck.shared.migrateAtLaunch()
        CaptionPreference.migrate()   // old "Outline" background → edge style
        _store = State(initialValue: LibraryStore())
        _suggestionsStore = State(initialValue: YouTubeSuggestionsStore())

        // Cookie settings used to be separate for Suggestions; carry them over.
        let defaults = UserDefaults.standard
        for (old, new) in [("suggestionsBrowserCookies", AppPreference.browserCookies),
                           ("suggestionsRememberCookies", AppPreference.rememberCookies)]
        where defaults.object(forKey: new) == nil {
            if let value = defaults.object(forKey: old) { defaults.set(value, forKey: new) }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(suggestionsStore: suggestionsStore)
                .environment(store)
                .environment(syncHost)
                .task { syncHost.attach(store) }
                .onOpenURL { url in store.importVideoPackage(url) }
                .modifier(SignInRequestAlert(host: syncHost))
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // Help menu: the online manual instead of the empty Help Book.
            CommandGroup(replacing: .help) {
                Button("VideoLibrary Manual") { NSWorkspace.shared.open(AppLinks.manual) }
                    .keyboardShortcut("?", modifiers: .command)
                Button("Install Guide") { NSWorkspace.shared.open(AppLinks.installGuide) }
                Button("What's New") { NSWorkspace.shared.open(AppLinks.changelog) }
                Divider()
                Button("Report a Problem…") { NSWorkspace.shared.open(AppLinks.issues) }
            }
            CommandGroup(after: .toolbar) {
                Toggle("Open Videos in Full Screen", isOn: $playerOpensFullScreen)
            }
        }

        Window("Sign In to YouTube", id: YouTubeSignInView.windowID) {
            YouTubeSignInView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView(suggestionsStore: suggestionsStore)
                .environment(store)
                .environment(syncHost)
        }
    }
}
