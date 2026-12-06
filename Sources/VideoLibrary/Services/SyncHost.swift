import CryptoKit
import Foundation
import Network
import Observation
import SwiftUI

/// The Mac's end of iPhone sync. Advertises `_vlsync._tcp` over Bonjour
/// (peer-to-peer included, so it works without shared Wi-Fi) while a phone is
/// paired or the pairing sheet is open, and answers the phone's requests:
/// libraries, catalogs, watch progress, sync selections and file transfers.
/// Everything is merged into `LibraryStore` here, in the process that owns
/// library.json, so no file watching is needed.
@Observable
@MainActor
final class SyncHost {
    private(set) var peers: [SyncPeer] = SyncPairings.peers()
    private(set) var isListening = false
    private(set) var listenerError: String?
    /// Shown while pairing: XXXX-XXXX-XXXX-XXXX.
    private(set) var pairingCode: String?
    /// "iPhone 14 · Syncing…" per connected device ID.
    private(set) var activity: [String: String] = [:]
    /// Set when a phone just paired, so the sheet can close itself.
    private(set) var justPaired: SyncPeer?

    /// A paired phone asking for this Mac's sign-in; the Mac's user decides.
    struct SignInRequest: Identifiable {
        let id = UUID()
        let deviceName: String
        let services: [String]
        var serviceNames: String {
            services.map { $0 == "nebula" ? "Nebula" : "YouTube" }.formatted(.list(type: .and))
        }
    }
    private(set) var signInRequest: SignInRequest?
    @ObservationIgnored private var signInAnswer: CheckedContinuation<Bool, Never>?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private weak var store: LibraryStore?
    @ObservationIgnored private var failedPairingAttempts = 0
    @ObservationIgnored private var pairingTimeout: Task<Void, Never>?
    @ObservationIgnored private var usbWatcher: Task<Void, Never>?
    /// usbmuxd device IDs with an open sync connection.
    @ObservationIgnored private var usbConnected: Set<Int> = []
    /// Paired phones connected by cable right now (sync IDs).
    private(set) var usbPeers: Set<String> = []

    static let maxPairingAttempts = 10
    static let pairingWindow: Duration = .seconds(300)

    /// Files a phone may upload into a library (a video and the files beside it).
    static let uploadExtensions: Set<String> = ["mp4", "m4v", "mov", "m4a", "mp3", "jpg", "jpeg", "png", "webp", "vtt", "srt", "json"]

    var hostID: String { SyncPairings.deviceID }
    var hostName: String { Host.current().localizedName ?? "Mac" }

    func attach(_ store: LibraryStore) {
        self.store = store
        updateListening()
    }

    // MARK: Listening

    private var shouldListen: Bool { !peers.isEmpty || pairingCode != nil }

    private func updateListening() {
        if shouldListen, listener == nil { startListener() }
        if !shouldListen, let listener { listener.cancel(); self.listener = nil; isListening = false }
        if !peers.isEmpty, usbWatcher == nil { startUSBWatcher() }
        if peers.isEmpty { usbWatcher?.cancel(); usbWatcher = nil }
    }

    // MARK: USB

