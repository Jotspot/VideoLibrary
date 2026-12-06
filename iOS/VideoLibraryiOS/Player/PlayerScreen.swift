import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - Presenter

/// Opens videos in Apple's player (AVPlayerViewController, presented full
/// screen with its Done button, scrubber, AirPlay, PiP, speeds and zoom).
///
/// Captions: each video gets a real captions track (its .vtt, cleaned up,
/// combined with the video when it opens), so the player's own captions
/// button appears. Two ways to draw them (Settings › Captions):
/// - Ours (default): the system's drawing of the track is made fully
///   transparent and our styled, word-by-word captions are drawn in the
///   player's content overlay instead. The captions button turns ours on and
///   off. In Picture in Picture the system's drawing is shown, since our
///   overlay can't appear there.
/// - Apple's: the system draws the track, styled by iPhone Settings ›
///   Accessibility › Subtitles & Captioning.
@Observable
@MainActor
final class PlayerPresenter {
    /// The video on screen (nil while closed or while only in PiP).
    private(set) var current: VideoItem?

    @ObservationIgnored private var session: PlayerSession?
    @ObservationIgnored private var controller: AVPlayerViewController?
    @ObservationIgnored private var delegate: PlayerDelegate?
    @ObservationIgnored private var services: (store: PhoneLibraryStore, player: NativePlayerService,
                                               music: MusicPlayerService, sync: PhoneSyncService)?

    func connect(store: PhoneLibraryStore, player: NativePlayerService, music: MusicPlayerService, sync: PhoneSyncService) {
        services = (store, player, music, sync)
    }

    func play(_ item: VideoItem) {
        guard let services, item.videoURL != nil else { return }
        endSession()   // a previous video (e.g. still in PiP)
        let session = PlayerSession(item: item, store: services.store, player: services.player,
                                    music: services.music, sync: services.sync)
        let controller = RotatingPlayerController()
        controller.player = services.player.player
        controller.modalPresentationStyle = .fullScreen
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline =
            UserDefaults.standard.object(forKey: PhonePreference.autoPiP) as? Bool ?? true
        controller.updatesNowPlayingInfoCenter = false   // the session sets title, channel and thumbnail itself
        controller.speeds = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2].map {
            AVPlaybackSpeed(rate: $0, localizedName: $0 == 1 ? "Normal" : "\(Float($0).formatted())×")
        }
        let delegate = PlayerDelegate(presenter: self)
        controller.delegate = delegate
        controller.loadViewIfNeeded()
        session.addCaptionOverlay(to: controller)

        self.session = session
        self.controller = controller
        self.delegate = delegate
        current = item
        Task {
            // Face the video's way (AppOrientation): UIKit turns the screen
            // as part of presenting (and back as part of dismissing).
            controller.shape = await AppOrientation.shape(of: item)
            AppOrientation.lockRoot()
            guard self.controller === controller else { return }
            Self.topViewController()?.present(controller, animated: true)
        }
        Task {
            await session.start()
            if let speed = controller.speeds.first(where: { abs($0.rate - session.startRate) < 0.01 }) {
                controller.selectSpeed(speed)
            }
        }
    }

    /// Closes the player (e.g. a shared link opened while watching).
    func close() {
        guard let controller, controller.presentingViewController != nil else { return }
        controller.dismiss(animated: true) { [weak self] in self?.playerClosed() }
    }

    // MARK: Events from the player

    /// Done, swipe down, or the automatic dismissal when PiP starts.
    fileprivate func playerClosed() {
        current = nil
        guard let session else { return }
        if session.inPictureInPicture {
            session.saveProgress(force: true)
        } else {
            endSession()
        }
    }

    fileprivate func pictureInPictureStarted() {
        session?.inPictureInPicture = true
    }

    /// PiP's "return to app" button: show the player again.
    fileprivate func restoreFromPictureInPicture(_ done: @escaping (Bool) -> Void) {
        guard let controller, let session else { done(false); return }
        if controller.presentingViewController != nil { done(true); return }
        guard let top = Self.topViewController() else { done(false); return }
        current = session.item
        let item = session.item
        top.present(controller, animated: true) { done(true) }
    }

    fileprivate func pictureInPictureStopped() {
        guard let session else { return }
        session.inPictureInPicture = false
        // Closed from the PiP window without returning to the app.
        if controller?.presentingViewController == nil { endSession() }
    }

    private func endSession() {
        session?.finish()
        session = nil
        controller?.player = nil
        controller = nil
        delegate = nil
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
        var top = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// Apple's player, facing the way `AppOrientation` says (presented full
/// screen, AVPlayerViewController on its own kept to the presenter's
/// upright orientation and refused to turn for landscape videos).
final class RotatingPlayerController: AVPlayerViewController {
    /// The video's shape, set before presenting.
    var shape: AppOrientation.Shape?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        MainActor.assumeIsolated { AppOrientation.playerMask(for: shape) }
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        MainActor.assumeIsolated { AppOrientation.preferredOrientation(for: shape) }
    }
}

