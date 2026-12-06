import CryptoKit
import Foundation
import Network
import Observation
import UIKit

/// The iPhone's end of Mac sync. Browses for paired Macs over Bonjour
/// (peer-to-peer included) and, whenever one is nearby and the app is open:
/// merges watch progress both ways, sends videos downloaded on the phone to
/// the Mac, brings over what the Mac's sync selection chooses, and removes
/// copies the selection dropped. Deletes never cross devices.
@Observable
@MainActor
final class PhoneSyncService {
    struct NearbyMac: Identifiable, Equatable {
        var id: String          // the Mac's sync ID (TXT record)
        var name: String
        var endpoint: NWEndpoint
    }

    private(set) var peers: [SyncPeer] = SyncPairings.peers()
    private(set) var nearby: [NearbyMac] = []
    private(set) var syncingMacID: String?
    /// "Sending 2 videos…", per Mac.
    private(set) var status: [String: String] = [:]
    private(set) var lastSync: [String: Date] = [:]
    private(set) var lastError: [String: String] = [:]
    private(set) var transferFraction: Double?
    /// Live details while syncing.
    private(set) var link: [String: String] = [:]
    private(set) var currentFile: String?
    private(set) var bytesPerSecond: Double = 0
    private(set) var transferBytes: (done: Int64, total: Int64) = (0, 0)
    /// "Sent 1 · Received 3 · 4 positions updated · 820 MB in 41 s"
    private(set) var lastSummary: [String: String] = [:]
    @ObservationIgnored private var meter = SpeedMeter()
    @ObservationIgnored private var counts = (sent: 0, received: 0, positions: 0, songs: 0, bytes: Int64(0))

    @ObservationIgnored private let library: PhoneLibraryStore
    /// Set by the app: where music from the Mac goes.
    @ObservationIgnored var music: PhoneMusicStore?
    @ObservationIgnored private var browser: NWBrowser?
    /// USB: the Mac reaches this port through usbmuxd while the app is open.
    @ObservationIgnored private var usbListener: NWListener?
    /// Open USB connections, per Mac. Kept open between syncs; one request at a time.
    @ObservationIgnored private var usbSessions: [String: Session] = [:]
    private(set) var usbMacs: Set<String> = []
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    private var state = SyncState.load()

    /// Off by default: keep the phone's own downloads after they're on the Mac.
    static let removeAfterUploadKey = "syncRemoveAfterUpload"
    /// Off by default: phone downloads only go to the Mac when you choose "Send to Mac".
    static let sendAutomaticallyKey = "syncSendDownloadsAutomatically"

    /// Videos waiting to be sent to the next Mac that syncs.
    var pendingSends: Set<String> { state.toSend }

    func send(_ item: VideoItem) {
        state.toSend.insert(item.ytdlpID)
        state.save()
        syncSoon(force: true)
    }

    /// True when the last sync saw this video in the Mac's library.
    func isOnMac(_ item: VideoItem) -> Bool { state.onMac.contains(item.ytdlpID) }

    func send(_ items: [VideoItem]) {
        state.toSend.formUnion(items.filter { !isOnMac($0) && !$0.ytdlpID.hasPrefix("local-") }.map(\.ytdlpID))
        state.save()
        syncSoon(force: true)
    }

    /// Whether the video came from a Mac's selection (deleting it here tells that Mac to stop sending it).
    func cameFromMac(_ item: VideoItem) -> Bool {
        state.fromMac.values.contains { $0.contains(item.ytdlpID) }
    }

    /// Deletes videos on this iPhone. Ones the Mac sent are left out of its
    /// selection at the next sync, so they don't come straight back.
    func delete(_ items: [VideoItem]) {
        for (macID, ids) in state.fromMac {
            let gone = ids.intersection(items.map(\.ytdlpID))
            guard !gone.isEmpty else { continue }
            state.fromMac[macID] = ids.subtracting(gone)
            state.toExclude[macID, default: []].formUnion(gone)
        }
        state.toSend.subtract(items.map(\.ytdlpID))
        state.save()
        library.delete(items)
    }

    func cancelSend(_ item: VideoItem) {
        state.toSend.remove(item.ytdlpID)
        state.save()
    }

    init(library: PhoneLibraryStore) {
        self.library = library
    }