    /// Every few seconds, asks usbmuxd for iPhones on a cable and dials the
    /// sync port of any not yet connected. The phone only listens while
    /// VideoLibrary is open, so most attempts are simply refused.
    private func startUSBWatcher() {
        usbWatcher = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkUSB()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func checkUSB() async {
        guard let devices = try? await USBMux.devices() else { return }
        for device in devices where device.connectionType == "USB" && !usbConnected.contains(device.id) {
            guard let connection = try? await USBMux.connect(to: device, port: SyncService.usbPort) else { continue }
            usbConnected.insert(device.id)
            accept(connection, usbDevice: device.id)
        }
    }

    private func startListener() {
        do {
            let listener = try NWListener(using: PeerConnection.parameters())
            var txt = NWTXTRecord()
            txt[SyncService.txtDeviceID] = hostID
            listener.service = NWListener.Service(name: hostName, type: SyncService.bonjourType, txtRecord: txt)
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.isListening = true; self?.listenerError = nil
                    case .failed(let error):
                        self?.isListening = false
                        self?.listenerError = error.localizedDescription
                        self?.listener = nil
                    case .cancelled: self?.isListening = false
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            listenerError = error.localizedDescription
        }
    }

    // MARK: Pairing

    func beginPairing() {
        pairingCode = SecureChannel.makePairingCode()
        failedPairingAttempts = 0
        justPaired = nil
        updateListening()
        pairingTimeout?.cancel()
        pairingTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.pairingWindow)
            guard !Task.isCancelled else { return }
            self?.endPairing()
        }
    }

    func endPairing() {
        pairingCode = nil
        pairingTimeout?.cancel()
        updateListening()
    }

    /// The text in the pairing QR code: the Mac's ID and the code.
    var pairingQRText: String? {
        pairingCode.map { "videolibrary-pair:\(hostID):\($0)" }
    }

    func forget(_ peer: SyncPeer) {
        SyncPairings.forget(peer.id)
        peers = SyncPairings.peers()
        updateListening()
    }

    private func pairingFailed() {
        failedPairingAttempts += 1
        if failedPairingAttempts >= Self.maxPairingAttempts {
            DebugLog.write("Too many wrong pairing codes; pairing stopped.", category: "sync")
            endPairing()
        }
    }

    // MARK: Sending a sign-in

    func answerSignInRequest(_ allow: Bool) {
        signInRequest = nil
        signInAnswer?.resume(returning: allow)
        signInAnswer = nil
    }

    /// Shows the request on the Mac and waits (up to two minutes) for an answer.
    private func askToSendSignIn(_ request: SignInRequest) async -> Bool {
        guard signInAnswer == nil else { return false }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            self?.answerSignInRequest(false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            signInAnswer = continuation
            signInRequest = request
        }
    }

    // MARK: Serving one phone

    private func accept(_ connection: NWConnection, usbDevice: Int? = nil) {
        let peer = PeerConnection(connection: connection)
        let code = pairingCode
        let hello = SecureChannel.Hello(deviceID: hostID, deviceName: hostName, platform: "macOS",
                                        mode: .paired, nonce: SecureChannel.makeNonce())
        Task {
            var remote: SecureChannel.Hello?
            do {
                try await peer.start()
                let theirs = try await peer.handshakeAsResponder(hello: hello) { theirs in
                    switch theirs.mode {
                    case .pairing: return code.map(SecureChannel.pairingKey(code:))
                    case .paired: return SyncPairings.key(for: theirs.deviceID).map { SymmetricKey(data: $0) }
                    }
                }
                remote = theirs
                if usbDevice != nil { usbPeers.insert(theirs.deviceID) }
                try await serve(peer, remote: theirs)
            } catch {
                if !(error is CancellationError) {
                    DebugLog.write("Sync connection ended: \(error.localizedDescription)", category: "sync")
                }
            }
            if let id = remote?.deviceID {
                activity[id] = nil
                if usbDevice != nil { usbPeers.remove(id) }
            }
            if let usbDevice { usbConnected.remove(usbDevice) }
            await peer.close()
        }
    }

    private func serve(_ peer: PeerConnection, remote: SecureChannel.Hello) async throws {
        if remote.mode == .pairing {
            // Opening this first request proves the phone typed the right code.
            let request: SyncRequest
            do {
                request = try await peer.receive(SyncRequest.self)
            } catch {
                pairingFailed()
                throw error
            }
            guard case .pair = request, pairingCode != nil else {
                try await peer.send(SyncReply.failure(SyncFailure(code: .notPaired, message: "Pairing isn't open on the Mac.")))
                return
            }
            let key = SecureChannel.makeDeviceKey().withUnsafeBytes { Data($0) }
            let newPeer = SyncPeer(id: remote.deviceID, name: remote.deviceName, platform: remote.platform,
                                   pairedAt: Date(), lastSeen: Date())
            guard SyncPairings.add(newPeer, key: key) else {
                try await peer.send(SyncReply.failure(SyncFailure(code: .other, message: "The Mac couldn't save the pairing securely.")))
                return
            }
            try await peer.send(SyncReply.paired(key: key, hostID: hostID, hostName: hostName))
            peers = SyncPairings.peers()
            justPaired = newPeer
            endPairing()
            return
        }

        SyncPairings.markSeen(remote.deviceID)
        peers = SyncPairings.peers()
        activity[remote.deviceID] = usbPeers.contains(remote.deviceID) ? "Connected by USB" : "Connected"
        while true {
            let request = try await peer.receive(SyncRequest.self)
            try await handle(request, from: remote, over: peer)
        }
    }

    private func handle(_ request: SyncRequest, from remote: SecureChannel.Hello, over peer: PeerConnection) async throws {
        guard let store else {
            try await peer.send(SyncReply.failure(SyncFailure(code: .other, message: "The library isn't ready.")))
            return
        }
        func fail(_ code: SyncFailure.Code, _ message: String) async throws {
            try await peer.send(SyncReply.failure(SyncFailure(code: code, message: message)))
        }
        func rootURL(_ libraryID: UUID) -> URL? {
            guard let library = store.syncLibrary(libraryID), library.isAvailable else { return nil }
            return library.url
        }
        let offline = "That library's drive isn't connected to the Mac."

        switch request {
        case .pair:
            try await fail(.other, "Already paired.")

        case .libraries:
            try await peer.send(SyncReply.libraries(store.syncLibraries()))

        case .catalog(let libraryID):
            guard let root = rootURL(libraryID), let items = store.syncItems(in: libraryID) else {
                return try await fail(.libraryOffline, offline)
            }
            activity[remote.deviceID] = "Syncing"
            let selection = store.syncSelection(for: remote.deviceID, in: libraryID)
            let selected = SyncMerge.selectedIDs(selection, in: items)
            let entries = items.compactMap { item -> SyncCatalogEntry? in
                guard item.status == .downloaded, let video = item.videoFilePath,
                      FileManager.default.fileExists(atPath: video),
                      let videoRelative = SyncPath.relative(video, to: root) else { return nil }
                let others = ([item.infoJSONPath, item.thumbnailPath].compactMap { $0 } + Array(item.subtitlePaths.values))
                    .filter { FileManager.default.fileExists(atPath: $0) }
                    .compactMap { SyncPath.relative($0, to: root) }
                let files = [videoRelative] + others
                let size = files.reduce(Int64(0)) { total, path in
                    let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)
                    return total + ((attributes?[.size] as? Int64) ?? 0)
                }
                return SyncCatalogEntry(ytdlpID: item.ytdlpID, title: item.title, uploader: item.uploader,
                                        duration: item.duration, uploadDate: item.uploadDate, dateAdded: item.dateAdded,
                                        progress: item.watchProgress, progressUpdatedAt: item.watchProgressUpdatedAt,
                                        files: files, totalSize: size, selected: selected.contains(item.ytdlpID))
            }
            try await peer.send(SyncReply.catalog(entries))

        case .pushProgress(let libraryID, let stamps):
            guard rootURL(libraryID) != nil else { return try await fail(.libraryOffline, offline) }
            store.applySyncedProgress(stamps, in: libraryID)
            try await peer.send(SyncReply.ok)

        case .getSelection(let libraryID):
            try await peer.send(SyncReply.selection(store.syncSelection(for: remote.deviceID, in: libraryID)))

        case .setSelection(let libraryID, let selection):
            guard rootURL(libraryID) != nil else { return try await fail(.libraryOffline, offline) }
            store.setSyncSelection(selection, for: remote.deviceID, in: libraryID)
            try await peer.send(SyncReply.selection(store.syncSelection(for: remote.deviceID, in: libraryID)))

        case .musicCatalog(let libraryID):
            let catalog = MusicSettings.syncDirectory(for: libraryID, store: store)
                .map { MusicSettings.syncCatalog(in: $0) } ?? SyncMusicCatalog()
            try await peer.send(SyncReply.music(catalog))

        case .downloadSong(let libraryID, let songID, let offset):
            guard let directory = MusicSettings.syncDirectory(for: libraryID, store: store),
                  let song = MusicLibraryFile.read(from: directory).tracks.first(where: { $0.id == songID }),
                  MusicScanner.isAudioFile(song.url),
                  let size = (try? FileManager.default.attributesOfItem(atPath: song.path)[.size]) as? Int64 else {
                return try await fail(.notFound, "That song isn't on the Mac any more.")
            }
            activity[remote.deviceID] = "Sending music"
            try await peer.send(SyncReply.fileHeader(size: size))
            try await peer.sendFile(song.url, from: min(max(0, offset), size))

        case .download(let libraryID, let path, let offset):
            guard let root = rootURL(libraryID) else { return try await fail(.libraryOffline, offline) }
            guard let file = SyncPath.resolve(path, in: root),
                  let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? Int64 else {
                return try await fail(.notFound, "That file isn't in the library.")
            }
            activity[remote.deviceID] = "Sending videos"
            try await peer.send(SyncReply.fileHeader(size: size))
            try await peer.sendFile(file, from: min(max(0, offset), size))

        case .upload(let libraryID, let path, let size, _):
            guard let root = rootURL(libraryID) else { return try await fail(.libraryOffline, offline) }
            guard let destination = SyncPath.resolve(path, in: root),
                  Self.uploadExtensions.contains(destination.pathExtension.lowercased()), size >= 0 else {
                return try await fail(.badPath, "That file can't be added to the library.")
            }
            activity[remote.deviceID] = "Receiving videos"
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Hidden while it arrives, so the library's disk scan ignores it.
            let partial = folder.appendingPathComponent(".\(destination.lastPathComponent).vlsync-part")
            let have = ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size]) as? Int64) ?? 0
            let offset = min(have, size)
            try await peer.send(SyncReply.uploadReady(offset: offset))
            try await peer.receiveFile(into: partial, from: offset, limit: size)
            let received = ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size]) as? Int64) ?? -1
            guard received == size else {
                return try await fail(.other, "The file didn't arrive completely.")
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partial, to: destination)
            try await peer.send(SyncReply.ok)

        case .suggestions(let feed, let query, let limit):
            activity[remote.deviceID] = "Loading suggestions"
            defer { activity[remote.deviceID] = "Connected" }
            do {
                let limit = min(max(limit, 1), 100)
                let videos: [SuggestedVideo]
                if let query, !query.isEmpty {
                    videos = try await YouTubeFeedService.search(query, limit: limit)
                } else {
                    videos = try await YouTubeFeedService.fetchFeed(YouTubeFeedKind(rawValue: feed) ?? .subscriptions, limit: limit)
                }
                DebugLog.write("Sent \(videos.count) suggestions (\(query == nil ? feed : "search")) to a paired iPhone.", category: "sync")
                try await peer.send(SyncReply.suggestions(videos))
            } catch {
                return try await fail(.other, error.localizedDescription)
            }

        case .signIn(let services):
            let known = services.filter { !CookieCache.sites(forService: $0).isEmpty }
            guard !known.isEmpty else { return try await fail(.other, "Nothing to send.") }
            activity[remote.deviceID] = "Waiting for you to allow sign-in"
            let allowed = await askToSendSignIn(SignInRequest(deviceName: remote.deviceName, services: known))
            activity[remote.deviceID] = "Connected"
            guard allowed else { return try await fail(.declined, "The sign-in wasn't sent. Allow it on the Mac when asked.") }
            let sites = known.reduce(into: Set<String>()) { $0.formUnion(CookieCache.sites(forService: $1)) }
            let text = CookieCache.exportText(sites: sites) ?? ""
            DebugLog.write("Sent saved sign-in (\(known.joined(separator: ", "))) to a paired iPhone.", category: "sync")
            try await peer.send(SyncReply.signIn(netscapeText: text, services: known))

        case .addToLibrary(let libraryID, let infoJSONPath, let progress):
            guard let root = rootURL(libraryID) else { return try await fail(.libraryOffline, offline) }
            guard let info = SyncPath.resolve(infoJSONPath, in: root), info.lastPathComponent.hasSuffix(".info.json") else {
                return try await fail(.badPath, "That isn't a video's info file.")
            }
            if store.addSyncedVideo(infoJSON: info, root: root, progress: progress, in: libraryID) {
                try await peer.send(SyncReply.ok)
            } else {
                try await fail(.notFound, "The video's files weren't all received.")
            }
        }
    }
}

/// The Mac's "Send your sign-in to <iPhone>?" question.
struct SignInRequestAlert: ViewModifier {
    let host: SyncHost

    func body(content: Content) -> some View {
        content.alert(
            "Send your \(host.signInRequest?.serviceNames ?? "YouTube") sign-in to “\(host.signInRequest?.deviceName ?? "iPhone")”?",
            isPresented: Binding(get: { host.signInRequest != nil }, set: { if !$0 && host.signInRequest != nil { host.answerSignInRequest(false) } })
        ) {
            Button("Don't Send", role: .cancel) { host.answerSignInRequest(false) }
            Button("Send Sign-In") { host.answerSignInRequest(true) }
        } message: {
            Text("The iPhone will be signed in with the same account, so it can download videos that need a sign-in. It's sent encrypted to this paired iPhone only.")
        }
    }
}
