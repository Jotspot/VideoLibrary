import AVFoundation

/// Merges a separate H.264 video stream and AAC audio stream into one .mp4
/// without re-encoding (the iOS stand-in for yt-dlp's ffmpeg merge).
/// The format selector only picks avc1 video + m4a audio, which AVFoundation
/// can pass through unchanged.
enum StreamMuxer {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { "Couldn't combine the video and audio: \(reason)" }
    }

    static func merge(video: URL, audio: URL, into output: URL) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)

        guard let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw Failure(reason: "the video stream has no video track")
        }
        guard let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw Failure(reason: "the audio stream has no audio track")
        }
        let videoRange = try await playableRange(of: sourceVideo, in: video)
        let audioRange = try await playableRange(of: sourceAudio, in: audio)

        let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        try videoTrack?.insertTimeRange(videoRange, of: sourceVideo, at: .zero)
        videoTrack?.preferredTransform = try await sourceVideo.load(.preferredTransform)

        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        try audioTrack?.insertTimeRange(audioRange, of: sourceAudio, at: .zero)

        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure(reason: "passthrough export isn't available")
        }
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: output, as: .mp4)
    }

    /// Audio only: copies the AAC track into an .m4a trimmed to its real
    /// length, tagged with title, artist and cover so Music shows them.
    static func audio(from source: URL, into output: URL, title: String?, artist: String?, cover: URL?) async throws {
        let asset = AVURLAsset(url: source)
        guard let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw Failure(reason: "the stream has no audio track")
        }
        let composition = AVMutableComposition()
        let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        try track?.insertTimeRange(try await playableRange(of: sourceAudio, in: source), of: sourceAudio, at: .zero)
        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure(reason: "passthrough export isn't available")
        }
        func item(_ identifier: AVMetadataIdentifier, _ value: (NSCopying & NSObjectProtocol)?) -> AVMetadataItem? {
            guard let value else { return nil }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            if identifier == .iTunesMetadataCoverArt { item.dataType = kCMMetadataBaseDataType_JPEG as String }
            return item
        }
        export.metadata = [
            item(.iTunesMetadataSongName, title as NSString?),
            item(.iTunesMetadataArtist, artist as NSString?),
            item(.iTunesMetadataCoverArt, cover.flatMap { try? Data(contentsOf: $0) } as NSData?)
        ].compactMap { $0 }
        try await export.export(to: output, as: .m4a)
    }

    /// The track's real time range. YouTube's DASH files carry the full duration in
    /// `moov` *and* again in their `moof` fragments, and AVFoundation adds the two,
    /// so a 19 s stream loads as 38 s (the merged video froze for the second half).
    /// The header's own duration is right, so trim to it, but only when the
    /// track is about twice as long: HLS fragmented files (Nebula) have a
    /// header that covers only the first segment, and trimming to that
    /// saved 6 seconds of a 1-minute video.
    static func playableRange(of track: AVAssetTrack, in file: URL) async throws -> CMTimeRange {
        let range = try await track.load(.timeRange)
        guard let header = MP4Header.duration(of: file), header.seconds > 0 else { return range }
        let ratio = range.duration.seconds / header.seconds
        guard ratio > 1.8, ratio < 2.2 else { return range }
        return CMTimeRange(start: range.start, duration: header)
    }
}

