import CryptoKit
import Foundation
import Network

/// One encrypted sync connection (Network.framework TCP, peer-to-peer allowed).
///
/// Wire format: every frame is a 4-byte big-endian length and a body. The two
/// handshake frames are plaintext `SecureChannel.Hello` JSON; every frame after
/// them is sealed by `SecureChannel` and starts with a kind byte:
/// 0 = JSON message, 1 = file data, 2 = end of file data.
actor PeerConnection {
    enum Kind: UInt8 { case message = 0, data = 1, end = 2 }

    enum Failure: Error, LocalizedError {
        case closed
        case frameTooLarge
        case unknownPeer
        case unexpected(String)

        var errorDescription: String? {
            switch self {
            case .closed: "The connection closed."
            case .frameTooLarge: "The other device sent an invalid message."
            case .unknownPeer: "This device isn't paired."
            case .unexpected(let what): "Unexpected sync message: \(what)"
            }
        }
    }

    static let maxFrame = SyncService.chunkSize + 64 * 1024

    let connection: NWConnection
    private var channel: SecureChannel?
    private(set) var remoteHello: SecureChannel.Hello?
    private let queue = DispatchQueue(label: "vlsync.connection")

    init(connection: NWConnection) {
        self.connection = connection
    }

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.noDelay = true
        tcp.keepaliveIdle = 15
        tcp.connectionTimeout = 15
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }

    // MARK: Opening

    func start() async throws {
        if case .ready = connection.state { return }   // USB: usbmuxd hands over an open tunnel
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = ResumeOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumed.run { continuation.resume() }
                case .failed(let error):
                    resumed.run { continuation.resume(throwing: error) }
                case .waiting(let error):
                    // No route (e.g. peer-to-peer not up yet); give up rather than hang.
                    resumed.run { continuation.resume(throwing: error) }
                case .cancelled:
                    resumed.run { continuation.resume(throwing: Failure.closed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() {
        connection.cancel()
    }

    /// The iPhone's side: sends its hello, reads the Mac's, and sets up encryption.
    func handshakeAsInitiator(hello: SecureChannel.Hello, key: SymmetricKey) async throws -> SecureChannel.Hello {
        try await handshakeAsInitiator(hello: hello) { _ in key }
    }

    /// As above, choosing the key once the Mac has said who it is (USB, where
    /// the Mac opens the connection and the phone doesn't know which Mac it is).
    func handshakeAsInitiator(hello: SecureChannel.Hello,
                              key: @Sendable (SecureChannel.Hello) -> SymmetricKey?) async throws -> SecureChannel.Hello {
        let mine = try JSONEncoder().encode(hello)
        try await writeFrame(mine)
        let theirsData = try await readFrame()
        let theirs = try JSONDecoder().decode(SecureChannel.Hello.self, from: theirsData)
        guard let shared = key(theirs) else { throw Failure.unknownPeer }
        remoteHello = theirs
        channel = SecureChannel(sharedKey: shared, initiatorHello: mine, responderHello: theirsData, isInitiator: true)
        return theirs
    }

    /// The Mac's side. `key` returns the shared key for the phone's hello (its
    /// pairing key, or the pairing-code key), or nil to refuse.
    func handshakeAsResponder(hello: SecureChannel.Hello,
                              key: @Sendable (SecureChannel.Hello) -> SymmetricKey?) async throws -> SecureChannel.Hello {
        let theirsData = try await readFrame()
        let theirs = try JSONDecoder().decode(SecureChannel.Hello.self, from: theirsData)
        guard let shared = key(theirs) else { throw Failure.unknownPeer }
        let mine = try JSONEncoder().encode(hello)
        try await writeFrame(mine)
        remoteHello = theirs
        channel = SecureChannel(sharedKey: shared, initiatorHello: theirsData, responderHello: mine, isInitiator: false)
        return theirs
    }

    // MARK: Messages

    func send<T: Encodable>(_ message: T) async throws {
        try await sendSealed(.message, try JSONEncoder().encode(message))
    }

    func receive<T: Decodable>(_ type: T.Type) async throws -> T {
        let (kind, payload) = try await receiveSealed()
        guard kind == .message else { throw Failure.unexpected("data instead of a message") }
        return try JSONDecoder().decode(T.self, from: payload)
    }

    // MARK: Files

    /// Sends `url` from `offset` as data frames, then an end frame. Several
    /// frames are queued before waiting, so the link never sits idle between
    /// chunks (waiting for each one made transfers much slower than the link).
    func sendFile(_ url: URL, from offset: Int64, progress: @Sendable (Int64) -> Void = { _ in }) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var sent = offset
        var queued = 0
        let failure = SendFailure()
        while let chunk = try handle.read(upToCount: SyncService.chunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            queued += 1
            if queued % SyncService.framesInFlight == 0 {
                try await sendSealed(.data, chunk)      // frames go out in order: this waits for the earlier ones too
            } else {
                try queueSealed(.data, chunk, failure: failure)
            }
            if let error = failure.error { throw error }
            sent += Int64(chunk.count)
            progress(sent)
        }
        try await sendSealed(.end, Data())
        if let error = failure.error { throw error }
    }

    /// Path details for the sync screen: "USB", "Wi-Fi", "Direct (AWDL)", "Ethernet".
    nonisolated var linkDescription: String {
        guard let path = connection.currentPath else { return "Network" }
        if path.availableInterfaces.first?.name.hasPrefix("awdl") == true
            || path.localEndpoint.map({ "\($0)".contains("%awdl") }) == true { return "Direct link" }
        if case .hostPort(let host, _)? = path.remoteEndpoint, "\(host)".hasPrefix("127.0.0.1") || "\(host)" == "::1" {
            return "USB"
        }
        if path.usesInterfaceType(.wiredEthernet) { return "Ethernet" }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.loopback) { return "USB" }
        return "Network"
    }

    /// Appends data frames to `url` (from `offset`) until the end frame.
    func receiveFile(into url: URL, from offset: Int64, limit: Int64,
                     progress: @Sendable (Int64) -> Void = { _ in }) async throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))
        var received = offset
        while true {
            let (kind, payload) = try await receiveSealed()
            switch kind {
            case .data:
                received += Int64(payload.count)
                guard received <= limit else { throw Failure.unexpected("more data than announced") }
                try handle.write(contentsOf: payload)
                progress(received)
            case .end:
                return
            case .message:
                throw Failure.unexpected("message during a file transfer")
            }
        }
    }

    // MARK: Framing

    private func sendSealed(_ kind: Kind, _ payload: Data) async throws {
        guard var channel else { throw Failure.unexpected("not connected") }
        var plaintext = Data([kind.rawValue])
        plaintext.append(payload)
        let sealed = try channel.seal(plaintext)
        self.channel = channel
        try await writeFrame(sealed)
    }

    private func receiveSealed() async throws -> (Kind, Data) {
        let frame = try await readFrame()
        guard var channel else { throw Failure.unexpected("not connected") }
        let plaintext = try channel.open(frame)
        self.channel = channel
        guard let first = plaintext.first, let kind = Kind(rawValue: first) else {
            throw Failure.unexpected("unknown frame")
        }
        return (kind, plaintext.dropFirst())
    }

    private func queueSealed(_ kind: Kind, _ payload: Data, failure: SendFailure) throws {
        guard var channel else { throw Failure.unexpected("not connected") }
        var plaintext = Data([kind.rawValue])
        plaintext.append(payload)
        let sealed = try channel.seal(plaintext)
        self.channel = channel
        connection.send(content: Self.framed(sealed), completion: .contentProcessed { error in
            if let error { failure.record(error) }
        })
    }

    private static func framed(_ body: Data) -> Data {
        var frame = Data(count: 4)
        let length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: length) { frame.replaceSubrange(0..<4, with: $0) }
        frame.append(body)
        return frame
    }

    private func writeFrame(_ body: Data) async throws {
        var frame = Data(count: 4)
        let length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: length) { frame.replaceSubrange(0..<4, with: $0) }
        frame.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func readFrame() async throws -> Data {
        let header = try await read(exactly: 4)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length <= Self.maxFrame else { throw Failure.frameTooLarge }
        return length == 0 ? Data() : try await read(exactly: length)
    }

    private func read(exactly count: Int) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let needed = count - buffer.count
            let piece: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: needed) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: Failure.closed)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            buffer.append(piece)
        }
        return buffer
    }
}

/// The first error from frames sent without waiting.
final class SendFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var error: Error? { lock.lock(); defer { lock.unlock() }; return stored }
    func record(_ error: Error) { lock.lock(); if stored == nil { stored = error }; lock.unlock() }
}

/// Resumes a continuation at most once from a callback that may fire repeatedly.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
