import Foundation
import UIKit

/// Fetches stream pieces with a background URLSession, so they keep
/// downloading while the app is suspended or the phone is asleep. iOS runs
/// the transfers itself and wakes the app (or relaunches it) when they finish.
/// Unlike continued processing it needs no identifiers in Info.plist, so it
/// works whatever bundle ID the app was re-signed with.
///
/// Each request is one piece of a file: `Job` (destination + offset), kept
/// in the task's description so a piece that finishes while the app isn't
/// running still lands in the right place after a relaunch. A finished piece
/// is moved next to its destination as `<destination>.chunk-<offset>`
/// (`.whole` when the server ignored Range); `RangedDownloader` appends them
/// in order.
///
/// Pieces made while the app is in the background are delayed by iOS at its
/// discretion (it may wait for Wi-Fi or power), so everything known is queued
/// before the app leaves the screen (`PhoneDownloadManager.prepareForBackground`).
final class BackgroundTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundTransfer()

    struct Job: Codable, Hashable, Sendable {
        var d: String   // destination path
        var o: Int64    // offset
        var l: Int64    // length asked for

        var chunkPath: String { d + ".chunk-\(o)" }
        var wholePath: String { d + ".whole" }
        var text: String { String(data: (try? JSONEncoder().encode(self)) ?? Data(), encoding: .utf8) ?? "" }
        init(destination: String, offset: Int64, length: Int64) { d = destination; o = offset; l = length }
        init?(text: String?) {
            guard let data = text?.data(using: .utf8), let job = try? JSONDecoder().decode(Job.self, from: data) else { return nil }
            self = job
        }
    }

    struct Outcome: Sendable {
        var status: Int
        /// From Content-Range ("bytes 0-9/1234" → 1234).
        var total: Int64?
        /// The server ignored Range and sent the whole file.
        var whole = false
    }

    private let lock = NSLock()
    private var waiters: [Int: [CheckedContinuation<Outcome, Error>]] = [:]
    private var progressHandlers: [Int: [@Sendable (Int64) -> Void]] = [:]
    private var outcomes: [Int: Outcome] = [:]
    /// Results of tasks that ended before anyone waited for them.
    private var finished: [Int: Result<Outcome, Error>] = [:]
    private var eventsCompletion: (() -> Void)?

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _inBackground = false
    nonisolated(unsafe) private static var _continuedProcessing = false
    nonisolated(unsafe) private static var _lastEvent = Date.distantPast

    /// The app isn't on screen.
    static var inBackground: Bool {
        get { stateLock.withLock { _inBackground } }
        set { stateLock.withLock { _inBackground = newValue } }
    }
    /// iOS's continued processing task is keeping the app running.
    static var continuedProcessing: Bool {
        get { stateLock.withLock { _continuedProcessing } }
        set { stateLock.withLock { _continuedProcessing = newValue } }
    }
    /// When the session last reported anything (a background wake).
    static var lastEvent: Date { stateLock.withLock { _lastEvent } }
    private static func noteEvent() { stateLock.withLock { _lastEvent = Date() } }

    /// In-process requests: only while continued processing keeps the app
    /// running in the background (requests made in the background session
    /// then would be left for iOS to start whenever it likes).
    static var usesBackgroundSession: Bool { !(inBackground && continuedProcessing) }

    private(set) lazy var session: URLSession = {
        let id = (Bundle.main.bundleIdentifier ?? "com.videolibrary.ios") + ".transfers"
        let configuration = URLSessionConfiguration.background(withIdentifier: id)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Reconnects to transfers from before a relaunch; call at launch.
    @MainActor
    func activate() {
        _ = session
        Self.inBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Self.inBackground = true
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Self.inBackground = false
        }
    }

    /// From the app delegate: iOS woke the app for this session's events.
    func handleEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == session.configuration.identifier else { completion(); return }
        lock.withLock { eventsCompletion = completion }
        Self.noteEvent()
        DebugLog.write("Woken for finished background transfers", category: "download")
    }

    // MARK: Requests

    /// Queues a piece without waiting for it (unless it's already on disk or queued).
    func schedule(_ request: URLRequest, job: Job) async {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: job.chunkPath), !manager.fileExists(atPath: job.wholePath) else { return }
        let text = job.text
        let tasks = await session.allTasks
        guard !tasks.contains(where: { $0.taskDescription == text && $0.state != .canceling && $0.state != .completed }) else { return }
        let task = session.downloadTask(with: request)
        task.taskDescription = text
        task.resume()
    }

    /// Fetches one piece (joining a queued request for it if there is one)
    /// and returns once it's on disk as `job.chunkPath` (or `wholePath`).
    func fetch(_ request: URLRequest, job: Job, background: Bool,
               progress: @escaping @Sendable (Int64) -> Void) async throws -> Outcome {
        let text = job.text
        let existing = await session.allTasks.first {
            $0.taskDescription == text && $0.state != .canceling && $0.state != .completed
        }
        // In-process only for pieces iOS isn't already fetching.
        guard background || existing != nil else { return try await fetchInProcess(request, job: job, progress: progress) }
        let task: URLSessionTask = existing ?? {
            let task = session.downloadTask(with: request)
            task.taskDescription = text
            return task
        }()
        let id = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let done = finished.removeValue(forKey: id) {
                    lock.unlock()
                    continuation.resume(with: done)
                    return
                }
                waiters[id, default: []].append(continuation)
                progressHandlers[id, default: []].append(progress)
                lock.unlock()
                if existing == nil { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// While continued processing keeps the app running: a plain request.
    private func fetchInProcess(_ request: URLRequest, job: Job,
                                progress: @escaping @Sendable (Int64) -> Void) async throws -> Outcome {
        let (file, response) = try await RangedDownloader.defaultSession.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let outcome = Self.store(file, for: job, response: http)
        if let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 { progress(size) }
        try? FileManager.default.removeItem(at: file)
        return outcome
    }

    /// Cancels every queued piece of files in this folder (Pause, Cancel, Remove).
    func cancelAll(under folder: URL) async {
        let prefix = folder.path
        for task in await session.allTasks {
            if let job = Job(text: task.taskDescription), job.d.hasPrefix(prefix) { task.cancel() }
        }
    }

    /// Moves a finished piece into place. Called on the session's queue (or
    /// in-process), before URLSession deletes its temporary file.
    @discardableResult
    private static func store(_ file: URL, for job: Job, response: HTTPURLResponse) -> Outcome {
        let status = response.statusCode
        var outcome = Outcome(status: status, total: RangedDownloader.totalSize(from: response))
        guard status == 200 || status == 206 else { return outcome }
        let manager = FileManager.default
        let folder = URL(fileURLWithPath: job.d).deletingLastPathComponent()
        // The download was cancelled and its folder removed: drop the piece.
        guard manager.fileExists(atPath: folder.path) else { return outcome }
        outcome.whole = status == 200
        let target = outcome.whole ? job.wholePath : job.chunkPath
        try? manager.removeItem(atPath: target)
        try? manager.moveItem(at: file, to: URL(fileURLWithPath: target))
        return outcome
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let handlers = lock.withLock { progressHandlers[downloadTask.taskIdentifier] ?? [] }
        for handler in handlers { handler(totalBytesWritten) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = Job(text: downloadTask.taskDescription),
              let http = downloadTask.response as? HTTPURLResponse else { return }
        let outcome = Self.store(location, for: job, response: http)
        lock.withLock { outcomes[downloadTask.taskIdentifier] = outcome }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Self.noteEvent()
        let id = task.taskIdentifier
        lock.lock()
        let result: Result<Outcome, Error>
        if let error {
            result = .failure(error)
        } else {
            result = .success(outcomes[id] ?? Outcome(status: (task.response as? HTTPURLResponse)?.statusCode ?? 0))
        }
        outcomes[id] = nil
        progressHandlers[id] = nil
        let waiting = waiters.removeValue(forKey: id) ?? []
        if waiting.isEmpty {
            finished[id] = result
            // Nobody will ask for these after a while (finished before a relaunch).
            if finished.count > 500 { finished.removeAll() }
        }
        lock.unlock()
        for waiter in waiting { waiter.resume(with: result) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Give the downloads a moment to pick up what arrived (they also hold
        // background time of their own) before telling iOS we're done.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            let completion = lock.withLock { () -> (() -> Void)? in
                defer { eventsCompletion = nil }
                return eventsCompletion
            }
            completion?()
        }
    }
}