private final class PlayerDelegate: NSObject, AVPlayerViewControllerDelegate {
    weak var presenter: PlayerPresenter?
    init(presenter: PlayerPresenter) { self.presenter = presenter }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard !context.isCancelled else { return }   // a swipe down that snapped back
            MainActor.assumeIsolated { self?.presenter?.playerClosed() }
        }
    }

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { presenter?.pictureInPictureStarted() }
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            guard let presenter else { completionHandler(false); return }
            presenter.restoreFromPictureInPicture(completionHandler)
        }
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        MainActor.assumeIsolated { presenter?.pictureInPictureStopped() }
    }
}

// MARK: - Session

/// One video being watched: loading (with its captions track), resume,
/// progress, Now Playing, captions and the clean-up afterwards.
@MainActor
final class PlayerSession {
    let item: VideoItem
    private let store: PhoneLibraryStore
    private let player: NativePlayerService
    private let music: MusicPlayerService
    private let sync: PhoneSyncService
    var inPictureInPicture = false {
        didSet { applyCaptionRendering() }
    }
    private var lastStoredProgress: TimeInterval = 0
    private var observer: Any?
    private var selectionObserver: NSObjectProtocol?
    private var artwork: MPMediaItemArtwork?
    private var finished = false
    private let captionModel: CaptionModel
    private var boundsObservation: NSKeyValueObservation?
    private var legibleGroup: AVMediaSelectionGroup?
    /// While it suppresses rendering, the player keeps the captions track
    /// selected (so its captions button shows On) but doesn't draw it.
    /// A fresh one per item: an output attached to two items at once is an
    /// exception (the swap back from AirPlay crashed).
    private var legibleOutput = AVPlayerItemLegibleOutput()
    private weak var outputItem: AVPlayerItem?
    /// The captions option we selected ourselves (nil = off). A change to
    /// anything else counts as the user's only right after they tapped the
    /// player; otherwise the setting is put back.
    private var appliedOption: AVMediaSelectionOption?
    /// Set while swapping items for AirPlay, so the jump to 0 in between
    /// isn't saved as progress.
    private var swapping = false
    private var swapGeneration = 0
    private let openedAt = Date()
    /// The video + captions composition (nil when the video has no captions).
    private var captionAsset: AVAsset?
    private var playingPlainForAirPlay = false
    private var routeObserver: NSObjectProtocol?
    private var controlsTracker: ControlsTracker?

