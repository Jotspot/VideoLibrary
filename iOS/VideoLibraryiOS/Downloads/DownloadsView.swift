import SwiftUI

/// Paste a link and pick a resolution (the phone's Add Video).
struct AddVideoSheet: View {
    @Environment(PhoneDownloadManager.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    // Starts from Settings › Downloads; choices here don't change the default.
    @State private var resolution = DownloadRequestOptions.defaults.downloadResolution
    @State private var quality = DownloadRequestOptions.defaults.downloadQuality
    @State private var link = ""
    @State private var allowPlaylist = false
    @State private var audioOnly = DownloadRequestOptions.defaults.audioOnly
    @State private var signIn = DownloadRequestOptions.defaults.signIn
    var onAdded: () -> Void

    init(onAdded: @escaping () -> Void = {}) {
        self.onAdded = onAdded
    }

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isValid: Bool {
        guard let url = URL(string: trimmed), let scheme = url.scheme else { return false }
        return (scheme == "http" || scheme == "https") && url.host() != nil
    }
    private var looksLikePlaylist: Bool {
        trimmed.contains("list=") || trimmed.contains("/playlist") || trimmed.contains("/@")
            || trimmed.contains("/channel/")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://www.youtube.com/watch?v=…", text: $link, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1...3)
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { link = first }
                    }
                } header: {
                    Text("Link")
                } footer: {
                    Text("YouTube, Nebula, Vimeo and most sites yt-dlp supports.")
                }
                if looksLikePlaylist {
                    Section {
                        Toggle("Download the whole playlist", isOn: $allowPlaylist)
                    } footer: {
                        Text("Off downloads only the video in the link.")
                    }
                }
                Section("Quality") {
                    Picker("Resolution", selection: Binding(
                        get: { audioOnly ? nil : Optional(resolution) },
                        set: { value in if let value { resolution = value; audioOnly = false } else { audioOnly = true } })) {
                        ForEach(DownloadResolution.allCases) { Text($0.label).tag(Optional($0)) }
                        Divider()
                        Text("Audio Only (M4A)").tag(DownloadResolution?.none)
                    }
                    if audioOnly {
                        Text("Saves the sound only, to Music › Downloaded Music.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Picker("Quality", selection: $quality) {
                            ForEach(DownloadQuality.allCases) { Text($0.label).tag($0) }
                        }
                        Text(quality.helpText).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("Sign-In", selection: $signIn) {
                        ForEach(DownloadRequestOptions.SignInChoice.allCases) { Text($0.label).tag($0) }
                    }
                    .disabled(!CookieCache.hasSavedCookies)
                } header: {
                    Text("YouTube & Nebula Sign-In")
                } footer: {
                    Text(CookieCache.hasSavedCookies
                         ? signIn.help
                         : "You're not signed in. Sign in under Settings › YouTube & Nebula Sign-In, or bring the Mac's sign-in over in Settings › Mac Sync.")
                }
            }
            .navigationTitle("Add Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Download") {
                        downloads.enqueue(url: trimmed, options: DownloadRequestOptions(
                            resolution: resolution.rawValue, quality: quality.rawValue,
                            allowPlaylist: allowPlaylist && looksLikePlaylist, audioOnly: audioOnly,
                            signIn: signIn))
                        dismiss()
                        onAdded()
                    }
                    .disabled(!isValid)
                }
            }
            .onAppear {
                // Pre-fill from the clipboard only if it holds a link (doesn't trigger the paste prompt).
                if link.isEmpty, UIPasteboard.general.hasURLs, let url = UIPasteboard.general.url {
                    link = url.absoluteString
                }
            }
        }
    }
}

struct DownloadsView: View {
    @Environment(PhoneDownloadManager.self) private var downloads
    @Environment(PhoneLibraryStore.self) private var library
    @Environment(PlayerPresenter.self) private var presenter
    @Environment(PhoneSyncService.self) private var sync
    @State private var addingVideo = false

