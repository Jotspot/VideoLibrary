import AVFoundation
import Foundation
import Observation
import UIKit

/// Choices made in Add Video.
struct DownloadRequestOptions: Codable, Sendable, Equatable {
    var resolution: String = DownloadResolution.best.rawValue
    var quality: String = DownloadQuality.best.rawValue
    var allowPlaylist = false
    /// Saves an .m4a to Music › Downloaded Music instead of a video.
    var audioOnly = false
    var signIn: SignInChoice = .automatic

    /// When the saved YouTube/Nebula sign-in is used (the Mac's cookie choice).
    enum SignInChoice: String, Codable, CaseIterable, Identifiable, Sendable {
        /// YouTube signed out first, the sign-in only if YouTube asks for it
        /// (signed-in accounts can be held to 360p); other sites signed in.
        case automatic
        case always
        case never

        var id: String { rawValue }
        var label: String {
            switch self {
            case .automatic: "Automatic"
            case .always: "Use My Sign-In"
            case .never: "Signed Out"
            }
        }
        var help: String {
            switch self {
            case .automatic: "YouTube is tried signed out first, then with your sign-in if it asks (age-restricted or members-only videos)."
            case .always: "Always sends your saved sign-in. YouTube sometimes limits signed-in downloads to lower quality."
            case .never: "Never sends your sign-in, even if YouTube asks for it."
            }
        }
    }

    init(resolution: String = DownloadResolution.best.rawValue, quality: String = DownloadQuality.best.rawValue,
         allowPlaylist: Bool = false, audioOnly: Bool = false, signIn: SignInChoice = .automatic) {
        self.resolution = resolution
        self.quality = quality
        self.allowPlaylist = allowPlaylist
        self.audioOnly = audioOnly
        self.signIn = signIn
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try values.decodeIfPresent(String.self, forKey: .resolution) ?? DownloadResolution.best.rawValue
        quality = try values.decodeIfPresent(String.self, forKey: .quality) ?? DownloadQuality.best.rawValue
        allowPlaylist = try values.decodeIfPresent(Bool.self, forKey: .allowPlaylist) ?? false
        audioOnly = try values.decodeIfPresent(Bool.self, forKey: .audioOnly) ?? false
        signIn = (try? values.decodeIfPresent(SignInChoice.self, forKey: .signIn)) ?? .automatic
    }

    var downloadResolution: DownloadResolution { DownloadResolution(rawValue: resolution) ?? .best }
    var downloadQuality: DownloadQuality { DownloadQuality(rawValue: quality) ?? .best }

    /// The resolution and quality last chosen in Add Video (for shared links and Shortcuts).
    static var defaults: DownloadRequestOptions {
        let store = UserDefaults.standard
        return DownloadRequestOptions(
            // Same defaults as the Mac: 1080p, Balanced.
            resolution: store.string(forKey: "downloadResolution") ?? DownloadResolution.p1080.rawValue,
            quality: store.string(forKey: "downloadQuality") ?? DownloadQuality.balanced.rawValue,
            audioOnly: store.bool(forKey: PhonePreference.defaultsToAudio),
            signIn: store.string(forKey: PhonePreference.signIn).flatMap(SignInChoice.init(rawValue:)) ?? .automatic)
    }
}

/// One download in the Downloads tab. Main-actor state the views observe.
@Observable
@MainActor
final class PhoneDownloadTask: Identifiable {
    enum Phase: String, Codable {
        case queued, fetchingInfo, downloading, merging, saving, finished, failed, cancelled, paused

        var isActive: Bool { [.fetchingInfo, .downloading, .merging, .saving].contains(self) }
        var isDone: Bool { [.finished, .failed, .cancelled].contains(self) }
    }

    nonisolated let id: UUID
    let url: String
    let options: DownloadRequestOptions
    var title: String?
    var uploader: String?
    var phase: Phase = .queued
    var bytesDone: Int64 = 0
    var bytesTotal: Int64?
    var bytesPerSecond: Double = 0
    var failure: DownloadFailure?
    var note: String?
    var log: [String] = []
    var itemID: UUID?
    var resolutionLabel: String?
    /// yt-dlp warned that YouTube is forcing SABR streaming (HD may be missing).
    var sawSABR = false

    init(id: UUID = UUID(), url: String, options: DownloadRequestOptions) {
        self.id = id
        self.url = url
        self.options = options
    }

    var fraction: Double? {
        guard let bytesTotal, bytesTotal > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(bytesTotal))
    }

    var sourceName: String {
        let host = URL(string: url)?.host()?.lowercased() ?? ""
        if host.contains("youtube") || host.contains("youtu.be") { return "YouTube" }
        if host.contains("nebula") { return "Nebula" }
        if host.contains("vimeo") { return "Vimeo" }
        return host.replacingOccurrences(of: "www.", with: "").capitalized
    }

    var isYouTube: Bool { sourceName == "YouTube" }

    func appendLog(_ line: String) {
        log.append(line)
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }
}

/// Runs downloads on the iPhone: yt-dlp (embedded Python) resolves the
/// streams, `RangedDownloader` fetches them, `StreamMuxer` merges them, and
/// the result is written in the Mac's layout (`<uploader>/<title> [<id>].mp4`
/// plus `.info.json`, `.jpg`, `.en.vtt`) and added to the library.
@Observable
@MainActor
final class PhoneDownloadManager {
    private(set) var tasks: [PhoneDownloadTask] = []
    /// Counts finished downloads, so sync can send new ones to the Mac.
    private(set) var completedCount = 0
    var maxConcurrent = 2

    @ObservationIgnored private let library: PhoneLibraryStore
    @ObservationIgnored private var workers: [UUID: Task<Void, Never>] = [:]
    /// Downloads being stopped by Pause rather than Cancel.
    @ObservationIgnored private var pausing: Set<UUID> = []
    /// Background time while anything needs the CPU (looking up links,
    /// merging, saving). Pieces themselves download without it (`BackgroundTransfer`).
    @ObservationIgnored private var hold: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var holdExpiredAt: Date?
    /// The system progress card, when iOS allows it (only with the bundle ID
    /// the app was built with: TrollStore, or a sideload that kept it).
    @ObservationIgnored private let continued = ContinuedWork(kind: "downloads")
    /// Streams looked up ahead of their turn, so their pieces can be queued
    /// before the app leaves the screen (and a download can start without
    /// yt-dlp, which may not get to run in the background).
    @ObservationIgnored private var prefetched: [UUID: (resolved: Resolved, at: Date)] = [:]
    @ObservationIgnored private var prefetching: Task<Void, Never>?
    @ObservationIgnored private var prefetchFailed: Set<UUID> = []
    /// Links are good for about 6 hours; looked-up streams are reused for 4.
    private static let prefetchLifetime: TimeInterval = 4 * 3600

