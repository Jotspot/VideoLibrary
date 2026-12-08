import MediaPlayer
import SwiftUI
import UIKit

/// The Music tab: songs, albums, artists and folders, from Downloaded Music
/// and any folders added from Files.
struct MusicView: View {
    @Environment(PhoneMusicStore.self) private var music
    @Environment(MusicPlayerService.self) private var player
    @State private var section = Section.songs
    @State private var search = ""
    @State private var addingFolder = false
    @State private var error: String?

    enum Section: String, CaseIterable { case songs = "Songs", albums = "Albums", artists = "Artists", playlists = "Playlists" }

    private var songs: [Song] {
        music.songs.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            .matching(search: search)
    }

    private var isSearching: Bool { !search.allSatisfy(\.isWhitespace) }

    /// While searching, a playlist shows when its name matches or it holds a
    /// matching song; its page then lists just those songs.
    private func searched(_ name: String, _ tracks: [Song]) -> [Song]? {
        guard isSearching else { return tracks }
        let words = search.split(whereSeparator: \.isWhitespace)
        if words.allSatisfy({ name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }) { return tracks }
        let matches = tracks.matching(search: search)
        return matches.isEmpty ? nil : matches
    }

    var body: some View {
        List {
            if music.songs.isEmpty && !music.isScanning {
                ContentUnavailableView {
                    Label("No Music Yet", systemImage: "music.note")
                } description: {
                    Text("Download a video as audio only (in Add Video or Suggestions), or add a folder of songs from Files.")
                } actions: {
                    Button("Add a Folder…") { addingFolder = true }.buttonStyle(.borderedProminent)
                }
                .listRowBackground(Color.clear)
            } else {
                SwiftUI.Section {
                    Picker("Show", selection: $section) {
                        ForEach(Section.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    if section == .songs {
                        HStack(spacing: 12) {
                            Button { player.play(songs, shuffled: false) } label: {
                                Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                            }
                            Button { player.play(songs, shuffled: true) } label: {
                                Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 4, trailing: 0))
                    }
                }
                if isSearching, songs.isEmpty, section != .playlists {
                    ContentUnavailableView.search(text: search)
                        .listRowBackground(Color.clear)
                }
                switch section {
                case .songs: songList(songs)
                case .albums: albumList
                case .artists: artistList
                case .playlists: playlistList
                }
            }
            if music.isScanning {
                HStack { ProgressView(); Text(music.scanStatus).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Music")
        .searchable(text: $search, prompt: "Songs, artists, albums")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { addingFolder = true } label: { Label("Add Folder", systemImage: "folder.badge.plus") }
            }
        }
        .refreshable { await Task { await music.rescan() }.value }
        .task { await music.rescan() }
        .fileImporter(isPresented: $addingFolder, allowedContentTypes: [.folder]) { result in
            Task {
                do { try await music.addFolder(try result.get()) } catch { self.error = error.localizedDescription }
            }
        }
        .alert("Couldn't Add the Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }

    @ViewBuilder
    private func songList(_ list: [Song]) -> some View {
        ForEach(list) { song in
            SongRow(song: song) { player.play(list, startingAt: song) }
        }
    }

    private var albumList: some View {
        let albums = Dictionary(grouping: songs, by: \.albumKey).values
            .map { tracks in tracks.sorted { ($0.discNumber ?? 0, $0.trackNumber ?? 0) < ($1.discNumber ?? 0, $1.trackNumber ?? 0) } }
            .sorted { $0[0].album.localizedStandardCompare($1[0].album) == .orderedAscending }
        return ForEach(albums, id: \.first!.albumKey) { tracks in
            NavigationLink {
                SongListScreen(title: tracks[0].album.isEmpty ? "Unknown Album" : tracks[0].album, songs: tracks)
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(url: music.artworkURL(for: tracks[0]), size: 56)
                    VStack(alignment: .leading) {
                        Text(tracks[0].album.isEmpty ? "Unknown Album" : tracks[0].album).lineLimit(1)
                        Text("\(tracks[0].displayAlbumArtist) · \(tracks.count) songs").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    private var artistList: some View {
        let artists = Dictionary(grouping: songs, by: { $0.displayAlbumArtist.isEmpty ? "Unknown Artist" : $0.displayAlbumArtist })
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        return ForEach(artists, id: \.key) { artist, tracks in
            NavigationLink {
                SongListScreen(title: artist, songs: tracks.sorted { $0.album == $1.album ? ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) : $0.album < $1.album })
            } label: {
                LabeledContent(artist, value: "\(tracks.count)")
            }
        }
    }

    @ViewBuilder
    private var playlistList: some View {
        let liked = songs.filter(\.liked)
        if !liked.isEmpty {
            NavigationLink {
                SongListScreen(title: "Liked Songs", songs: liked)
            } label: {
                playlistLabel("Liked Songs", count: liked.count, icon: "heart.fill")
            }
        }
        let sorted = music.playlists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .filter { searched($0.name, music.tracks(in: $0)) != nil }
        ForEach(sorted.filter { !music.isFromMac($0) }) { playlist in
            playlistLink(playlist)
        }
        let fromMac = sorted.filter { music.isFromMac($0) }
        if !fromMac.isEmpty {
            SwiftUI.Section("From Mac") {
                ForEach(fromMac) { playlist in playlistLink(playlist) }
            }
        }
        SwiftUI.Section("Folders") { folderList }
    }

    private func playlistLink(_ playlist: MusicPlaylist) -> some View {
        let tracks = searched(playlist.name, music.tracks(in: playlist)) ?? []
        return NavigationLink {
            SongListScreen(title: playlist.name, songs: tracks)
        } label: {
            playlistLabel(playlist.name, count: tracks.count, icon: "music.note.list")
        }
    }

    private func playlistLabel(_ name: String, count: Int, icon: String) -> some View {
        Label {
            VStack(alignment: .leading) {
                Text(name)
                Text("\(count) song\(count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon)
        }
    }

    private var folderList: some View {
        ForEach(music.sources.filter { source in !isSearching || songs.contains { $0.sourceID == source.id } }) { source in
            let tracks = songs.filter { $0.sourceID == source.id }
            NavigationLink {
                SongListScreen(title: source.name, songs: tracks.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
            } label: {
                Label {
                    VStack(alignment: .leading) {
                        Text(source.name)
                        Text("\(tracks.count) songs").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: source.id == PhoneMusicStore.downloadedSourceID ? "arrow.down.circle"
                          : source.id == PhoneMusicStore.macSourceID ? "desktopcomputer" : "folder")
                }
            }
            .swipeActions {
                if source.id != PhoneMusicStore.downloadedSourceID, source.id != PhoneMusicStore.macSourceID {
                    Button("Remove", role: .destructive) { music.remove(source) }
                }
            }
        }
    }
}

struct SongListScreen: View {
    @Environment(MusicPlayerService.self) private var player
    let title: String
    let songs: [Song]

    var body: some View {
        List {
            HStack(spacing: 12) {
                Button { player.play(songs, shuffled: false) } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity) }
                Button { player.play(songs, shuffled: true) } label: { Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.bordered)
            .listRowBackground(Color.clear)
            ForEach(songs) { song in
                SongRow(song: song) { player.play(songs, startingAt: song) }
            }
        }
        .navigationTitle(title)
    }
}

struct SongRow: View {
    @Environment(PhoneMusicStore.self) private var music
    @Environment(MusicPlayerService.self) private var player
    let song: Song
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                ArtworkView(url: music.artworkURL(for: song), size: 44)
                    .overlay {
                        if player.current?.id == song.id {
                            Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                .font(.caption).foregroundStyle(.white)
                                .frame(width: 44, height: 44).background(.black.opacity(0.45), in: .rect(cornerRadius: 6))
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).lineLimit(1)
                        .foregroundStyle(player.current?.id == song.id ? Color.accentColor : .primary)
                    Text([song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if song.liked { Image(systemName: "heart.fill").font(.caption).foregroundStyle(.pink) }
                Text(song.formattedDuration).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { player.playNext([song]) } label: { Label("Play Next", systemImage: "text.insert") }
            Button { player.addToQueue([song]) } label: { Label("Add to Queue", systemImage: "text.append") }
            Button { music.toggleLike(song) } label: {
                Label(song.liked ? "Unlike" : "Like", systemImage: song.liked ? "heart.slash" : "heart")
            }
        }
        .swipeActions(edge: .leading) {
            Button { player.playNext([song]) } label: { Label("Play Next", systemImage: "text.insert") }.tint(.orange)
        }
    }
}

struct ArtworkView: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        Group {
            if let url, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [.pink.opacity(0.6), .purple.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size > 100 ? 14 : 6))
    }
}

/// The bar under the tabs while music plays (iOS 26 tab bar accessory).
struct NowPlayingAccessory: View {
    @Environment(PhoneMusicStore.self) private var music
    @Environment(MusicPlayerService.self) private var player
    @State private var expanded = false

    var body: some View {
        if let song = player.current {
            HStack(spacing: 10) {
                ArtworkView(url: music.artworkURL(for: song), size: 32)
                VStack(alignment: .leading, spacing: 0) {
                    Text(song.title).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(song.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { player.togglePlayPause() } label: { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill") }
                Button { player.next() } label: { Image(systemName: "forward.fill") }
            }
            .font(.title3)
            .padding(.horizontal, 14)
            .contentShape(.rect)
            .onTapGesture { expanded = true }
            .sheet(isPresented: $expanded) { NowPlayingSheet() }
        }
    }
}

struct NowPlayingSheet: View {
    @Environment(PhoneMusicStore.self) private var music
    @Environment(MusicPlayerService.self) private var player
    @State private var scrub: Double?

    var body: some View {
        @Bindable var player = player
        VStack(spacing: 22) {
            Capsule().fill(.secondary.opacity(0.4)).frame(width: 40, height: 5).padding(.top, 8)
            if let song = player.current {
                ArtworkView(url: music.artworkURL(for: song), size: 300)
                    .shadow(radius: 20, y: 10)
                    .scaleEffect(player.isPlaying ? 1 : 0.88)
                    .animation(.spring, value: player.isPlaying)
                HStack {
                    VStack(alignment: .leading) {
                        Text(song.title).font(.title3.bold()).lineLimit(1)
                        Text(song.artist).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button { music.toggleLike(song) } label: {
                        Image(systemName: music.songs.first { $0.id == song.id }?.liked == true ? "heart.fill" : "heart")
                            .font(.title2).foregroundStyle(.pink)
                    }
                }
                VStack(spacing: 4) {
                    Slider(value: Binding(get: { scrub ?? player.currentTime }, set: { scrub = $0 }),
                           in: 0...max(player.duration, 1)) { editing in
                        if !editing, let scrub { player.seek(to: scrub); self.scrub = nil }
                    }
                    HStack {
                        Text(PlayerSession.format(scrub ?? player.currentTime))
                        Spacer()
                        Text("-" + PlayerSession.format(max(0, player.duration - (scrub ?? player.currentTime))))
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 44) {
                    Button { player.isShuffled.toggle() } label: {
                        Image(systemName: "shuffle").foregroundStyle(player.isShuffled ? Color.accentColor : .secondary)
                    }
                    Button { player.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 44))
                    }
                    Button { player.next() } label: { Image(systemName: "forward.fill").font(.title) }
                    Button { player.repeatMode = player.repeatMode.next } label: {
                        Image(systemName: player.repeatMode.symbol).foregroundStyle(player.repeatMode == .off ? .secondary : Color.accentColor)
                    }
                }
                .foregroundStyle(.primary)
                if !player.upNext.isEmpty {
                    List {
                        SwiftUI.Section("Up Next") {
                            ForEach(player.upNext) { next in
                                Button { player.jump(to: next) } label: {
                                    HStack {
                                        ArtworkView(url: music.artworkURL(for: next), size: 36)
                                        Text(next.title).lineLimit(1)
                                        Spacer()
                                        Text(next.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listStyle(.plain)
                } else {
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 24)
        .presentationDragIndicator(.hidden)
    }
}