/// Reads the movie duration from an MP4's `moov/mvhd` box without loading the file.
enum MP4Header {
    static func duration(of file: URL) -> CMTime? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var offset: UInt64 = 0
        let end = (try? handle.seekToEnd()) ?? 0
        // Walk top-level boxes until moov; YouTube puts it right after ftyp.
        while offset + 8 <= end {
            guard let header = read(handle, at: offset, count: 16), header.count >= 8 else { return nil }
            var size = UInt64(be32(header, 0))
            let type = String(decoding: header[4..<8], as: UTF8.self)
            var headerSize: UInt64 = 8
            if size == 1, header.count >= 16 { size = be64(header, 8); headerSize = 16 }
            if size == 0 { size = end - offset }
            guard size >= headerSize else { return nil }
            if type == "moov" {
                let length = Int(min(size - headerSize, 4 << 20))
                guard let moov = read(handle, at: offset + headerSize, count: length) else { return nil }
                return mvhdDuration(in: moov)
            }
            offset += size
        }
        return nil
    }

    private static func mvhdDuration(in moov: Data) -> CMTime? {
        var index = 0
        while index + 8 <= moov.count {
            let size = Int(be32(moov, index))
            let type = String(decoding: moov[(moov.startIndex + index + 4)..<(moov.startIndex + index + 8)], as: UTF8.self)
            guard size >= 8 else { return nil }
            if type == "mvhd" {
                let body = index + 8
                let version = moov[moov.startIndex + body]
                let timescale: UInt32
                let duration: UInt64
                if version == 1 {
                    guard body + 32 <= moov.count else { return nil }
                    timescale = be32(moov, body + 20)
                    duration = be64(moov, body + 24)
                } else {
                    guard body + 20 <= moov.count else { return nil }
                    timescale = be32(moov, body + 12)
                    duration = UInt64(be32(moov, body + 16))
                }
                guard timescale > 0, duration > 0 else { return nil }
                return CMTime(value: CMTimeValue(duration), timescale: CMTimeScale(timescale))
            }
            index += size
        }
        return nil
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
        try? handle.seek(toOffset: offset)
        return try? handle.read(upToCount: count)
    }

    private static func be32(_ data: Data, _ index: Int) -> UInt32 {
        let start = data.startIndex + index
        return data[start..<(start + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func be64(_ data: Data, _ index: Int) -> UInt64 {
        let start = data.startIndex + index
        return data[start..<(start + 8)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// HLS downloads from yt-dlp are its segments joined end to end. With one
/// header followed by fragments AVFoundation reads them fine, but some sites
/// (Nebula) send segments it reads as only the first few seconds (the header
/// repeated in every segment, or every segment's clock starting at zero).
/// `repairIfShort` splits such a file back into its segments, each with the
/// header before it, and joins them in order with a passthrough export.
enum FragmentedFile {
    struct Box { let type: String; let offset: UInt64; let size: UInt64 }

    static func boxes(in file: URL) -> [Box] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        var offset: UInt64 = 0
        var result: [Box] = []
        while offset + 8 <= end {
            try? handle.seek(toOffset: offset)
            guard let header = try? handle.read(upToCount: 16), header.count >= 8 else { break }
            var size = header.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let type = String(decoding: header[4..<8], as: UTF8.self)
            if size == 1, header.count >= 16 { size = header[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
            if size == 0 { size = end - offset }
            guard size >= 8, offset + size <= end else { break }
            result.append(Box(type: type, offset: offset, size: size))
            offset += size
        }
        return result
    }

    /// "ftyp moov moof mdat moof mdat … (ftyp×1 moov×1 moof×10 mdat×10)" for the log.
    static func layout(of file: URL) -> String {
        let all = boxes(in: file)
        var counts: [String: Int] = [:]
        for box in all { counts[box.type, default: 0] += 1 }
        let first = all.prefix(8).map(\.type).joined(separator: " ")
        return "\(first)\(all.count > 8 ? " …" : "") (" + counts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ") + ")"
    }

    /// Returns true if the file was rebuilt.
    @discardableResult
    static func repairIfShort(_ file: URL, expected: Double?) async throws -> Bool {
        let asset = AVURLAsset(url: file)
        let loaded = (try? await asset.load(.duration))?.seconds ?? 0
        let all = boxes(in: file)
        let headers = all.filter { $0.type == "moov" }.count
        let short = (expected ?? 0) > 0 && loaded < (expected ?? 0) * 0.8
        guard short || headers > 1, all.contains(where: { $0.type == "moof" }) else { return false }
        DebugLog.write("HLS file reads as \(Int(loaded)) s of \(Int(expected ?? 0)) s; rebuilding from its segments", category: "download")

        let folder = file.deletingLastPathComponent().appendingPathComponent("segments-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        func data(_ box: Box) throws -> Data {
            try handle.seek(toOffset: box.offset)
            return try handle.read(upToCount: Int(box.size)) ?? Data()
        }

        // Each moof (+ its mdat) becomes a small file with the latest header before it.
        var header = Data()
        var headerFresh = false
        var segments: [URL] = []
        var index = 0
        while index < all.count {
            let box = all[index]
            switch box.type {
            case "ftyp":
                header = try data(box); headerFresh = true
            case "moov":
                if !headerFresh { header = Data() }
                header += try data(box); headerFresh = false
            case "moof":
                var piece = header + (try data(box))
                if index + 1 < all.count, all[index + 1].type == "mdat" {
                    piece += try data(all[index + 1]); index += 1
                }
                let url = folder.appendingPathComponent("\(segments.count).mp4")
                try piece.write(to: url)
                segments.append(url)
            default:
                break
            }
            index += 1
        }
        guard !segments.isEmpty else { return false }

        let composition = AVMutableComposition()
        var targets: [AVMediaType: AVMutableCompositionTrack] = [:]
        var cursor = CMTime.zero
        for url in segments {
            let segment = AVURLAsset(url: url)
            var length = CMTime.zero
            for track in try await segment.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
                let range = try await track.load(.timeRange)
                guard range.duration.seconds > 0 else { continue }
                let target = targets[track.mediaType] ?? {
                    let made = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)!
                    targets[track.mediaType] = made
                    return made
                }()
                try target.insertTimeRange(range, of: track, at: cursor)
                if track.mediaType == .video, cursor == .zero {
                    target.preferredTransform = try await track.load(.preferredTransform)
                }
                length = max(length, range.duration)
            }
            cursor = cursor + length
        }
        guard cursor.seconds > loaded + 1 else {
            DebugLog.write("HLS rebuild gave \(Int(cursor.seconds)) s; keeping the file as it was", category: "download")
            return false
        }
        let output = folder.appendingPathComponent("joined.mp4")
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw StreamMuxer.Failure(reason: "passthrough export isn't available")
        }
        try await export.export(to: output, as: .mp4)
        try? manager.removeItem(at: file)
        try manager.moveItem(at: output, to: file)
        DebugLog.write("HLS file rebuilt: \(segments.count) segments, \(Int(cursor.seconds)) s", category: "download")
        return true
    }
}