    /// True while a video or song of ours is playing (the keep-alive isn't
    /// needed then, and must not change the audio setup under it).
    @ObservationIgnored var isPlayingMedia: () -> Bool = { false }
    @ObservationIgnored private let keepAlive = BackgroundKeepAlive.shared

    /// The app keeps running in the background (continued processing or the keep-alive).
    private var staysRunning: Bool { continued.isRunning || keepAlive.isRunning }

    /// The app's one manager, for the Shortcuts action (which can run with
    /// the app in the background).
    @ObservationIgnored nonisolated(unsafe) static weak var current: PhoneDownloadManager?

    init(library: PhoneLibraryStore) {
        self.library = library
        Self.current = self
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.startKeepAliveIfNeeded() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopKeepAlive() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForBackground() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdExpiredAt = nil; self?.prefetchAhead(); self?.pump() }
        }
        // A deleted video's finished download leaves the list (and can be
        // downloaded again from Suggestions).
        NotificationCenter.default.addObserver(forName: PhoneLibraryStore.itemsRemoved,
                                               object: nil, queue: .main) { [weak self] note in
            guard let ids = note.object as? Set<UUID> else { return }
            MainActor.assumeIsolated { self?.forgetFinished(itemIDs: ids) }
        }
        continued.onExpire = { [weak self] in
            // Stop was tapped (or iOS ended the time): stop now; Retry resumes
            // from the partial files.
            guard let self else { return }
            for task in self.tasks where task.phase.isActive || task.phase == .queued {
                self.cancel(task)
            }
        }
        restoreQueue()
    }

    /// Keeps the system progress card in step with the queue.
    func updateBackgroundProgress() {
        refreshHold()
        BackgroundTransfer.continuedProcessing = staysRunning
        let working = tasks.filter { $0.phase.isActive || $0.phase == .queued }
        guard !working.isEmpty else {
            continued.end(success: !tasks.contains { $0.phase == .failed })
            stopKeepAlive()
            BackgroundTransfer.continuedProcessing = false
            return
        }
        let current = working.last { $0.phase.isActive } ?? working.last!
        let title = working.count == 1 ? "Downloading \(current.title ?? "video")" : "Downloading \(working.count) videos"
        let done = working.reduce(Int64(0)) { $0 + $1.bytesDone }
        let total = working.reduce(Int64(0)) { $0 + ($1.bytesTotal ?? 0) }
        let fraction = total > 0 ? Double(done) / Double(total) : nil
        var subtitle = current.phase == .fetchingInfo ? "Contacting \(current.sourceName)…" : current.title ?? ""
        if let fraction, current.phase == .downloading {
            subtitle = "\(Int(fraction * 100))% · \(DownloadRow.bytes(done)) of \(DownloadRow.bytes(total))"
        } else if current.phase == .merging || current.phase == .saving {
            subtitle = "Saving \(current.title ?? "video")…"
        }
        if continued.isRunning {
            continued.update(fraction: fraction, title: title, subtitle: subtitle)
        } else {
            continued.begin(title: title, subtitle: subtitle)
        }
        BackgroundTransfer.continuedProcessing = staysRunning
    }

    /// Experimental keep-alive: only once the app is closed, with downloads
    /// queued, nothing of ours playing, and no continued processing.
    private func startKeepAliveIfNeeded() {
        guard BackgroundKeepAlive.isEnabled, !keepAlive.holds("downloads"), !continued.isRunning, !isPlayingMedia(),
              tasks.contains(where: { $0.phase.isActive || $0.phase == .queued }) else { return }
        keepAlive.start(for: "downloads")
        BackgroundTransfer.continuedProcessing = staysRunning
        prefetchAhead()
    }

    /// A Shortcuts download with the app in the background: queue it and,
    /// with the experimental keep-alive on, keep the app running for it.
    func enqueueInBackground(url: String) {
        _ = enqueue(url: url, options: .defaults)
        if UIApplication.shared.applicationState != .active { startKeepAliveIfNeeded() }
        DebugLog.write("Download added from Shortcuts (keep-alive \(keepAlive.isRunning ? "on" : "off"))", category: "download")
    }

    private func stopKeepAlive() {
        guard keepAlive.holds("downloads") else { return }
        keepAlive.stop(for: "downloads")
        BackgroundTransfer.continuedProcessing = staysRunning
    }

    /// Keeps background time while a download needs the CPU. When iOS ends
    /// it, the app is suspended; pieces keep downloading, and the next one
    /// to finish wakes the app, which takes background time again.
    private func refreshHold() {
        let busy = tasks.contains { $0.phase.isActive } || prefetching != nil
        guard busy else { endHold(); return }
        guard hold == .invalid else { return }
        if UIApplication.shared.applicationState == .background, let expired = holdExpiredAt,
           BackgroundTransfer.lastEvent < expired {
            return   // nothing has woken the app since iOS ended the last one
        }
        hold = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated {
                self?.holdExpiredAt = Date()
                self?.endHold()
            }
        }
    }

    private func endHold() {
        guard hold != .invalid else { return }
        UIApplication.shared.endBackgroundTask(hold)
        hold = .invalid
    }

    /// The app is leaving the screen: queue every piece of every stream
    /// already looked up, while iOS still starts them right away (pieces
    /// asked for from the background wait until iOS sees fit).
    func prepareForBackground() {
        guard !staysRunning else { return }
        let candidates = tasks.filter { $0.phase.isActive || $0.phase == .queued }
        let jobs: [(URLRequest, BackgroundTransfer.Job)] = candidates.flatMap { task -> [(URLRequest, BackgroundTransfer.Job)] in
            guard let entry = prefetched[task.id], Date().timeIntervalSince(entry.at) < Self.prefetchLifetime else { return [] }
            return pieces(for: task, resolved: entry.resolved)
        }
        guard !jobs.isEmpty else { return }
        let background = UIApplication.shared.beginBackgroundTask(withName: "Queue pieces") {}
        Task {
            for (request, job) in jobs { await BackgroundTransfer.shared.schedule(request, job: job) }
            DebugLog.write("Queued \(jobs.count) pieces for \(candidates.count) downloads before going to the background", category: "download")
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    /// Every remaining piece of a download's direct YouTube streams.
    private func pieces(for task: PhoneDownloadTask, resolved: Resolved) -> [(URLRequest, BackgroundTransfer.Job)] {
        guard task.isYouTube else { return [] }
        let folder = workFolder(for: task.id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let chunk = RangedDownloader().chunkSize
        var result: [(URLRequest, BackgroundTransfer.Job)] = []
        for (index, format) in resolved.formats.enumerated() {
            guard let link = format["url"]?.string, let url = URL(string: link),
                  format["protocol"]?.string.map({ !$0.contains("m3u8") && !$0.contains("dash") }) ?? true,
                  let size = (format["filesize"]?.double).map({ Int64($0) }), size > 0 else { continue }
            let part = Self.partURL(in: folder, index: index, format: format)
            var offset = RangedDownloader.size(of: part)
            if offset > size { offset = 0 }
            let headers = Self.requestHeaders(for: format)
            while offset < size {
                let length = min(chunk, size - offset)
                var request = URLRequest(url: url)
                for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
                result.append((request, BackgroundTransfer.Job(destination: part.path, offset: offset, length: length)))
                offset += length
            }
        }
        return result
    }

    /// `part<n>-<format id>.<ext>`: the format id keeps pieces of a different
    /// format (after a fresh lookup) from mixing into the file.
    static func partURL(in folder: URL, index: Int, format: JSONValue) -> URL {
        let id = (format["format_id"]?.string ?? "x").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return folder.appendingPathComponent("part\(index)-\(id).\(format["ext"]?.string ?? "bin")")
    }

    /// Looks up the streams of queued YouTube downloads one at a time while
    /// the app is open, so they're ready to download in the background.
    private func prefetchAhead() {
        guard prefetching == nil else { return }
        prefetching = Task { [weak self] in
            while let self, !Task.isCancelled {
                let now = Date()
                let next = self.tasks.reversed().first { task in
                    task.phase == .queued && task.isYouTube && !task.options.allowPlaylist
                        && !self.prefetchFailed.contains(task.id)
                        && (self.prefetched[task.id].map { now.timeIntervalSince($0.at) > Self.prefetchLifetime } ?? true)
                }
                guard let next, UIApplication.shared.applicationState != .background
                        || self.hold != .invalid || self.keepAlive.isRunning else { break }
                let folder = self.workFolder(for: next.id)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    if let resolved = try await self.pickStreams(next, workFolder: folder, prefetching: true),
                       next.phase == .queued || next.phase.isActive {
                        self.prefetched[next.id] = (resolved, Date())
                        if UIApplication.shared.applicationState != .active { self.prepareForBackground() }
                    }
                } catch {
                    self.prefetchFailed.insert(next.id)   // looked up again when its turn comes
                }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.prefetching = nil
            self?.refreshHold()
        }
    }

    var activeCount: Int { tasks.filter { $0.phase.isActive || $0.phase == .queued }.count }

    // MARK: Queue

    @discardableResult
    func enqueue(url: String, options: DownloadRequestOptions) -> PhoneDownloadTask {
        let task = PhoneDownloadTask(url: url.trimmingCharacters(in: .whitespacesAndNewlines), options: options)
        tasks.insert(task, at: 0)
        saveQueue()
        pump()
        prefetchAhead()
        return task
    }

    func cancel(_ task: PhoneDownloadTask) {
        pausing.remove(task.id)
        workers[task.id]?.cancel()
        prefetched[task.id] = nil
        stopPieces(of: task)
        if task.phase == .queued || task.phase == .paused { finish(task, phase: .cancelled) }
    }

    /// Stops pieces queued with iOS (they'd keep downloading otherwise).
    private func stopPieces(of task: PhoneDownloadTask) {
        let folder = workFolder(for: task.id)
        Task { await BackgroundTransfer.shared.cancelAll(under: folder) }
    }

    /// Stops a download but keeps its partial files; Resume continues from them.
    func pause(_ task: PhoneDownloadTask) {
        stopPieces(of: task)
        if workers[task.id] != nil {
            pausing.insert(task.id)
            workers[task.id]?.cancel()
        } else if task.phase == .queued {
            finish(task, phase: .paused)
        }
    }

    func resume(_ task: PhoneDownloadTask) {
        guard task.phase == .paused else { return }
        task.phase = .queued
        saveQueue()
        pump()
    }

    var canPauseAll: Bool { tasks.contains { $0.phase.isActive || $0.phase == .queued } }
    var canResumeAll: Bool { tasks.contains { $0.phase == .paused } }
    func pauseAll() { for task in tasks where task.phase.isActive || task.phase == .queued { pause(task) } }
    func resumeAll() { for task in tasks.reversed() where task.phase == .paused { resume(task) } }

    func retry(_ task: PhoneDownloadTask) {
        guard task.phase.isDone, task.phase != .finished else { return }
        task.failure = nil
        task.note = nil
        task.phase = .queued
        saveQueue()
        pump()
    }

    func remove(_ task: PhoneDownloadTask) {
        cancel(task)
        tasks.removeAll { $0.id == task.id }
        removeWorkFolder(for: task.id)
        saveQueue()
    }

    private func forgetFinished(itemIDs: Set<UUID>) {
        let gone = tasks.filter { $0.phase == .finished && $0.itemID.map(itemIDs.contains) == true }
        guard !gone.isEmpty else { return }
        for task in gone { removeWorkFolder(for: task.id) }
        tasks.removeAll { task in gone.contains { $0.id == task.id } }
        saveQueue()
    }

    /// The download of a YouTube video still in the list (queued, running,
    /// paused, failed or finished), newest first.
    func task(forVideoID id: String) -> PhoneDownloadTask? {
        tasks.first { $0.url.contains(id) && $0.phase != .cancelled }
    }

    func clearFinished() {
        for task in tasks where task.phase.isDone { removeWorkFolder(for: task.id) }
        tasks.removeAll { $0.phase.isDone }
        saveQueue()
    }

    private func pump() {
        let running = tasks.filter { $0.phase.isActive }.count
        guard running < maxConcurrent else { return }
        // Oldest first: tasks are listed newest first.
        for task in tasks.reversed() where task.phase == .queued && workers[task.id] == nil {
            guard tasks.filter({ $0.phase.isActive }).count < maxConcurrent else { break }
            start(task)
        }
    }

    private func start(_ task: PhoneDownloadTask) {
        task.phase = .fetchingInfo
        task.bytesDone = 0
        task.bytesPerSecond = 0
        updateBackgroundProgress()
        workers[task.id] = Task { [weak self] in
            await self?.run(task)
            self?.workers[task.id] = nil
            self?.prefetched[task.id] = nil
            self?.saveQueue()
            self?.pump()
            self?.updateBackgroundProgress()
        }
    }

    private func finish(_ task: PhoneDownloadTask, phase: PhoneDownloadTask.Phase) {
        task.phase = phase
        task.bytesPerSecond = 0
        saveQueue()
        updateBackgroundProgress()
    }

    // MARK: Running one download

    private struct Resolved: Sendable {
        var client: String?
        var infoPath: String
        var filename: String
        var title: String?
        var uploader: String?
        var formats: [JSONValue]
        var subtitles: [String: JSONValue]
        var thumbnail: String?
        var signedIn = false
        var duration: Double?

        var shortSide: Int? {
            let sides = formats.compactMap { format -> Int? in
                guard let width = format["width"]?.int, let height = format["height"]?.int,
                      width > 0, height > 0 else { return nil }
                return min(width, height)
            }
            return sides.max()
        }
    }

    private func run(_ task: PhoneDownloadTask) async {
        let workFolder = workFolder(for: task.id)
        do {
            try FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)

            var current: Resolved
            if let entry = prefetched[task.id], Date().timeIntervalSince(entry.at) < Self.prefetchLifetime {
                current = entry.resolved
                task.phase = .fetchingInfo
                task.resolutionLabel = current.shortSide.flatMap(VideoQuality.resolutionLabel(shortSide:))
                DebugLog.write("Download \(task.id) started with streams looked up ahead", category: "download")
            } else {
                guard let picked = try await pickStreams(task, workFolder: workFolder, prefetching: false) else {
                    return   // a playlist, expanded into tasks
                }
                current = picked
            }
            prefetched[task.id] = (current, Date())

            do {
                try await transfer(task, resolved: current, workFolder: workFolder)
            } catch let failure as RangedDownloader.Failure where failure.status == 403 {
                // The links expired (pieces can wait hours in the background): look them up again once.
                DebugLog.write("Download \(task.id) links expired; looking them up again", category: "download")
                prefetched[task.id] = nil
                guard let fresh = try await pickStreams(task, workFolder: workFolder, prefetching: false) else { return }
                current = fresh
                prefetched[task.id] = (current, Date())
                try await transfer(task, resolved: current, workFolder: workFolder)
            }
            try Task.checkCancellation()
            try await save(task, resolved: current, workFolder: workFolder)
            removeWorkFolder(for: task.id)
            finish(task, phase: .finished)
            completedCount += 1
            DebugLog.write("Download \(task.id) finished: \(task.title ?? task.url)", category: "download")
        } catch is CancellationError {
            finish(task, phase: pausing.remove(task.id) != nil ? .paused : .cancelled)
        } catch let error as URLError where error.code == .cancelled {
            finish(task, phase: pausing.remove(task.id) != nil ? .paused : .cancelled)
        } catch {
            if pausing.remove(task.id) != nil { finish(task, phase: .paused); return }
            let output = (task.log + [Self.errorText(error)]).joined(separator: "\n")
            DebugLog.write("Download \(task.id) failed:\n\(output.suffix(4000))", category: "download")
            var failure = DownloadFailure.fromOutput(output).forSite(task.sourceName).phoneWording()
            failure.details = output
            task.failure = failure
            finish(task, phase: .failed)
        }
    }

    /// Finds the streams to download: signed out first on YouTube, the
    /// sign-in when the failure needs it, other clients for HD. Returns nil
    /// for a playlist (its videos are queued instead).
    private func pickStreams(_ task: PhoneDownloadTask, workFolder: URL, prefetching: Bool) async throws -> Resolved? {
        task.sawSABR = false
        // Signed out first on YouTube (signed-in accounts can be held to 360p);
        // the sign-in only when the failure needs it. Other sites use it from the start.
        var signedIn = !task.isYouTube && CookieCache.hasSavedCookies
        DebugLog.write("Download \(task.id) \(prefetching ? "looking up ahead" : "started"): \(task.sourceName), resolution=\(task.options.resolution), quality=\(task.options.quality), audioOnly=\(task.options.audioOnly), signIn=\(task.options.signIn.rawValue)", category: "download")
        if task.options.signIn == .always, CookieCache.hasSavedCookies { signedIn = true }
        if task.options.signIn == .never { signedIn = false }
        let first: FirstAttempt
        // Start with the YouTube client that worked last time (saves the
        // seconds spent on clients YouTube refuses), else yt-dlp's defaults.
        let firstClient = task.isYouTube ? ClientMemory.working(signedIn: signedIn) : nil
        do {
            guard let resolved = try await resolve(task, workFolder: workFolder, playerClient: firstClient,
                                                   signedIn: signedIn, prefetching: prefetching) else {
                return nil
            }
            first = .resolved(resolved)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let text = Self.errorText(error)
            let needsSignIn = DownloadFailure.fromOutput((task.log + [text]).joined(separator: "\n")).fix == .chooseBrowserCookies
            DebugLog.write("Download \(task.id) default attempt failed (needsSignIn=\(needsSignIn)): \(text.suffix(300))", category: "download")
            if needsSignIn, !signedIn, task.isYouTube, task.options.signIn != .never, CookieCache.hasYouTubeSignIn {
                if !prefetching { task.note = "Trying with your sign-in…" }
                signedIn = true
                guard let resolved = try await resolve(task, workFolder: workFolder, playerClient: nil,
                                                       signedIn: true, prefetching: prefetching) else { return nil }
                if !prefetching { task.note = nil }
                first = .resolved(resolved)
            } else if task.isYouTube, !needsSignIn {
                // e.g. only images offered: the other YouTube clients may still work.
                first = .failed(text)
            } else {
                throw error
            }
        }
        let current = try await bestYouTubeStreams(task, first: first, firstClient: firstClient,
                                                   workFolder: workFolder, signedIn: signedIn, prefetching: prefetching)
        DebugLog.write("Download \(task.id) streams: \(current.client ?? "default") client, \(current.shortSide.map { "\($0)p" } ?? "?"), signedIn=\(signedIn)", category: "download")
        return current
    }

    /// Tried in order when yt-dlp's default clients don't give working HD
    /// links. yt-dlp 2026.11.23 defaults to tv_samsung + visionos; in testing
    /// (Dec 2026) web_safari, ios, mweb and web offered only images under
    /// YouTube's SABR experiment, tv answered "The page needs to be reloaded",
    /// and android_vr needs a PO token. visionos takes no sign-in.
    static func fallbackClients(signedIn: Bool) -> [String] {
        signedIn ? ["tv_samsung", "web_embedded", "web_safari", "mweb"]
                 : ["tv_samsung", "visionos", "web_embedded", "web_safari", "mweb", "android_vr"]
    }

    /// Keeps the first resolve if its links work and it's HD; otherwise asks
    /// the other YouTube clients and keeps the best working result.
    private func bestYouTubeStreams(_ task: PhoneDownloadTask, first: FirstAttempt, firstClient: String?,
                                    workFolder: URL, signedIn: Bool, prefetching: Bool = false) async throws -> Resolved {
        let resolution = task.options.downloadResolution
        func good(_ resolved: Resolved) -> Bool {
            task.options.audioOnly || !FormatSelector.isLow(shortSide: resolved.shortSide, resolution: resolution)
        }
        var lastError: String?
        var best: Resolved?
        switch first {
        case .resolved(let resolved):
            if !task.isYouTube { return resolved }
            if await streamsReachable(resolved) {
                if good(resolved) {
                    if let firstClient { ClientMemory.remember(firstClient, signedIn: signedIn) }
                    return resolved
                }
                best = resolved
            } else {
                DebugLog.write("Download \(task.id) \(firstClient ?? "default") client's links were refused", category: "download")
                lastError = "ERROR: HTTP Error 403: YouTube refused the stream links"
            }
        case .failed(let error):
            lastError = error
        }
        if !prefetching {
            task.note = best == nil ? "YouTube refused the stream; trying another way…" : "Looking for an HD version…"
        }
        defer { if !prefetching { task.note = nil } }
        if firstClient != nil { ClientMemory.forget(signedIn: signedIn) }
        // The remembered client failed: yt-dlp's defaults (nil) get a turn too.
        let candidates: [String?] = (firstClient == nil ? [] : [nil])
            + Self.fallbackClients(signedIn: signedIn).filter { $0 != firstClient }.map { Optional($0) }
        for candidate in candidates {
            let client = candidate ?? "default"
            try Task.checkCancellation()
            do {
                guard let other = try await resolve(task, workFolder: workFolder, playerClient: candidate,
                                                    signedIn: signedIn, prefetching: prefetching) else { continue }
                guard await streamsReachable(other) else {
                    DebugLog.write("Download \(task.id) \(client): links refused", category: "download")
                    continue
                }
                DebugLog.write("Download \(task.id) \(client): \(other.shortSide.map { "\($0)p" } ?? "?")", category: "download")
                if good(other) {
                    if let candidate { ClientMemory.remember(candidate, signedIn: signedIn) }
                    return other
                }
                if (other.shortSide ?? 0) > (best?.shortSide ?? -1) { best = other }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = Self.errorText(error)
                DebugLog.write("Download \(task.id) \(client) failed: \(lastError!.suffix(300))", category: "download")
            }
        }
        if let best { return best }
        throw YtDlpEngine.PythonError(traceback: (task.log + [lastError ?? "ERROR: HTTP Error 403: YouTube refused every stream link"]).joined(separator: "\n"))
    }

    private enum FirstAttempt {
        case resolved(Resolved)
        case failed(String)
    }

    private func streamsReachable(_ resolved: Resolved) async -> Bool {
        for format in resolved.formats {
            guard let link = format["url"]?.string, let url = URL(string: link) else { return false }
            if let proto = format["protocol"]?.string, proto.contains("m3u8") || proto.contains("dash") { return false }
            let headers = Self.requestHeaders(for: format)
            if !(await RangedDownloader.isReachable(url, headers: headers)) { return false }
        }
        return true
    }

    /// Limits a format selector to direct HTTPS files: the phone fetches
    /// streams in ranges and can't save HLS (m3u8) or DASH manifests, which
    /// yt-dlp would otherwise pick when YouTube hides the direct links.
    static func directOnly(_ selector: String) -> String {
        selector.replacingOccurrences(of: #"\b(bestvideo|bestaudio|best)\b"#, with: "$1[protocol=https]",
                                      options: .regularExpression)
    }

    /// YouTube: direct files only (its HLS is a fallback that drops quality).
    /// Other sites (Nebula is HLS-only): direct files or HLS, which yt-dlp
    /// fetches itself; never DASH manifests.
    static func limitProtocols(_ selector: String, youTube: Bool) -> String {
        if youTube { return directOnly(selector) }
        return selector.replacingOccurrences(of: #"\b(bestvideo|bestaudio|best)\b"#, with: "$1[protocol!*=dash]",
                                             options: .regularExpression)
    }

    /// The stream's request headers plus the cookies yt-dlp holds for its
    /// domain (`cookies` is Set-Cookie style: "a=1; Domain=…; Path=/; b=2; …").
    static func requestHeaders(for format: JSONValue) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in format["http_headers"]?.object ?? [:] { headers[key] = value.string }
        if let raw = format["cookies"]?.string, !raw.isEmpty, headers["Cookie"] == nil {
            let attributes: Set<String> = ["domain", "path", "expires", "max-age", "secure", "httponly", "samesite", "version", "comment"]
            let pairs = raw.split(separator: ";").compactMap { part -> String? in
                let piece = part.trimmingCharacters(in: .whitespaces)
                guard let equals = piece.firstIndex(of: "=") else { return nil }
                let name = piece[..<equals].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !attributes.contains(name.lowercased()) else { return nil }
                return piece
            }
            if !pairs.isEmpty { headers["Cookie"] = pairs.joined(separator: "; ") }
        }
        return headers
    }

    private static func errorText(_ error: Error) -> String {
        if let python = error as? YtDlpEngine.PythonError { return python.traceback }
        let text = error.localizedDescription
        return text.hasPrefix("ERROR:") ? text : "ERROR: \(text)"
    }

    /// Asks yt-dlp for the streams. Returns nil for a playlist (its videos are queued instead).
    private func resolve(_ task: PhoneDownloadTask, workFolder: URL,
                         playerClient: String?, signedIn: Bool = false, prefetching: Bool = false) async throws -> Resolved? {
        if !prefetching { task.phase = .fetchingInfo }
        var argument: [String: JSONValue] = [
            "url": .string(task.url),
            "format": .string(Self.limitProtocols(task.options.audioOnly ? FormatSelector.audioOnly
                              : FormatSelector.video(resolution: task.options.downloadResolution,
                                                     quality: task.options.downloadQuality),
                              youTube: task.isYouTube)),
            "formatSort": .array(FormatSelector.sort(resolution: task.options.downloadResolution,
                                                     quality: task.options.downloadQuality).map { .string($0) }),
            "allowPlaylist": .bool(task.options.allowPlaylist),
            "flatPlaylist": .bool(true),
            "workDir": .string(workFolder.path),
            "infoName": .string("info-\(playerClient ?? "default").json")
        ]
        if let playerClient {
            argument["extractorArgs"] = .object(["youtube": .object(["player_client": .array([.string(playerClient)])])])
        }
        // yt-dlp reads cookies from a file: decrypt into a private temp file for
        // this one call, then re-encrypt what yt-dlp refreshed and destroy it.
        var cookies: CookieCache.Session?
        if signedIn, CookieCache.hasSavedCookies {
            cookies = try CookieCache.beginSession()
            argument["cookieFile"] = .string(cookies!.fileURL.path)
        }
        defer { cookies?.finish(keepUpdates: true) }
        let json = String(data: try JSONEncoder().encode(argument), encoding: .utf8) ?? "{}"

        let output = try await YtDlpEngine.shared.call("extract", argument: json) { [weak task] event in
            guard let line = event.line else { return }
            Task { @MainActor in
                task?.appendLog(line)
                if line.contains("SABR") { task?.sawSABR = true }
            }
        }
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(output.utf8))

        if let entries = value["entries"]?.array {
            if prefetching { return nil }
            let urls = entries.compactMap { entry -> String? in
                if let url = entry["url"]?.string, url.hasPrefix("http") { return url }
                return entry["id"]?.string.map { "https://www.youtube.com/watch?v=\($0)" }
            }
            var single = task.options
            single.allowPlaylist = false
            for url in urls.reversed() { enqueue(url: url, options: single) }
            task.title = value["playlist"]?["title"]?.string ?? "Playlist"
            task.note = "Added \(urls.count) video\(urls.count == 1 ? "" : "s") to the queue"
            removeWorkFolder(for: task.id)
            finish(task, phase: .finished)
            return nil
        }

        guard let infoPath = value["infoPath"]?.string,
              let filename = value["filename"]?.string,
              let formats = value["formats"]?.array, !formats.isEmpty else {
            throw YtDlpEngine.PythonError(traceback: "ERROR: yt-dlp returned no downloadable formats")
        }
        task.title = value["title"]?.string ?? task.title
        task.uploader = value["uploader"]?.string ?? task.uploader
        let resolved = Resolved(client: playerClient, infoPath: infoPath, filename: filename,
                                title: task.title, uploader: task.uploader,
                                formats: formats,
                                subtitles: value["subtitles"]?.object ?? [:],
                                thumbnail: value["thumbnail"]?.string, signedIn: signedIn,
                                duration: value["duration"]?.double)
        task.resolutionLabel = resolved.shortSide.flatMap(VideoQuality.resolutionLabel(shortSide:))
        return resolved
    }

    /// Downloads every chosen stream into the work folder, then merges them.
    private func transfer(_ task: PhoneDownloadTask, resolved: Resolved, workFolder: URL) async throws {
        task.phase = .downloading
        // Size known, or estimated from the bitrate (HLS lists neither), so
        // the bar and total show from the start.
        let sizes = resolved.formats.map { format -> Int64? in
            if let size = format["filesize"]?.double ?? format["filesize_approx"]?.double { return Int64(size) }
            if let kbps = format["tbr"]?.double, let duration = resolved.duration, kbps > 0, duration > 0 {
                return Int64(kbps * 125 * duration)
            }
            return nil
        }
        let tally = ProgressTally(sizes: sizes)

        for (index, format) in resolved.formats.enumerated() {
            let part = Self.partURL(in: workFolder, index: index, format: format)
            // Other sites: yt-dlp fetches the stream itself, with exactly the
            // cookies and headers it used (TikTok refused our own request), and
            // handles HLS (Nebula). YouTube's direct files use RangedDownloader.
            if !task.isYouTube || format["protocol"]?.string?.contains("m3u8") == true {
                try await downloadWithYtDlp(task, format: format, index: index, to: part, tally: tally,
                                            signedIn: resolved.signedIn, expectedDuration: resolved.duration)
                continue
            }
            guard let link = format["url"]?.string, let url = URL(string: link) else {
                throw YtDlpEngine.PythonError(traceback: "ERROR: a stream has no direct URL (\(format["protocol"]?.string ?? "unknown protocol"))")
            }
            if let proto = format["protocol"]?.string, proto.contains("dash") {
                throw YtDlpEngine.PythonError(traceback: "ERROR: Requested format is not available: streaming-only format (\(proto))")
            }
            let headers = Self.requestHeaders(for: format)

            try await RangedDownloader().download(from: url, headers: headers, to: part,
                                                  expectedSize: sizes[index]) { [weak task, weak self] bytes, total in
                Task { @MainActor in
                    guard let task, let self else { return }
                    tally.update(index: index, bytes: bytes, total: total)
                    task.bytesDone = tally.done
                    task.bytesTotal = tally.total
                    task.bytesPerSecond = tally.meter.update(bytes: tally.done)
                    self.updateBackgroundProgress()
                }
            }
        }

        let parts = resolved.formats.indices.map { Self.partURL(in: workFolder, index: $0, format: resolved.formats[$0]) }
        let output = workFolder.appendingPathComponent("merged.mp4")
        try? FileManager.default.removeItem(at: output)
        if parts.count >= 2 {
            task.phase = .merging
            task.bytesPerSecond = 0
            // yt-dlp lists video first, then audio.
            try await StreamMuxer.merge(video: parts[0], audio: parts[1], into: output)
        } else if let only = parts.first {
            try FileManager.default.moveItem(at: only, to: output)
        }
    }

    /// One stream fetched by yt-dlp in Python (with the same sign-in): direct
    /// files, or HLS with its own segment downloader. An HLS result is only
    /// usable if the segments are fragmented MP4; MPEG-TS can't be read by
    /// AVFoundation, and there's no ffmpeg on the phone to convert it.
    private func downloadWithYtDlp(_ task: PhoneDownloadTask, format: JSONValue, index: Int, to part: URL,
                             tally: ProgressTally, signedIn: Bool, expectedDuration: Double?) async throws {
        guard let formatID = format["format_id"]?.string else {
            throw YtDlpEngine.PythonError(traceback: "ERROR: a stream has no format id")
        }
        let base = part.deletingPathExtension().path
        var argument: [String: JSONValue] = [
            "url": .string(task.url),
            "format": .string(formatID),
            "outtmpl": .string(base + ".ytdlp.%(ext)s")
        ]
        var cookies: CookieCache.Session?
        if signedIn, CookieCache.hasSavedCookies {
            cookies = try CookieCache.beginSession()
            argument["cookieFile"] = .string(cookies!.fileURL.path)
        }
        defer { cookies?.finish(keepUpdates: true) }
        let json = String(data: try JSONEncoder().encode(argument), encoding: .utf8) ?? "{}"
        let firstProgress = LineCollector()
        let output = try await YtDlpEngine.shared.call("download", argument: json) { [weak task, weak self] event in
            if let line = event.line { Task { @MainActor in task?.appendLog(line) } }
            guard event.kind == "progress" else { return }
            if firstProgress.all.isEmpty {
                firstProgress.append("x")
                let fields = ["downloaded", "total", "fragmentIndex", "fragmentCount"]
                    .map { "\($0)=\(event.fields[$0].map { "\($0.double ?? -1)" } ?? "nil")" }.joined(separator: " ")
                DebugLog.write("Stream \(formatID) progress: \(fields)", category: "download")
            }
            let done = Int64(event.fields["downloaded"]?.double ?? 0)
            var total = event.fields["total"]?.double.flatMap { $0 > 0 ? Int64($0) : nil }
            // HLS (Nebula): yt-dlp's size estimate jumps around and ends up
            // below what's downloaded; the fragment count is reliable.
            if let index = event.fields["fragmentIndex"]?.double, let count = event.fields["fragmentCount"]?.double,
               index > 0, count > 0, done > 0 {
                total = max(done, Int64(Double(done) * count / index))
            } else if let known = total, known < done {
                total = done
            }
            Task { @MainActor in
                guard let task, let self else { return }
                tally.update(index: index, bytes: done, total: total)
                task.bytesDone = tally.done
                task.bytesTotal = tally.total
                task.bytesPerSecond = tally.meter.update(bytes: tally.done)
                self.updateBackgroundProgress()
            }
        }
        guard let data = output.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let path = value["path"]?.string else {
            throw YtDlpEngine.PythonError(traceback: "ERROR: the download produced no file")
        }
        try? FileManager.default.removeItem(at: part)
        try FileManager.default.moveItem(at: URL(fileURLWithPath: path), to: part)
        if let size = try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int64 {
            tally.update(index: index, bytes: size, total: size)
            task.bytesDone = tally.done
            task.bytesTotal = tally.total
        }
        let tracks = (try? await AVURLAsset(url: part).load(.tracks)) ?? []
        if tracks.isEmpty {
            DebugLog.write("Download \(task.id) stream \(formatID) isn't readable MP4 (likely MPEG-TS)", category: "download")
            throw YtDlpEngine.PythonError(traceback: "ERROR: unsupported stream container: \(task.sourceName) streams this video as MPEG-TS, which the iPhone can't save")
        }
        if format["protocol"]?.string?.contains("m3u8") == true {
            let seconds = (try? await AVURLAsset(url: part).load(.duration))?.seconds ?? 0
            DebugLog.write("Stream \(formatID): \(RangedDownloader.size(of: part)) bytes, reads as \(Int(seconds)) s of \(Int(expectedDuration ?? 0)) s; \(FragmentedFile.layout(of: part))", category: "download")
            task.phase = .merging
            try await FragmentedFile.repairIfShort(part, expected: expectedDuration)
            task.phase = .downloading
        }
    }

    /// Moves the video into the library with its thumbnail, captions and
    /// .info.json, then adds (or updates) the library entry.
    private func save(_ task: PhoneDownloadTask, resolved: Resolved, workFolder: URL) async throws {
        task.phase = .saving
        if task.options.audioOnly { return try await saveAudio(task, resolved: resolved, workFolder: workFolder) }
        let root = library.root
        let relative = (resolved.filename as NSString).deletingPathExtension
        let base = root.appendingPathComponent(relative)
        let manager = FileManager.default
        try manager.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)

        let video = URL(fileURLWithPath: base.path + ".mp4")
        try? manager.removeItem(at: video)
        try manager.moveItem(at: workFolder.appendingPathComponent("merged.mp4"), to: video)

        let infoJSON = URL(fileURLWithPath: base.path + ".info.json")
        try? manager.removeItem(at: infoJSON)
        try manager.moveItem(at: URL(fileURLWithPath: resolved.infoPath), to: infoJSON)

        // Thumbnail and captions are extras: a failure here doesn't fail the download.
        if let link = resolved.thumbnail, let url = URL(string: link) {
            await Extras.saveThumbnail(from: url, to: URL(fileURLWithPath: base.path + ".jpg"))
        }
        for (language, track) in resolved.subtitles {
            guard (track["ext"]?.string ?? "vtt") == "vtt" else { continue }
            let target = URL(fileURLWithPath: base.path + ".\(language).vtt")
            // HLS captions (Nebula): yt-dlp already joined the segments.
            if let path = track["path"]?.string, manager.fileExists(atPath: path) {
                try? manager.removeItem(at: target)
                try? manager.moveItem(at: URL(fileURLWithPath: path), to: target)
                continue
            }
            guard let link = track["url"]?.string, let url = URL(string: link) else { continue }
            var headers: [String: String] = [:]
            for (key, value) in track["headers"]?.object ?? [:] { headers[key] = value.string }
            await Extras.saveFile(from: url, headers: headers, to: target)
        }

        guard var item = DiskVideoInfo.read(from: infoJSON)?.videoItem() else {
            throw YtDlpEngine.PythonError(traceback: "ERROR: the downloaded video's info couldn't be read")
        }
        let references = DownloadedFileLocator.references(nearInfoJSONPath: infoJSON.path)
        item.videoFilePath = references.video ?? video.path
        item.thumbnailPath = references.thumbnail
        item.subtitlePaths = references.subtitles
        item.infoJSONPath = infoJSON.path
        item.videoFileSize = (try? manager.attributesOfItem(atPath: video.path)[.size] as? Int64) ?? nil
        item.status = .downloaded
        library.upsert(item)
        task.itemID = library.items.first { $0.ytdlpID == item.ytdlpID }?.id
        task.bytesDone = task.bytesTotal ?? task.bytesDone
    }

    // MARK: Files

    /// Audio only: the .m4a goes to Music › Downloaded Music/<uploader>/, with
    /// the thumbnail as cover art beside it; the Music tab rescans.
    private func saveAudio(_ task: PhoneDownloadTask, resolved: Resolved, workFolder: URL) async throws {
        let manager = FileManager.default
        let relative = (resolved.filename as NSString).deletingPathExtension
        let base = PhoneMusicStore.downloadedFolder.appendingPathComponent(relative)
        try manager.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        let song = URL(fileURLWithPath: base.path + ".m4a")
        let cover = URL(fileURLWithPath: base.path + ".jpg")
        if let link = resolved.thumbnail, let url = URL(string: link) {
            await Extras.saveThumbnail(from: url, to: cover)
        }
        // Remux (no re-encoding): trims YouTube's doubled DASH length and adds tags + cover.
        try await StreamMuxer.audio(from: workFolder.appendingPathComponent("merged.mp4"), into: song,
                                    title: resolved.title, artist: resolved.uploader,
                                    cover: manager.fileExists(atPath: cover.path) ? cover : nil)
        try? manager.removeItem(atPath: resolved.infoPath)
        task.note = "Saved to Music"
        task.bytesDone = task.bytesTotal ?? task.bytesDone
        NotificationCenter.default.post(name: PhoneMusicStore.songsDownloaded, object: nil)
    }

    private func workFolder(for id: UUID) -> URL {
        library.root.appendingPathComponent(".VideoLibrary/tmp/\(id.uuidString)", isDirectory: true)
    }

    private func removeWorkFolder(for id: UUID) {
        try? FileManager.default.removeItem(at: workFolder(for: id))
    }

    // MARK: Persistence (the queue survives the app being closed)

    private struct SavedTask: Codable {
        var id: UUID
        var url: String
        var options: DownloadRequestOptions
        var title: String?
        var uploader: String?
        var phase: PhoneDownloadTask.Phase
    }

    private static var queueURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("downloads.json")
    }

    private func saveQueue() {
        // Unfinished work only; finished ones are in the library.
        let saved = tasks.filter { $0.phase != .finished && $0.phase != .cancelled }.map {
            SavedTask(id: $0.id, url: $0.url, options: $0.options, title: $0.title,
                      uploader: $0.uploader, phase: $0.phase)
        }
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: Self.queueURL, options: .atomic)
        }
    }

    private func restoreQueue() {
        guard let data = try? Data(contentsOf: Self.queueURL),
              let saved = try? JSONDecoder().decode([SavedTask].self, from: data) else { return }
        tasks = saved.map { entry in
            let task = PhoneDownloadTask(id: entry.id, url: entry.url, options: entry.options)
            task.title = entry.title
            task.uploader = entry.uploader
            // Interrupted downloads go back in the queue and resume from their
            // partial files; paused ones stay paused.
            task.phase = entry.phase == .failed ? .failed : entry.phase == .paused ? .paused : .queued
            if entry.phase == .failed {
                task.failure = DownloadFailure(title: "Download didn't finish",
                                               explanation: "It failed before the app was closed. Retry to try again.")
            }
            return task
        }
        pump()
        prefetchAhead()
    }
}

