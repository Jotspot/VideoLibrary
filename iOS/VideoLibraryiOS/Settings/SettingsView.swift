import SwiftUI

struct SettingsView: View {
    @AppStorage(PhonePreference.musicEnabled) private var musicEnabled = false

    var body: some View {
        Form {
            Section {
                NavigationLink { MacSyncView() } label: {
                    Label("Mac Sync", systemImage: "desktopcomputer")
                }
                NavigationLink { AccountsView() } label: {
                    Label("YouTube & Nebula Sign-In", systemImage: "person.crop.circle")
                }
            }
            Section {
                NavigationLink { DownloadSettingsView() } label: {
                    Label("Downloads", systemImage: "arrow.down.circle")
                }
                NavigationLink { PlaybackSettingsView() } label: {
                    Label("Playback", systemImage: "play.rectangle")
                }
                NavigationLink { CaptionSettingsView() } label: {
                    Label("Captions", systemImage: "captions.bubble")
                }
            }
            Section {
                Toggle(isOn: $musicEnabled) {
                    Label("Music", systemImage: "music.note")
                }
            } footer: {
                Text(musicEnabled
                     ? "The Music tab plays songs you download as audio, folders you add, and music you choose to sync from the Mac."
                     : "The Music tab is hidden and no music syncs from the Mac. Your songs stay on this iPhone.")
            }
            Section {
                NavigationLink { StorageSettingsView() } label: {
                    Label("App Storage", systemImage: "internaldrive")
                }
                NavigationLink { DownloadToolsView() } label: {
                    Label("Download Tools", systemImage: "wrench.and.screwdriver")
                }
            }
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            }
        }
        .navigationTitle("Settings")
    }
}

/// Settings › Downloads: what Add Video, shared links and Shortcuts start with.
struct DownloadSettingsView: View {
    @AppStorage(PhonePreference.resolution) private var resolution = DownloadResolution.p1080.rawValue
    @AppStorage(PhonePreference.quality) private var quality = DownloadQuality.balanced.rawValue
    @AppStorage(PhonePreference.defaultsToAudio) private var audioOnly = false
    @AppStorage(PhonePreference.hideShorts) private var hideShorts = true
    @AppStorage(SuggestionFilter.minimumLengthKey) private var minimumLength = 60
    @AppStorage(SuggestionFilter.hideLivestreamsKey) private var hideLivestreams = true
    @AppStorage(PhonePreference.signIn) private var signIn = DownloadRequestOptions.SignInChoice.automatic.rawValue
    @AppStorage(BackgroundKeepAlive.settingKey) private var keepAlive = false

