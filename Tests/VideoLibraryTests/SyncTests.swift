import CryptoKit
import Foundation
import Testing
@testable import VideoLibrary

@Suite("SecureChannel")
struct SecureChannelTests {
    private func pair(key: SymmetricKey = SymmetricKey(size: .bits256),
                      otherKey: SymmetricKey? = nil) -> (SecureChannel, SecureChannel) {
        let a = Data("hello-a".utf8), b = Data("hello-b".utf8)
        return (SecureChannel(sharedKey: key, initiatorHello: a, responderHello: b, isInitiator: true),
                SecureChannel(sharedKey: otherKey ?? key, initiatorHello: a, responderHello: b, isInitiator: false))
    }

    @Test("both directions round-trip")
    func roundTrip() throws {
        var (phone, mac) = pair()
        let sealed = try phone.seal(Data("progress".utf8))
        #expect(try mac.open(sealed) == Data("progress".utf8))
        let reply = try mac.seal(Data("ok".utf8))
        #expect(try phone.open(reply) == Data("ok".utf8))
    }

    @Test("a different key is refused")
    func wrongKey() throws {
        var (phone, mac) = pair(otherKey: SymmetricKey(size: .bits256))
        let sealed = try phone.seal(Data("hi".utf8))
        #expect(throws: SecureChannel.Failure.authenticationFailed) { try mac.open(sealed) }
    }

    @Test("replayed, reordered and tampered frames are refused")
    func replay() throws {
        var (phone, mac) = pair()
        let first = try phone.seal(Data("1".utf8))
        let second = try phone.seal(Data("2".utf8))
        #expect(throws: SecureChannel.Failure.authenticationFailed) { try mac.open(second) }
        _ = try mac.open(first)
        #expect(throws: SecureChannel.Failure.authenticationFailed) { try mac.open(first) }
        var tampered = second
        tampered[tampered.count - 1] ^= 1
        #expect(throws: SecureChannel.Failure.authenticationFailed) { try mac.open(tampered) }
    }

    @Test("a frame can't be sent back to its sender")
    func reflection() throws {
        var (phone, _) = pair()
        let sealed = try phone.seal(Data("x".utf8))
        #expect(throws: SecureChannel.Failure.authenticationFailed) { try phone.open(sealed) }
    }

    @Test("pairing codes are long, readable and typed loosely")
    func codes() {
        let code = SecureChannel.makePairingCode()
        #expect(code.count == 19)
        #expect(code.filter { $0 != "-" }.allSatisfy { SecureChannel.codeAlphabet.contains($0) })
        let typed = code.lowercased().replacingOccurrences(of: "-", with: " ")
        let a = SecureChannel.pairingKey(code: code).withUnsafeBytes { Data($0) }
        let b = SecureChannel.pairingKey(code: typed).withUnsafeBytes { Data($0) }
        #expect(a == b)
    }
}

@Suite("SyncMerge")
struct SyncMergeTests {
    private let old = Date(timeIntervalSinceReferenceDate: 1_000)
    private let new = Date(timeIntervalSinceReferenceDate: 2_000)

    @Test("the newer position wins either way")
    func newerWins() {
        let local = [ProgressStamp(ytdlpID: "a", seconds: 50, updatedAt: new),
                     ProgressStamp(ytdlpID: "b", seconds: 10, updatedAt: old),
                     ProgressStamp(ytdlpID: "only-here", seconds: 5, updatedAt: new)]
        let remote = [ProgressStamp(ytdlpID: "a", seconds: 300, updatedAt: old),
                      ProgressStamp(ytdlpID: "b", seconds: 90, updatedAt: new)]
        let result = SyncMerge.reconcile(local: local, remote: remote)
        #expect(result.sendToRemote.map(\.ytdlpID) == ["a"])
        #expect(result.applyLocally.map(\.ytdlpID) == ["b"])
        #expect(result.applyLocally.first?.seconds == 90)
    }

