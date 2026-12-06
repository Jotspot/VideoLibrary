import AVFoundation
import VideoToolbox

/// Re-encodes a video as HEVC at a bitrate we choose (Settings › Storage ›
/// Optimize Storage). Apple's HEVC export presets pick their own, higher
/// bitrates, which can make YouTube's already-lean H.264 files *bigger*, so
/// this uses AVAssetReader → AVAssetWriter with an explicit average bitrate.
/// Audio is copied unchanged. The original is replaced only after the new
/// file is complete and smaller.
enum VideoCompressor {
    enum Target: String, CaseIterable, Identifiable, Sendable {
        case same, p720, p480
        var id: String { rawValue }
        var title: String {
            switch self {
            case .same: "Original"
            case .p720: "720p"
            case .p480: "480p"
            }
        }
        var detail: String {
            switch self {
            case .same: "Keeps each video's resolution; smaller files that look about the same."
            case .p720: "Much smaller; still sharp on an iPhone."
            case .p480: "Smallest; fine for talking heads and podcasts."
            }
        }
        var maxShortSide: Int? {
            switch self {
            case .same: nil
            case .p720: 720
            case .p480: 480
            }
        }
    }

    /// What compressing one file would do.
    struct Plan: Sendable {
        let path: String
        let sourceBytes: Int64
        let estimatedBytes: Int64
        let width: Int
        let height: Int
        let videoBitrate: Int
        let frameRate: Float
        let duration: Double
        let downscaled: Bool
        var savedBytes: Int64 { max(0, sourceBytes - estimatedBytes) }
        /// Worth doing: at least 15% (and 5 MB) smaller.
        var worthIt: Bool { savedBytes >= 5_000_000 && Double(estimatedBytes) < Double(sourceBytes) * 0.85 }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static func plan(path: String, target: Target) async -> Plan? {
        let url = URL(fileURLWithPath: path)
        guard let sourceBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? nil,
              sourceBytes > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let video = try? await asset.loadTracks(withMediaType: .video).first,
              let (natural, transform, fps, rate, formats) = try? await video.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions),
              let duration = try? await asset.load(.duration).seconds, duration > 1 else { return nil }
        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        let audioRate = Double((try? await audio?.load(.estimatedDataRate)) ?? 128_000)

        let isHEVC = formats.contains { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }
        // Shown size (portrait videos are often stored rotated).
        let shown = natural.applying(transform)
        let sourceWidth = abs(shown.width), sourceHeight = abs(shown.height)
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let shortSide = min(sourceWidth, sourceHeight)
        var scale: CGFloat = 1
        if let limit = target.maxShortSide, shortSide > CGFloat(limit) + 8 { scale = CGFloat(limit) / shortSide }
        if isHEVC && scale == 1 { return nil }   // already HEVC at this size
        // Encoded (unrotated) size, even numbers.
        func even(_ value: CGFloat) -> Int { max(2, Int((value * scale / 2).rounded()) * 2) }
        let width = even(natural.width), height = even(natural.height)

        let frameRate = fps > 0 ? fps : 30
        let pixels = Double(width * height)
        // HEVC budget: ~0.035 bits per pixel per frame at 30 fps (1080p30 ≈ 2.2 Mbps,
        // 720p30 ≈ 1 Mbps); higher frame rates need less per frame.
        let fpsFactor = pow(Double(frameRate) / 30, 0.6)
        let budget = pixels * 30 * 0.035 * fpsFactor
        // Never more than ~60% of what the source spends on the same pixels.
        let sourcePixels = Double(natural.width * natural.height)
        let sourceRate = Double(rate > 0 ? rate : Float(Double(sourceBytes) * 8 / duration - audioRate))
        let fromSource = sourceRate * (isHEVC ? 0.9 : 0.6) * (pixels / max(sourcePixels, 1))
        let bitrate = Int(max(250_000, min(budget, fromSource)))
        let estimated = Int64((Double(bitrate) + audioRate) * duration / 8 * 1.02)
        return Plan(path: path, sourceBytes: sourceBytes, estimatedBytes: estimated,
                    width: width, height: height, videoBitrate: bitrate, frameRate: frameRate,
                    duration: duration, downscaled: scale < 1)
    }

