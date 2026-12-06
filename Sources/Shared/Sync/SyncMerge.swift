import Foundation

/// What a Mac library keeps on one paired phone. Edited on either device and
/// stored on the Mac in `{library}/.VideoLibrary/sync/<deviceID>.json`, so it
/// travels with the library's drive. The newer `updatedAt` wins.
struct SyncSelection: Codable, Sendable, Equatable {
    /// Videos sent one by one (yt-dlp ids): "Send to iPhone" on the Mac.
    var videoIDs: Set<String> = []
    /// Videos taken off even though a channel or rule would include them.
    var excludedVideoIDs: Set<String> = []
    /// Whole channels (uploader names).
    var channels: Set<String> = []
    /// For chosen channels: only each channel's newest N videos (0 = all).
    var channelLimit = 0
    /// The newest N unwatched videos (0 = off).
    var newestUnwatched = 0
    /// Everything added in the last N days (0 = off).
    var recentDays = 0
    /// Videos started but not finished.
    var continueWatching = false
    /// Channels and rules leave out videos watched to the end (so they leave
    /// the phone once finished). Videos sent one by one stay.
    var skipWatched = false
    /// Keep the rules' videos under this size, newest first (0 = no limit).
    /// Videos sent one by one always count first.
    var maxBytes: Int64 = 0
    var updatedAt: Date = .distantPast

    init() {}

    var isEmpty: Bool {
        videoIDs.isEmpty && channels.isEmpty && newestUnwatched == 0 && recentDays == 0 && !continueWatching
    }

    private enum CodingKeys: String, CodingKey {
        case videoIDs, excludedVideoIDs, channels, channelLimit, newestUnwatched, recentDays
        case continueWatching, skipWatched, maxBytes, updatedAt
    }

    /// Older versions wrote only some of the fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        videoIDs = try c.decodeIfPresent(Set<String>.self, forKey: .videoIDs) ?? []
        excludedVideoIDs = try c.decodeIfPresent(Set<String>.self, forKey: .excludedVideoIDs) ?? []
        channels = try c.decodeIfPresent(Set<String>.self, forKey: .channels) ?? []
        channelLimit = try c.decodeIfPresent(Int.self, forKey: .channelLimit) ?? 0
        newestUnwatched = try c.decodeIfPresent(Int.self, forKey: .newestUnwatched) ?? 0
        recentDays = try c.decodeIfPresent(Int.self, forKey: .recentDays) ?? 0
        continueWatching = try c.decodeIfPresent(Bool.self, forKey: .continueWatching) ?? false
        skipWatched = try c.decodeIfPresent(Bool.self, forKey: .skipWatched) ?? false
        maxBytes = try c.decodeIfPresent(Int64.self, forKey: .maxBytes) ?? 0
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    }
}

enum SyncMerge {
    /// Picks the newer of two watch positions for the same video. A position
    /// with a timestamp beats one without (older app versions never set it);
    /// with neither, the further position wins.
    static func newer(local: ProgressStamp, remote: ProgressStamp) -> ProgressStamp {
        switch (local.updatedAt, remote.updatedAt) {
        case let (l?, r?): return r > l ? remote : local
        case (nil, _?): return remote
        case (_?, nil): return local
        case (nil, nil): return remote.seconds > local.seconds ? remote : local
        }
    }

    /// For each video on both sides: which side has to change.
    /// Returns (stamps the remote should take, stamps this side should take).
    static func reconcile(local: [ProgressStamp], remote: [ProgressStamp])
        -> (sendToRemote: [ProgressStamp], applyLocally: [ProgressStamp]) {
        let remoteByID = Dictionary(remote.map { ($0.ytdlpID, $0) }, uniquingKeysWith: { a, _ in a })
        var send: [ProgressStamp] = []
        var apply: [ProgressStamp] = []
        for mine in local {
            guard let theirs = remoteByID[mine.ytdlpID] else { continue }
            guard abs(mine.seconds - theirs.seconds) >= 1 || mine.updatedAt != theirs.updatedAt else { continue }
            let winner = newer(local: mine, remote: theirs)
            if winner == mine {
                if abs(mine.seconds - theirs.seconds) >= 1 { send.append(mine) }
            } else if abs(mine.seconds - theirs.seconds) >= 1 {
                apply.append(theirs)
            }
        }
        return (send, apply)
    }

    /// The last change wins.
    static func merge(_ a: SyncSelection, _ b: SyncSelection) -> SyncSelection {
        b.updatedAt > a.updatedAt ? b : a
    }