    @Test("a timestamp beats none; without either the further position wins")
    func missingTimestamps() {
        let stamped = ProgressStamp(ytdlpID: "a", seconds: 10, updatedAt: old)
        let unstamped = ProgressStamp(ytdlpID: "a", seconds: 500, updatedAt: nil)
        #expect(SyncMerge.newer(local: unstamped, remote: stamped) == stamped)
        let far = ProgressStamp(ytdlpID: "a", seconds: 500, updatedAt: nil)
        let near = ProgressStamp(ytdlpID: "a", seconds: 20, updatedAt: nil)
        #expect(SyncMerge.newer(local: near, remote: far) == far)
    }

    @Test("same position isn't sent back and forth")
    func noChurn() {
        let a = ProgressStamp(ytdlpID: "a", seconds: 100.2, updatedAt: old)
        let b = ProgressStamp(ytdlpID: "a", seconds: 100.0, updatedAt: new)
        let result = SyncMerge.reconcile(local: [a], remote: [b])
        #expect(result.sendToRemote.isEmpty && result.applyLocally.isEmpty)
    }

    @Test("selection: videos, channels, newest unwatched, recent, exclusions")
    func selection() {
        func item(_ id: String, _ uploader: String, daysAgo: Double, watched: Bool = false) -> VideoItem {
            var item = VideoItem(ytdlpID: id, title: id, uploader: uploader, uploaderID: uploader,
                                 uploadDate: nil, duration: 100, description: "", tags: [],
                                 viewCount: nil, likeCount: nil, status: .downloaded)
            item.videoFilePath = "/lib/\(id).mp4"
            item.dateAdded = Date(timeIntervalSinceReferenceDate: 100_000 - daysAgo * 86_400)
            item.watchProgress = watched ? 100 : 0
            return item
        }
        let items = [item("v1", "A", daysAgo: 30), item("v2", "B", daysAgo: 20),
                     item("v3", "C", daysAgo: 2, watched: true), item("v4", "C", daysAgo: 1),
                     item("v5", "D", daysAgo: 40)]
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        var selection = SyncSelection()
        selection.videoIDs = ["v5"]
        selection.channels = ["A"]
        #expect(SyncMerge.selectedIDs(selection, in: items, now: now) == ["v1", "v5"])
        selection.newestUnwatched = 1
        #expect(SyncMerge.selectedIDs(selection, in: items, now: now) == ["v1", "v4", "v5"])
        selection.recentDays = 3
        selection.excludedVideoIDs = ["v1"]
        #expect(SyncMerge.selectedIDs(selection, in: items, now: now) == ["v3", "v4", "v5"])

        // Watched videos leave rules (not one-by-one sends).
        selection.skipWatched = true
        #expect(SyncMerge.selectedIDs(selection, in: items, now: now) == ["v4", "v5"])

        // Newest N per channel.
        var perChannel = SyncSelection()
        perChannel.channels = ["C"]
        perChannel.channelLimit = 1
        #expect(SyncMerge.selectedIDs(perChannel, in: items, now: now) == ["v4"])

        // Continue watching picks up started, unfinished videos.
        var started = items
        started[1].watchProgress = 30
        var resume = SyncSelection()
        resume.continueWatching = true
        #expect(SyncMerge.selectedIDs(resume, in: started, now: now) == ["v2"])
    }

    @Test("storage limit keeps one-by-one sends and the newest rule videos")
    func storageLimit() {
        func item(_ id: String, daysAgo: Double, size: Int64) -> VideoItem {
            var item = VideoItem(ytdlpID: id, title: id, uploader: "A", uploaderID: "A", uploadDate: nil,
                                 duration: 100, description: "", tags: [], viewCount: nil, likeCount: nil, status: .downloaded)
            item.videoFilePath = "/lib/\(id).mp4"
            item.videoFileSize = size
            item.dateAdded = Date(timeIntervalSinceReferenceDate: 100_000 - daysAgo * 86_400)
            return item
        }
        let items = [item("old", daysAgo: 9, size: 400), item("mid", daysAgo: 5, size: 400),
                     item("new", daysAgo: 1, size: 400), item("sent", daysAgo: 20, size: 500)]
        var selection = SyncSelection()
        selection.videoIDs = ["sent"]
        selection.channels = ["A"]
        selection.maxBytes = 1_000
        #expect(SyncMerge.selectedIDs(selection, in: items) == ["sent", "new"])
    }

