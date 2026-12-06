import Foundation
import Network

/// Talks to macOS's `usbmuxd` (the service Finder uses for iPhones) to open a
/// TCP connection to a port on a connected iPhone. Used by the Mac for USB
/// sync: the iPhone app listens on `SyncService.usbPort` while it's open.
enum USBMux {
    struct Device: Sendable, Equatable {
        var id: Int
        /// "USB" or "Network" (Finder's Wi-Fi sync).
        var connectionType: String
    }

    enum Failure: Error { case badReply, refused(Int) }

    static let socketPath = "/var/run/usbmuxd"

    static func devices() async throws -> [Device] {
        let connection = try await open()
        defer { connection.cancel() }
        let reply = try await exchange(connection, ["MessageType": "ListDevices"])
        let list = reply["DeviceList"] as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard let properties = entry["Properties"] as? [String: Any],
                  let id = (properties["DeviceID"] as? Int) ?? (entry["DeviceID"] as? Int) else { return nil }
            return Device(id: id, connectionType: properties["ConnectionType"] as? String ?? "USB")
        }
    }

    /// A connection that, once this returns, is a raw tunnel to `port` on the device.
    static func connect(to device: Device, port: UInt16) async throws -> NWConnection {
        let connection = try await open()
        let reply = try await exchange(connection, [
            "MessageType": "Connect",
            "DeviceID": device.id,
            "PortNumber": Int(port.bigEndian)   // usbmuxd wants network byte order
        ])
        let number = reply["Number"] as? Int ?? -1
        guard number == 0 else {
            connection.cancel()
            throw Failure.refused(number)
        }
        return connection
    }

    // MARK: Protocol (16-byte little-endian header + XML plist)

    private static func open() async throws -> NWConnection {
        let connection = NWConnection(to: .unix(path: socketPath), using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: Failure.badReply) }
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "vlsync.usbmux"))
        }
        return connection
    }

    private static func exchange(_ connection: NWConnection, _ message: [String: Any]) async throws -> [String: Any] {
        var dict = message
        dict["ClientVersionString"] = "VideoLibrary"
        dict["ProgName"] = "VideoLibrary"
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var packet = Data()
        for value in [UInt32(16 + body.count), 1, 8, 1] {
            withUnsafeBytes(of: value.littleEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        let header = try await read(connection, count: 16)
        let length = header.prefix(4).enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
        guard length >= 16, length < 1 << 20 else { throw Failure.badReply }
        let payload = try await read(connection, count: length - 16)
        guard let reply = try PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any] else {
            throw Failure.badReply
        }
        return reply
    }

    private static func read(_ connection: NWConnection, count: Int) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let piece: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: count - buffer.count) { data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if complete { continuation.resume(throwing: Failure.badReply) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            buffer.append(piece)
        }
        return buffer
    }
}
