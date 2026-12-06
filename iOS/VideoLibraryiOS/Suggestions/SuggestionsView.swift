import SwiftUI

/// Suggestions on the phone: your YouTube Recommended or Subscriptions feed (with
/// the saved sign-in) and YouTube search, read by the embedded yt-dlp.
/// Tap a video's download button to download it, or the video for more choices.
struct SuggestionsView: View {
    @Environment(PhoneDownloadManager.self) private var downloads
    @Environment(PhoneLibraryStore.self) private var library
    @Environment(PhoneSyncService.self) private var sync
    /// Experimental, off by default: read the feed on a nearby paired Mac
    /// (with the Mac's sign-in) when one is reachable.
    @AppStorage("suggestionsFromMacExperimental") private var fromMac = false
    @State private var confirmFromMac = false
    @AppStorage("suggestionsFeed") private var kind = Feed.recommended
    @AppStorage(PhonePreference.hideShorts) private var hideShorts = true
    @AppStorage(SuggestionFilter.minimumLengthKey) private var minimumLength = 60
    @AppStorage(SuggestionFilter.hideLivestreamsKey) private var hideLivestreams = true
    @State private var videos: [SuggestedVideo] = []
    @State private var loading = false
    @State private var error: String?
    /// YouTube didn't accept the saved sign-in (expired or rotated cookies).
    @State private var signInRejected = false
    @State private var search = ""
    @State private var searchedFor = ""
    @State private var chosen: SuggestedVideo?
    var showDownloads: () -> Void = {}

    enum Feed: String, CaseIterable, Identifiable {
        case recommended = "Recommended", subscriptions = "Subscriptions"
        var id: String { rawValue }
        var other: Feed { self == .recommended ? .subscriptions : .recommended }
        var url: String { self == .subscriptions ? "https://www.youtube.com/feed/subscriptions" : "https://www.youtube.com/" }
    }