    @Test("selections written by older versions still decode")
    func oldSelectionDecodes() throws {
        let json = #"{"videoIDs":["a"],"excludedVideoIDs":[],"channels":["C"],"newestUnwatched":5,"recentDays":0,"updatedAt":10}"#
        let selection = try JSONDecoder().decode(SyncSelection.self, from: Data(json.utf8))
        #expect(selection.videoIDs == ["a"] && selection.newestUnwatched == 5 && !selection.skipWatched && selection.maxBytes == 0)
    }
}

@Suite("SyncPath")
struct SyncPathTests {
    let root = URL(fileURLWithPath: "/tmp/vl-root")

    @Test("keeps files inside the library")
    func inside() {
        #expect(SyncPath.resolve("Channel/Video [id].mp4", in: root)?.lastPathComponent == "Video [id].mp4")
    }

    @Test("refuses escapes, absolute paths and the app folder")
    func refused() {
        for bad in ["../etc/passwd", "a/../../b", "/etc/passwd", ".VideoLibrary/library.json",
                    "a//b", "./a", "", "a/./b"] {
            #expect(SyncPath.resolve(bad, in: root) == nil, "\(bad)")
        }
    }
}

@Suite("VideoPackage")
struct VideoPackageTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vlpkg-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a video and its files round-trip with progress")
    func roundTrip() throws {
        let source = try tempDir(), target = try tempDir()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: target) }
        let folder = source.appendingPathComponent("Chan", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("Clip [x1].mp4")
        let vtt = folder.appendingPathComponent("Clip [x1].en.vtt")
        let videoBytes = Data((0..<9_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try videoBytes.write(to: video)
        try Data("WEBVTT".utf8).write(to: vtt)

        var item = VideoItem(ytdlpID: "x1", title: "Clip", uploader: "Chan", uploaderID: "c", uploadDate: nil,
                             duration: 60, description: "", tags: [], viewCount: nil, likeCount: nil, status: .downloaded)
        item.videoFilePath = video.path
        item.subtitlePaths = ["en": vtt.path]
        item.watchProgress = 42
        item.watchProgressUpdatedAt = Date(timeIntervalSinceReferenceDate: 5)

        let package = source.appendingPathComponent("clip.vlvideo")
        try VideoPackage.write(item, root: source, to: package)
        let unpacked = try VideoPackage.unpack(package, into: target)

        #expect(unpacked.videoFilePath == target.appendingPathComponent("Chan/Clip [x1].mp4").standardizedFileURL.resolvingSymlinksInPath().path
                || unpacked.videoFilePath?.hasSuffix("Chan/Clip [x1].mp4") == true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: unpacked.videoFilePath!)) == videoBytes)
        #expect(unpacked.subtitlePaths["en"].map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? nil } == "WEBVTT")
        #expect(unpacked.watchProgress == 42 && unpacked.watchProgressUpdatedAt == item.watchProgressUpdatedAt)
    }

    @Test("refuses a package that would write outside the library")
    func refusesEscapes() throws {
        let target = try tempDir()
        defer { try? FileManager.default.removeItem(at: target) }
        var item = VideoItem(ytdlpID: "x", title: "x", uploader: "x", uploaderID: "x", uploadDate: nil,
                             duration: 1, description: "", tags: [], viewCount: nil, likeCount: nil, status: .downloaded)
        item.videoFilePath = "../escape.mp4"
        let manifest = try JSONEncoder().encode(VideoPackage.Manifest(item: item, files: [.init(path: "../escape.mp4", size: 1)]))
        var data = Data("VLVIDEO1".utf8)
        var length = UInt64(manifest.count).bigEndian
        data.append(Data(bytes: &length, count: 8))
        data.append(manifest)
        data.append(0)
        let package = target.appendingPathComponent("bad.vlvideo")
        try data.write(to: package)
        #expect(throws: (any Error).self) { try VideoPackage.unpack(package, into: target) }
        #expect(!FileManager.default.fileExists(atPath: target.deletingLastPathComponent().appendingPathComponent("escape.mp4").path))
    }
}
