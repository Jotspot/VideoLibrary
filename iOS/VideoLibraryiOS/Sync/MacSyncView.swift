import SwiftUI
import VisionKit

/// Settings › Mac Sync.
struct MacSyncView: View {
    @Environment(PhoneSyncService.self) private var sync
    @Environment(PhoneLibraryStore.self) private var library
    @AppStorage(PhoneSyncService.removeAfterUploadKey) private var removeAfterUpload = false
    @AppStorage(PhoneSyncService.sendAutomaticallyKey) private var sendAutomatically = false

    var body: some View {
        Form {
            if sync.peers.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.largeTitle).foregroundStyle(.tint)
                        Text("Sync with your Mac").font(.headline)
                        Text("Keep watch progress in step, bring videos from the Mac to this iPhone, and send videos you download here to the Mac.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }

            ForEach(sync.peers) { peer in
                Section {
                    NavigationLink { MacDetailView(peer: peer) } label: { MacStatusCard(peer: peer) }
                    if sync.isNearby(peer) {
                        Button {
                            sync.syncSoon(force: true)
                        } label: {
                            Label(sync.syncingMacID == peer.id ? "Syncing…" : "Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(sync.syncingMacID != nil)
                    }
                }
            }

            Section {
                NavigationLink { PairMacView() } label: {
                    Label(sync.peers.isEmpty ? "Pair with a Mac" : "Pair Another Mac", systemImage: "plus.circle")
                }
            } footer: {
                Text("Sync runs while VideoLibrary is open on both: on the same Wi-Fi, directly between the devices, or fastest of all over a USB cable.")
            }

            if !sync.peers.isEmpty {
                let waiting = library.items.filter { sync.pendingSends.contains($0.ytdlpID) }
                if !waiting.isEmpty {
                    Section {
                        ForEach(waiting) { item in
                            HStack(spacing: 10) {
                                ThumbnailView(path: item.thumbnailPath)
                                    .frame(width: 64, height: 36)
                                    .clipShape(.rect(cornerRadius: 5))
                                VStack(alignment: .leading) {
                                    Text(item.title).lineLimit(1)
                                    Text(item.formattedVideoFileSize ?? item.uploader).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .swipeActions {
                                Button("Don't Send", role: .destructive) { sync.cancelSend(item) }
                            }
                        }
                    } header: {
                        Text("Waiting to Send")
                    } footer: {
                        Text("These go to the Mac at the next sync. Swipe to cancel.")
                    }
                }

                Section {
                    Toggle("Send My Downloads Automatically", isOn: $sendAutomatically)
                    Toggle("Remove from iPhone Once on the Mac", isOn: $removeAfterUpload)
                } header: {
                    Text("Videos Downloaded on This iPhone")
                } footer: {
                    Text(sendAutomatically
                         ? "Every video you download here is copied to the Mac at the next sync."
                         : "Videos stay on this iPhone until you choose Send to Mac (touch and hold a video in the library).")
                }
            }
        }
        .navigationTitle("Mac Sync")
        .onAppear { sync.startBrowsing() }
    }
}

/// A Mac's name, how it's connected, and what sync is doing right now.
private struct MacStatusCard: View {
    @Environment(PhoneSyncService.self) private var sync
    let peer: SyncPeer

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.title2)
                    .foregroundStyle(sync.isNearby(peer) ? Color.accentColor : .secondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name).font(.headline)
                    HStack(spacing: 6) {
                        Circle().fill(sync.isNearby(peer) ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                        Text(connection).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            if sync.syncingMacID == peer.id {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sync.status[peer.id] ?? "Syncing…").font(.subheadline)
                    if let file = sync.currentFile {
                        Text(file).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if let fraction = sync.transferFraction {
                        ProgressView(value: fraction)
                        Text(transferLine).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            } else {
                if let error = sync.lastError[peer.id] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let summary = sync.lastSummary[peer.id] {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var connection: String {
        var parts: [String] = []
        if let label = sync.connectionLabel(peer) {
            parts.append(label == "Nearby" ? "Nearby" : "Connected · \(label)")
        } else {
            parts.append("Not nearby")
        }
        if let last = sync.lastSync[peer.id] ?? peer.lastSeen {
            parts.append("Synced \(last.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }

    /// "120 MB of 840 MB · 32 MB/s · 20 s left"
    private var transferLine: String {
        let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        var parts = ["\(format(sync.transferBytes.done)) of \(format(sync.transferBytes.total))"]
        if sync.bytesPerSecond > 0 { parts.append("\(format(Int64(sync.bytesPerSecond)))/s") }
        if let left = sync.secondsLeft {
            parts.append(left < 60 ? "\(Int(left.rounded())) s left" : "\(Int((left / 60).rounded())) min left")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: Pairing

struct PairMacView: View {
    @Environment(PhoneSyncService.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: PhoneSyncService.NearbyMac?
    @State private var code = ""
    @State private var working = false
    @State private var error: String?
    @State private var scanning = false

    var body: some View {
        Form {
            Section {
                Text("On the Mac, open VideoLibrary › Settings › iPhone and click Pair iPhone.")
                    .foregroundStyle(.secondary)
                if DataScannerViewController.isSupported {
                    Button { scanning = true } label: { Label("Scan the Mac's Code", systemImage: "qrcode.viewfinder") }
                }
            }

            Section {
                if sync.unpairedNearby.isEmpty {
                    HStack { ProgressView(); Text("Looking for Macs…").foregroundStyle(.secondary) }
                }
                ForEach(sync.unpairedNearby) { mac in
                    Button { chosen = mac } label: {
                        HStack {
                            Label(mac.name, systemImage: "desktopcomputer")
                            Spacer()
                            if chosen?.id == mac.id { Image(systemName: "checkmark") }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            } header: {
                Text("Or type the code")
            }

            if let chosen {
                Section {
                    TextField("XXXX-XXXX-XXXX-XXXX", text: $code)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button(working ? "Pairing…" : "Pair with \(chosen.name)") {
                        Task { await pair { try await sync.pair(with: chosen, code: code) } }
                    }
                    .disabled(working || SecureChannel.normalizeCode(code).count != 16)
                }
            }

            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Pair with a Mac")
        .onAppear { sync.startBrowsing() }
        .sheet(isPresented: $scanning) {
            QRScannerView { text in
                scanning = false
                Task { await pair { try await sync.pairFromQR(text) } }
            }
            .ignoresSafeArea()
        }
    }

    private func pair(_ action: () async throws -> Void) async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await action()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Reads the pairing QR code with VisionKit's live scanner.
struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var done = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let text = code.payloadStringValue,
                   text.hasPrefix("videolibrary-pair:"), !done {
                    done = true
                    scanner.stopScanning()
                    onCode(text)
                }
            }
        }
    }
}

// MARK: One Mac

/// Choose what to keep on this iPhone from the Mac's library: videos (with
/// thumbnails and a check to tap), whole channels, and automatic rules, with
/// a storage bar so the cost is visible before anything copies.
struct MacDetailView: View {
    @Environment(PhoneSyncService.self) private var sync
    @Environment(PhoneLibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let peer: SyncPeer

    enum Tab: String, CaseIterable { case videos = "Videos", channels = "Channels" }
    enum Filter: String, CaseIterable { case all = "All", chosen = "Chosen", notChosen = "Not Chosen" }

    @State private var snapshot: PhoneSyncService.MacSnapshot?
    @State private var error: String?
    @State private var loading = false
    @State private var confirmForget = false
    @State private var search = ""
    @State private var tab = Tab.videos
    @State private var filter = Filter.all
    @State private var musicChoice = PhoneSyncService.MusicChoice()

    var body: some View {
        List {
            if let snapshot {
                header(snapshot)
                if let current = snapshot.library, current.available {
                    rulesSection(snapshot)
                    sentSection(snapshot)
                    if !snapshot.music.songs.isEmpty, PhonePreference.isMusicEnabled { musicSection(snapshot.music) }
                    Section {
                        NavigationLink {
                            browser
                        } label: {
                            LabeledContent {
                                Text("\(snapshot.catalog.filter(\.selected).count) of \(snapshot.catalog.count)")
                            } label: {
                                Label("All Videos on \(peer.name)", systemImage: "square.grid.2x2")
                            }
                        }
                    } footer: {
                        Text("Browse everything on the Mac, add single videos or leave out ones the rules picked.")
                    }
                }
            } else if loading {
                HStack { ProgressView(); Text("Asking \(peer.name)…").foregroundStyle(.secondary) }
            } else if let error {
                ContentUnavailableView("Can't Reach \(peer.name)", systemImage: "desktopcomputer.trianglebadge.exclamationmark",
                                       description: Text(error))
            }

            Section {
                Button("Forget This Mac", role: .destructive) { confirmForget = true }
            }
        }
        .navigationTitle(peer.name)
        .refreshable { await Task { await load() }.value }
        .task {
            musicChoice = .load(for: peer.id)
            await load()
        }
        .onChange(of: musicChoice) { old, new in
            if old != new { sync.setMusicChoice(new, for: peer) }
        }
        .confirmationDialog("Forget \(peer.name)?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) {
                sync.forget(peer)
                dismiss()
            }
        } message: {
            Text("Sync stops until you pair again. Videos already on this iPhone stay.")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func header(_ snapshot: PhoneSyncService.MacSnapshot) -> some View {
        Section {
            if snapshot.libraries.count > 1 {
                Picker("Mac Library", selection: Binding(
                    get: { snapshot.library?.id },
                    set: { id in sync.setLibraryID(id, for: peer.id); Task { await load() } })) {
                    ForEach(snapshot.libraries) { library in
                        Text(library.name + (library.available ? "" : " (drive not connected)")).tag(Optional(library.id))
                    }
                }
            }
            if let current = snapshot.library, !current.available {
                Label("Connect the drive with “\(current.name)” to the Mac to sync it. Videos you send wait until then.",
                      systemImage: "externaldrive.badge.xmark")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                StorageBar(catalog: snapshot.catalog, onPhone: onPhone)
            }
        } footer: {
            Text("Chosen videos are copied to this iPhone at each sync. Unchoosing one removes the iPhone's copy (its watch position is kept); videos you downloaded here are never removed.")
        }
    }

    @ViewBuilder
    private func videoSection(_ snapshot: PhoneSyncService.MacSnapshot) -> some View {
        let entries = filteredEntries(snapshot.catalog)
        Section {
            if entries.isEmpty {
                Text(search.isEmpty ? "Nothing here." : "No matches.").foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                Button { toggle(entry) } label: {
                    CatalogRow(entry: entry, macID: peer.id, reason: reason(for: entry, in: snapshot.selection),
                               onPhone: onPhone.contains(entry.ytdlpID), version: sync.thumbnailsVersion)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("\(entries.count) video\(entries.count == 1 ? "" : "s")")
        }
    }

    @ViewBuilder
    private func channelSection(_ snapshot: PhoneSyncService.MacSnapshot) -> some View {
        Section {
            ForEach(channels(snapshot.catalog), id: \.name) { channel in
                let whole = snapshot.selection.channels.contains(channel.name)
                let chosen = channel.entries.filter(\.selected).count
                Button { toggleChannel(channel.name) } label: {
                    HStack(spacing: 12) {
                        ChannelBadge(name: channel.name)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name).lineLimit(1)
                            Text("\(channel.entries.count) videos · \(Self.size(channel.entries.reduce(0) { $0 + $1.totalSize }))"
                                 + (chosen > 0 && !whole ? " · \(chosen) chosen" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        CheckCircle(state: whole ? .on : (chosen > 0 ? .partial : .off))
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        } footer: {
            Text("Choosing a channel keeps all of its videos here, including new ones the Mac downloads later.")
        }
    }

    /// Everything in the Mac library, to add or leave out single videos.
    private var browser: some View {
        List {
            if let snapshot {
                Section {
                    Picker("Show", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                switch tab {
                case .videos: videoSection(snapshot)
                case .channels: channelSection(snapshot)
                }
            }
        }
        .navigationTitle("All Videos")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search videos and channels")
        .toolbar {
            if tab == .videos {
                Menu {
                    Picker("Show", selection: $filter) {
                        ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                    }
                } label: {
                    Label("Filter", systemImage: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
            }
        }
    }

    @ViewBuilder
    private func rulesSection(_ snapshot: PhoneSyncService.MacSnapshot) -> some View {
        Section {
            NavigationLink {
                channelPicker
            } label: {
                LabeledContent {
                    Text(snapshot.selection.channels.isEmpty ? "None" : "\(snapshot.selection.channels.count)")
                } label: {
                    Label("Channels", systemImage: "person.2")
                }
            }
            Picker(selection: ruleBinding(\.newestUnwatched)) {
                Text("Off").tag(0)
                ForEach([5, 10, 20, 50], id: \.self) { Text("\($0) videos").tag($0) }
            } label: {
                Label("Newest unwatched", systemImage: "sparkles.tv")
            }
            Picker(selection: ruleBinding(\.recentDays)) {
                Text("Off").tag(0)
                Text("1 day").tag(1)
                Text("3 days").tag(3)
                Text("Week").tag(7)
                Text("2 weeks").tag(14)
                Text("Month").tag(30)
            } label: {
                Label("Added in the last", systemImage: "calendar")
            }
            Toggle(isOn: ruleBinding(\.continueWatching)) {
                Label("Continue watching", systemImage: "play.circle")
            }
        } header: {
            Text("Keep on This iPhone")
        } footer: {
            Text("New videos on the Mac that match come over at each sync.")
        }

        Section {
            Toggle(isOn: ruleBinding(\.skipWatched)) {
                Label("Remove once watched", systemImage: "checkmark.circle")
            }
            Picker(selection: Binding(
                get: { Int((snapshot.selection.maxBytes) / 1_000_000_000) },
                set: { gb in update { $0.maxBytes = Int64(gb) * 1_000_000_000 } })) {
                Text("No limit").tag(0)
                ForEach([2, 5, 10, 20, 50, 100], id: \.self) { Text("\($0) GB").tag($0) }
            } label: {
                Label("Use at most", systemImage: "internaldrive")
            }
        } footer: {
            Text("Finished videos leave the iPhone at the next sync; their watch position stays. With a limit, videos in progress and the newest come first. Videos sent from the Mac always stay until you remove them.")
        }
    }

    @ViewBuilder
    private func sentSection(_ snapshot: PhoneSyncService.MacSnapshot) -> some View {
        let sent = snapshot.catalog.filter { snapshot.selection.videoIDs.contains($0.ytdlpID) }
            .sorted { $0.dateAdded > $1.dateAdded }
        Section {
            if sent.isEmpty {
                Text("On the Mac, right-click a video (or select several) and choose Send to \(UIDevice.current.name).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(sent) { entry in
                CatalogRow(entry: entry, macID: peer.id, reason: nil,
                           onPhone: onPhone.contains(entry.ytdlpID), version: sync.thumbnailsVersion, showsCheck: false)
                    .swipeActions {
                        Button("Remove", role: .destructive) { update { $0.videoIDs.remove(entry.ytdlpID) } }
                    }
            }
        } header: {
            Text("Sent from \(peer.name)")
        }
    }

    @ViewBuilder
    private func musicSection(_ catalog: SyncMusicCatalog) -> some View {
        let picked = musicChoice.pick(from: catalog).songs
        Section {
            Toggle(isOn: $musicChoice.enabled) {
                Label("Sync Music", systemImage: "music.note")
            }
            if musicChoice.enabled {
                Toggle("All Songs", isOn: $musicChoice.allSongs)
                if !musicChoice.allSongs {
                    ForEach(catalog.playlists) { playlist in
                        Toggle(isOn: Binding(
                            get: { musicChoice.playlistIDs.contains(playlist.id) },
                            set: { on in
                                if on { musicChoice.playlistIDs.insert(playlist.id) } else { musicChoice.playlistIDs.remove(playlist.id) }
                            })) {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(playlist.name)
                                    Text("\(playlist.songIDs.count) songs").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: playlist.kind == .folder ? "folder" : "music.note.list")
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Music on \(peer.name)")
        } footer: {
            Text(musicChoice.enabled
                 ? "\(picked.count) of \(catalog.songs.count) songs · \(Self.size(picked.reduce(0) { $0 + $1.size })). Playlists come over too and stay in step with the Mac."
                 : "Music from the Mac is removed from this iPhone at the next sync.")
        }
    }

    private var channelPicker: some View {
        List {
            if let snapshot {
                Section {
                    Picker("Videos per channel", selection: ruleBinding(\.channelLimit)) {
                        Text("All").tag(0)
                        ForEach([1, 3, 5, 10, 25], id: \.self) { Text("Newest \($0)").tag($0) }
                    }
                }
                channelSection(snapshot)
            }
        }
        .navigationTitle("Channels")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search channels")
    }

    // MARK: Data

    private var onPhone: Set<String> {
        Set(library.items.filter { $0.videoFilePath.map(FileManager.default.fileExists(atPath:)) == true }.map(\.ytdlpID))
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let fresh = try await sync.snapshot(of: peer)
            snapshot = fresh
            error = nil
            if let id = fresh.library?.id, fresh.library?.available == true {
                let newestFirst = fresh.catalog.sorted { $0.dateAdded > $1.dateAdded }
                Task { await sync.fetchThumbnails(for: newestFirst, peer: peer, libraryID: id) }
            }
        } catch {
            snapshot = nil
            self.error = error.localizedDescription
        }
    }

    private func matches(_ entry: SyncCatalogEntry) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || entry.title.localizedCaseInsensitiveContains(query)
            || entry.uploader.localizedCaseInsensitiveContains(query)
    }

    private func filteredEntries(_ catalog: [SyncCatalogEntry]) -> [SyncCatalogEntry] {
        catalog.filter { entry in
            matches(entry) && (filter == .all || (filter == .chosen) == entry.selected)
        }
        .sorted { $0.dateAdded > $1.dateAdded }
    }

    private func channels(_ catalog: [SyncCatalogEntry]) -> [(name: String, entries: [SyncCatalogEntry])] {
        Dictionary(grouping: catalog.filter(matches), by: \.uploader)
            .map { (name: $0.key, entries: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Why a video is chosen when it wasn't picked on its own.
    private func reason(for entry: SyncCatalogEntry, in selection: SyncSelection) -> String? {
        guard entry.selected, !selection.videoIDs.contains(entry.ytdlpID) else { return nil }
        return selection.channels.contains(entry.uploader) ? "Channel" : "Rule"
    }

    private func ruleBinding<Value>(_ keyPath: WritableKeyPath<SyncSelection, Value>) -> Binding<Value> {
        Binding(
            get: { (snapshot?.selection ?? SyncSelection())[keyPath: keyPath] },
            set: { value in update { $0[keyPath: keyPath] = value } }
        )
    }

    private func update(_ change: (inout SyncSelection) -> Void) {
        guard var selection = snapshot?.selection else { return }
        change(&selection)
        save(selection)
    }

    private func toggle(_ entry: SyncCatalogEntry) {
        guard var selection = snapshot?.selection, let catalog = snapshot?.catalog else { return }
        let items = catalog.map(\.asVideoItem)
        if entry.selected {
            selection.videoIDs.remove(entry.ytdlpID)
            if SyncMerge.selectedIDs(selection, in: items).contains(entry.ytdlpID) {
                selection.excludedVideoIDs.insert(entry.ytdlpID)
            }
        } else {
            selection.excludedVideoIDs.remove(entry.ytdlpID)
            selection.videoIDs.insert(entry.ytdlpID)
        }
        save(selection)
    }

    private func toggleChannel(_ name: String) {
        guard var selection = snapshot?.selection, let catalog = snapshot?.catalog else { return }
        let ids = catalog.filter { $0.uploader == name }.map(\.ytdlpID)
        if selection.channels.contains(name) {
            selection.channels.remove(name)
            selection.videoIDs.subtract(ids)
        } else {
            selection.channels.insert(name)
            selection.excludedVideoIDs.subtract(ids)
        }
        save(selection)
    }

    /// Updates the list right away, then saves on the Mac (which starts a sync).
    private func save(_ selection: SyncSelection) {
        guard var current = snapshot, let libraryID = current.library?.id else { return }
        current.selection = selection
        let chosen = SyncMerge.selectedIDs(selection, in: current.catalog.map(\.asVideoItem))
        current.catalog = current.catalog.map { var entry = $0; entry.selected = chosen.contains(entry.ytdlpID); return entry }
        snapshot = current
        Task {
            do {
                try await sync.updateSelection(selection, on: peer, libraryID: libraryID)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// How much the chosen videos take, against the iPhone's free space.
private struct StorageBar: View {
    let catalog: [SyncCatalogEntry]
    let onPhone: Set<String>

    var body: some View {
        let chosen = catalog.filter(\.selected)
        let chosenSize = chosen.reduce(Int64(0)) { $0 + $1.totalSize }
        let toCopy = chosen.filter { !onPhone.contains($0.ytdlpID) }.reduce(Int64(0)) { $0 + $1.totalSize }
        let free = PhoneSyncService.freeSpace(at: FileManager.default.temporaryDirectory)
        let capacity = max(Double(chosenSize - toCopy) + Double(free), 1)
        let tooBig = toCopy > free - 500_000_000

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(chosen.count) chosen").font(.headline)
                Text(MacDetailView.size(chosenSize)).foregroundStyle(.secondary)
                Spacer()
                Text("\(MacDetailView.size(free)) free").font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                let width = proxy.size.width
                HStack(spacing: 0) {
                    Rectangle().fill(Color.accentColor)
                        .frame(width: width * min(1, Double(chosenSize - toCopy) / capacity))
                    Rectangle().fill(tooBig ? Color.red : Color.accentColor.opacity(0.45))
                        .frame(width: width * min(1, Double(toCopy) / capacity))
                    Spacer(minLength: 0)
                }
                .frame(height: 8)
                .background(Color.secondary.opacity(0.2))
                .clipShape(.capsule)
            }
            .frame(height: 8)
            if toCopy > 0 {
                Text(tooBig ? "Not enough space for \(MacDetailView.size(toCopy)) more. Choose fewer videos."
                            : "\(MacDetailView.size(toCopy)) still to copy at the next sync.")
                    .font(.caption).foregroundStyle(tooBig ? .red : .secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct CatalogRow: View {
    let entry: SyncCatalogEntry
    let macID: String
    let reason: String?
    let onPhone: Bool
    let version: Int
    var showsCheck = true

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
                .frame(width: 96, height: 54)
                .clipShape(.rect(cornerRadius: 6))
                .overlay(alignment: .bottomTrailing) {
                    if entry.duration > 0 {
                        let duration = entry.duration
                        Text(Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.black.opacity(0.75), in: .rect(cornerRadius: 3))
                            .padding(3)
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.subheadline).lineLimit(2)
                HStack(spacing: 4) {
                    Text("\(entry.uploader) · \(MacDetailView.size(entry.totalSize))").lineLimit(1)
                    if onPhone { Image(systemName: "iphone").accessibilityLabel("On this iPhone") }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: .capsule)
                        .foregroundStyle(.tint)
                }
            }
            Spacer(minLength: 0)
            if showsCheck { CheckCircle(state: entry.selected ? .on : .off) }
        }
        .contentShape(.rect)
    }

    @ViewBuilder
    private var thumbnail: some View {
        let url = PhoneSyncService.thumbnailURL(macID: macID, ytdlpID: entry.ytdlpID)
        if FileManager.default.fileExists(atPath: url.path) {
            ThumbnailView(path: url.path).id("\(url.path)-\(version)")
        } else {
            ZStack {
                Color.secondary.opacity(0.15)
                Image(systemName: "play.rectangle").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ChannelBadge: View {
    let name: String
    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.headline)
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(Color(hue: Double(name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % 360) / 360, saturation: 0.45, brightness: 0.75), in: .circle)
    }
}

private struct CheckCircle: View {
    enum State { case off, partial, on }
    let state: State
    var body: some View {
        Image(systemName: state == .on ? "checkmark.circle.fill" : state == .partial ? "minus.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(state == .off ? AnyShapeStyle(Color.secondary.opacity(0.5)) : AnyShapeStyle(.tint))
            .contentTransition(.symbolEffect(.replace))
            .accessibilityLabel(state == .on ? "Chosen" : "Not chosen")
    }
}

extension SyncCatalogEntry {
    /// Enough of a library item for `SyncMerge.selectedIDs` (rules use date added and progress).
    var asVideoItem: VideoItem {
        var item = VideoItem(ytdlpID: ytdlpID, title: title, uploader: uploader, uploaderID: uploader,
                             uploadDate: uploadDate, duration: duration, description: "", tags: [],
                             viewCount: nil, likeCount: nil, status: .downloaded)
        item.videoFilePath = files.first
        item.dateAdded = dateAdded
        item.watchProgress = progress
        item.videoFileSize = totalSize
        return item
    }
}