    // MARK: Discovery

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: SyncService.bonjourType, domain: nil),
                                using: PeerConnection.parameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let macs = results.compactMap { result -> NearbyMac? in
                guard case .service(let name, _, _, _) = result.endpoint,
                      case .bonjour(let txt) = result.metadata,
                      let id = txt[SyncService.txtDeviceID] else { return nil }
                return NearbyMac(id: id, name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in
                self?.nearby = macs
                self?.syncSoon()
            }
        }
        browser.start(queue: .main)
        self.browser = browser
        startUSBListener()
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
        nearby = []
        usbListener?.cancel()
        usbListener = nil
        for session in usbSessions.values { Task { await session.connection.close() } }
        usbSessions = [:]
        usbMacs = []
    }

    // MARK: USB

    /// Listens on the loopback interface only: usbmuxd delivers the Mac's USB
    /// connections there, and nothing on the network can reach it. The
    /// connection is still the paired, encrypted protocol, with the phone as
    /// the initiator (it sends its hello first) even though the Mac dialled.
    private func startUSBListener() {
        guard usbListener == nil, let port = NWEndpoint.Port(rawValue: SyncService.usbPort) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.acceptUSB(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.usbListener = nil } }
        }
        listener.start(queue: .main)
        usbListener = listener
    }

    private func acceptUSB(_ raw: NWConnection) {
        let connection = PeerConnection(connection: raw)
        let hello = makeHello(mode: .paired)
        Task {
            do {
                try await connection.start()
                let theirs = try await connection.handshakeAsInitiator(hello: hello) { mac in
                    SyncPairings.key(for: mac.deviceID).map { SymmetricKey(data: $0) }
                }
                if let old = usbSessions[theirs.deviceID] { await old.connection.close() }
                usbSessions[theirs.deviceID] = Session(connection)
                usbMacs.insert(theirs.deviceID)
                link[theirs.deviceID] = "USB"
                syncSoon(force: true)
            } catch {
                await connection.close()
            }
        }
    }

    private func dropUSB(_ macID: String, _ session: Session) {
        guard usbSessions[macID] === session else { return }
        usbSessions[macID] = nil
        usbMacs.remove(macID)
        link[macID] = nil
        Task { await session.connection.close() }
    }

    var unpairedNearby: [NearbyMac] {
        nearby.filter { mac in !peers.contains { $0.id == mac.id } }
    }

    func isNearby(_ peer: SyncPeer) -> Bool { usbMacs.contains(peer.id) || nearby.contains { $0.id == peer.id } }

    /// "USB", "Wi-Fi", "Direct link"… for the Mac's row.
    func connectionLabel(_ peer: SyncPeer) -> String? {
        if usbMacs.contains(peer.id) { return "USB" }
        return nearby.contains { $0.id == peer.id } ? (link[peer.id] ?? "Nearby") : nil
    }

    // MARK: Pairing

    enum PairingError: LocalizedError {
        case macNotFound, refused(String), wrongCode
        var errorDescription: String? {
            switch self {
            case .macNotFound: "That Mac isn't nearby. Open VideoLibrary on the Mac and keep the pairing window open."
            case .refused(let message): message
            case .wrongCode: "The code didn't match. Check it on the Mac and try again."
            }
        }
    }

    /// Pairs with a nearby Mac using the code it shows (typed or from its QR code).
    func pair(with mac: NearbyMac, code: String) async throws {
        let connection = PeerConnection(connection: NWConnection(to: mac.endpoint, using: PeerConnection.parameters()))
        defer { Task { await connection.close() } }
        try await connection.start()
        let hello = makeHello(mode: .pairing)
        _ = try await connection.handshakeAsInitiator(hello: hello, key: SecureChannel.pairingKey(code: code))
        try await connection.send(SyncRequest.pair)
        let reply: SyncReply
        do {
            reply = try await connection.receive(SyncReply.self)
        } catch {
            // The Mac drops the connection when it can't open our request: a wrong code.
            throw PairingError.wrongCode
        }
        switch reply {
        case .paired(let key, let hostID, let hostName):
            let peer = SyncPeer(id: hostID, name: hostName, platform: "macOS", pairedAt: Date(), lastSeen: Date())
            guard SyncPairings.add(peer, key: key) else {
                throw PairingError.refused("The iPhone couldn't save the pairing securely.")
            }
            peers = SyncPairings.peers()
            syncSoon(force: true)
        case .failure(let failure):
            throw PairingError.refused(failure.message)
        default:
            throw PairingError.refused("The Mac sent an unexpected reply.")
        }
    }

    /// Reads `videolibrary-pair:<macID>:<code>` from the Mac's QR code.
    func pairFromQR(_ text: String) async throws {
        let parts = text.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, parts[0] == "videolibrary-pair" else { throw PairingError.wrongCode }
        guard let mac = nearby.first(where: { $0.id == parts[1] }) else { throw PairingError.macNotFound }
        try await pair(with: mac, code: parts[2])
    }

    func forget(_ peer: SyncPeer) {
        SyncPairings.forget(peer.id)
        peers = SyncPairings.peers()
        state.fromMac[peer.id] = nil
        state.save()
    }

    private func makeHello(mode: SecureChannel.Hello.Mode) -> SecureChannel.Hello {
        SecureChannel.Hello(deviceID: SyncPairings.deviceID, deviceName: UIDevice.current.name,
                            platform: "iOS", mode: mode, nonce: SecureChannel.makeNonce())
    }

    // MARK: Which Mac library

    func libraryID(for macID: String) -> UUID? {
        UserDefaults.standard.string(forKey: "syncLibrary.\(macID)").flatMap(UUID.init(uuidString:))
    }

    func setLibraryID(_ id: UUID?, for macID: String) {
        UserDefaults.standard.set(id?.uuidString, forKey: "syncLibrary.\(macID)")
        syncSoon(force: true)
    }

    // MARK: Sessions

    /// One connection to a paired Mac for a block of requests.
    final class Session: @unchecked Sendable {
        let connection: PeerConnection
        /// A USB session is shared, so blocks of requests take turns.
        let turns = AsyncTurns()
        init(_ connection: PeerConnection) { self.connection = connection }

        func request(_ request: SyncRequest) async throws -> SyncReply {
            try await connection.send(request)
            let reply = try await connection.receive(SyncReply.self)
            if case .failure(let failure) = reply { throw failure }
            return reply
        }
    }

    enum SyncError: LocalizedError {
        case notNearby, notRecognized, unexpected
        var errorDescription: String? {
            switch self {
            case .notNearby: "The Mac isn't nearby, or VideoLibrary isn't open on it."
            case .notRecognized: "The Mac doesn't recognize this iPhone anymore. Forget it here and pair again."
            case .unexpected: "The Mac sent an unexpected reply."
            }
        }
    }

    func withSession<T>(_ peer: SyncPeer, _ body: (Session) async throws -> T) async throws -> T {
        if let usb = usbSessions[peer.id] {
            await usb.turns.acquire()
            defer { usb.turns.release() }
            link[peer.id] = "USB"
            do {
                return try await body(usb)
            } catch let failure as SyncFailure {
                throw failure                       // the Mac answered; the link is fine
            } catch {
                dropUSB(peer.id, usb)               // the cable or app went away; Wi-Fi next time
                throw error
            }
        }
        guard let mac = nearby.first(where: { $0.id == peer.id }) else { throw SyncError.notNearby }
        guard let key = SyncPairings.key(for: peer.id) else { throw SyncError.notRecognized }
        let connection = PeerConnection(connection: NWConnection(to: mac.endpoint, using: PeerConnection.parameters()))
        defer { Task { await connection.close() } }
        try await connection.start()
        let theirs: SecureChannel.Hello
        do {
            theirs = try await connection.handshakeAsInitiator(hello: makeHello(mode: .paired), key: SymmetricKey(data: key))
        } catch PeerConnection.Failure.closed {
            throw SyncError.notRecognized
        }
        guard theirs.deviceID == peer.id else { throw SyncError.notRecognized }
        link[peer.id] = connection.linkDescription
        do {
            return try await body(Session(connection))
        } catch PeerConnection.Failure.closed {
            throw SyncError.notRecognized
        } catch SecureChannel.Failure.authenticationFailed {
            throw SyncError.notRecognized
        }
    }

    /// The Mac's libraries and, for the chosen one, its catalog and this phone's selection.
    struct MacSnapshot {
        var libraries: [SyncLibrary]
        var library: SyncLibrary?
        var catalog: [SyncCatalogEntry]
        var music = SyncMusicCatalog()
        var selection: SyncSelection
    }

    func snapshot(of peer: SyncPeer) async throws -> MacSnapshot {
        try await withSession(peer) { session in
            guard case .libraries(let libraries) = try await session.request(.libraries) else { throw SyncError.unexpected }
            let chosen = chooseLibrary(libraries, for: peer.id)
            guard let chosen, chosen.available else {
                return MacSnapshot(libraries: libraries, library: chosen, catalog: [], selection: SyncSelection())
            }
            guard case .catalog(let catalog) = try await session.request(.catalog(libraryID: chosen.id)),
                  case .selection(let selection) = try await session.request(.getSelection(libraryID: chosen.id)) else {
                throw SyncError.unexpected
            }
            var snapshot = MacSnapshot(libraries: libraries, library: chosen, catalog: catalog, selection: selection)
            // Last, since a Mac too old to know this request ends the session.
            if case .music(let music)? = try? await session.request(.musicCatalog(libraryID: chosen.id)) {
                snapshot.music = music
            }
            return snapshot
        }
    }

    func updateSelection(_ selection: SyncSelection, on peer: SyncPeer, libraryID: UUID) async throws {
        var selection = selection
        selection.updatedAt = Date()
        _ = try await withSession(peer) { session in
            try await session.request(.setSelection(libraryID: libraryID, selection: selection))
        }
        syncSoon(force: true)
    }

    private func chooseLibrary(_ libraries: [SyncLibrary], for macID: String) -> SyncLibrary? {
        if let id = libraryID(for: macID), let match = libraries.first(where: { $0.id == id }) { return match }
        return libraries.first(where: \.isCurrent) ?? libraries.first
    }

    // MARK: Syncing

    /// Starts a sync with every nearby paired Mac, unless one ran in the last minute.
    func syncSoon(force: Bool = false) {
        guard syncTask == nil, UIApplication.shared.applicationState != .background else { return }
        let due = peers.filter { peer in
            isNearby(peer) && (force || (lastSync[peer.id].map { Date().timeIntervalSince($0) > 60 } ?? true))
        }
        guard !due.isEmpty else { return }
        syncTask = Task { [weak self] in
            for peer in due { await self?.sync(with: peer) }
            self?.syncTask = nil
        }
    }

    /// The system progress card while files move (not for quick check-ins).
    @ObservationIgnored private let continued = ContinuedWork(kind: "sync")

    private func sync(with peer: SyncPeer) async {
        continued.onExpire = { [weak self] in self?.syncTask?.cancel() }
        DebugLog.write("Sync with \(peer.name) started", category: "sync")
        syncingMacID = peer.id
        status[peer.id] = "Connecting…"
        lastError[peer.id] = nil
        let background = UIApplication.shared.beginBackgroundTask(withName: "Mac Sync")
        let started = Date()
        counts = (0, 0, 0, 0, 0)
        defer {
            UIApplication.shared.endBackgroundTask(background)
            continued.end(success: lastError[peer.id] == nil)
            syncingMacID = nil
            transferFraction = nil
            currentFile = nil
            bytesPerSecond = 0
        }
        do {
            try await withSession(peer) { session in try await self.runSync(session, peer: peer) }
            lastSummary[peer.id] = summary(seconds: Date().timeIntervalSince(started), link: link[peer.id])
            DebugLog.write("Sync with \(peer.name) finished: \(lastSummary[peer.id] ?? "")", category: "sync")
            lastSync[peer.id] = Date()
            status[peer.id] = nil
            SyncPairings.markSeen(peer.id)
            peers = SyncPairings.peers()
        } catch is CancellationError {
            status[peer.id] = nil
        } catch let failure as SyncFailure where failure.code == .libraryOffline {
            // A drive library that's unplugged: pushes wait until it's back.
            lastSync[peer.id] = Date()
            status[peer.id] = nil
            lastError[peer.id] = "The Mac library's drive isn't connected. Videos will sync once it is."
        } catch {
            status[peer.id] = nil
            lastError[peer.id] = error.localizedDescription
            DebugLog.write("Sync with \(peer.name) failed: \(error.localizedDescription)", category: "sync")
        }
    }

    private func runSync(_ session: Session, peer: SyncPeer) async throws {
        guard case .libraries(let libraries) = try await session.request(.libraries) else { throw SyncError.unexpected }
        guard let target = chooseLibrary(libraries, for: peer.id) else { return }
        guard target.available else {
            throw SyncFailure(code: .libraryOffline, message: "Drive not connected")
        }
        // Videos deleted on this iPhone leave the Mac's selection first.
        if let gone = state.toExclude[peer.id], !gone.isEmpty,
           case .selection(var selection) = try await session.request(.getSelection(libraryID: target.id)) {
            selection.videoIDs.subtract(gone)
            selection.excludedVideoIDs.formUnion(gone)
            selection.updatedAt = Date()
            _ = try await session.request(.setSelection(libraryID: target.id, selection: selection))
            state.toExclude[peer.id] = nil
            state.save()
        }
        guard case .catalog(let catalog) = try await session.request(.catalog(libraryID: target.id)) else {
            throw SyncError.unexpected
        }
        let onMac = Dictionary(catalog.map { ($0.ytdlpID, $0) }, uniquingKeysWith: { a, _ in a })
        state.onMac = Set(onMac.keys)
        var fromMac = state.fromMac[peer.id] ?? []

        // 1. Watch progress, both ways; the newer position wins.
        status[peer.id] = "Syncing watch progress…"
        let localStamps = library.items.map {
            ProgressStamp(ytdlpID: $0.ytdlpID, seconds: $0.watchProgress, updatedAt: $0.watchProgressUpdatedAt)
        }
        let remoteStamps = catalog.map { ProgressStamp(ytdlpID: $0.ytdlpID, seconds: $0.progress, updatedAt: $0.progressUpdatedAt) }
        let (send, apply) = SyncMerge.reconcile(local: localStamps, remote: remoteStamps)
        if !send.isEmpty { _ = try await session.request(.pushProgress(libraryID: target.id, stamps: send)) }
        library.applySyncedProgress(apply)
        counts.positions = send.count + apply.count

        // 2. Videos you chose to send (or every phone download, if that's
        //    turned on) go to the Mac.
        let automatic = UserDefaults.standard.bool(forKey: Self.sendAutomaticallyKey)
        for id in state.toSend where onMac[id] != nil { state.toSend.remove(id) }   // already there
        let toPush = library.items.filter { item in
            item.status == .downloaded && onMac[item.ytdlpID] == nil && !fromMac.contains(item.ytdlpID)
                && !item.ytdlpID.hasPrefix("local-") && item.infoJSONPath != nil && item.videoFilePath != nil
                && (automatic || state.toSend.contains(item.ytdlpID))
        }
        for (index, item) in toPush.enumerated() {
            status[peer.id] = "Sending \(index + 1) of \(toPush.count) to \(peer.name)…"
            try await upload(item, to: target.id, session: session)
            state.toSend.remove(item.ytdlpID)
            state.onMac.insert(item.ytdlpID)
            state.save()
            counts.sent += 1
            if UserDefaults.standard.bool(forKey: Self.removeAfterUploadKey) {
                library.delete(item)
            }
        }

        // 3. Videos the Mac's selection chooses come to the phone.
        let have = Set(library.items.filter { $0.videoFilePath.map(FileManager.default.fileExists(atPath:)) == true }.map(\.ytdlpID))
        let toPull = catalog.filter { $0.selected && !have.contains($0.ytdlpID) }
        let needed = toPull.reduce(Int64(0)) { $0 + $1.totalSize }
        if needed > 0, Self.freeSpace(at: library.root) < needed + 500_000_000 {
            lastError[peer.id] = "Not enough space on this iPhone for the videos chosen on the Mac (\(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)))."
        } else {
            for (index, entry) in toPull.enumerated() {
                status[peer.id] = "Receiving \(index + 1) of \(toPull.count) from \(peer.name)…"
                try await download(entry, from: target.id, session: session)
                fromMac.insert(entry.ytdlpID)
                counts.received += 1
                state.fromMac[peer.id] = fromMac
                state.save()
            }
        }

        // 4. Copies that came from the Mac and are no longer chosen are removed
        //    (their progress was merged in step 1). Videos deleted on the Mac stay.
        for id in fromMac {
            guard let entry = onMac[id], !entry.selected,
                  let item = library.items.first(where: { $0.ytdlpID == id }) else { continue }
            library.delete(item)
            fromMac.remove(id)
        }
        state.fromMac[peer.id] = fromMac
        state.save()

        // 5. Music: the Mac's whole collection, or the playlists chosen here.
        try await syncMusic(session, peer: peer, libraryID: target.id)
    }

    // MARK: Music

    /// What music comes from a Mac: everything (default) or chosen playlists.
    struct MusicChoice: Codable, Equatable {
        /// Off until chosen: music never syncs on its own.
        var enabled = false
        var allSongs = true
        var playlistIDs: Set<UUID> = []

        static func load(for macID: String) -> MusicChoice {
            UserDefaults.standard.data(forKey: "musicSync.\(macID)")
                .flatMap { try? JSONDecoder().decode(MusicChoice.self, from: $0) } ?? MusicChoice()
        }

        func save(for macID: String) {
            if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "musicSync.\(macID)") }
        }

        /// The songs and playlists this choice brings over.
        func pick(from catalog: SyncMusicCatalog) -> (songs: [SyncMusicCatalog.Song], playlists: [SyncMusicCatalog.Playlist]) {
            guard enabled else { return ([], []) }
            if allSongs { return (catalog.songs, catalog.playlists) }
            let playlists = catalog.playlists.filter { playlistIDs.contains($0.id) }
            let ids = Set(playlists.flatMap(\.songIDs))
            return (catalog.songs.filter { ids.contains($0.id) }, playlists)
        }
    }

    func setMusicChoice(_ choice: MusicChoice, for peer: SyncPeer) {
        choice.save(for: peer.id)
        syncSoon(force: true)
    }

    private func syncMusic(_ session: Session, peer: SyncPeer, libraryID: UUID) async throws {
        guard let music, PhonePreference.isMusicEnabled else { return }
        let choice = MusicChoice.load(for: peer.id)
        var pulled = state.songsFromMac[peer.id] ?? []
        guard choice.enabled || !pulled.isEmpty else { return }
        guard case .music(let catalog)? = try? await session.request(.musicCatalog(libraryID: libraryID)) else { return }
        let (songs, playlists) = choice.pick(from: catalog)
        let root = PhoneMusicStore.macFolder
        func destination(_ song: SyncMusicCatalog.Song) -> URL? {
            guard let url = SyncPath.resolve(song.relativePath, in: root), MusicScanner.isAudioFile(url) else { return nil }
            return url
        }

        let missing = songs.filter { song in
            destination(song).map { Self.size(of: $0.path) != song.size } ?? false
        }
        let needed = missing.reduce(Int64(0)) { $0 + $1.size }
        if needed > 0, Self.freeSpace(at: root.deletingLastPathComponent()) < needed + 500_000_000 {
            lastError[peer.id] = "Not enough space on this iPhone for the Mac's music (\(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)))."
        } else {
            for (index, song) in missing.enumerated() {
                // Turned off mid-sync: stop receiving now.
                guard MusicChoice.load(for: peer.id) == choice, PhonePreference.isMusicEnabled else {
                    DebugLog.write("Music sync stopped: the choice changed", category: "sync")
                    return
                }
                guard let url = destination(song) else { continue }
                status[peer.id] = "Receiving music \(index + 1) of \(missing.count)…"
                try await receive(.downloadSong(libraryID: libraryID, songID: song.id, offset: 0), into: url,
                                  label: song.relativePath, session: session)
                pulled.insert(song.relativePath)
                counts.songs += 1
                state.songsFromMac[peer.id] = pulled
                state.save()
            }
        }

        // Songs no longer chosen (or gone from the Mac) leave the phone.
        let wanted = Set(songs.map(\.relativePath))
        for path in pulled where !wanted.contains(path) {
            if let url = SyncPath.resolve(path, in: root) { try? FileManager.default.removeItem(at: url) }
            pulled.remove(path)
        }
        state.songsFromMac[peer.id] = pulled
        state.save()

        let pathByID = Dictionary(catalog.songs.compactMap { song in destination(song).map { (song.id, $0.path) } },
                                  uniquingKeysWith: { a, _ in a })
        let liked = Set(catalog.songs.filter(\.liked).compactMap { pathByID[$0.id] })
        await music.applyFromMac(playlists: playlists.map { ($0.id, $0.name, $0.songIDs.compactMap { pathByID[$0] }) },
                                 likedPaths: liked)
    }

    // MARK: Transfers

    /// Receives one file for `request` into `destination` (via a hidden partial file).
    private func receive(_ request: SyncRequest, into destination: URL, label: String, session: Session) async throws {
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appendingPathComponent(".\(destination.lastPathComponent).vlsync-part")
        try? FileManager.default.removeItem(at: partial)
        try await session.connection.send(request)
        let reply = try await session.connection.receive(SyncReply.self)
        if case .failure(let failure) = reply { throw failure }
        guard case .fileHeader(let size) = reply else { throw SyncError.unexpected }
        beginFile(label, total: size, done: 0)
        try await session.connection.receiveFile(into: partial, from: 0, limit: size) { received in
            Task { @MainActor in self.updateTransfer(done: received, total: size) }
        }
        counts.bytes += size
        guard Self.size(of: partial.path) == size else { throw SyncFailure(code: .other, message: "A file didn't arrive completely.") }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partial, to: destination)
        transferFraction = nil
    }

    private func upload(_ item: VideoItem, to libraryID: UUID, session: Session) async throws {
        let root = library.root
        let paths = [item.videoFilePath, item.thumbnailPath].compactMap { $0 } + Array(item.subtitlePaths.values)
            + [item.infoJSONPath].compactMap { $0 }
        let files = paths.filter { FileManager.default.fileExists(atPath: $0) }
        let total = files.reduce(Int64(0)) { $0 + Self.size(of: $1) }
        var sentBefore: Int64 = 0
        for path in files {
            guard let relative = SyncPath.relative(path, to: root) else { continue }
            let size = Self.size(of: path)
            guard case .uploadReady(let offset) = try await session.request(
                .upload(libraryID: libraryID, path: relative, size: size, offset: 0)) else { throw SyncError.unexpected }
            let base = sentBefore
            beginFile(path, total: total, done: base + offset)
            try await session.connection.sendFile(URL(fileURLWithPath: path), from: offset) { sent in
                Task { @MainActor in self.updateTransfer(done: base + sent, total: total) }
            }
            counts.bytes += size - offset
            guard case .ok = try await session.connection.receive(SyncReply.self) else { throw SyncError.unexpected }
            sentBefore += size
        }
        guard let info = item.infoJSONPath, let relativeInfo = SyncPath.relative(info, to: root) else { return }
        let stamp = ProgressStamp(ytdlpID: item.ytdlpID, seconds: item.watchProgress, updatedAt: item.watchProgressUpdatedAt)
        _ = try await session.request(.addToLibrary(libraryID: libraryID, infoJSONPath: relativeInfo, progress: stamp))
        transferFraction = nil
    }

    private func download(_ entry: SyncCatalogEntry, from libraryID: UUID, session: Session) async throws {
        let root = library.root
        var receivedBefore: Int64 = 0
        var videoPath: String?
        for path in entry.files {
            guard let destination = SyncPath.resolve(path, in: root) else { continue }
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let partial = folder.appendingPathComponent(".\(destination.lastPathComponent).vlsync-part")
            let offset = Self.size(of: partial.path)
            try await session.connection.send(SyncRequest.download(libraryID: libraryID, path: path, offset: offset))
            let reply = try await session.connection.receive(SyncReply.self)
            if case .failure(let failure) = reply { throw failure }
            guard case .fileHeader(let size) = reply else { throw SyncError.unexpected }
            let base = receivedBefore
            let total = entry.totalSize
            beginFile(path, total: total, done: base + min(offset, size))
            try await session.connection.receiveFile(into: partial, from: min(offset, size), limit: size) { received in
                Task { @MainActor in self.updateTransfer(done: base + received, total: total) }
            }
            counts.bytes += size - min(offset, size)
            guard Self.size(of: partial.path) == size else { throw SyncFailure(code: .other, message: "A file didn't arrive completely.") }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: partial, to: destination)
            receivedBefore += size
            if videoPath == nil { videoPath = destination.path }   // the video is listed first
        }
        guard let videoPath else { return }
        library.addSyncedVideo(entry: entry, videoPath: videoPath)
        transferFraction = nil
    }

    // MARK: Sign-in from the Mac

    /// Asks the Mac for its saved sign-in (the Mac's user has to allow it) and
    /// merges it into this iPhone's encrypted cookie store. Returns the services received.
    /// The Mac's YouTube feed (or a search), read by the Mac with its own
    /// sign-in. Nothing secret crosses over, and it keeps working when a
    /// copied sign-in wouldn't (YouTube ties sign-ins to where they're used).
    func suggestions(from peer: SyncPeer, feed: String, query: String? = nil, limit: Int = 40) async throws -> [SuggestedVideo] {
        let reply = try await withSession(peer) { session in
            try await session.request(.suggestions(feed: feed, query: query, limit: limit))
        }
        guard case .suggestions(let videos) = reply else { throw SyncError.unexpected }
        return videos
    }

    /// A paired Mac that can be reached right now (USB first).
    var reachableMac: SyncPeer? {
        peers.first { usbMacs.contains($0.id) } ?? peers.first(where: isNearby)
    }

    func requestSignIn(from peer: SyncPeer, services: [String]) async throws -> [String] {
        let reply = try await withSession(peer) { session in try await session.request(.signIn(services: services)) }
        guard case .signIn(let text, let sent) = reply else { throw SyncError.unexpected }
        guard text.contains("\t") else { return [] }
        let sites = sent.reduce(into: Set<String>()) { $0.formUnion(CookieCache.sites(forService: $1)) }
        try CookieCache.merge(netscapeText: text, replacingSites: sites)
        UserDefaults.standard.set(peer.name, forKey: "signInSource")
        return sent
    }

    // MARK: Thumbnails for the chooser

    /// Bumped as thumbnails arrive, so the chooser redraws.
    private(set) var thumbnailsVersion = 0

    nonisolated static func thumbnailURL(macID: String, ytdlpID: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sync-thumbnails/\(macID)", isDirectory: true)
            .appendingPathComponent(ytdlpID.replacingOccurrences(of: "/", with: "_") + ".jpg")
    }

    /// Fetches the Mac's thumbnails that aren't cached yet, newest first, over one session.
    func fetchThumbnails(for entries: [SyncCatalogEntry], peer: SyncPeer, libraryID: UUID) async {
        let images: Set<String> = ["jpg", "jpeg", "png", "webp"]
        let missing = entries.compactMap { entry -> (String, URL)? in
            let target = Self.thumbnailURL(macID: peer.id, ytdlpID: entry.ytdlpID)
            guard !FileManager.default.fileExists(atPath: target.path),
                  let path = entry.files.first(where: { images.contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) })
            else { return nil }
            return (path, target)
        }
        guard !missing.isEmpty else { return }
        try? await withSession(peer) { session in
            for (index, (path, target)) in missing.enumerated() {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let partial = target.appendingPathExtension("part")
                try await session.connection.send(SyncRequest.download(libraryID: libraryID, path: path, offset: 0))
                let reply = try await session.connection.receive(SyncReply.self)
                guard case .fileHeader(let size) = reply else { continue }
                try await session.connection.receiveFile(into: partial, from: 0, limit: size)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: partial, to: target)
                if index % 6 == 5 || index == missing.count - 1 { thumbnailsVersion += 1 }
            }
        }
        thumbnailsVersion += 1
    }

    // MARK: Progress details

    private func beginFile(_ path: String, total: Int64, done: Int64) {
        currentFile = URL(fileURLWithPath: path).lastPathComponent
        if done == 0 { meter = SpeedMeter() }
        let macName = peers.first { $0.id == syncingMacID }?.name ?? "Mac"
        if !continued.isRunning {
            continued.begin(title: "Syncing with \(macName)", subtitle: currentFile ?? "")
        }
        updateTransfer(done: done, total: total)
    }

    private func updateTransfer(done: Int64, total: Int64) {
        transferBytes = (done, total)
        transferFraction = total > 0 ? min(1, Double(done) / Double(total)) : nil
        bytesPerSecond = meter.update(bytes: done)
        let macName = peers.first { $0.id == syncingMacID }?.name ?? "Mac"
        let what = syncingMacID.flatMap { status[$0] } ?? currentFile ?? ""
        continued.update(fraction: transferFraction, title: "Syncing with \(macName)", subtitle: what)
    }

    /// Seconds left in the current transfer, from the measured speed.
    var secondsLeft: Double? {
        guard bytesPerSecond > 0, transferBytes.total > transferBytes.done else { return nil }
        return Double(transferBytes.total - transferBytes.done) / bytesPerSecond
    }

    private func summary(seconds: TimeInterval, link: String?) -> String {
        var parts: [String] = []
        if counts.sent > 0 { parts.append("Sent \(counts.sent)") }
        if counts.received > 0 { parts.append("Received \(counts.received)") }
        if counts.songs > 0 { parts.append("\(counts.songs) song\(counts.songs == 1 ? "" : "s")") }
        if counts.positions > 0 { parts.append("\(counts.positions) position\(counts.positions == 1 ? "" : "s") updated") }
        if counts.bytes > 0 {
            let size = ByteCountFormatter.string(fromByteCount: counts.bytes, countStyle: .file)
            parts.append("\(size) in \(Int(seconds.rounded())) s")
        }
        if parts.isEmpty { parts.append("Everything was up to date") }
        if let link { parts.append("via \(link)") }
        return parts.joined(separator: " · ")
    }

    // MARK: Helpers

    nonisolated static func size(of path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? Int64) ?? 0
    }

    nonisolated static func freeSpace(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? .max
    }

    /// Which videos came from each Mac (and so may be removed when it deselects them).
    private struct SyncState: Codable {
        var fromMac: [String: Set<String>] = [:]
        var toSend: Set<String> = []
        /// Videos the Mac had at the last sync (for "Send to Mac" menus).
        var onMac: Set<String> = []
        /// Videos deleted here that each Mac should stop sending.
        var toExclude: [String: Set<String>] = [:]
        /// Songs that came from each Mac (paths under Music/From Mac).
        var songsFromMac: [String: Set<String>] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            fromMac = try values.decodeIfPresent([String: Set<String>].self, forKey: .fromMac) ?? [:]
            toSend = try values.decodeIfPresent(Set<String>.self, forKey: .toSend) ?? []
            onMac = try values.decodeIfPresent(Set<String>.self, forKey: .onMac) ?? []
            toExclude = try values.decodeIfPresent([String: Set<String>].self, forKey: .toExclude) ?? [:]
            songsFromMac = try values.decodeIfPresent([String: Set<String>].self, forKey: .songsFromMac) ?? [:]
        }

        static var url: URL {
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("sync-state.json")
        }

        static func load() -> SyncState {
            guard let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(SyncState.self, from: data) else { return SyncState() }
            return state
        }

        func save() {
            if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.url, options: .atomic) }
        }
    }
}

/// Lets async blocks take turns (on the main actor) without blocking a thread.
@MainActor
final class AsyncTurns: @unchecked Sendable {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    nonisolated init() {}

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}