    /// Writes the compressed copy to `output`. Throws on failure or cancellation
    /// (the partial output is removed; the original is never touched here).
    static func compress(_ plan: Plan, to output: URL, progress: @escaping (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        let asset = AVURLAsset(url: URL(fileURLWithPath: plan.path))
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure(errorDescription: "The file has no video")
        }
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let transform = try await videoTrack.load(.preferredTransform)

        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderTrackOutput?
        var audioHint: CMFormatDescription?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)   // passthrough
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) { reader.add(output); audioOutput = output }
            audioHint = try await audioTrack.load(.formatDescriptions).first
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: plan.videoBitrate,
                AVVideoExpectedSourceFrameRateKey: Int(plan.frameRate.rounded()),
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String
            ]
        ])
        videoInput.transform = transform
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw Failure(errorDescription: "HEVC isn't available") }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioHint)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) { writer.add(input); audioInput = input } else { audioOutput = nil }
        }

        guard reader.startReading() else { throw reader.error ?? Failure(errorDescription: "The video couldn't be read") }
        guard writer.startWriting() else { throw writer.error ?? Failure(errorDescription: "The copy couldn't be written") }
        writer.startSession(atSourceTime: .zero)

        let audioReader = audioOutput, audioWriter = audioInput
        let duration = max(plan.duration, 1)
        let report: (CMTime) -> Void = { time in
            let seconds = time.seconds
            if seconds.isFinite { progress(min(1, max(0, seconds / duration))) }
        }
        do {
            try await withTaskCancellationHandler {
                async let videoDone: Void = pump(videoOutput, into: videoInput, label: "video", onTime: report)
                async let audioDone: Void = {
                    if let audioReader, let audioWriter { await pump(audioReader, into: audioWriter, label: "audio", onTime: nil) }
                }()
                _ = await (videoDone, audioDone)
                try Task.checkCancellation()
            } onCancel: {
                reader.cancelReading()
            }
            if reader.status == .failed { throw reader.error ?? Failure(errorDescription: "Reading the video failed") }
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? Failure(errorDescription: "Writing the copy failed")
            }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    private static func pump(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, label: String,
                             onTime: ((CMTime) -> Void)?) async {
        let queue = DispatchQueue(label: "VideoCompressor.\(label)")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while input.isReadyForMoreMediaData {
                    guard let buffer = output.copyNextSampleBuffer() else {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    if !input.append(buffer) {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    onTime?(CMSampleBufferGetPresentationTimeStamp(buffer))
                }
            }
        }
    }

    /// Replaces the original with the finished copy and, when downscaled,
    /// updates the .info.json size so the resolution badge matches.
    static func replace(original path: String, with compressed: URL, plan: Plan, infoJSONPath: String?) throws -> Int64 {
        let manager = FileManager.default
        let newSize = (try manager.attributesOfItem(atPath: compressed.path)[.size] as? Int64) ?? 0
        guard newSize > 0, newSize < plan.sourceBytes else {
            try? manager.removeItem(at: compressed)
            throw Failure(errorDescription: "The compressed copy wasn't smaller, so the original was kept")
        }
        _ = try manager.replaceItemAt(URL(fileURLWithPath: path), withItemAt: compressed)
        if plan.downscaled, let infoJSONPath,
           let data = try? Data(contentsOf: URL(fileURLWithPath: infoJSONPath)),
           var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let portrait = (json["height"] as? Int ?? 0) > (json["width"] as? Int ?? 0)
            let long = max(plan.width, plan.height), short = min(plan.width, plan.height)
            json["width"] = portrait ? short : long
            json["height"] = portrait ? long : short
            json["resolution"] = "\(json["width"]!)x\(json["height"]!)"
            if let out = try? JSONSerialization.data(withJSONObject: json) {
                try? out.write(to: URL(fileURLWithPath: infoJSONPath), options: .atomic)
            }
        }
        return newSize
    }
}