    init(item: VideoItem, store: PhoneLibraryStore, player: NativePlayerService,
         music: MusicPlayerService, sync: PhoneSyncService) {
        self.item = item
        self.store = store
        self.player = player
        self.music = music
        self.sync = sync
        captionModel = CaptionModel(item: item)
        if let path = item.thumbnailPath, let image = UIImage(contentsOfFile: path) {
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    }

    var startRate: Float {
        Float(UserDefaults.standard.object(forKey: PhonePreference.defaultRate) as? Double ?? 1)
    }

    /// Resume where the user left off, unless they were within 10 s of the end (Mac rule).
    private var resumeTime: TimeInterval {
        let resumes = UserDefaults.standard.object(forKey: PhonePreference.resumes) as? Bool ?? true
        guard resumes, item.watchProgress > 0 else { return 0 }
        guard item.duration <= 0 || item.watchProgress < item.duration - 10 else { return 0 }
        return item.watchProgress
    }

    private var usesAppleCaptions: Bool {
        UserDefaults.standard.string(forKey: PhonePreference.captionRenderer) == "apple"
    }

    func start() async {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        music.pause()   // one thing plays at a time, as on the Mac
        guard let url = item.videoURL else { return }
        let start = resumeTime
        lastStoredProgress = start
        let playerItem = await CaptionTrack.playerItem(for: url, cues: captionModel.subtitles, id: item.ytdlpID)
        if playerItem.asset is AVComposition { captionAsset = playerItem.asset }
        // The captions track drives Apple's captions button. Chosen before
        // playback starts, so Apple's captions show from the first second.
        if let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .legible) {
            legibleGroup = group
            // Our choice, not iOS's "Subtitles & Captioning" automatic pick.
            player.player.appliesMediaSelectionCriteriaAutomatically = false
            prepareCaptions(on: playerItem)
            DebugLog.write("Captions track: \(group.options.map(\.displayName)), showing: \(captionModel.enabled)", category: "player")
            selectionObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: nil, queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let item = note.object as? AVPlayerItem, item === self.player.player.currentItem else { return }
                    self.selectionChanged()
                }
            }
        }
        guard !finished else { return }
        player.load(item: playerItem, url: url, startAt: start)
        player.rate = startRate
        player.play()

        // AirPlay can't send a combined (captions + video) item as video, so
        // the plain file plays while AirPlay is on.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeChanged() }
        }
        routeChanged()
        #if DEBUG
        // -simulateAirPlay: swap to the plain file and back every 8 s (the
        // Simulator has no AirPlay) to test the swap.
        if ProcessInfo.processInfo.arguments.contains("-simulateAirPlay") {
            Task { [weak self] in
                var on = false
                while true {
                    try? await Task.sleep(for: .seconds(8))
                    guard let self, !self.finished else { return }
                    on.toggle()
                    self.routeChanged(forceAirPlay: on)
                }
            }
        }
        #endif

        observer = player.player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 10), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.saveProgress(at: time.seconds)
                self?.updateNowPlaying()
            }
        }
        let player = player
        let skip = Double(UserDefaults.standard.object(forKey: PhonePreference.skipSeconds) as? Int ?? 10)
        music.videoRemote = .init(play: { player.play() }, pause: { player.pause() },
                                  toggle: { player.togglePlayPause() },
                                  seek: { player.seek(to: $0) }, skip: { player.seek(by: $0 < 0 ? -skip : skip) })
        updateNowPlaying()
    }

    /// Selects our captions option (or none) and attaches the output that
    /// lets us hide the system's drawing of it.
    private func prepareCaptions(on playerItem: AVPlayerItem) {
        guard let group = legibleGroup else { return }
        let enabled = Self.captionsSetting
        captionModel.enabled = enabled
        // iOS also lists an automatic "Forced" option; ours is the full one.
        let full = group.options.first { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        appliedOption = enabled ? full : nil
        playerItem.select(appliedOption, in: group)
        if let old = outputItem, old !== playerItem { old.remove(legibleOutput) }
        legibleOutput = AVPlayerItemLegibleOutput()
        playerItem.add(legibleOutput)
        outputItem = playerItem
        applyCaptionRendering()
    }

    /// Settings › Captions › Show Captions (on unless turned off).
    private static var captionsSetting: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: PhonePreference.captionsEnabled) == nil ? true : defaults.bool(forKey: PhonePreference.captionsEnabled)
    }

    /// Swaps between the captions item and the plain file as AirPlay turns
    /// on and off, keeping the position and play state. The new item is
    /// seeked once it's ready (a seek before that was dropped over AirPlay,
    /// restarting the video and saving 0 as its progress).
    private func routeChanged(forceAirPlay: Bool? = nil) {
        guard !finished, let captionAsset, let url = item.videoURL else { return }
        let airPlay = forceAirPlay
            ?? AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        guard airPlay != playingPlainForAirPlay else { return }
        playingPlainForAirPlay = airPlay
        let current = player.player.currentTime().seconds
        let time = swapping ? lastStoredProgress : (current.isFinite ? current : lastStoredProgress)
        let wasPlaying = swapping ? true : player.isPlaying
        let rate = player.rate
        swapping = true
        swapGeneration += 1
        let generation = swapGeneration
        let next = airPlay ? AVPlayerItem(url: url) : AVPlayerItem(asset: captionAsset)
        if airPlay {
            outputItem?.remove(legibleOutput)
            outputItem = nil
        } else {
            prepareCaptions(on: next)
        }
        player.load(item: next, url: url, startAt: 0)
        captionModel.onAirPlay = airPlay
        DebugLog.write("AirPlay \(airPlay ? "on: playing the plain file" : "off: captions track back") at \(Int(time)) s", category: "player")
        Task { [weak self] in
            await Self.waitUntilReady(next)
            guard let self, !self.finished, generation == self.swapGeneration else { return }
            await self.player.player.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                                          toleranceBefore: .zero, toleranceAfter: .zero)
            guard !self.finished, generation == self.swapGeneration else { return }
            self.player.rate = rate
            if wasPlaying { self.player.play() }
            self.swapping = false
        }
    }

    /// Waits (up to 10 s) for an item to be ready to play.
    private static func waitUntilReady(_ item: AVPlayerItem) async {
        for _ in 0..<100 {
            if item.status != .unknown { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The captions button in the player was used: our captions follow it.
    /// Only a change the user made (they tapped the player in the last
    /// 20 s) is kept and saved as the setting; anything else (iOS picking a
    /// track by itself, the "Forced" option) is put back to the setting.
    private func selectionChanged() {
        guard let group = legibleGroup, let current = player.player.currentItem, current === outputItem else { return }
        let selected = current.currentMediaSelection.selectedMediaOption(in: group)
        guard selected != appliedOption else { return }
        // The captions menu is in another window, so its taps may not reach
        // our recognizer; controls on screen (not just after opening) count too.
        let fromUser = (controlsTracker?.tappedRecently(within: 20) ?? false)
            || (captionModel.controlsShown && Date().timeIntervalSince(openedAt) > 5)
        let on = selected.map { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } ?? false
        guard fromUser else {
            // Not the user: back to what Settings says.
            DebugLog.write("Captions: iOS picked \(selected?.displayName ?? "Off"); put back", category: "player")
            current.select(appliedOption, in: group)
            return
        }
        DebugLog.write("Captions turned \(on ? "on" : "off") in the player", category: "player")
        if !on, selected != nil {
            // "Off" in the menu can arrive as iOS's automatic "Forced" option.
            current.select(nil, in: group)
            appliedOption = nil
        } else {
            appliedOption = selected
        }
        UserDefaults.standard.set(on, forKey: PhonePreference.captionsEnabled)
        captionModel.enabled = on
    }

    /// Ours: the system doesn't draw the track (except in PiP, where our
    /// overlay can't go). Apple's: the system draws it.
    private func applyCaptionRendering() {
        let systemVisible = usesAppleCaptions || inPictureInPicture
        legibleOutput.suppressesPlayerRendering = !systemVisible
        captionModel.drawsOurs = !usesAppleCaptions && !inPictureInPicture
    }

    /// Our captions, drawn in the player's content overlay (above the video,
    /// under the system controls), kept just above the bottom of the picture.
    func addCaptionOverlay(to controller: AVPlayerViewController) {
        guard let overlay = controller.contentOverlayView else { return }
        let model = captionModel
        model.enabled = Self.captionsSetting
        model.drawsOurs = !usesAppleCaptions
        let host = UIHostingController(rootView: PlayerCaptionOverlay(model: model).environment(player))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.frame = overlay.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.safeAreaRegions = []
        overlay.addSubview(host.view)
        boundsObservation = controller.observe(\.videoBounds, options: [.initial, .new]) { controller, _ in
            let bounds = controller.videoBounds
            Task { @MainActor in model.videoBounds = bounds }
        }
        objc_setAssociatedObject(controller, &PlayerSession.hostKey, host, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        controlsTracker = ControlsTracker(controller: controller, player: player, model: model)
    }
    private static var hostKey: UInt8 = 0

    func saveProgress(at seconds: TimeInterval? = nil, force: Bool = false) {
        guard !swapping else { return }
        let seconds = seconds ?? player.player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        guard force || abs(seconds - lastStoredProgress) >= 5 else { return }
        lastStoredProgress = seconds
        store.updateWatchProgress(for: item.id, seconds: seconds)
    }

    func finish() {
        guard !finished else { return }
        let midSwap = swapping
        swapping = false
        finished = true
        if let observer { player.player.removeTimeObserver(observer) }
        observer = nil
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        controlsTracker = nil
        boundsObservation = nil
        music.videoRemote = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let position = midSwap ? lastStoredProgress : player.player.currentTime().seconds
        saveProgress(at: position, force: true)
        let duration = item.duration > 0 ? item.duration : player.duration
        // Silence now; unload a moment later. Unloading blocks the main
        // thread for a while, which held up turning the app upright again.
        player.pause()
        let loaded = player.player.currentItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [player] in
            // Unless another video has started since.
            guard let loaded, player.player.currentItem === loaded else { return }
            player.stop()
        }
        // Settings › Playback › Delete videos after watching them.
        let defaults = UserDefaults.standard
        let threshold = defaults.object(forKey: PhonePreference.autoDeleteThreshold) as? Int ?? 100
        if defaults.bool(forKey: PhonePreference.autoDeleteFinished), position.isFinite,
           PhonePreference.isFinished(progress: position, duration: duration, percent: threshold),
           let current = store.item(withID: item.id) {
            sync.delete([current])
        }
    }

    /// Lock Screen, Control Center and AirPlay show the video's title,
    /// channel and thumbnail.
    private func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.uploader,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPMediaItemPropertyPlaybackDuration: max(player.duration, item.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentPlaybackTime,
            MPNowPlayingInfoPropertyPlaybackRate: player.isPlaying ? Double(player.rate) : 0
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = player.isPlaying ? .playing : .paused
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

// MARK: - Controls visibility

/// AVPlayerViewController doesn't say when its controls show or hide, so
/// this follows the same rules it does: they show on a tap and while paused,
/// a tap on the video (not on a control) hides them, and they hide after a
/// few seconds of playing untouched.
@MainActor
private final class ControlsTracker: NSObject, UIGestureRecognizerDelegate {
    private weak var controller: AVPlayerViewController?
    private let model: CaptionModel
    private let player: NativePlayerService
    private var hideTask: Task<Void, Never>?
    private var pauseCheck: Task<Void, Never>?
    private var statusObservation: NSKeyValueObservation?
    private var lastTap: Date?

    func tappedRecently(within seconds: TimeInterval) -> Bool {
        lastTap.map { Date().timeIntervalSince($0) < seconds } ?? false
    }
    private static let hideAfter: Duration = .seconds(3.5)

    init(controller: AVPlayerViewController, player: NativePlayerService, model: CaptionModel) {
        self.controller = controller
        self.player = player
        self.model = model
        super.init()
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        controller.view.addGestureRecognizer(tap)
        statusObservation = player.player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let paused = player.timeControlStatus == .paused
            Task { @MainActor in self?.playStateChanged(paused: paused) }
        }
        show()
    }

    deinit {
        hideTask?.cancel()
        pauseCheck?.cancel()
    }

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        lastTap = Date()
        guard let view = controller?.view else { return }
        let hit = view.hitTest(tap.location(in: view), with: nil)
        var onControl = false
        var current = hit
        while let candidate = current, candidate !== view {
            if candidate is UIControl { onControl = true; break }
            current = candidate.superview
        }
        if onControl || !model.controlsShown {
            show()
        } else if player.isPlaying {
            hide()
        }
    }

    private func playStateChanged(paused: Bool) {
        pauseCheck?.cancel()
        guard paused else {
            // Back to playing (e.g. after loading): the controls hide on their own.
            if model.controlsShown { show() }
            return
        }
        // Only a real pause shows the controls: swapping in the captions
        // track or AirPlay pauses for a blink, which made captions jump.
        pauseCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, !self.player.isPlaying else { return }
            self.show(autoHide: false)
        }
    }

    private func show(autoHide: Bool = true) {
        model.controlsShown = true
        hideTask?.cancel()
        guard autoHide else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.hideAfter)
            guard !Task.isCancelled, let self, self.player.isPlaying else { return }
            self.hide()
        }
    }

    private func hide() {
        hideTask?.cancel()
        model.controlsShown = false
    }
}