    private var shown: [SuggestedVideo] {
        videos.filter(SuggestionFilter(hideShorts: hideShorts, minimumLength: minimumLength,
                                       hideLivestreams: hideLivestreams).allows)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if searchedFor.isEmpty {
                    Picker("Feed", selection: $kind) {
                        ForEach(Feed.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if !CookieCache.hasYouTubeSignIn && searchedFor.isEmpty && macForFeed == nil {
                    ContentUnavailableView {
                        Label("Sign In to See Your Feed", systemImage: "person.crop.circle.badge.questionmark")
                    } description: {
                        Text("Sign in to YouTube in Settings (or get the sign-in from your Mac) to see your subscriptions here. Search works without it.")
                    }
                } else if signInRejected && searchedFor.isEmpty && videos.isEmpty {
                    ContentUnavailableView {
                        Label("YouTube Didn't Accept the Sign-In", systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text(UserDefaults.standard.string(forKey: "signInSource").map {
                            "YouTube sent back an empty feed, so it no longer accepts the sign-in copied from \($0). A sign-in imported from a browser stops working once that browser renews it. Signing in on this iPhone keeps working on its own."
                        } ?? "YouTube sent back an empty feed, so it no longer accepts the saved sign-in. Sign in again to see your feed.")
                    } actions: {
                        NavigationLink("Sign In on This iPhone") { AccountsView() }
                            .buttonStyle(.borderedProminent)
                        Button("Try Again") { Task { await load() } }
                    }
                } else if let error {
                    ContentUnavailableView("Couldn't Load", systemImage: "exclamationmark.triangle", description: Text(error))
                } else if loading && videos.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text(searchedFor.isEmpty ? "Loading your \(kind.rawValue.lowercased()) feed…" : "Searching YouTube for “\(searchedFor)”…")
                            .font(.headline).multilineTextAlignment(.center)
                        Text("This can take a few seconds.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 80)
                } else {
                    if loading {
                        // Refreshing a list that's already showing.
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(searchedFor.isEmpty ? "Refreshing…" : "Searching…").font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .frame(maxWidth: .infinity)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 420), spacing: 14)], spacing: 16) {
                        ForEach(shown) { video in
                            SuggestionCard(video: video, state: state(of: video),
                                           open: { chosen = video }, download: { download(video) })
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
        .navigationTitle(searchedFor.isEmpty ? "Suggestions" : "“\(searchedFor)”")
        .searchable(text: $search, prompt: "Search YouTube")
        .onSubmit(of: .search) { searchedFor = search; Task { await load() } }
        .onChange(of: search) { _, text in if text.isEmpty, !searchedFor.isEmpty { searchedFor = ""; Task { await load() } } }
        .onChange(of: kind) { _, _ in Task { await load() } }
        .onChange(of: fromMac) { _, _ in Task { await load() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Hide Shorts", isOn: $hideShorts)
                    Toggle("Hide Livestreams", isOn: $hideLivestreams)
                    Section("Experimental") {
                        Toggle(isOn: Binding(get: { fromMac }, set: { on in
                            if on { confirmFromMac = true } else { fromMac = false }
                        })) {
                            Label("Load Feed Through My Mac", systemImage: "flask")
                        }
                    }
                    Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                } label: { Label("Options", systemImage: "ellipsis.circle") }
            }
        }
        // Pull-to-refresh cancels its task when the list redraws mid-load; run
        // the load outside it so it finishes (it showed "CancellationError").
        .refreshable { await Task { await load() }.value }
        .task {
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "-search"), index + 1 < arguments.count {
                search = arguments[index + 1]; searchedFor = search
            }
            #endif
            if videos.isEmpty { await load() }
        }
        .alert("Load Feed Through Your Mac?", isPresented: $confirmFromMac) {
            Button("Turn On") { fromMac = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Experimental. When a paired Mac with VideoLibrary open is nearby or plugged in, it reads your YouTube feed with its own sign-in and sends the list here. It can be slow, and only works while the Mac app is open; otherwise this iPhone loads the feed itself.")
        }
        .confirmationDialog(chosen?.title ?? "", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
                            titleVisibility: .visible) {
            if let video = chosen {
                Button("Download") { download(video) }
                Button("Download Audio Only") { download(video, audioOnly: true) }
                ShareLink(item: video.youtubeURL) { Text("Share Link…") }
            }
        }
    }

    /// yt-dlp's wording when YouTube ignores the cookies.
    static func meansSignInRejected(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("no longer valid") || lower.contains("rotated")
            || lower.contains("sign in to confirm") || lower.contains("login required")
            || lower.contains("need to log in") || lower.contains("account cookies")
    }

    enum CardState: Equatable {
        case none
        /// Queued or running; the fraction once the size is known.
        case downloading(Double?)
        case inLibrary
    }

    private func state(of video: SuggestedVideo) -> CardState {
        if library.items.contains(where: { $0.ytdlpID == video.id }) { return .inLibrary }
        // From the download itself, so a deleted or failed one can be downloaded again.
        guard let task = downloads.task(forVideoID: video.id),
              task.phase == .queued || task.phase == .paused || task.phase.isActive else { return .none }
        return .downloading(task.phase == .downloading ? task.fraction : nil)
    }

    private func download(_ video: SuggestedVideo, audioOnly: Bool = false) {
        var options = DownloadRequestOptions.defaults
        if audioOnly { options.audioOnly = true }
        _ = downloads.enqueue(url: video.youtubeURL.absoluteString, options: options)
    }

    /// The paired Mac to read the feed from, when that's on and one is reachable.
    private var macForFeed: SyncPeer? {
        fromMac ? sync.reachableMac : nil
    }

    private func load() async {
        let feed = kind, query = searchedFor
        // Show the last list for this feed right away; the fresh one replaces it.
        if query.isEmpty, let cached = FeedCache.lists[feed] { videos = cached }
        // A new search starts from an empty page, so the loading state is
        // obvious instead of the old list sitting there.
        if !query.isEmpty { videos = []; error = nil; loading = true }
        // Feeds come from a nearby Mac first: it reads YouTube with its own
        // sign-in, so nothing depends on a copied sign-in staying valid.
        if searchedFor.isEmpty, let mac = macForFeed {
            loading = true
            signInRejected = false
            error = nil
            do {
                let list = try await sync.suggestions(from: mac, feed: kind == .subscriptions ? "subscriptions" : "recommended")
                loading = false
                DebugLog.write("Suggestions \(kind.rawValue) from the Mac: \(list.count) videos", category: "suggestions")
                if !list.isEmpty {
                    FeedCache.lists[feed] = list
                    if feed == kind, query == searchedFor { videos = list }
                    return
                }
                if !CookieCache.hasYouTubeSignIn {
                    videos = []
                    error = "\(mac.name)'s YouTube feed came back empty, so YouTube isn't accepting its sign-in either. Sign in to YouTube again on the Mac (Settings › Downloads), or sign in on this iPhone."
                    return
                }
            } catch is CancellationError {
                loading = false
                return
            } catch {
                loading = false
                DebugLog.write("Suggestions from the Mac failed: \(error.localizedDescription)", category: "suggestions")
            }
        }
        let target: String
        if !searchedFor.isEmpty {
            target = "ytsearch40:\(searchedFor)"
        } else {
            guard CookieCache.hasYouTubeSignIn else { videos = []; return }
            target = kind.url
        }
        loading = true
        signInRejected = false
        error = nil
        defer { loading = false }
        var session: CookieCache.Session?
        var argument: [String: JSONValue] = ["url": .string(target), "limit": .number(40)]
        if CookieCache.hasYouTubeSignIn, let opened = try? CookieCache.beginSession() {
            session = opened
            argument["cookieFile"] = .string(opened.fileURL.path)
        }
        defer { session?.finish(keepUpdates: true) }
        let lines = LineCollector()
        do {
            let json = String(data: try JSONEncoder().encode(argument), encoding: .utf8) ?? "{}"
            let output = try await YtDlpEngine.shared.call("feed", argument: json) { event in
                if let line = event.line { lines.append(line) }
            }
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(output.utf8))
            let list = Self.videos(from: value)
            if query.isEmpty, !list.isEmpty { FeedCache.lists[feed] = list }
            // Switched feeds (or searched) while this loaded: keep it for later only.
            guard feed == kind, query == searchedFor else { return }
            videos = list
            error = nil
            let problems = lines.all.filter { $0.contains("WARNING") || $0.contains("ERROR") }
            // YouTube answers a sign-in it no longer accepts with an empty feed
            // and no error at all (that was the blank screen).
            signInRejected = videos.isEmpty && searchedFor.isEmpty && session != nil
            DebugLog.write("Suggestions \(searchedFor.isEmpty ? kind.rawValue : "search"): \(videos.count) videos, signedIn=\(session != nil)"
                           + (problems.isEmpty ? "" : "\n" + problems.suffix(6).joined(separator: "\n")), category: "suggestions")
            if videos.isEmpty, !signInRejected, let last = problems.last {
                error = last.replacingOccurrences(of: "WARNING: ", with: "").replacingOccurrences(of: "ERROR: ", with: "")
            }
            // Load the other feed too, so switching to it is instant.
            if query.isEmpty, FeedCache.lists[feed.other] == nil, macForFeed == nil {
                let other = feed.other
                Task { await preload(other) }
            }
        } catch is CancellationError {
            // Superseded by a newer load; keep what's shown.
        } catch {
            guard feed == kind, query == searchedFor else { return }
            let text = (error as? YtDlpEngine.PythonError)?.traceback ?? error.localizedDescription
            DebugLog.write("Suggestions failed: \(text.suffix(1500))\n\(lines.all.suffix(6).joined(separator: "\n"))", category: "suggestions")
            if session != nil, (lines.all + [text]).contains(where: Self.meansSignInRejected) {
                signInRejected = true
                return
            }
            self.error = (error as? YtDlpEngine.PythonError)?.traceback.split(separator: "\n").last.map(String.init)
                ?? error.localizedDescription
        }
    }

    /// Fetches a feed into the cache without showing it.
    private func preload(_ feed: Feed) async {
        guard CookieCache.hasYouTubeSignIn, let session = try? CookieCache.beginSession() else { return }
        defer { session.finish(keepUpdates: true) }
        let argument: [String: JSONValue] = ["url": .string(feed.url), "limit": .number(40),
                                             "cookieFile": .string(session.fileURL.path)]
        guard let json = try? String(data: JSONEncoder().encode(argument), encoding: .utf8),
              let output = try? await YtDlpEngine.shared.call("feed", argument: json, onEvent: { _ in }),
              let value = try? JSONDecoder().decode(JSONValue.self, from: Data(output.utf8)) else { return }
        let list = Self.videos(from: value)
        guard !list.isEmpty else { return }
        FeedCache.lists[feed] = list
        if feed == kind, searchedFor.isEmpty, videos.isEmpty { videos = list }
    }

    /// Feed or search entries from `vl_engine.feed`.
    private static func videos(from value: JSONValue) -> [SuggestedVideo] {
        (value["entries"]?.array ?? []).compactMap { entry in
                guard let id = entry["id"]?.string else { return nil }
                let url = entry["url"]?.string ?? ""
                var video = SuggestedVideo(
                    id: id, title: entry["title"]?.string ?? "", channelTitle: entry["channel"]?.string ?? "",
                    channelID: entry["channelID"]?.string ?? "",
                    thumbnailURL: entry["thumbnail"]?.string.flatMap(URL.init(string:)) ?? URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"),
                    publishedAt: entry["timestamp"]?.double.map { Date(timeIntervalSince1970: $0) },
                    duration: entry["duration"]?.double, source: .subscription)
                if url.contains("/shorts/") { video.isVerticalShort = true }
                video.liveStatus = entry["liveStatus"]?.string
                return video
        }
    }
}

/// The last list of each feed, kept while the app runs.
@MainActor
enum FeedCache {
    static var lists: [SuggestionsView.Feed: [SuggestedVideo]] = [:]
}

private struct SuggestionCard: View {
    let video: SuggestedVideo
    let state: SuggestionsView.CardState
    /// Tap on the thumbnail or title: the choices (audio only, share…).
    let open: () -> Void
    /// The big button: download right away with the default settings.
    let download: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AsyncImage(url: video.thumbnailURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.secondary.opacity(0.15)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 12))
            .overlay(alignment: .bottomTrailing) {
                if let duration = video.duration, duration > 0 {
                    Text(Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                        .font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: .rect(cornerRadius: 5)).padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                switch state {
                case .none: EmptyView()
                case .downloading: badge("Downloading", "arrow.down.circle.fill")
                case .inLibrary: badge("In Library", "checkmark.circle.fill")
                }
            }
            .contentShape(.rect)
            .onTapGesture(perform: open)
            .accessibilityAddTraits(.isButton)
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text([video.channelTitle, video.publishedAt?.formatted(.relative(presentation: .named))].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
                .onTapGesture(perform: open)
                downloadButton
            }
        }
    }

