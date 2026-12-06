import Foundation

/// Runs yt-dlp inside the app through the embedded CPython (see PythonBridge.c and
/// python/vl_engine.py). Each call runs on its own background thread: the Apple
/// WebKit JS plugin waits on the main run loop, so the main thread must stay free.
final class YtDlpEngine: @unchecked Sendable {
    static let shared = YtDlpEngine()

    struct PythonError: LocalizedError {
        let traceback: String
        /// yt-dlp's own `ERROR: …` line if the traceback carries one, else the last line.
        var errorDescription: String? {
            let lines = traceback.split(separator: "\n").map(String.init)
            if let error = lines.last(where: { $0.contains("ERROR:") }) {
                return String(error[error.range(of: "ERROR:")!.lowerBound...])
            }
            return lines.last ?? traceback
        }
    }

    /// One line from Python: `{"event": "log"|"progress"|"stage", ...}`.
    struct Event: Sendable {
        let kind: String
        let fields: [String: JSONValue]
        var line: String? { fields["line"]?.string }
    }

    private let lock = NSLock()
    private var handlers: [Int64: @Sendable (Event) -> Void] = [:]
    private var cancelled: Set<Int64> = []
    private var nextToken: Int64 = 1
    private var startError: String?
    private var started = false

    private init() {}

    // MARK: Startup

    /// Starts Python once (on first use). Safe to call repeatedly.
    func start() throws {
        lock.lock(); defer { lock.unlock() }
        if started { return }
        if let startError { throw PythonError(traceback: startError) }

        let resources = Bundle.main.resourceURL!
        let home = resources.appendingPathComponent("python").path
        let bundledPackages = resources.appendingPathComponent("app_packages").path
        let app = resources.appendingPathComponent("vl_python").path
        // A yt-dlp downloaded by "Update yt-dlp" goes first, so it shadows the bundled one.
        // An updated yt-dlp (Settings › Download Tools) is put first on sys.path by
        // vl_engine.prepare, which falls back to this bundled copy if it won't import.
        let packages = [bundledPackages]

        // OpenSSL inside Python has no system trust store on iOS; use certifi's bundle.
        let certifi = resources.appendingPathComponent("app_packages/certifi/cacert.pem").path
        setenv("SSL_CERT_FILE", certifi, 1)
        setenv("NO_COLOR", "1", 1)
        // yt-dlp's cache (player JS, challenge solutions) must live somewhere writable.
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("yt-dlp", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        setenv("XDG_CACHE_HOME", cache.deletingLastPathComponent().path, 1)
        setenv("HOME", NSHomeDirectory(), 1)

        let error = vl_python_start(home, packages.joined(separator: ":"), app) { token, line in
            YtDlpEngine.shared.deliver(token: token, line: line.map { String(cString: $0) } ?? "")
        }
        if let error {
            let message = String(cString: error)
            free(error)
            startError = message
            throw PythonError(traceback: message)
        }
        started = true

        // Import yt-dlp now: an updated copy is used if it loads, else the bundled one.
        let folder = Self.updatedPackagesFolder
        let updates = ["yt-dlp.zip", "yt_dlp_ejs.whl"].compactMap { folder?.appendingPathComponent($0).path }
        let argument = (try? String(data: JSONEncoder().encode(["updatePaths": updates]), encoding: .utf8)) ?? "{}"
        var failed: Int32 = 0
        if let raw = vl_python_call("vl_engine", "prepare", 0, argument, &failed) {
            let output = String(cString: raw)
            free(raw)
            if failed == 0, output.contains("\"ok\": false") {
                updateLoadFailed = true
            }
        }
    }

    /// True when an installed yt-dlp update didn't import and the bundled copy is in use.
    private(set) var updateLoadFailed = false

    /// Where Settings › Tools › Update yt-dlp installs a newer yt-dlp.
    static var updatedPackagesFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("yt-dlp-update", isDirectory: true)
    }

    // MARK: Calls

    /// Calls `vl_engine.<function>(token, argument)` and returns its string result.
    /// `onEvent` receives log/progress lines on the Python thread; keep it quick.
    func call(_ function: String, argument: String,
              onEvent: @escaping @Sendable (Event) -> Void = { _ in }) async throws -> String {
        try start()
        let token = register(onEvent)
        defer { unregister(token) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                let thread = Thread {
                    var failed: Int32 = 0
                    guard let raw = vl_python_call("vl_engine", function, token, argument, &failed) else {
                        continuation.resume(throwing: PythonError(traceback: "No result from Python"))
                        return
                    }
                    let output = String(cString: raw)
                    free(raw)
                    if failed != 0 {
                        if output.contains("Cancelled") && self.isCancelled(token) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: PythonError(traceback: output))
                        }
                    } else {
                        continuation.resume(returning: output)
                    }
                }
                thread.name = "yt-dlp \(function)"
                thread.stackSize = 8 << 20   // yt-dlp's extractors recurse deeply
                thread.qualityOfService = .userInitiated
                thread.start()
            }
        } onCancel: {
            self.cancel(token)
        }
    }

    // MARK: Event plumbing

    private func register(_ handler: @escaping @Sendable (Event) -> Void) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let token = nextToken
        nextToken += 1
        handlers[token] = handler
        return token
    }

    private func unregister(_ token: Int64) {
        lock.lock(); defer { lock.unlock() }
        handlers[token] = nil
        cancelled.remove(token)
    }

    private func cancel(_ token: Int64) {
        lock.lock(); defer { lock.unlock() }
        cancelled.insert(token)
    }

    private func isCancelled(_ token: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled.contains(token)
    }

    /// Called from Python's `_vlhost.emit`. Returns 1 to ask Python to stop.
    fileprivate func deliver(token: Int64, line: String) -> Int32 {
        lock.lock()
        let handler = handlers[token]
        let stop = cancelled.contains(token)
        lock.unlock()
        if let handler,
           let data = line.data(using: .utf8),
           case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: data) {
            handler(Event(kind: fields["event"]?.string ?? "", fields: fields))
        }
        return stop ? 1 : 0
    }
}

/// A minimal JSON value for loosely-typed yt-dlp output.
enum JSONValue: Codable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    var string: String? { if case .string(let v) = self { return v }; return nil }
    var double: Double? { if case .number(let v) = self { return v }; return nil }
    var int: Int? { double.map { Int($0) } }
    var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
    var object: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
}
