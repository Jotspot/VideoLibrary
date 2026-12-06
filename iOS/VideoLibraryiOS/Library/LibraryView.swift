import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(PhoneLibraryStore.self) private var store
    @Environment(PlayerPresenter.self) private var presenter
    @Environment(PhoneSyncService.self) private var sync
    @Environment(PhoneLibraries.self) private var libraries
    @State private var copying: String?
    @State private var copyError: String?
    @State private var managingLibraries = false
    @AppStorage("librarySort") private var sort = PhoneLibraryStore.Sort.dateAdded
    @State private var search = ""
    @State private var pendingDelete: [VideoItem] = []
    @State private var isSelecting = false
    @State private var selection = Set<UUID>()
    @State private var showingStorage = false
    /// Optimize Storage for chosen videos (selection bar, a video's menu).
    @State private var optimizing: OptimizeChoice?
    @State private var addingVideo = false
    @State private var package: SharedPackage?
    @State private var preparingPackage = false
    @State private var importingFiles = false
    @State private var choosingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importStatus: String?
    /// Shows the Downloads tab after a download is added.
    var showDownloads: () -> Void

    init(showDownloads: @escaping () -> Void = {}) {
        self.showDownloads = showDownloads
    }

    var body: some View {
        let visible = store.visibleItems(search: search, sort: sort)
        ScrollView {
            if store.items.isEmpty {
                ContentUnavailableView(
                    "No Videos Yet",
                    systemImage: "film.stack",
                    description: Text("Videos you download appear here. You can also copy a VideoLibrary folder into this app in the Files app.")
                )
                .padding(.top, 80)
            } else if visible.isEmpty {
                ContentUnavailableView.search(text: search).padding(.top, 80)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260, maximum: 420), spacing: 14)], spacing: 14) {
                    ForEach(visible) { item in
                        Button {
                            if isSelecting {
                                if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
                            } else {
                                presenter.play(item)
                            }
                        } label: {
                            VideoCard(item: item, resolution: store.resolutionLabels[item.id],
                                      sending: sync.pendingSends.contains(item.ytdlpID))
                                .overlay(alignment: .topTrailing) {
                                    if isSelecting {
                                        Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title2)
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, selection.contains(item.id) ? Color.accentColor : .black.opacity(0.35))
                                            .shadow(radius: 2)
                                            .padding(8)
                                    }
                                }
                                .opacity(isSelecting && !selection.contains(item.id) ? 0.75 : 1)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { if !isSelecting { menu(for: item) } }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle(libraries.locations.count > 1 ? libraries.current.name : "Library")
        .searchable(text: $search, prompt: "Search titles and channels")
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    let ids = Set(visible.map(\.id))
                    Button(ids.isSubset(of: selection) ? "Deselect All" : "Select All") {
                        if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { endSelecting() }.fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    let chosen = store.items.filter { selection.contains($0.id) }
                    if !sync.peers.isEmpty {
                        Button { sync.send(chosen); endSelecting() } label: {
                            Label("Send to Mac", systemImage: "desktopcomputer.and.arrow.down")
                        }
                        .disabled(chosen.isEmpty)
                    }
                    Button { optimizing = OptimizeChoice(ids: Set(chosen.map(\.id))) } label: {
                        Label("Optimize Storage", systemImage: "wand.and.sparkles")
                    }
                    .disabled(chosen.isEmpty)
                    Spacer()
                    Text(chosen.isEmpty ? "Select Videos" : "\(chosen.count) · \(Self.size(of: chosen))")
                        .font(.subheadline.monospacedDigit())
                    Spacer()
                    Button(role: .destructive) { pendingDelete = chosen } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .disabled(chosen.isEmpty)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { addingVideo = true } label: { Label("Add Video", systemImage: "plus") }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Library", selection: Binding(get: { libraries.currentID }, set: { libraries.open($0) })) {
                            ForEach(libraries.locations) { location in
                                Label(location.name + (libraries.unavailable.contains(location.id) ? " (not connected)" : ""),
                                      systemImage: location.isBuiltIn ? "iphone" : "externaldrive")
                                    .tag(location.id)
                            }
                        }
                        Divider()
                        Button { managingLibraries = true } label: { Label("Manage Libraries…", systemImage: "folder.badge.gearshape") }
                    } label: {
                        Label("Libraries", systemImage: libraries.current.isBuiltIn ? "iphone" : "externaldrive")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if !store.items.isEmpty {
                            Button { isSelecting = true } label: { Label("Select Videos", systemImage: "checkmark.circle") }
                            Button { showingStorage = true } label: { Label("Free Up Space…", systemImage: "internaldrive") }
                            Divider()
                        }
                        Button { importingFiles = true } label: { Label("Import from Files…", systemImage: "folder") }
                        Button { choosingPhotos = true } label: { Label("Import from Photos…", systemImage: "photo.on.rectangle") }
                        Divider()
                        Picker("Sort By", selection: $sort) {
                            ForEach(PhoneLibraryStore.Sort.allCases) { Text($0.label).tag($0) }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
            }
        }
        .toolbar(isSelecting ? .hidden : .automatic, for: .tabBar)
        .sheet(isPresented: $showingStorage) { NavigationStack { StorageView() } }
        .sheet(item: $optimizing) { choice in
            NavigationStack { OptimizeStorageView(limitedTo: choice.ids) }
        }
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.movie, .video], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task { await importVideos(urls, temporary: false) }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photoItems, matching: .videos)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task {
                importStatus = "Getting videos from Photos…"
                var urls: [URL] = []
                for item in items {
                    if let movie = try? await item.loadTransferable(type: ImportedMovie.self) { urls.append(movie.url) }
                }
                await importVideos(urls, temporary: true)
            }
        }
        .alert("Import", isPresented: Binding(get: { importStatus?.hasPrefix("Imported") == true || importStatus?.hasPrefix("No ") == true },
                                              set: { if !$0 { importStatus = nil } })) {
            Button("OK") { importStatus = nil }
        } message: { Text(importStatus ?? "") }
        .sheet(isPresented: $addingVideo) { AddVideoSheet(onAdded: showDownloads) }
        .sheet(isPresented: $managingLibraries) { NavigationStack { LibrariesView() } }
        .alert("Couldn't Copy", isPresented: Binding(get: { copyError != nil }, set: { if !$0 { copyError = nil } })) {
            Button("OK") {}
        } message: { Text(copyError ?? "") }
        .sheet(item: $package) { package in
            ActivitySheet(items: [package.url]).ignoresSafeArea()
        }
        .overlay {
            if preparingPackage {
                ProgressView("Preparing…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
            } else if let importStatus, !importStatus.hasPrefix("Imported"), !importStatus.hasPrefix("No ") {
                ProgressView(importStatus).padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
            } else if let copying {
                ProgressView(copying).padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } }),
            titleVisibility: .visible
        ) {
            Button(pendingDelete.count == 1 ? "Delete from iPhone" : "Delete \(pendingDelete.count) Videos", role: .destructive) {
                sync.delete(pendingDelete)
                pendingDelete = []
                endSelecting()
            }
        } message: {
            Text(deleteMessage)
        }
    }

    /// Copies videos into the library's Imported folder (the Mac's Import
    /// Videos › Copy): title from the file name, thumbnail from an early frame.
    /// They play and sync progress like any video but aren't sent to the Mac.
    private func importVideos(_ urls: [URL], temporary: Bool) async {
        guard !urls.isEmpty else { importStatus = "No videos were imported."; return }
        importStatus = "Importing…"
        let scoped = urls.map { $0.startAccessingSecurityScopedResource() }
        let root = store.root
        let result = await VideoImporter.importFiles(urls, into: root, copy: true) { done, total in
            Task { @MainActor in importStatus = "Importing \(done) of \(total)…" }
        }
        for (url, started) in zip(urls, scoped) where started { url.stopAccessingSecurityScopedResource() }
        if temporary { for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
        for item in result.items { store.upsert(item) }
        var summary = "Imported \(result.items.count) video\(result.items.count == 1 ? "" : "s")."
        if !result.unplayable.isEmpty {
            summary += " Skipped \(result.unplayable.count) this iPhone can't play (\(result.unplayable.prefix(3).joined(separator: ", ")))."
        }
        if !result.failed.isEmpty { summary += " Couldn't copy \(result.failed.joined(separator: ", "))." }
        DebugLog.write("Import: \(summary)", category: "library")
        importStatus = result.items.isEmpty && result.unplayable.isEmpty && result.failed.isEmpty ? "No videos were imported." : summary
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete “\(pendingDelete[0].title)”?" : "Delete \(pendingDelete.count) videos (\(Self.size(of: pendingDelete)))?"
    }

    private var deleteMessage: String {
        var text = "The videos and their captions are removed from this iPhone. Copies on your Mac aren't affected."
        if pendingDelete.contains(where: sync.cameFromMac) {
            text += " Videos that came from the Mac won't be sent again."
        }
        return text
    }

    private func endSelecting() {
        isSelecting = false
        selection = []
    }

    static func size(of items: [VideoItem]) -> String {
        let bytes = items.reduce(Int64(0)) { total, item in
            total + (item.videoFileSize ?? item.videoFilePath.map { PhoneSyncService.size(of: $0) } ?? 0)
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @ViewBuilder
    private func menu(for item: VideoItem) -> some View {
        if item.watchProgressFraction > 0 {
            Button {
                store.updateWatchProgress(for: item.id, seconds: 0)
                var restarted = item
                restarted.watchProgress = 0
                presenter.play(restarted)
            } label: {
                Label("Play from Beginning", systemImage: "backward.end.fill")
            }
        }
        if let url = item.videoURL {
            ShareLink(item: url) { Label("Share Video File…", systemImage: "square.and.arrow.up") }
            Button {
                prepareAirDrop(item)
            } label: {
                Label("Send with AirDrop…", systemImage: "dot.radiowaves.left.and.right")
            }
        }
        if !sync.peers.isEmpty, !item.ytdlpID.hasPrefix("local-"), item.infoJSONPath != nil {
            if sync.pendingSends.contains(item.ytdlpID) {
                Button { sync.cancelSend(item) } label: {
                    Label("Don't Send to Mac", systemImage: "xmark.circle")
                }
            } else if !sync.isOnMac(item) {
                Button { sync.send(item) } label: {
                    Label("Send to Mac", systemImage: "desktopcomputer.and.arrow.down")
                }
            }
        }
        let others = libraries.locations.filter { $0.id != libraries.currentID && !libraries.unavailable.contains($0.id) }
        if !others.isEmpty {
            Menu {
                ForEach(others) { target in
                    Button(target.name) { copy(item, to: target) }
                }
            } label: {
                Label("Copy to Library", systemImage: "externaldrive.badge.plus")
            }
        }
        if item.videoFilePath != nil, !["mp3", "m4a"].contains((item.videoFilePath! as NSString).pathExtension.lowercased()) {
            Button { optimizing = OptimizeChoice(ids: [item.id]) } label: {
                Label("Optimize Storage…", systemImage: "wand.and.sparkles")
            }
        }
        Button {
            isSelecting = true
            selection = [item.id]
        } label: {
            Label("Select", systemImage: "checkmark.circle")
        }
        Divider()
        let channel = store.items.filter { $0.uploader == item.uploader }
        if channel.count > 1 {
            Button(role: .destructive) { pendingDelete = channel } label: {
                Label("Delete All \(channel.count) from \(item.uploader)…", systemImage: "person.crop.circle.badge.minus")
            }
        }
        Button(role: .destructive) { pendingDelete = [item] } label: {
            Label("Delete", systemImage: "trash")
        }
    }
}

extension LibraryView {
    private func copy(_ item: VideoItem, to target: PhoneLibraries.Location) {
        copying = "Copying to \(target.name)…"
        Task {
            defer { copying = nil }
            do {
                try await libraries.copy([item], to: target) { _ in }
            } catch {
                copyError = error.localizedDescription
            }
        }
    }

    /// Packs the video with its captions and position (`.vlvideo`) for AirDrop to the Mac.
    private func prepareAirDrop(_ item: VideoItem) {
        preparingPackage = true
        let root = store.root
        Task {
            defer { preparingPackage = false }
            if let url = try? await Task.detached { try VideoPackage.makeTemporaryPackage(for: item, root: root) }.value {
                package = SharedPackage(url: url)
            }
        }
    }
}

struct SharedPackage: Identifiable {
    let url: URL
    var id: URL { url }
}

/// The system share sheet (AirDrop) for files made on demand.
struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct VideoCard: View {
    let item: VideoItem
    var resolution: String?
    var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { ThumbnailView(path: item.thumbnailPath) }
                .clipped()
                .overlay(alignment: .topLeading) {
                    if sending {
                        Label("Waiting to send to Mac", systemImage: "desktopcomputer.and.arrow.down")
                            .labelStyle(.iconOnly)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(Color.accentColor.opacity(0.9), in: .circle)
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 4) {
                        if let resolution {
                            badge(resolution, emphasized: resolution == "4K" || resolution == "1440p")
                        }
                        badge(item.formattedDuration(), emphasized: false)
                    }
                    .padding(8)
                }
                .overlay(alignment: .bottom) {
                    // Watch progress along the thumbnail's bottom edge, like YouTube.
                    if item.watchProgressFraction > 0 && item.watchProgressFraction < 1 {
                        GeometryReader { proxy in
                            Rectangle().fill(.red)
                                .frame(width: proxy.size.width * item.watchProgressFraction, height: 3)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2, reservesSpace: true)
                    .foregroundStyle(.primary)
                Text(detailLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.background.secondary, in: .rect(cornerRadius: 14))
        .clipShape(.rect(cornerRadius: 14))
        .contentShape(.rect(cornerRadius: 14))
    }

    /// "Channel · Oct 3, 2026 · 143.6 MB"
    private var detailLine: String {
        var parts = [item.uploader]
        if let uploaded = item.uploadDate { parts.append(uploaded.formatted(date: .abbreviated, time: .omitted)) }
        if let size = item.formattedVideoFileSize { parts.append(size) }
        return parts.joined(separator: " · ")
    }

    private func badge(_ text: String, emphasized: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(emphasized ? Color.accentColor.opacity(0.9) : Color.black.opacity(0.75), in: .rect(cornerRadius: 5))
    }
}

/// A video from the Photos picker, copied to a private temporary folder
/// (the picker's own file goes away when loading ends).
struct ImportedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return ImportedMovie(url: copy)
        }
    }
}

/// The videos Optimize Storage was opened for.
struct OptimizeChoice: Identifiable {
    let id = UUID()
    let ids: Set<UUID>
}
