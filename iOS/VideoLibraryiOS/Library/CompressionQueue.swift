import AVFoundation
import UIKit

/// Optimize Storage's work list: videos waiting to be re-encoded, one at a
/// time, shown in Optimize Storage and the Downloads tab. It keeps going
/// when you leave those screens. With Settings › Downloads › Keep Running in
/// the Background on, the silent keep-alive keeps it going after leaving the
/// app; otherwise it gets iOS's short background time. If iOS interrupts a
/// video's encoding (it may stop video encoding in the background), that
/// video goes back in the queue and starts over when the app is open again;
/// the original is never touched until its copy is finished.
@Observable
@MainActor
final class CompressionQueue {
    static let shared = CompressionQueue()

    enum State: Equatable { case queued, running, done, failed(String) }

    struct Job: Identifiable {
        let id: UUID            // the library item's id
        let ytdlpID: String
        let title: String
        let infoJSONPath: String?
        let plan: VideoCompressor.Plan
        var state: State = .queued
        var fraction = 0.0
        var savedBytes: Int64 = 0
    }

    private(set) var jobs: [Job] = []
    @ObservationIgnored weak var store: PhoneLibraryStore?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var hold: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let keepAlive = BackgroundKeepAlive.shared
    /// The worker was stopped to try again later (not by Stop).
    @ObservationIgnored private var requeueing = false

    var isWorking: Bool { jobs.contains { $0.state == .queued || $0.state == .running } }
    var current: Job? { jobs.first { $0.state == .running } }
    var pendingCount: Int { jobs.filter { $0.state == .queued || $0.state == .running }.count }
    var savedTotal: Int64 { jobs.reduce(0) { $0 + $1.savedBytes } }
    var estimatedRemaining: Int64 {
        jobs.filter { $0.state == .queued || $0.state == .running }.reduce(0) { $0 + $1.plan.savedBytes }
    }
    /// The whole batch, for one progress bar.
    var overallFraction: Double {
        guard !jobs.isEmpty else { return 0 }
        let done = jobs.reduce(0.0) { sum, job in
            switch job.state {
            case .done, .failed: sum + 1
            case .running: sum + job.fraction
            case .queued: sum
            }
        }
        return done / Double(jobs.count)
    }

