import SwiftUI

struct RootView: View {
    @Environment(PlayerPresenter.self) private var presenter
    @Environment(PhoneLibraryStore.self) private var library
    @Environment(PhoneDownloadManager.self) private var downloads
    @Environment(PhoneSyncService.self) private var sync
    @Environment(PhoneLibraries.self) private var libraries
    @Environment(MusicPlayerService.self) private var musicPlayer
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = RootTab.library
    @State private var received: String?
    #if DEBUG
    @State private var debugScreen: DebugScreen?
    struct DebugScreen: Identifiable { let name: String; var id: String { name } }
    #endif

    @AppStorage(PhonePreference.musicEnabled) private var musicEnabled = false

    enum RootTab: Hashable { case library, suggestions, music, downloads, settings }

    var body: some View {
        TabView(selection: $selection) {
            Tab("Library", systemImage: "film.stack", value: RootTab.library) {
                NavigationStack { LibraryView { selection = .downloads } }
            }
            Tab("Suggestions", systemImage: "sparkles.tv", value: RootTab.suggestions) {
                NavigationStack { SuggestionsView() }
            }
            if musicEnabled {
                Tab("Music", systemImage: "music.note", value: RootTab.music) {
                    NavigationStack { MusicView() }
                }
            }
            Tab("Downloads", systemImage: "arrow.down.circle", value: RootTab.downloads) {
                NavigationStack { DownloadsView() }
            }
            .badge(downloads.activeCount)
            Tab("Settings", systemImage: "gearshape", value: RootTab.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .modifier(NowPlayingAccessoryModifier(isPlaying: musicPlayer.current != nil))
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Look for paired Macs while the app is open; sync when one is nearby.
            switch phase {
            case .active:
                libraries.refreshAvailability()
                if !sync.peers.isEmpty { sync.startBrowsing() }
                sync.syncSoon()
            case .background: sync.stopBrowsing()
            default: break
            }
        }
        .onOpenURL { url in
            if url.scheme == "videolibrary" { startSharedDownload(url) } else { Task { await receivePackage(url) } }
        }
        .alert(received ?? "", isPresented: Binding(get: { received != nil }, set: { if !$0 { received = nil } })) {
            Button("OK") {}
        }
        .onChange(of: downloads.completedCount) { _, _ in sync.syncSoon(force: true) }
        .task(id: scenePhase) {
            // While open, check in with nearby Macs every couple of minutes so
            // videos sent from the Mac arrive without reopening the app.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                if scenePhase == .active, presenter.current == nil { sync.syncSoon() }
            }
        }
        #if DEBUG
        .sheet(item: $debugScreen) { screen in
            NavigationStack {
                switch screen.name {
                case "storage": StorageView()
                case "storage-settings": StorageSettingsView()
                case "optimize": OptimizeStorageView()
                case "add": AddVideoSheet()
                case "downloads": DownloadSettingsView()
                case "playback": PlaybackSettingsView()
                case "captions": CaptionSettingsView()
                default: SettingsView()
                }
            }
        }
        // The library stays upright (AppOrientation); the player turns.
        .onAppear { AppOrientation.lockRoot() }
        // Testing aid: `-openVideo <yt-dlp id>` opens that video at launch
        // (the Simulator can't be tapped from scripts).
        .task {
            // Launch arguments act once (the task restarts if the view is rebuilt, e.g. on rotation).
            guard !Self.handledLaunchArguments else { return }
            Self.handledLaunchArguments = true
            let arguments = ProcessInfo.processInfo.arguments
            #if DEBUG
            // `-compress <yt-dlp id> [original|p720|p480]`: queues Optimize Storage for one video.
            if let index = arguments.firstIndex(of: "-compress"), index + 1 < arguments.count,
               let item = library.items.first(where: { $0.ytdlpID == arguments[index + 1] }), let path = item.videoFilePath {
                let target = index + 2 < arguments.count ? VideoCompressor.Target(rawValue: arguments[index + 2]) ?? .same : .same
                if let plan = await VideoCompressor.plan(path: path, target: target) {
                    CompressionQueue.shared.add([(item, plan)])
                    selection = .downloads
                }
            }
            #endif
            if let index = arguments.firstIndex(of: "-openURL"), index + 1 < arguments.count,
               let url = URL(string: arguments[index + 1]) {
                startSharedDownload(url)
            }
            if let index = arguments.firstIndex(of: "-pairCode"), index + 1 < arguments.count {
                // Pairs with the first nearby unpaired Mac, then asks it for its newest videos.
                sync.startBrowsing()
                for _ in 0..<30 where sync.unpairedNearby.isEmpty { try? await Task.sleep(for: .seconds(1)) }
                if let mac = sync.unpairedNearby.first {
                    do {
                        try await sync.pair(with: mac, code: arguments[index + 1])
                        print("[synctest] paired with \(mac.name)")
                    } catch { print("[synctest] pairing failed: \(error.localizedDescription)") }
                } else { print("[synctest] no Mac found") }
            }
            if arguments.contains("-syncSelectNewest"), let peer = sync.peers.first {
                for _ in 0..<60 where sync.syncingMacID != nil || sync.lastSync[peer.id] == nil {
                    try? await Task.sleep(for: .seconds(1))
                }
                do {
                    let snapshot = try await sync.snapshot(of: peer)
                    var selection = snapshot.selection
                    selection.newestUnwatched = 10
                    try await sync.updateSelection(selection, on: peer, libraryID: snapshot.library!.id)
                    print("[synctest] selection set; catalog \(snapshot.catalog.count)")
                } catch { print("[synctest] selection failed: \(error.localizedDescription)") }
            }
            if let index = arguments.firstIndex(of: "-importPackage"), index + 1 < arguments.count {
                await receivePackage(URL(fileURLWithPath: arguments[index + 1]))
            }
            for (index, argument) in arguments.enumerated() where argument == "-download" && index + 1 < arguments.count {
                downloads.enqueue(url: arguments[index + 1], options: DownloadRequestOptions(audioOnly: arguments.contains("-audio")))
                selection = .downloads
            }
            if arguments.contains("-tab-music") { selection = .music }
            if arguments.contains("-tab-settings") { selection = .settings }
            if let index = arguments.firstIndex(of: "-screen"), index + 1 < arguments.count {
                debugScreen = DebugScreen(name: arguments[index + 1])
            }
            if arguments.contains("-tab-suggestions") { selection = .suggestions }
            if let index = arguments.firstIndex(of: "-openVideo"), index + 1 < arguments.count {
                try? await Task.sleep(for: .seconds(1))
                if let item = library.items.first(where: { $0.ytdlpID == arguments[index + 1] }) {
                    presenter.play(item)
                    // `-closeVideoAfter <seconds>`: closes it again (rotation tests).
                    if let close = arguments.firstIndex(of: "-closeVideoAfter"), close + 1 < arguments.count,
                       let seconds = Double(arguments[close + 1]) {
                        let presenter = presenter
                        Task { @MainActor in   // not tied to this view's task
                            try? await Task.sleep(for: .seconds(seconds))
                            presenter.close()
                        }
                    }
                }
            }
        }
        #endif
    }