// MARK: - Captions track

/// Turns our parsed captions into a real captions track for Apple's player:
/// a subtitle track written from our cues, combined with the video when it
/// opens. The video file itself is never changed (synced files must stay
/// identical).
enum CaptionTrack {
    /// The video with our captions added as a subtitle track, or the plain
    /// video if that can't be made.
    static func playerItem(for videoURL: URL, cues: [SubtitleCue], id: String) async -> AVPlayerItem {
        guard !cues.isEmpty else { return AVPlayerItem(url: videoURL) }
        var step = "write"
        do {
            let subtitlesURL = try await writeSubtitles(cues, id: id)
            step = "video"
            let video = AVURLAsset(url: videoURL)
            let duration = try await video.load(.duration)
            let composition = AVMutableComposition()
            for track in try await video.load(.tracks) {
                let target = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
                try target?.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
            }
            step = "subtitles"
            let subtitles = AVURLAsset(url: subtitlesURL)   // kept alive until inserted
            guard let track = try await subtitles.load(.tracks).first else { return AVPlayerItem(url: videoURL) }
            let range = try await track.load(.timeRange)
            step = "insert"
            let target = composition.addMutableTrack(withMediaType: .subtitle, preferredTrackID: kCMPersistentTrackID_Invalid)
            try target?.insertTimeRange(CMTimeRange(start: .zero, duration: min(range.end, duration)), of: track, at: .zero)
            target?.languageCode = "eng"
            target?.extendedLanguageTag = "en"
            let item = composition.copy() as! AVComposition
            return await MainActor.run { AVPlayerItem(asset: item) }
        } catch {
            let ns = error as NSError
            DebugLog.write("Captions track not made at \(step) (\(ns.domain) \(ns.code), \(ns.userInfo[NSUnderlyingErrorKey] ?? "")); playing without it", category: "player")
            return AVPlayerItem(url: videoURL)
        }
    }

