import AVFoundation

/// Experimental (Settings › Downloads › Keep Running in the Background):
/// plays silence while downloads are queued and the app isn't on screen,
/// so iOS keeps the app running (the app has the audio background mode).
/// Everything then works as in the foreground: links are looked up, pieces
/// are requested right away, files are merged and saved. It mixes with
/// other audio, so music from other apps isn't interrupted. About 1% of
/// battery an hour on top of the downloading itself.
///
/// Started only when the app leaves the screen with work queued (downloads,
/// or Optimize Storage compressing) and nothing of ours playing; stopped when
/// the app comes back or nothing needs it any more.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    static let settingKey = "downloadsKeepAliveExperimental"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: settingKey) }

    private(set) var isRunning = false
    /// Who needs it ("downloads", "compression"): it runs while any does.
    private var reasons: Set<String> = []

    func holds(_ reason: String) -> Bool { reasons.contains(reason) }

    func start(for reason: String) {
        reasons.insert(reason)
        start()
    }

    func stop(for reason: String) {
        reasons.remove(reason)
        if reasons.isEmpty { stop() }
    }
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var interruptionObserver: NSObjectProtocol?
    private var startedAt: Date?

    private func start() {
        guard !isRunning else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else { return }
            buffer.frameLength = buffer.frameCapacity
            if let samples = buffer.floatChannelData?[0] {
                samples.initialize(repeating: 0, count: Int(buffer.frameLength))   // true silence
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            node.scheduleBuffer(buffer, at: nil, options: .loops)
            node.play()
            self.engine = engine
            self.node = node
            isRunning = true
            startedAt = Date()
            observeInterruptions()
            DebugLog.write("Keep-alive started (silent audio)", category: "background")
        } catch {
            DebugLog.write("Keep-alive couldn't start: \(error.localizedDescription)", category: "background")
            reasons = []
            restoreSession()
        }
    }

    private func stop() {
        guard isRunning else { return }
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        isRunning = false
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        let minutes = startedAt.map { Int(Date().timeIntervalSince($0) / 60) } ?? 0
        DebugLog.write("Keep-alive stopped after \(minutes) min", category: "background")
        restoreSession()
    }

    /// Back to the app's resting setup; the players switch to .playback
    /// (not mixed, with Now Playing and Lock Screen controls) when they start.
    private func restoreSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.soloAmbient)   // the players set .playback when they start
    }

    /// A call or another app's exclusive audio pauses the engine; carry on after.
    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            MainActor.assumeIsolated {
                guard let self, self.isRunning, let engine = self.engine else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                if !engine.isRunning { try? engine.start() }
                self.node?.play()
                DebugLog.write("Keep-alive resumed after an interruption", category: "background")
            }
        }
    }
}