    /// The yt-dlp ids a selection puts on the phone, from a library's items.
    static func selectedIDs(_ selection: SyncSelection, in items: [VideoItem], now: Date = Date()) -> Set<String> {
        let downloaded = items.filter { $0.status == .downloaded && $0.videoFilePath != nil }
        let watched: (VideoItem) -> Bool = { $0.watchProgressFraction >= 0.9 }
        let candidates = selection.skipWatched ? downloaded.filter { !watched($0) } : downloaded
        let newestFirst = candidates.sorted { $0.dateAdded > $1.dateAdded }

        var ruled = Set<String>()
        if !selection.channels.isEmpty {
            var perChannel: [String: Int] = [:]
            for item in newestFirst where selection.channels.contains(item.uploader) {
                let count = perChannel[item.uploader, default: 0]
                guard selection.channelLimit == 0 || count < selection.channelLimit else { continue }
                perChannel[item.uploader] = count + 1
                ruled.insert(item.ytdlpID)
            }
        }
        if selection.newestUnwatched > 0 {
            ruled.formUnion(newestFirst.filter { !watched($0) }.prefix(selection.newestUnwatched).map(\.ytdlpID))
        }
        if selection.recentDays > 0 {
            let cutoff = now.addingTimeInterval(-Double(selection.recentDays) * 86_400)
            ruled.formUnion(newestFirst.filter { $0.dateAdded >= cutoff }.map(\.ytdlpID))
        }
        if selection.continueWatching {
            ruled.formUnion(downloaded.filter { $0.watchProgress > 5 && !watched($0) }.map(\.ytdlpID))
        }
        ruled.subtract(selection.excludedVideoIDs)
        var ids = selection.videoIDs.subtracting(selection.excludedVideoIDs)

        guard selection.maxBytes > 0 else { return ids.union(ruled) }
        let byID = Dictionary(downloaded.map { ($0.ytdlpID, $0) }, uniquingKeysWith: { a, _ in a })
        let size: (VideoItem) -> Int64 = { item in
            item.videoFileSize ?? item.videoFilePath.flatMap {
                (try? FileManager.default.attributesOfItem(atPath: $0)[.size]) as? Int64
            } ?? 0
        }
        var used = ids.compactMap { byID[$0] }.reduce(Int64(0)) { $0 + size($1) }
        // In progress first, then newest.
        let ordered = downloaded.filter { ruled.contains($0.ytdlpID) && !ids.contains($0.ytdlpID) }
            .sorted { a, b in
                let ai = a.watchProgress > 5, bi = b.watchProgress > 5
                return ai != bi ? ai : a.dateAdded > b.dateAdded
            }
        for item in ordered {
            guard used + size(item) <= selection.maxBytes else { continue }
            used += size(item)
            ids.insert(item.ytdlpID)
        }
        return ids
    }
}

/// Paired devices: names and IDs in a plain JSON file, keys in `SecretVault`.
struct SyncPeer: Codable, Sendable, Identifiable, Equatable {
    var id: String
    var name: String
    var platform: String
    var pairedAt: Date
    var lastSeen: Date?
}

enum SyncPairings {
    /// This device's sync ID (not secret; generated once).
    static var deviceID: String {
        let key = "syncDeviceID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: key)
        return made
    }

    private static var peersURL: URL {
        SecureStore.directory.deletingLastPathComponent().appendingPathComponent("sync-peers.json")
    }

    static func peers() -> [SyncPeer] {
        guard let data = try? Data(contentsOf: peersURL) else { return [] }
        return (try? JSONDecoder().decode([SyncPeer].self, from: data)) ?? []
    }

    static func savePeers(_ peers: [SyncPeer]) {
        try? FileManager.default.createDirectory(at: peersURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(peers) { try? data.write(to: peersURL, options: .atomic) }
    }

    static func key(for peerID: String) -> Data? {
        guard let text = SecretVault.value(.syncPairings),
              let keys = try? JSONDecoder().decode([String: Data].self, from: Data(text.utf8)) else { return nil }
        return keys[peerID]
    }

    /// Stores the key, then the peer. Returns false if the key couldn't be saved encrypted.
    @discardableResult
    static func add(_ peer: SyncPeer, key: Data) -> Bool {
        var keys = (SecretVault.value(.syncPairings))
            .flatMap { try? JSONDecoder().decode([String: Data].self, from: Data($0.utf8)) } ?? [:]
        keys[peer.id] = key
        guard let json = try? JSONEncoder().encode(keys),
              SecretVault.set(String(decoding: json, as: UTF8.self), for: .syncPairings) else { return false }
        var all = peers().filter { $0.id != peer.id }
        all.append(peer)
        savePeers(all)
        return true
    }

    static func forget(_ peerID: String) {
        var keys = (SecretVault.value(.syncPairings))
            .flatMap { try? JSONDecoder().decode([String: Data].self, from: Data($0.utf8)) } ?? [:]
        keys[peerID] = nil
        if let json = try? JSONEncoder().encode(keys) {
            SecretVault.set(keys.isEmpty ? nil : String(decoding: json, as: UTF8.self), for: .syncPairings)
        }
        savePeers(peers().filter { $0.id != peerID })
    }

    static func markSeen(_ peerID: String) {
        var all = peers()
        guard let index = all.firstIndex(where: { $0.id == peerID }) else { return }
        all[index].lastSeen = Date()
        savePeers(all)
    }
}