    /// Our cues (two-line groups, no rolling duplicates or per-word tags) as a
    /// 3GPP timed-text subtitle track in `Caches/Captions/<id>.mov`. iOS lists
    /// this kind of track as captions; a WebVTT text track it doesn't
    /// (the Mac does).
    private static func writeSubtitles(_ cues: [SubtitleCue], id: String) async throws -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Captions", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(id.replacingOccurrences(of: "/", with: "_")).mov")
        try? FileManager.default.removeItem(at: url)

        let format = try formatDescription()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        input.languageCode = "eng"
        input.extendedLanguageTag = "en"
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        var last = 0.0
        func append(_ text: String, from start: Double, to end: Double) throws {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            guard input.append(try sample(text, from: start, to: end, format: format)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        for cue in cues {
            let start = max(cue.start, last)
            guard cue.end > start + 0.05 else { continue }
            let lines = cue.hasWordTimings
                ? cue.lines.map { $0.map(\.text).joined() }
                : cue.text.components(separatedBy: "\n")
            let text = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
            guard !text.isEmpty else { continue }
            if start > last + 0.001 { try append("", from: last, to: start) }   // gaps are empty samples
            try append(text, from: start, to: cue.end)
            last = cue.end
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return url
    }

    /// A 'tx3g' sample description: centred, bottom, white text, no background.
    private static func formatDescription() throws -> CMFormatDescription {
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func be32(_ v: Int) -> [UInt8] { be16(v >> 16) + be16(v) }
        let font = Array("Sans-Serif".utf8)
        let fonts = be16(1) + be16(1) + [UInt8(font.count)] + font
        var body: [UInt8] = [0, 0, 0, 0, 0, 0] + be16(1)       // reserved, data reference index
        body += be32(0)                                          // display flags
        body += [1, 0xff]                                        // centred, bottom
        body += [0, 0, 0, 0]                                     // background
        body += be16(0) + be16(0) + be16(0) + be16(0)            // default text box
        body += be16(0) + be16(0) + be16(1) + [0, 18] + [255, 255, 255, 255]   // default style
        body += be32(8 + fonts.count) + Array("ftab".utf8) + fonts
        let entry = be32(8 + body.count) + Array("tx3g".utf8) + body
        var format: CMFormatDescription?
        let status = entry.withUnsafeBufferPointer {
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: nil, bigEndianTextDescriptionData: $0.baseAddress!, size: $0.count,
                flavor: nil, mediaType: kCMMediaType_Subtitle, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return format
    }

    /// One tx3g sample: a big-endian UInt16 length, then the UTF-8 text.
    private static func sample(_ text: String, from start: Double, to end: Double, format: CMFormatDescription) throws -> CMSampleBuffer {
        let bytes = Array(text.utf8)
        let data = [UInt8((bytes.count >> 8) & 0xff), UInt8(bytes.count & 0xff)] + bytes
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
                                                        blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                        dataLength: data.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: end - start, preferredTimescale: 1000),
                                        presentationTimeStamp: CMTime(seconds: start, preferredTimescale: 1000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var buffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                           sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return buffer
    }
}

// MARK: - Our caption overlay

/// What the caption overlay needs: the parsed captions, whether to draw
/// them, and where the picture sits in the player.
@Observable
@MainActor
final class CaptionModel {
    let subtitles: [SubtitleCue]
    var videoBounds: CGRect = .zero
    /// Captions on (the player's captions button / Settings).
    var enabled = true
    /// False while Apple's captions are drawn instead (setting, or PiP).
    var drawsOurs = true
    /// Best guess at whether the player's controls are on screen (AVKit
    /// doesn't say), so captions can move up above them.
    var controlsShown = true
    /// The plain file is playing for AirPlay: no captions track.
    var onAirPlay = false

    init(item: VideoItem) {
        let behavior = CaptionBehavior(rawValue: UserDefaults.standard.string(forKey: CaptionPreference.behavior) ?? "") ?? .pairs
        let path = ["en", "en-orig", "en-US"].lazy.compactMap { item.subtitlePaths[$0] }.first
            ?? item.subtitlePaths.values.first
        subtitles = path.flatMap { try? SubtitleParser.parse(fileURL: URL(fileURLWithPath: $0), behavior: behavior) } ?? []
    }
}

/// Rolling captions over the video, styled by Settings › Captions.
private struct PlayerCaptionOverlay: View {
    let model: CaptionModel
    @Environment(NativePlayerService.self) private var player
    @State private var currentCue: SubtitleCue?

    @AppStorage(CaptionPreference.behavior) private var captionBehavior = CaptionBehavior.pairs
    @AppStorage(CaptionPreference.size) private var captionSize = CaptionSize.medium
    @AppStorage(CaptionPreference.font) private var captionFont = CaptionFont.system
    @AppStorage(CaptionPreference.weight) private var captionWeight = CaptionWeight.semibold
    @AppStorage(CaptionPreference.color) private var captionColor = CaptionColor.white
    @AppStorage(CaptionPreference.background) private var captionBackground = CaptionBackground.box
    @AppStorage(CaptionPreference.backgroundOpacity) private var captionBackgroundOpacity = 0.72
    @AppStorage(CaptionPreference.edge) private var captionEdge = CaptionEdge.shadow
    @AppStorage(CaptionPreference.position) private var captionPosition = CaptionPosition.bottom
    @AppStorage(CaptionPreference.revealWords) private var captionRevealWords = true
    @AppStorage(CaptionPreference.animated) private var captionAnimated = false
    @AppStorage(CaptionPreference.holdThroughPauses) private var captionHoldsThroughPauses = true

    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            // Near the bottom of the picture, like Apple's captions; moved up
            // above the scrubber and buttons while the controls show.
            let below = model.videoBounds.isEmpty ? 0 : proxy.size.height - model.videoBounds.maxY
            let clearOfControls: CGFloat = landscape ? 128 : 110
            let bottom = model.controlsShown ? max(below + 12, clearOfControls) : max(below + 12, landscape ? 22 : 30)
            VStack {
                if captionPosition == .bottom { Spacer(minLength: 0) }
                if model.enabled, model.drawsOurs, !model.onAirPlay, let cue = currentCue, !cue.text.isEmpty {
                    CaptionText(cue: cue, time: player.currentPlaybackTime, revealWords: captionRevealWords,
                                style: style, scale: landscape ? 0.9 : 0.72)
                        .frame(maxWidth: .infinity)
                        .transition(captionAnimated ? .opacity : .identity)
                }
                if captionPosition != .bottom { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, captionPosition == .bottom ? bottom : 0)
            .padding(.top, captionPosition == .bottom ? 0 : max(model.videoBounds.minY + 12, 70))
            .animation(.smooth(duration: 0.3), value: model.controlsShown)
        }
        .ignoresSafeArea()
        .onChange(of: player.currentPlaybackTime, initial: true) { _, time in updateCue(at: time) }
    }

    private var style: CaptionStyle {
        CaptionStyle(behavior: captionBehavior, size: captionSize, font: captionFont, weight: captionWeight,
                     color: captionColor, background: captionBackground,
                     backgroundOpacity: captionBackgroundOpacity, edge: captionEdge, position: captionPosition,
                     animated: captionAnimated)
    }

    private func updateCue(at time: Double) {
        let subtitles = model.subtitles
        var cue = subtitles.first { $0.start <= time && $0.end > time }
        // Bridge short silences (up to 1.5 s) so the box doesn't blink, as on the Mac.
        if cue == nil, captionHoldsThroughPauses,
           let last = subtitles.last(where: { $0.start <= time }), time - last.end < 1.5 {
            cue = last
        }
        if cue?.id != currentCue?.id { currentCue = cue }
    }
}
