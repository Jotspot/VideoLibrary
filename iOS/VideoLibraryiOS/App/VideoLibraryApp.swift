import AVFoundation
import MediaPlayer
import UIKit
import SwiftUI

/// Hands background-transfer wake-ups to `BackgroundTransfer`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundTransfer.shared.handleEvents(identifier: identifier, completion: completionHandler)
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { AppOrientation.appMask }
    }
}

@main
struct VideoLibraryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var library: PhoneLibraryStore
    @State private var libraries: PhoneLibraries
    @State private var downloads: PhoneDownloadManager
    @State private var sync: PhoneSyncService
    @State private var player = NativePlayerService()
    @State private var presenter = PlayerPresenter()
    @State private var music: PhoneMusicStore
    @State private var musicPlayer = MusicPlayerService()

    init() {
        CaptionPreference.migrate()   // old "Outline" background → edge style
        BackgroundTransfer.shared.activate()   // reconnect to pieces downloading from before a relaunch
        let library = PhoneLibraryStore()
        _library = State(initialValue: library)
        _libraries = State(initialValue: PhoneLibraries(store: library))
        _downloads = State(initialValue: PhoneDownloadManager(library: library))
        CompressionQueue.shared.store = library
        let sync = PhoneSyncService(library: library)
        let music = PhoneMusicStore()
        sync.music = music
        _sync = State(initialValue: sync)
        _music = State(initialValue: music)
        // The audio session is set up for playback only when a video or song
        // starts (PlayerSession.start, MusicPlayerService.willPlay): set at
        // launch, iOS offered AirPlay as soon as the app opened.
    }

    /// DEBUG `-autorun`: the engine test screen instead of the app.
    private static var engineTest: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-autorun")
        #else
        false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            if Self.engineTest {
                #if DEBUG
                EngineSpikeView()
                #endif
            } else {
                RootView()
                    .environment(library)
                    .environment(libraries)
                    .environment(downloads)
                    .environment(sync)
                    .environment(player)
                    .environment(presenter)
                    .environment(music)
                    .environment(musicPlayer)
                    .task {
                        connectMusic()
                        presenter.connect(store: library, player: player, music: musicPlayer, sync: sync)
                        let player = player, musicPlayer = musicPlayer
                        downloads.isPlayingMedia = { player.isPlaying || musicPlayer.isPlaying }
                    }
            }
        }
    }
}

extension VideoLibraryApp {
    private func connectMusic() {
        let music = music
        musicPlayer.artworkURL = { music.artworkURL(for: $0) }
        musicPlayer.makeArtwork = { url in
            UIImage(contentsOfFile: url.path).map { image in MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
        }
        musicPlayer.willPlay = {
            // Keep playing with the screen locked or in the background (UIBackgroundModes: audio).
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
        }
        musicPlayer.onTrackStarted = { song in
            music.beginAccess(for: song)
            music.recordPlay(song)
        }
    }
}

/// iOS-only preference keys (the Mac's live in its AppPreference). Caption
/// keys are the shared `CaptionPreference` ones, so both apps use the same names.
enum PhonePreference {
    static let captionsEnabled = "captionsEnabled"
    // Same keys as the Mac's AppPreference where the setting exists there.
    static let resolution = "downloadResolution"
    static let quality = "downloadQuality"
    static let defaultsToAudio = "downloadDefaultsToAudio"
    static let autoDeleteFinished = "libraryAutoDeleteFinished"
    static let autoDeleteThreshold = "libraryAutoDeleteThreshold"
    static let hideShorts = "hideShorts"
    // iPhone only.
    static let skipSeconds = "playerSkipSeconds"
    static let defaultRate = "playerDefaultRate"
    static let resumes = "playerResumes"
    static let autoPiP = "playerAutoPiP"
    /// "ours" (default): our styled captions; "apple": the player draws them
    /// with iPhone Settings › Accessibility › Subtitles & Captioning.
    static let captionRenderer = "captionRenderer"
    static let signIn = "downloadSignIn"
    /// The Music tab and music sync (the Mac's Settings › Music switch). On by default here.
    static let musicEnabled = "musicEnabled"
    static var isMusicEnabled: Bool { UserDefaults.standard.object(forKey: musicEnabled) as? Bool ?? false }

    static let autoDeleteThresholds = [100, 95, 90, 85, 80, 75]

    /// Mac rule: 100% allows a couple of seconds of slack at the very end.
    static func isFinished(progress: TimeInterval, duration: TimeInterval, percent: Int) -> Bool {
        guard duration > 0, progress > 0 else { return false }
        let needed = percent >= 100 ? duration - 2 : duration * Double(percent) / 100
        return progress >= max(1, needed)
    }
}