    /// A `.vlvideo` opened from AirDrop or Files.
    /// videolibrary://download?url=<link>, from the share sheet or Shortcuts:
    /// starts the download with the default quality and shows Downloads.
    @MainActor private static var handledLaunchArguments = false

    private func startSharedDownload(_ url: URL) {
        guard url.host() == "download",
              let link = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value,
              let target = URL(string: link), target.scheme?.hasPrefix("http") == true else { return }
        _ = downloads.enqueue(url: target.absoluteString, options: .defaults)
        presenter.close()
        selection = .downloads
    }

    private func receivePackage(_ url: URL) async {
        guard url.pathExtension.lowercased() == VideoPackage.fileExtension else { return }
        do {
            let item = try await library.importVideoPackage(url)
            selection = .library
            received = "Added “\(item.title)”"
        } catch {
            received = "Couldn't add the video: \(error.localizedDescription)"
        }
    }
}

/// The music bar under the tabs; hidden when nothing is queued (iOS 26.1+),
/// always present on 26.0.
private struct NowPlayingAccessoryModifier: ViewModifier {
    let isPlaying: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isPlaying) { NowPlayingAccessory() }
        } else if isPlaying {
            content.tabViewBottomAccessory { NowPlayingAccessory() }
        } else {
            content
        }
    }
}