/// Bytes across a download's streams (video + audio).
@MainActor
final class ProgressTally {
    private var doneByStream: [Int64]
    private var totalByStream: [Int64?]
    let meter = SpeedMeter()

    init(sizes: [Int64?]) {
        doneByStream = Array(repeating: 0, count: sizes.count)
        totalByStream = sizes
    }

    func update(index: Int, bytes: Int64, total: Int64?) {
        doneByStream[index] = bytes
        if let total { totalByStream[index] = total }
    }

    var done: Int64 { doneByStream.reduce(0, +) }
    /// Known sizes added up (a stream not started yet with no estimate
    /// counts once it reports one), so there's always a bar and a total.
    var total: Int64? {
        let known = totalByStream.compactMap { $0 }.reduce(0, +)
        return known > 0 ? max(known, done) : nil
    }
}

/// Smoothed download speed for the progress line.
@MainActor
final class SpeedMeter {
    private var lastBytes: Int64 = 0
    private var lastTime = Date()
    private var speed: Double = 0

    func update(bytes: Int64) -> Double {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTime)
        guard elapsed >= 0.5 else { return speed }
        let instant = Double(max(0, bytes - lastBytes)) / elapsed
        speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
        lastBytes = bytes
        lastTime = now
        return speed
    }
}

