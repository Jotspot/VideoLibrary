import CryptoKit
import Foundation

/// The encryption for Mac ↔ iPhone sync. Both sides hold the same 256-bit key
/// (made at pairing, kept in `SecretVault`), or, while pairing, a key derived
/// from the code the Mac shows.
///
/// Handshake (plaintext): each side sends a `Hello` with a fresh 32-byte
/// nonce. Both derive one ChaCha20-Poly1305 key per direction with HKDF over
/// the shared key, both nonces and a hash of both hellos. Every later frame is
/// sealed with a counter nonce, so frames can't be replayed, reordered or
/// moved between sessions, and the first frame each side opens proves the
/// other knows the key.
struct SecureChannel: Sendable {
    struct Hello: Codable, Sendable, Equatable {
        enum Mode: String, Codable, Sendable { case paired, pairing }
        var version = 1
        var deviceID: String
        var deviceName: String
        var platform: String
        var mode: Mode
        var nonce: Data
    }

    enum Failure: Error, Equatable {
        case badFrame
        case authenticationFailed
    }

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    /// - Parameter isInitiator: true on the side that connected (the iPhone).
    init(sharedKey: SymmetricKey, initiatorHello: Data, responderHello: Data, isInitiator: Bool) {
        var transcript = SHA256()
        transcript.update(data: initiatorHello)
        transcript.update(data: responderHello)
        let salt = Data(transcript.finalize())
        let material = HKDF<SHA256>.deriveKey(inputKeyMaterial: sharedKey, salt: salt,
                                              info: Data("vlsync session v1".utf8), outputByteCount: 64)
        let bytes = material.withUnsafeBytes { Data($0) }
        let toResponder = SymmetricKey(data: bytes.prefix(32))
        let toInitiator = SymmetricKey(data: bytes.suffix(32))
        sendKey = isInitiator ? toResponder : toInitiator
        receiveKey = isInitiator ? toInitiator : toResponder
    }

    mutating func seal(_ plaintext: Data) throws -> Data {
        let nonce = try Self.nonce(sendCounter)
        sendCounter += 1
        return try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce).combined
    }

    mutating func open(_ frame: Data) throws -> Data {
        // combined = 12-byte nonce + ciphertext + 16-byte tag
        guard frame.count >= 28 else { throw Failure.badFrame }
        let expected = try Self.nonce(receiveCounter)
        guard frame.prefix(12) == expected.withUnsafeBytes({ Data($0) }) else {
            throw Failure.authenticationFailed
        }
        do {
            let box = try ChaChaPoly.SealedBox(combined: frame)
            let plaintext = try ChaChaPoly.open(box, using: receiveKey)
            receiveCounter += 1
            return plaintext
        } catch {
            throw Failure.authenticationFailed
        }
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    static func makeNonce() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: Pairing codes

    /// Letters and digits that can't be confused when read off a screen (no 0/O, 1/I/L).
    static let codeAlphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    /// 16 characters ≈ 78 bits: too many to guess even offline from a recorded
    /// handshake, unlike a 6-digit code. Shown as XXXX-XXXX-XXXX-XXXX.
    static func makePairingCode() -> String {
        var generator = SystemRandomNumberGenerator()
        let characters = (0..<16).map { _ in codeAlphabet.randomElement(using: &generator)! }
        return stride(from: 0, to: 16, by: 4).map { String(characters[$0..<$0 + 4]) }.joined(separator: "-")
    }

    /// Uppercases and drops spaces and dashes, so "abcd efgh…" matches "ABCD-EFGH-…".
    static func normalizeCode(_ code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    static func pairingKey(code: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(normalizeCode(code).utf8)),
                               salt: Data("vlsync pairing v1".utf8),
                               info: Data(), outputByteCount: 32)
    }

    static func makeDeviceKey() -> SymmetricKey { SymmetricKey(size: .bits256) }
}
