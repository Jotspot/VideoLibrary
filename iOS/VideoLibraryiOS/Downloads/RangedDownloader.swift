import Foundation

/// Downloads one stream URL in ~10 MB `Range` pieces, the way yt-dlp's
/// `http_chunk_size` does: YouTube throttles single long-lived requests.
/// Pieces land as files beside `destination` and are appended in order, so a
/// partial file resumes from its current size (after the app was suspended
/// or relaunched, or a retry).
struct RangedDownloader: Sendable {
    var chunkSize: Int64 = 10 * 1024 * 1024
    /// Attempts per chunk before giving up (dropped connections are common on phones).
    var attempts = 4

    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = true
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }()

    struct Failure: LocalizedError {
        let status: Int
        var reason: String?
        var errorDescription: String? {
            reason.map { "ERROR: \($0)" } ?? "ERROR: HTTP Error \(status) while downloading"
        }
    }

    /// Asks for the first KB: YouTube sometimes hands out stream links that
    /// answer 403 (a client it's blocking for now). Checking first lets the
    /// download switch clients before any time is spent.
    static func isReachable(_ url: URL, headers: [String: String]) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 15)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await defaultSession.data(for: request),
              let http = response as? HTTPURLResponse else { return true }   // network trouble: let the real download report it
        return (200..<300).contains(http.statusCode)
    }

    /// - Parameters:
    ///   - expectedSize: the format's `filesize` if yt-dlp knew it; found from
    ///     Content-Range otherwise.
    ///   - progress: (bytes so far, total or nil).
    ///
    /// Pieces go through `BackgroundTransfer`: with its background session
    /// every remaining piece is queued at once (iOS fetches them in parallel,
    /// also while the app is suspended) and appended here in order.
    func download(from url: URL, headers: [String: String], to destination: URL,
                  expectedSize: Int64?,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: destination.path) {
            manager.createFile(atPath: destination.path, contents: nil)
        }
        var total = expectedSize
        if let known = total, Self.size(of: destination) > known {
            // A stale partial file from a different format; start over.
            try FileHandle(forWritingTo: destination).truncate(atOffset: 0)
        }
        let counter = ChunkCounter(base: Self.size(of: destination))
        let report: @Sendable () -> Void = { progress(counter.bytes, total) }
        report()

        func request(_ offset: Int64, _ length: Int64) -> URLRequest {
            var request = URLRequest(url: url)
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
            return request
        }

        // Unknown size: the first piece tells (Content-Range).
        while total == nil {
            let offset = Self.size(of: destination)
            let job = BackgroundTransfer.Job(destination: destination.path, offset: offset, length: chunkSize)
            let outcome = try await piece(request(offset, chunkSize), job: job, counter: counter, report: report)
            total = outcome?.total
            if try appendReady(to: destination, counter: counter) { report(); return }
            // No size given: a short piece is the end of the file.
            if total == nil, Self.size(of: destination) - offset < chunkSize { report(); return }
        }
        guard let total else { return }

        let background = BackgroundTransfer.usesBackgroundSession
        var jobs: [(BackgroundTransfer.Job, URLRequest)] = []
        var offset = Self.size(of: destination)
        while offset < total {
            let length = min(chunkSize, total - offset)
            jobs.append((BackgroundTransfer.Job(destination: destination.path, offset: offset, length: length),
                         request(offset, length)))
            offset += length
        }
        for (job, _) in jobs { counter.adopt(job) }   // pieces already on disk count as done
        report()
        if background {
            for (job, request) in jobs { await BackgroundTransfer.shared.schedule(request, job: job) }
        }
        for (job, request) in jobs {
            try Task.checkCancellation()
            if try appendReady(to: destination, counter: counter) { break }
            if Self.size(of: destination) > job.o { continue }   // appended already
            _ = try await piece(request, job: job, counter: counter, report: report)
            if try appendReady(to: destination, counter: counter) { break }
            report()
        }
        _ = try appendReady(to: destination, counter: counter)
        report()
        if Self.size(of: destination) < total {
            throw Failure(status: 0, reason: "the stream ended early")
        }
    }

    /// One piece on disk (already there, or fetched with retries).
    private func piece(_ request: URLRequest, job: BackgroundTransfer.Job, counter: ChunkCounter,
                       report: @escaping @Sendable () -> Void) async throws -> BackgroundTransfer.Outcome? {
        let manager = FileManager.default
        var lastError: Error = URLError(.unknown)
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if manager.fileExists(atPath: job.chunkPath) || manager.fileExists(atPath: job.wholePath) { return nil }
            do {
                let outcome = try await BackgroundTransfer.shared.fetch(
                    request, job: job, background: BackgroundTransfer.usesBackgroundSession
                ) { written in
                    counter.update(job, written: written)
                    report()
                }
                if manager.fileExists(atPath: job.chunkPath) || manager.fileExists(atPath: job.wholePath) {
                    return outcome
                }
                counter.update(job, written: 0)
                // 4xx other than 429 won't get better by retrying (expired URL, forbidden).
                if (400..<500).contains(outcome.status) && outcome.status != 429 {
                    throw Failure(status: outcome.status)
                }
                lastError = Failure(status: outcome.status)
            } catch let error as Failure {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .seconds(Double(1 << attempt)))
        }
        throw lastError
    }

    /// Appends the pieces that continue the file, in order. True once the
    /// whole file is there (a server that ignored Range sent all of it).
    private func appendReady(to destination: URL, counter: ChunkCounter) throws -> Bool {
        let manager = FileManager.default
        let whole = destination.path + ".whole"
        if manager.fileExists(atPath: whole) {
            try? manager.removeItem(at: destination)
            try manager.moveItem(atPath: whole, toPath: destination.path)
            counter.reset(base: Self.size(of: destination))
            return true
        }
        while true {
            let size = Self.size(of: destination)
            let chunk = destination.path + ".chunk-\(size)"
            guard manager.fileExists(atPath: chunk) else { return false }
            if size == 0 {
                try manager.removeItem(at: destination)
                try manager.moveItem(atPath: chunk, toPath: destination.path)
            } else {
                let output = try FileHandle(forWritingTo: destination)
                let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: chunk))
                defer { try? output.close(); try? input.close() }
                try output.seekToEnd()
                while let data = try input.read(upToCount: 4 << 20), !data.isEmpty {
                    try output.write(contentsOf: data)
                }
                try manager.removeItem(atPath: chunk)
            }
            counter.appended(upTo: Self.size(of: destination))
        }
    }

    static func size(of file: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
    }

    /// Parses the total from `Content-Range: bytes 0-1023/123456`.
    static func totalSize(from response: HTTPURLResponse) -> Int64? {
        guard let range = response.value(forHTTPHeaderField: "Content-Range"),
              let slash = range.lastIndex(of: "/") else { return nil }
        return Int64(range[range.index(after: slash)...])
    }
}

/// Bytes of one stream: what's appended plus pieces on disk or arriving.
final class ChunkCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var base: Int64
    private var pieces: [Int64: Int64] = [:]   // offset → bytes

    init(base: Int64) { self.base = base }

    var bytes: Int64 { lock.withLock { base + pieces.values.reduce(0, +) } }

    func adopt(_ job: BackgroundTransfer.Job) {
        let size = RangedDownloader.size(of: URL(fileURLWithPath: job.chunkPath))
        guard size > 0 else { return }
        lock.withLock { pieces[job.o] = size }
    }

    func update(_ job: BackgroundTransfer.Job, written: Int64) {
        lock.withLock { pieces[job.o] = min(written, job.l) }
    }

    func appended(upTo size: Int64) {
        lock.withLock {
            base = size
            pieces = pieces.filter { $0.key >= size }
        }
    }

    func reset(base size: Int64) {
        lock.withLock { base = size; pieces = [:] }
    }
}