/// Thumbnail and caption files saved next to a download.
enum Extras {
    static func saveFile(from url: URL, headers: [String: String], to destination: URL) async {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return }
        try? data.write(to: destination, options: .atomic)
    }

    /// Saves the thumbnail as JPEG (YouTube often serves WebP), like the Mac's
    /// `--convert-thumbnails jpg`.
    static func saveThumbnail(from url: URL, to destination: URL) async {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data),
              let jpeg = image.jpegData(compressionQuality: 0.9) else { return }
        try? jpeg.write(to: destination, options: .atomic)
    }
}

extension DownloadFailure {
    /// The shared explanations are written for the Mac (browser cookies,
    /// Homebrew). Reword them for the iPhone's own fixes.
    func phoneWording() -> DownloadFailure {
        var copy = self
        let replacements = [
            ("In Settings › Downloads, choose the browser you're signed in to YouTube with", "Sign in to YouTube in Settings › YouTube & Nebula Sign-In"),
            ("Choose the browser you're signed in with in Settings › Downloads", "Sign in to YouTube in Settings › YouTube & Nebula Sign-In"),
            ("choose the browser you're signed in with in Settings › Downloads", "sign in to YouTube in Settings › YouTube & Nebula Sign-In"),
            ("Choosing your browser's cookies in Settings › Downloads also helps.", "Signing in to YouTube in Settings also helps."),
            ("this Mac", "this iPhone"),
            ("Update the tools with one click", "Update yt-dlp in Settings › Download Tools"),
            ("Updating the download tools", "Updating yt-dlp (Settings › Download Tools)"),
            ("or update the download tools", "or update yt-dlp in Settings"),
            ("yt-dlp gave up", "the download stopped")
        ]
        for (old, new) in replacements {
            copy.title = copy.title.replacingOccurrences(of: old, with: new)
            copy.explanation = copy.explanation.replacingOccurrences(of: old, with: new)
        }
        return copy
    }
}

/// The YouTube player client that last gave working HD links, signed in and
/// signed out separately, for 6 hours (like the Mac's `sabrClientMemory`).
enum ClientMemory {
    private static func key(_ signedIn: Bool) -> String { "youtubeWorkingClient.\(signedIn ? "in" : "out")" }

    static func working(signedIn: Bool) -> String? {
        guard let entry = UserDefaults.standard.dictionary(forKey: key(signedIn)),
              let client = entry["client"] as? String,
              let date = entry["date"] as? Date, Date().timeIntervalSince(date) < 6 * 3600 else { return nil }
        return client
    }

    static func remember(_ client: String, signedIn: Bool) {
        UserDefaults.standard.set(["client": client, "date": Date()], forKey: key(signedIn))
    }

    static func forget(signedIn: Bool) {
        UserDefaults.standard.removeObject(forKey: key(signedIn))
    }
}
