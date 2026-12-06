#if DEBUG
import AVKit
import SwiftUI

/// Step-0 spike screen: proves embedded Python + yt-dlp + the WebKit JS plugin
/// can resolve a YouTube video on iOS, and that a chunked download plus an
/// AVFoundation merge plays. Replaced by the real library UI in step 2.
struct EngineSpikeView: View {
    @State private var url = "https://www.youtube.com/watch?v=jNQXAC9IVRw"
    @State private var versions = "Starting Python…"
    @State private var log: [String] = []
    @State private var title: String?
    @State private var formats: [JSONValue] = []
    @State private var progress: Double = 0
    @State private var busy = false
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            List {
                Section("Engine") {
                    Text(versions).font(.caption.monospaced()).accessibilityIdentifier("versions")
                }
                Section("Video") {
                    TextField("URL", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Extract") { Task { await extract() } }.disabled(busy)
                    Button("Download and play") { Task { await downloadAndPlay() } }
                        .disabled(busy || formats.isEmpty)
                    if let title { Text(title).font(.headline).accessibilityIdentifier("title") }
                    ForEach(Array(formats.enumerated()), id: \.offset) { _, format in
                        Text(describe(format)).font(.caption.monospaced())
                    }
                    if busy || progress > 0 { ProgressView(value: progress) }
                }
                if let player {
                    Section("Player") {
                        VideoPlayer(player: player).frame(height: 220)
                    }
                }
                Section("Log") {
                    ForEach(Array(log.suffix(60).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced())
                    }
                }
            }
            .navigationTitle("Engine spike")
            .task {
                await loadVersions()
                if ProcessInfo.processInfo.arguments.contains("-autorun") { await autorun() }
            }
        }
    }

    private func describe(_ format: JSONValue) -> String {
        let id = format["format_id"]?.string ?? "?"
        let codec = format["vcodec"]?.string ?? ""
        let audio = format["acodec"]?.string ?? ""
        let height = format["height"]?.int.map { "\($0)p" } ?? ""
        return "\(id) \(height) v:\(codec) a:\(audio)"
    }

    private func append(_ line: String) {
        print("[spike] \(line)")
        Task { @MainActor in log.append(line) }
    }

    /// `-autorun`: runs every check without taps and writes Documents/spike-report.txt,
    /// so the spike can be verified from the command line (simctl) as well as by hand.
    private func autorun() async {
        await extract()
        await downloadAndPlay()
        try? await Task.sleep(for: .seconds(3))
        let playing = player.map { "rate=\($0.rate) time=\($0.currentTime().seconds) status=\($0.currentItem?.status.rawValue ?? -1)" } ?? "no player"
        let report = (["VERSIONS", versions, "TITLE", title ?? "none",
                       "FORMATS"] + formats.map(describe) + ["PLAYER", playing, "LOG"] + log)
            .joined(separator: "\n")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? report.write(to: documents.appendingPathComponent("spike-report.txt"), atomically: true, encoding: .utf8)
        print("[spike] AUTORUN DONE")
    }

    private func loadVersions() async {
        do {
            let started = Date()
            versions = try await YtDlpEngine.shared.call("versions", argument: "{}")
            versions += String(format: "\nstartup %.1fs", Date().timeIntervalSince(started))
        } catch {
            versions = "Python failed: \(error)"
        }
    }

    @State private var resolved: JSONValue?

    private func extract() async {
        busy = true
        defer { busy = false }
        title = nil
        formats = []
        let argument = (try? String(data: JSONEncoder().encode(["url": url]), encoding: .utf8)) ?? "{}"
        do {
            let started = Date()
            let output = try await YtDlpEngine.shared.call("extract", argument: argument) { event in
                if let line = event.line { append(line) }
            }
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(output.utf8))
            resolved = value
            title = (value["info"]?["title"]?.string ?? "untitled")
                + String(format: "  (%.1fs)", Date().timeIntervalSince(started))
            formats = value["formats"]?.array ?? []
        } catch {
            append("FAILED: \(error.localizedDescription)")
            if let error = error as? YtDlpEngine.PythonError { append(error.traceback) }
        }
    }

    private func downloadAndPlay() async {
        guard let resolved else { return }
        busy = true
        defer { busy = false }
        progress = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spike", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        do {
            var parts: [URL] = []
            let streams = formats
            for (index, format) in streams.enumerated() {
                guard let link = format["url"]?.string, let streamURL = URL(string: link) else { continue }
                var headers: [String: String] = [:]
                for (key, value) in format["http_headers"]?.object ?? [:] { headers[key] = value.string }
                let size = (format["filesize"]?.double ?? format["filesize_approx"]?.double).map { Int64($0) }
                let ext = format["ext"]?.string ?? "bin"
                let part = folder.appendingPathComponent("part\(index).\(ext)")
                append("GET \(format["format_id"]?.string ?? "?") (\(size.map { "\($0 / 1024) KB" } ?? "size unknown"))")
                let count = Double(streams.count)
                try await RangedDownloader().download(from: streamURL, headers: headers, to: part, expectedSize: size) { done, total in
                    guard let total, total > 0 else { return }
                    let share = (Double(index) + Double(done) / Double(total)) / count
                    Task { @MainActor in progress = share }
                }
                parts.append(part)
            }
            let output = folder.appendingPathComponent(
                ((resolved["filename"]?.string ?? "video.mp4") as NSString).lastPathComponent)
                .deletingPathExtension().appendingPathExtension("mp4")
            if parts.count == 2 {
                append("Merging with AVFoundation…")
                try await StreamMuxer.merge(video: parts[0], audio: parts[1], into: output)
            } else if let only = parts.first {
                try FileManager.default.moveItem(at: only, to: output)
            }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
            append("Saved \(output.lastPathComponent) (\(bytes / 1024) KB)")
            progress = 1
            player = AVPlayer(url: output)
            player?.play()
        } catch {
            append("FAILED: \(error.localizedDescription)")
        }
    }
}
#endif