    func isPending(_ itemID: UUID) -> Bool {
        jobs.contains { $0.id == itemID && ($0.state == .queued || $0.state == .running) }
    }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepAlive.stop(for: "compression") }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
    }

    func add(_ entries: [(item: VideoItem, plan: VideoCompressor.Plan)]) {
        // A new batch replaces the finished list.
        if !isWorking { jobs.removeAll() }
        for (item, plan) in entries where !isPending(item.id) {
            jobs.append(Job(id: item.id, ytdlpID: item.ytdlpID, title: item.title,
                            infoJSONPath: item.infoJSONPath, plan: plan))
        }
        DebugLog.write("Optimize Storage: \(entries.count) video(s) queued", category: "storage")
        pump()
    }

    /// Stops and drops what hasn't started; the video being encoded keeps its original.
    func stopAll() {
        worker?.cancel()
        jobs.removeAll { $0.state == .queued }
    }

    func clearFinished() {
        guard !isWorking else { return }
        jobs.removeAll()
    }

    // MARK: Running

    private func pump() {
        guard worker == nil, jobs.contains(where: { $0.state == .queued }) else { return }
        // Encoding needs the app running: open, or kept running by the keep-alive.
        guard UIApplication.shared.applicationState != .background || keepAlive.isRunning else { return }
        takeHold()
        requeueing = false
        worker = Task { [weak self] in
            await self?.runAll()
            guard let self else { return }
            self.worker = nil
            self.finishedBatch()
        }
    }

    private func runAll() async {
        while let index = jobs.firstIndex(where: { $0.state == .queued }) {
            if Task.isCancelled { return }
            if UIApplication.shared.applicationState == .background && !keepAlive.isRunning { return }
            await run(index)
        }
    }

    private func run(_ index: Int) async {
        jobs[index].state = .running
        jobs[index].fraction = 0
        let job = jobs[index]
        UIApplication.shared.isIdleTimerDisabled = true
        let tmp = (store?.root ?? PhoneLibraryStore.defaultRoot).appending(path: ".VideoLibrary/tmp", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let output = tmp.appending(path: "compress-\(job.id.uuidString).mp4")
        let started = Date()
        do {
            try await VideoCompressor.compress(job.plan, to: output) { [weak self] fraction in
                Task { @MainActor in self?.setFraction(fraction, for: job.id) }
            }
            let newSize = try VideoCompressor.replace(original: job.plan.path, with: output, plan: job.plan,
                                                      infoJSONPath: job.infoJSONPath)
            if let store, var item = store.item(withID: job.id) {
                item.videoFileSize = newSize
                store.upsert(item)
            }
            update(job.id) { $0.state = .done; $0.fraction = 1; $0.savedBytes = job.plan.sourceBytes - newSize }
            DebugLog.write("Compressed \(job.ytdlpID): \(job.plan.sourceBytes) → \(newSize) bytes in \(Int(Date().timeIntervalSince(started))) s\(UIApplication.shared.applicationState == .background ? " (in the background)" : "")", category: "storage")
        } catch {
            let interrupted = Self.isInterruption(error)
            if Task.isCancelled && requeueing {
                update(job.id) { $0.state = .queued; $0.fraction = 0 }
            } else if Task.isCancelled {
                update(job.id) { $0.state = .failed("Stopped; the original was kept") }
            } else if interrupted {
                // iOS stopped the encoder (usually on leaving the app): try again when open.
                update(job.id) { $0.state = .queued; $0.fraction = 0 }
                DebugLog.write("Compressing \(job.ytdlpID) was interrupted\(UIApplication.shared.applicationState == .background ? " in the background" : ""): \(error.localizedDescription); will retry", category: "storage")
                if UIApplication.shared.applicationState == .background {
                    // Don't spin on it: wait for the app to open.
                    requeueing = true
                    worker?.cancel()
                }
            } else {
                update(job.id) { $0.state = .failed(error.localizedDescription) }
                DebugLog.write("Compressing \(job.ytdlpID) failed: \(error.localizedDescription)", category: "storage")
            }
        }
    }

    private static func isInterruption(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == AVFoundationErrorDomain {
            return [AVError.operationInterrupted.rawValue, AVError.mediaServicesWereReset.rawValue,
                    AVError.sessionWasInterrupted.rawValue, AVError.unknown.rawValue].contains(ns.code)
        }
        return ns.domain == NSOSStatusErrorDomain   // VideoToolbox refusing in the background
    }

    private func setFraction(_ fraction: Double, for id: UUID) {
        update(id) { if $0.state == .running { $0.fraction = fraction } }
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }

    private func finishedBatch() {
        UIApplication.shared.isIdleTimerDisabled = false
        if !isWorking {
            keepAlive.stop(for: "compression")
            if savedTotal > 0 {
                DebugLog.write("Optimize Storage finished: saved \(savedTotal) bytes", category: "storage")
            }
        }
        endHold()
    }

    // MARK: Background

    private func enteredBackground() {
        guard isWorking else { return }
        if BackgroundKeepAlive.isEnabled {
            keepAlive.start(for: "compression")
        }
    }

    private func takeHold() {
        guard hold == .invalid else { return }
        hold = UIApplication.shared.beginBackgroundTask(withName: "Optimize Storage") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Out of background time without the keep-alive: stop the
                // current video (kept as it was) and finish it when open.
                if !self.keepAlive.isRunning {
                    self.requeueing = true
                    self.worker?.cancel()
                    DebugLog.write("Optimize Storage paused: out of background time (keep-alive off)", category: "storage")
                }
                self.endHold()
            }
        }
    }

    private func endHold() {
        guard hold != .invalid else { return }
        UIApplication.shared.endBackgroundTask(hold)
        hold = .invalid
    }
}