    @ViewBuilder
    private var downloadButton: some View {
        switch state {
        case .none:
            Button(action: download) {
                Image(systemName: "arrow.down").font(.title3.weight(.bold)).frame(width: 34, height: 34)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Download")
        case .downloading(let fraction):
            DownloadProgressRing(fraction: fraction)
                .frame(width: 50, height: 50)
                .accessibilityLabel(fraction.map { "Downloading, \(Int($0 * 100)) percent" } ?? "Downloading")
        case .inLibrary:
            Image(systemName: "checkmark").font(.title3.weight(.bold)).foregroundStyle(.secondary)
                .frame(width: 50, height: 50)
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel("In Library")
        }
    }

    private func badge(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.caption2.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.9), in: .capsule).padding(8)
    }
}

/// The download button while downloading: a ring filling with the progress
/// (spinning while it's queued or looking up the video).
private struct DownloadProgressRing: View {
    let fraction: Double?
    @State private var spin = false

    var body: some View {
        ZStack {
            Circle().stroke(Color.accentColor.opacity(0.2), lineWidth: 4)
            Circle()
                .trim(from: 0, to: fraction.map { max(0.03, $0) } ?? 0.25)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(fraction == nil ? (spin ? 270 : -90) : -90))
                .animation(fraction == nil ? .linear(duration: 1).repeatForever(autoreverses: false) : .smooth,
                           value: fraction == nil ? spin : false)
                .animation(.smooth, value: fraction)
            if let fraction {
                Text("\(Int(fraction * 100))").font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
            } else {
                Image(systemName: "arrow.down").font(.subheadline.weight(.bold)).foregroundStyle(Color.accentColor)
            }
        }
        .padding(4)
        .onAppear { spin = true }
    }
}

/// Lines yt-dlp printed during one call (filled from a background thread).
final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); if lines.count > 200 { lines.removeFirst() }; lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