    var body: some View {
        Form {
            Section {
                Picker("Resolution", selection: $resolution) {
                    ForEach(DownloadResolution.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Quality", selection: $quality) {
                    ForEach(DownloadQuality.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Audio Only", isOn: $audioOnly)
            } header: {
                Text("Defaults")
            } footer: {
                Text(audioOnly
                     ? "New downloads save songs (.m4a) to Music › Downloaded Music. Add Video can still pick a video."
                     : "Used for shared links and Shortcuts, and as Add Video's starting choice.")
            }
            Section {
                Picker("Use Sign-In", selection: $signIn) {
                    ForEach(DownloadRequestOptions.SignInChoice.allCases) { Text($0.label).tag($0.rawValue) }
                }
            } header: {
                Text("YouTube & Nebula Sign-In")
            } footer: {
                Text((DownloadRequestOptions.SignInChoice(rawValue: signIn) ?? .automatic).help)
            }
            Section {
                Toggle("Hide Shorts", isOn: $hideShorts)
                Picker("Also Hide Clips Shorter Than", selection: $minimumLength) {
                    Text("Don't Hide").tag(0)
                    Text("30 Seconds").tag(30)
                    Text("1 Minute").tag(60)
                    Text("2 Minutes").tag(120)
                    Text("3 Minutes").tag(180)
                }
                .disabled(!hideShorts)
                Toggle("Hide Livestreams", isOn: $hideLivestreams)
            } header: {
                Text("Suggestions")
            } footer: {
                Text("Livestreams are videos that are live now, scheduled, or recordings of past streams. The same filters are in the Suggestions menu.")
            }
            Section {
                Toggle(isOn: $keepAlive) {
                    Label("Keep Running in the Background", systemImage: "flask")
                }
            } header: {
                Text("Experimental")
            } footer: {
                Text("When you leave the app with downloads waiting, it plays silence so iOS keeps it running, and every download finishes as if the app were open, even with the phone locked. It stops as soon as the queue is empty or you come back. Uses about 1% of battery an hour on top of the downloading itself. Music from other apps keeps playing; a phone call pauses it until the call ends.\n\nWhen it's off, videos already looked up keep downloading through iOS's background transfers; the rest wait until iOS wakes the app, which can take a while.")
            }
        }
        .navigationTitle("Downloads")
    }
}

/// Settings › Playback.
struct PlaybackSettingsView: View {
    @AppStorage(PhonePreference.skipSeconds) private var skipSeconds = 10
    @AppStorage(PhonePreference.defaultRate) private var defaultRate = 1.0
    @AppStorage(PhonePreference.resumes) private var resumes = true
    @AppStorage(PhonePreference.autoPiP) private var autoPiP = true
    @AppStorage(AppOrientation.rotateAppKey) private var rotateApp = false
    @AppStorage(PhonePreference.autoDeleteFinished) private var autoDelete = false
    @AppStorage(PhonePreference.autoDeleteThreshold) private var threshold = 100

    var body: some View {
        Form {
            Section {
                Toggle("Resume where you left off", isOn: $resumes)
                Picker("Skip buttons", selection: $skipSeconds) {
                    ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) seconds").tag($0) }
                }
                Picker("Speed", selection: $defaultRate) {
                    ForEach([0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { rate in
                        Text(rate == 1 ? "Normal" : "\(rate.formatted())×").tag(rate)
                    }
                }
                Toggle("Picture in Picture when leaving the app", isOn: $autoPiP)
            } footer: {
                Text("Double-tap either side of the video to skip.")
            }
            Section {
                Toggle("Rotate the Rest of the App", isOn: $rotateApp)
                    .onChange(of: rotateApp) { _, _ in AppOrientation.settingChanged() }
            } header: {
                Text("Rotation")
            } footer: {
                Text("Videos always open the way they were filmed: landscape videos turn sideways (even with Rotation Lock on) and vertical videos and Shorts stay upright. Off, everything else stays upright and closing a video turns back upright.")
            }
            Section {
                Toggle("Delete videos after watching them", isOn: $autoDelete)
                if autoDelete {
                    Picker("Count as watched at", selection: $threshold) {
                        ForEach(PhonePreference.autoDeleteThresholds, id: \.self) { Text("\($0)%").tag($0) }
                    }
                }
            } footer: {
                Text("When you close a finished video it's removed from this iPhone. Videos from the Mac won't be sent again; the Mac keeps its copy.")
            }
        }
        .navigationTitle("Playback")
    }
}

/// yt-dlp's version and the in-app updater (the iPhone's stand-in for `brew upgrade`).
struct DownloadToolsView: View {
    @State private var updater = YtDlpUpdater()
    @AppStorage(YtDlpUpdater.nightlyKey) private var nightly = false

    var body: some View {
        Form {
            Section {
                if let versions = updater.versions {
                    LabeledContent("yt-dlp", value: versions.ytdlp + (versions.origin == "updated" ? " (updated)" : ""))
                    LabeledContent("Challenge solver", value: versions.ejs ?? "not found")
                    LabeledContent("YouTube JavaScript", value: versions.plugins.contains("apple-webkit-jsi") ? "WebKit" : "missing")
                    LabeledContent("Python", value: versions.python)
                } else {
                    HStack { ProgressView(); Text("Starting yt-dlp…").foregroundStyle(.secondary) }
                }
                if let error = updater.loadError {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
            } header: {
                Text("Installed")
            } footer: {
                Text("yt-dlp runs inside the app. YouTube changes often; if downloads start failing, update it here.")
            }

            Section {
                switch updater.state {
                case .idle, .upToDate, .failed:
                    Button("Check for Update") { Task { await updater.checkForUpdate() } }
                case .checking:
                    HStack { ProgressView(); Text("Checking…") }
                case .available(let version):
                    Button("Update to \(version)") { Task { await updater.install() } }
                case .installing:
                    HStack { ProgressView(); Text("Downloading and verifying…") }
                case .installed:
                    EmptyView()
                }
                Toggle("Nightly Builds", isOn: $nightly)
                    .onChange(of: nightly) { _, _ in Task { await updater.checkForUpdate() } }
                if updater.hasUpdateInstalled, updater.state != .installing {
                    Button("Use the Built-In Version", role: .destructive) { updater.revertToBundled() }
                }
            } footer: {
                switch updater.state {
                case .upToDate: Text("yt-dlp is up to date.")
                case .failed(let message): Text(message).foregroundStyle(.red)
                case .installed(let version):
                    Text("Installed \(version). Close VideoLibrary from the app switcher and open it again to use it.")
                default: Text("Downloads come from yt-dlp's GitHub releases and PyPI and are checked against their published SHA-256 checksums. Nightly builds get YouTube fixes first; turn them on if YouTube downloads fail even after updating.")
                }
            }

            #if DEBUG
            Section("Debug") {
                NavigationLink("Engine Test") { EngineSpikeView() }
            }
            #endif
        }
        .navigationTitle("Download Tools")
        .task { await updater.loadVersions() }
    }
}

/// The Mac's Settings › Captions, on the phone. Same keys, so the choices mean
/// the same thing on both devices.
struct CaptionSettingsView: View {
    @AppStorage(PhonePreference.captionsEnabled) private var captionsEnabled = true
    @AppStorage(CaptionPreference.behavior) private var behavior = CaptionBehavior.pairs
    @AppStorage(CaptionPreference.size) private var size = CaptionSize.medium
    @AppStorage(CaptionPreference.font) private var font = CaptionFont.system
    @AppStorage(CaptionPreference.weight) private var weight = CaptionWeight.semibold
    @AppStorage(CaptionPreference.color) private var color = CaptionColor.white
    @AppStorage(CaptionPreference.background) private var background = CaptionBackground.box
    @AppStorage(CaptionPreference.backgroundOpacity) private var backgroundOpacity = 0.72
    @AppStorage(CaptionPreference.edge) private var edge = CaptionEdge.shadow
    @AppStorage(CaptionPreference.position) private var position = CaptionPosition.bottom
    @AppStorage(CaptionPreference.revealWords) private var revealWords = true
    @AppStorage(CaptionPreference.animated) private var animated = false
    @AppStorage(CaptionPreference.holdThroughPauses) private var holdThroughPauses = true
    @AppStorage(PhonePreference.captionRenderer) private var renderer = "ours"

    var body: some View {
        Form {
            Section {
                Picker("Captions Style", selection: $renderer) {
                    Text("VideoLibrary").tag("ours")
                    Text("Apple").tag("apple")
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text(renderer == "apple"
                     ? "iOS draws the captions, styled by iPhone Settings › Accessibility › Subtitles & Captioning. They also show in Picture in Picture and on AirPlay. Words don't appear one by one, and the options below aren't used."
                     : "The app draws the captions, styled with the options below, and words can appear as they're spoken. The player's captions button turns them on and off. In Picture in Picture, iOS's own captions are shown instead.")
            }
            if renderer == "apple" {
                Section {
                    Toggle("Show captions when available", isOn: $captionsEnabled)
                }
            } else {
                customOptions
            }
        }
        .navigationTitle("Captions")
        .animation(.default, value: renderer)
    }

    @ViewBuilder private var customOptions: some View {
            Section {
                CaptionLivePreview(style: style, revealWords: revealWords, holdThroughPauses: holdThroughPauses)
                    .listRowInsets(EdgeInsets())
            }
            Section("Presets") {
                CaptionPresetPicker(refresh: [behavior.rawValue, size.rawValue, font.rawValue, weight.rawValue, color.rawValue,
                                              background.rawValue, edge.rawValue, "\(backgroundOpacity)", "\(revealWords)", "\(animated)"])
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                Toggle("Show captions when available", isOn: $captionsEnabled)
                Picker("Auto-captions", selection: $behavior) {
                    ForEach(CaptionBehavior.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Words appear as they're spoken", isOn: $revealWords)
                Toggle("Keep captions through short pauses", isOn: $holdThroughPauses)
                Toggle("Animate captions", isOn: $animated)
            } footer: {
                Text(behavior.help)
            }
            Section("Appearance") {
                Picker("Size", selection: $size) { ForEach(CaptionSize.allCases) { Text($0.label).tag($0) } }
                Picker("Font", selection: $font) { ForEach(CaptionFont.allCases) { Text($0.label).tag($0) } }
                Picker("Weight", selection: $weight) { ForEach(CaptionWeight.allCases) { Text($0.label).tag($0) } }
                Picker("Color", selection: $color) { ForEach(CaptionColor.allCases) { Text($0.label).tag($0) } }
                Picker("Background", selection: $background) { ForEach(CaptionBackground.allCases) { Text($0.label).tag($0) } }
                if background.hasBox {
                    LabeledContent("Opacity") {
                        HStack {
                            Slider(value: $backgroundOpacity, in: 0...1)
                            Text(backgroundOpacity < 0.01 ? "Clear" : backgroundOpacity.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 46, alignment: .trailing)
                        }
                    }
                }
                Picker("Text Edge", selection: $edge) { ForEach(CaptionEdge.allCases) { Text($0.label).tag($0) } }
                Picker("Position", selection: $position) { ForEach(CaptionPosition.allCases) { Text($0.label).tag($0) } }
            }
            Section {
                Button("Reset to Defaults", action: resetToDefaults)
            }
    }

    /// The defaults (the same as the Mac's Reset to Defaults).
    private func resetToDefaults() {
        behavior = .pairs
        size = .medium
        font = .system
        weight = .semibold
        color = .white
        background = .box
        backgroundOpacity = 0.72
        edge = .shadow
        position = .bottom
        revealWords = true
        animated = false
        holdThroughPauses = true
    }

    private var style: CaptionStyle {
        CaptionStyle(behavior: behavior, size: size, font: font, weight: weight, color: color,
                     background: background, backgroundOpacity: backgroundOpacity, edge: edge, position: position,
                     animated: animated)
    }
}

/// Sign-ins used by downloads (YouTube, Nebula): sign in here, or copy the
/// Mac's sign-in over the paired link.
struct AccountsView: View {
    @Environment(PhoneSyncService.self) private var sync
    @State private var signingIn = false
    @State private var working: String?
    @State private var message: String?
    @State private var refresh = 0
    @AppStorage("signInSource") private var source = ""

    var body: some View {
        let _ = refresh
        Form {
            Section {
                LabeledContent("YouTube", value: CookieCache.hasYouTubeSignIn ? "Signed in" : "Not signed in")
                if CookieCache.hasYouTubeSignIn, !source.isEmpty {
                    LabeledContent("From", value: source)
                }
                Button("Sign In to YouTube…") { signingIn = true }
                if CookieCache.hasYouTubeSignIn {
                    Button("Sign Out of YouTube", role: .destructive) {
                        CookieCache.remove(sites: CookieCache.sites(forService: "youtube"))
                        source = ""
                        refresh += 1
                    }
                }
            } header: {
                Text("YouTube")
            } footer: {
                Text("Downloads try without signing in first (YouTube sometimes limits signed-in accounts to 360p) and use the sign-in only for videos that need it: age-restricted, members-only or private.")
            }

            Section {
                LabeledContent("Nebula", value: CookieCache.value(named: "nebula_auth.apiToken", site: "nebula.tv")?.isEmpty == false ? "Signed in" : "Not signed in")
                if CookieCache.value(named: "nebula_auth.apiToken", site: "nebula.tv")?.isEmpty == false {
                    Button("Sign Out of Nebula", role: .destructive) {
                        CookieCache.remove(sites: CookieCache.sites(forService: "nebula"))
                        refresh += 1
                    }
                }
            } header: {
                Text("Nebula")
            }

            if !sync.peers.isEmpty {
                Section {
                    ForEach(sync.peers) { peer in
                        Button {
                            Task { await copy(from: peer) }
                        } label: {
                            HStack {
                                Label("Get Sign-In from \(peer.name)", systemImage: "desktopcomputer.and.arrow.down")
                                Spacer()
                                if working == peer.id { ProgressView() }
                            }
                        }
                        .disabled(working != nil || !sync.isNearby(peer))
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                } header: {
                    Text("From Your Mac")
                } footer: {
                    Text("Copies the YouTube and Nebula sign-ins saved in VideoLibrary on the Mac. The Mac asks you to allow it first, and it's sent encrypted over the paired link. Use this if Google won't let you sign in on the iPhone.")
                }
            }
        }
        .navigationTitle("Sign-In")
        .sheet(isPresented: $signingIn, onDismiss: { refresh += 1 }) { YouTubeSignInView() }
        .onAppear { sync.startBrowsing() }
    }

    private func copy(from peer: SyncPeer) async {
        working = peer.id
        message = "Allow it on \(peer.name)…"
        defer { working = nil; refresh += 1 }
        do {
            let got = try await sync.requestSignIn(from: peer, services: ["youtube", "nebula"])
            message = got.isEmpty ? "\(peer.name) has no saved sign-in. Sign in there first (Settings › Downloads)."
                                  : "Signed in with \(peer.name)'s sign-in."
        } catch {
            message = error.localizedDescription
        }
    }
}
