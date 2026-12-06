import CryptoKit
import Foundation
import Network
import Testing
@testable import VideoLibrary

/// Real Network.framework connections over loopback: handshake, messages,
/// file transfer with resume, and refusal of a wrong key.
@Suite("PeerConnection (loopback)", .serialized)
struct PeerConnectionTests {
    private func hello(_ id: String, _ mode: SecureChannel.Hello.Mode = .paired) -> SecureChannel.Hello {
        SecureChannel.Hello(deviceID: id, deviceName: id, platform: "test", mode: mode, nonce: SecureChannel.makeNonce())
    }

    /// Starts a listener; `serve` runs for the first connection.
    private func listen(_ serve: @escaping @Sendable (PeerConnection) async throws -> Void) async throws -> (NWListener, NWEndpoint.Port) {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            Task {
                let peer = PeerConnection(connection: connection)
                do { try await peer.start(); try await serve(peer) } catch {}
                await peer.close()
            }
        }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume(returning: listener.port!) }
                case .failed(let error): once.run { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return (listener, port)
    }

    private func connect(_ port: NWEndpoint.Port) async throws -> PeerConnection {
        let peer = PeerConnection(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        try await peer.start()
        return peer
    }

    @Test("handshake, request/reply and a resumed file transfer")
    func endToEnd() async throws {
        let key = SymmetricKey(size: .bits256)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("vl-src-\(UUID()).bin")
        let payload = Data((0..<(3 * SyncService.chunkSize + 12345)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let (listener, port) = try await listen { server in
            let phone = try await server.handshakeAsResponder(hello: hello("mac")) { theirs in
                theirs.deviceID == "phone" ? key : nil
            }
            #expect(phone.deviceID == "phone")
            while true {
                let request = try await server.receive(SyncRequest.self)
                switch request {
                case .libraries:
                    try await server.send(SyncReply.libraries([SyncLibrary(id: UUID(), name: "Test", available: true,
                                                                           isCurrent: true, isExternal: false, itemCount: 1)]))
                case .download(_, _, let offset):
                    try await server.send(SyncReply.fileHeader(size: Int64(payload.count)))
                    try await server.sendFile(source, from: offset)
                default:
                    try await server.send(SyncReply.ok)
                }
            }
        }
        defer { listener.cancel() }

        let client = try await connect(port)
        let mac = try await client.handshakeAsInitiator(hello: hello("phone"), key: key)
        #expect(mac.deviceID == "mac")

        try await client.send(SyncRequest.libraries)
        guard case .libraries(let libraries) = try await client.receive(SyncReply.self) else {
            Issue.record("expected libraries"); return
        }
        #expect(libraries.first?.name == "Test")

        // Pretend the first 1.5 chunks arrived before an interruption.
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("vl-dst-\(UUID()).bin")
        defer { try? FileManager.default.removeItem(at: destination) }
        let resumeAt = SyncService.chunkSize * 3 / 2
        try payload.prefix(resumeAt).write(to: destination)
        try await client.send(SyncRequest.download(libraryID: UUID(), path: "a/b.mp4", offset: Int64(resumeAt)))
        guard case .fileHeader(let size) = try await client.receive(SyncReply.self) else {
            Issue.record("expected header"); return
        }
        try await client.receiveFile(into: destination, from: Int64(resumeAt), limit: size)
        #expect(try Data(contentsOf: destination) == payload)

        // The connection is still in step after the transfer.
        try await client.send(SyncRequest.pair)
        guard case .ok = try await client.receive(SyncReply.self) else { Issue.record("expected ok"); return }
        await client.close()
    }

    @Test("a phone with the wrong key gets nothing")
    func wrongKey() async throws {
        let (listener, port) = try await listen { server in
            _ = try await server.handshakeAsResponder(hello: hello("mac")) { _ in SymmetricKey(size: .bits256) }
            _ = try await server.receive(SyncRequest.self)
            Issue.record("server opened a request sealed with the wrong key")
        }
        defer { listener.cancel() }
        let client = try await connect(port)
        _ = try await client.handshakeAsInitiator(hello: hello("phone"), key: SymmetricKey(size: .bits256))
        try await client.send(SyncRequest.libraries)
        await #expect(throws: (any Error).self) { _ = try await client.receive(SyncReply.self) }
        await client.close()
    }

    @Test("pairing with the code the Mac shows")
    func pairingCode() async throws {
        let code = SecureChannel.makePairingCode()
        let deviceKey = Data(repeating: 7, count: 32)
        let (listener, port) = try await listen { server in
            let phone = try await server.handshakeAsResponder(hello: hello("mac")) { theirs in
                theirs.mode == .pairing ? SecureChannel.pairingKey(code: code) : nil
            }
            guard case .pair = try await server.receive(SyncRequest.self) else { return }
            try await server.send(SyncReply.paired(key: deviceKey, hostID: "mac", hostName: phone.deviceName))
        }
        defer { listener.cancel() }
        let client = try await connect(port)
        _ = try await client.handshakeAsInitiator(hello: hello("phone", .pairing),
                                                  key: SecureChannel.pairingKey(code: code.lowercased()))
        try await client.send(SyncRequest.pair)
        guard case .paired(let key, let hostID, _) = try await client.receive(SyncReply.self) else {
            Issue.record("expected paired"); return
        }
        #expect(key == deviceKey && hostID == "mac")
        await client.close()
    }
}