    private var active: [PhoneDownloadTask] { downloads.tasks.filter { !$0.phase.isDone || $0.phase == .failed } }
    private var finished: [PhoneDownloadTask] { downloads.tasks.filter { $0.phase == .finished } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !CompressionQueue.shared.jobs.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Optimizing Storage", systemImage: "wand.and.sparkles").font(.headline).padding(.leading, 4)
                        CompressionStatus()
                            .padding(14)
                            .glassEffect(.regular, in: .rect(cornerRadius: 22))
                    }
                }
                if downloads.tasks.isEmpty && CompressionQueue.shared.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("No Downloads", systemImage: "arrow.down.circle")
                    } description: {
                        Text("Paste a video link, or share one to VideoLibrary from Safari or the YouTube app.")
                    } actions: {
                        Button("Add Video") { addingVideo = true }.buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 60)
                } else if !downloads.tasks.isEmpty {
                    panel
                    if !finished.isEmpty { finishedSection }
                }
            }
            .padding()
        }
        .navigationTitle("Downloads")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { addingVideo = true } label: { Label("Add Video", systemImage: "plus") }
            }
            if downloads.tasks.contains(where: { $0.phase.isDone }) {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear") { downloads.clearFinished() }
                }
            }
            if downloads.canPauseAll {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { downloads.pauseAll() } label: { Label("Pause All", systemImage: "pause") }
                }
            } else if downloads.canResumeAll {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { downloads.resumeAll() } label: { Label("Resume All", systemImage: "play") }
                }
            }
        }
        .sheet(isPresented: $addingVideo) { AddVideoSheet() }
    }

    /// The Mac's downloads panel: one glass card, one row per download.
    /// (No header inside: the screen title already says Downloads.)
    @ViewBuilder
    private var panel: some View {
        if !active.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(active) { task in
                    DownloadRow(task: task)
                    if task.id != active.last?.id { Divider().padding(.horizontal, 12) }
                }
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
        }
    }

    private var finishedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloaded").font(.headline).padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(finished) { task in
                    FinishedRow(task: task, item: task.itemID.flatMap(library.item(withID:)))
                    if task.id != finished.last?.id { Divider().padding(.leading, 112) }
                }
            }
            .background(.background.secondary, in: .rect(cornerRadius: 18))
        }
    }
}

/// A finished download: thumbnail, title, quality; tap to play.
private struct FinishedRow: View {
    @Environment(PhoneDownloadManager.self) private var downloads
    @Environment(PlayerPresenter.self) private var presenter
    @Environment(PhoneSyncService.self) private var sync
    let task: PhoneDownloadTask
    let item: VideoItem?

    var body: some View {
        Button {
            if let item { presenter.play(item) }
        } label: {
            HStack(spacing: 12) {
                ThumbnailView(path: item?.thumbnailPath)
                    .frame(width: 88, height: 50)
                    .clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item?.title ?? task.title ?? task.url).font(.subheadline.weight(.medium)).lineLimit(2)
                    Text([task.uploader, task.resolutionLabel, item?.formattedVideoFileSize].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let item, sync.pendingSends.contains(item.ytdlpID) {
                        Label("Waiting to send to Mac", systemImage: "desktopcomputer.and.arrow.down")
                            .font(.caption2).foregroundStyle(.tint)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let item, !sync.peers.isEmpty {
                if sync.pendingSends.contains(item.ytdlpID) {
                    Button { sync.cancelSend(item) } label: { Label("Don't Send to Mac", systemImage: "xmark.circle") }
                } else if !sync.isOnMac(item) {
                    Button { sync.send(item) } label: { Label("Send to Mac", systemImage: "desktopcomputer.and.arrow.down") }
                }
            }
            Button { downloads.remove(task) } label: { Label("Remove from List", systemImage: "xmark") }
        }
    }
}

struct DownloadRow: View {
    @Environment(PhoneDownloadManager.self) private var downloads
    let task: PhoneDownloadTask
    @State private var showDetails = false

    var body: some View {
        Group {
            if let failure = task.failure, task.phase == .failed {
                failureBody(failure)
            } else {
                progressBody
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// Laid out like the Mac's downloads panel: title, bar, status with
    /// percent + speed + cancel, then "25 MB of 53.5 MB".
    private var progressBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(task.title ?? task.url)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            // Always a filled bar (an indeterminate one draws as an empty track on iOS).
            ProgressView(value: task.phase == .downloading ? (task.fraction ?? 0) : (task.phase.isActive && task.phase != .fetchingInfo ? 1 : 0))
                .progressViewStyle(.linear)
                .tint(Color.accentColor)
                .animation(.smooth, value: task.fraction)
            HStack(spacing: 8) {
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if task.phase == .downloading || task.phase == .fetchingInfo {
                    let percent = Int((task.fraction ?? 0) * 100)
                    Text("\(percent)%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(percent)))
                        .animation(.snappy, value: percent)
                }
                if task.phase == .downloading, task.bytesPerSecond > 0 {
                    Text(Self.bytes(Int64(task.bytesPerSecond)) + "/s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: Int64(task.bytesPerSecond) / 100_000)
                }
                if task.phase == .cancelled {
                    Button { downloads.retry(task) } label: { Image(systemName: "arrow.clockwise.circle.fill").font(.title3) }
                        .buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel("Retry")
                } else if task.phase == .paused {
                    Button { downloads.resume(task) } label: { Image(systemName: "play.circle.fill").font(.title3) }
                        .buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel("Resume Download")
                } else if task.phase.isActive || task.phase == .queued {
                    Button { downloads.pause(task) } label: {
                        Image(systemName: "pause.circle.fill").font(.title3).symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.plain).foregroundStyle(.primary).accessibilityLabel("Pause Download")
                }
                Button { task.phase == .cancelled ? downloads.remove(task) : downloads.cancel(task) } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3).symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain).foregroundStyle(.primary)
                .accessibilityLabel(task.phase == .cancelled ? "Remove" : "Cancel Download")
            }
            if let line = bytesLine {
                Text(line).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
                    .animation(.snappy, value: line)
            }
        }
    }

    private var bytesLine: String? {
        switch task.phase {
        case .downloading:
            guard let total = task.bytesTotal else { return task.bytesDone > 0 ? Self.bytes(task.bytesDone) : nil }
            var line = "\(Self.bytes(task.bytesDone)) of \(Self.bytes(total))"
            if task.bytesPerSecond > 0, total > task.bytesDone {
                let left = Double(total - task.bytesDone) / task.bytesPerSecond
                line += left < 60 ? " · \(Int(left.rounded())) s left" : " · \(Int((left / 60).rounded())) min left"
            }
            return line
        case .fetchingInfo, .queued:
            return task.uploader
        default:
            return nil
        }
    }

    static func bytes(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: count)
    }

    private func failureBody(_ failure: DownloadFailure) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 3) {
                    Text(failure.title).font(.subheadline.weight(.semibold))
                    Text(task.title ?? task.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { downloads.remove(task) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            Text(failure.explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if failure.canRetry {
                    Button("Try Again", systemImage: "arrow.clockwise") { downloads.retry(task) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                Spacer()
                if !failure.details.isEmpty {
                    Button(showDetails ? "Hide Details" : "Details") { withAnimation { showDetails.toggle() } }
                        .font(.caption).buttonStyle(.plain).foregroundStyle(.tint)
                }
            }
            if showDetails {
                Text(Self.readableDetails(failure.details))
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.06), in: .rect(cornerRadius: 8))
            }
        }
    }

    /// yt-dlp's own messages (ERROR/WARNING and progress lines), without the
    /// Python traceback that follows an error.
    static func readableDetails(_ details: String) -> String {
        var lines: [Substring] = []
        var inTraceback = false
        for line in details.split(separator: "\n") {
            if line.hasPrefix("Traceback") || line.hasPrefix("During handling") { inTraceback = true; continue }
            if inTraceback {
                if line.hasPrefix(" ") || line.hasPrefix("\t") || line.contains("Error:") && !line.hasPrefix("ERROR:") { continue }
                inTraceback = false
            }
            if line.hasPrefix(" ") || line.hasPrefix("yt_dlp.utils.") { continue }
            if !lines.contains(line) { lines.append(line) }
        }
        return lines.suffix(12).joined(separator: "\n")
    }

    private var status: String {
        if let note = task.note { return note }
        switch task.phase {
        case .queued: return "Waiting…"
        case .fetchingInfo: return "Contacting \(task.sourceName)…"
        case .downloading: return task.resolutionLabel.map { "Downloading · \($0)" } ?? "Downloading"
        case .merging: return "Processing…"
        case .saving: return "Saving…"
        case .finished: return "Downloaded"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .paused: return "Paused"
        }
    }
}
