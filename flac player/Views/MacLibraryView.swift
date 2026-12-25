#if os(macOS)
import SwiftUI
import AppKit

struct MacLibraryActions {
    let search: () -> Void
    let equalizer: () -> Void
    let queue: () -> Void
}

extension FocusedValues {
    @Entry var macLibraryActions: MacLibraryActions?
}

struct MacLibraryView: View {
    @Environment(MusicLibrary.self) private var library
    @AppStorage("MacLibrarySelection") private var selected = "albums"
    @State private var showingPlayer = false
    @State private var showingQueue = false
    @State private var showingEQ = false
    @State private var showingFolders = false
    @State private var searchPresented = false
    @State private var query = ""
    @State private var editingPlaylist = false
    @State private var renamingPlaylist: Playlist?
    @State private var playlistName = ""
    @State private var detailReset = UUID()

    private enum SectionID: String, CaseIterable {
        case albums, artists, songs, recentlyAdded, recentlyPlayed, mostPlayed

        var label: (title: String, icon: String) {
            switch self {
            case .albums: ("Albums", "square.stack")
            case .artists: ("Artists", "person.crop.circle")
            case .songs: ("Songs", "music.note")
            case .recentlyAdded: ("Recently Added", "plus.circle")
            case .recentlyPlayed: ("Recently Played", "clock")
            case .mostPlayed: ("Most Played", "chart.bar")
            }
        }
    }

    var body: some View {
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("MacLibraryView body")
        #endif
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
        } detail: {
            NavigationStack {
                Group {
                    if !term.isEmpty { searchResults }
                    else if showingPlayer { MacNowPlaying() }
                    else { libraryContent }
                }
                .toolbar {
                    ToolbarItemGroup {
                        Button(showingPlayer ? "Back to Library" : "Now Playing", systemImage: showingPlayer ? "square.stack" : "music.note") {
                            if showingPlayer { showingPlayer = false } else { showNowPlaying() }
                        }
                        Button(showingQueue ? "Hide Queue" : "Show Queue", systemImage: "list.bullet") { showingQueue.toggle() }
                    }
                }
            }
            .id(selected)
            .id(detailReset)
        }
        .searchable(text: $query, isPresented: $searchPresented, prompt: "Songs, albums, artists")
        .inspector(isPresented: $showingQueue) {
            QueueView(closeInspector: { showingQueue = false })
                .inspectorColumnWidth(min: 250, ideal: 300, max: 450)
        }
        .focusedSceneValue(\.macLibraryActions, MacLibraryActions(
            search: {
                detailReset = UUID()
                searchPresented = true
            },
            equalizer: { showingEQ = true },
            queue: { showingQueue.toggle() }
        ))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: 80).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            MacPlayBar(openPlayer: showNowPlaying, toggleQueue: { showingQueue.toggle() })
                .padding([.horizontal, .bottom], 12)
        }
        .sheet(isPresented: $showingEQ) { EQPresetBrowser() }
        .sheet(isPresented: $showingFolders) { MusicFoldersView() }
        .alert(renamingPlaylist == nil ? "New Playlist" : "Rename Playlist", isPresented: $editingPlaylist) {
            TextField("Playlist name", text: $playlistName)
            Button(renamingPlaylist == nil ? "Create" : "Save") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let playlist = renamingPlaylist { library.renamePlaylist(playlist, name: name) }
                else { selected = playlistKey(library.createPlaylist(name: name)); showingPlayer = false }
            }.disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .frame(minWidth: 620, minHeight: 480)
    }

    private var sidebar: some View {
        List(selection: Binding<String?>(get: { selected }, set: { choice in
            guard let choice else { return }
            selected = choice
            showingPlayer = false
            query = ""
            searchPresented = false
        })) {
            Section("Library") {
                ForEach(SectionID.allCases, id: \.self) { section in
                    Label(section.label.title, systemImage: section.label.icon).tag(section.rawValue)
                }
            }
            Section("Playlists") {
                ForEach(library.playlists) { playlist in
                    Label(playlist.name, systemImage: "music.note.list")
                        .tag(playlistKey(playlist))
                        .dropDestination(for: String.self) { encoded, _ in
                            let songs = encoded.flatMap { MacLibraryDrag.songIDs(from: $0) }.compactMap { library.song(withID: $0) }
                            guard !songs.isEmpty else { return false }
                            library.addSongs(songs, to: playlist)
                            return true
                        }
                        .collectionActions(library.songsForPlaylist(playlist), extra: {
                            Button("Rename", systemImage: "pencil") { editPlaylist(playlist) }
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                if selected == playlistKey(playlist) { selected = SectionID.albums.rawValue }
                                library.deletePlaylist(playlist)
                            }
                        })
                }
                Button("New Playlist", systemImage: "plus") { editPlaylist(nil) }.buttonStyle(.plain)
            }
            Section("Sources") {
                ForEach(library.folders) { folder in
                    let online = library.isReachable(folder)
                    Label {
                        VStack(alignment: .leading) {
                            Text(folder.name).lineLimit(1)
                            Text(online ? "Online" : "Offline").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: online ? "folder" : "folder.badge.questionmark") }
                    .tag(sourceKey(folder))
                }
                Button("Manage Folders", systemImage: "folder.badge.plus") { showingFolders = true }.buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchResults: some View {
        let songs = library.songs.filter { song in
            [song.title, song.artist, song.album].contains { $0.localizedCaseInsensitiveContains(term) }
        }
        let albums = library.albums.filter { $0.title.localizedCaseInsensitiveContains(term) || $0.artist.localizedCaseInsensitiveContains(term) }
        return VStack(alignment: .leading) {
            if !albums.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(albums) { album in albumLink(album).frame(width: 130) }
                    }.padding(12)
                }.frame(height: 190)
            }
            if !songs.isEmpty { MacSongTable(songs: songs) }
            else if albums.isEmpty { ContentUnavailableView.search(text: term) }
        }.navigationTitle("Search")
    }

    @ViewBuilder private var libraryContent: some View {
        if let playlist = library.playlists.first(where: { playlistKey($0) == selected }) {
            PlaylistDetailView(playlist: playlist).id(playlist.id)
        } else if let folder = library.folders.first(where: { sourceKey($0) == selected }) {
            songPage(folder.name, songs: library.songs.filter { $0.sourceID == folder.id.uuidString })
        } else {
            switch SectionID(rawValue: selected) ?? .albums {
            case .albums:
                albumGrid(library.albums).navigationTitle("Albums")
            case .artists:
                List(library.artists, id: \.self) { artist in
                    NavigationLink(artist) {
                        albumGrid(library.albums.filter { $0.artist == artist }).navigationTitle(artist)
                    }
                }.navigationTitle("Artists")
            case .songs: songPage("Songs", songs: library.songs)
            case .recentlyAdded: songPage("Recently Added", songs: library.recentlyAdded)
            case .recentlyPlayed: songPage("Recently Played", songs: library.recentlyPlayed)
            case .mostPlayed: songPage("Most Played", songs: library.mostPlayed)
            }
        }
    }

    private func songPage(_ title: String, songs: [Song]) -> some View {
        MacSongTable(songs: songs).navigationTitle(title)
    }

    private func albumGrid(_ albums: [Album]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 20)], spacing: 24) {
                ForEach(albums) { album in albumLink(album) }
            }.padding(24)
        }.overlay {
            if albums.isEmpty {
                ContentUnavailableView {
                    Label("No Albums", systemImage: "music.note")
                } actions: {
                    Button("Manage Music Folders") { showingFolders = true }
                }
            }
        }
    }

    private func albumLink(_ album: Album) -> some View {
        NavigationLink { AlbumDetailView(album: album) } label: { AlbumCard(album: album) }
            .buttonStyle(.plain)
            .collectionActions(album.songs)
            .draggable(MacLibraryDrag.encode(album.songs))
    }

    private func playlistKey(_ playlist: Playlist) -> String { "playlist:\(playlist.id.uuidString)" }
    private func sourceKey(_ folder: MusicFolder) -> String { "source:\(folder.id.uuidString)" }

    private func editPlaylist(_ playlist: Playlist?) {
        renamingPlaylist = playlist
        playlistName = playlist?.name ?? ""
        editingPlaylist = true
    }

    private func showNowPlaying() {
        query = ""
        searchPresented = false
        detailReset = UUID()
        showingPlayer = true
    }
}

private enum MacLibraryDrag {
    static func encode(_ songs: [Song]) -> String {
        guard let data = try? JSONEncoder().encode(songs.map(\.id)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func songIDs(from value: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(value.utf8))) ?? []
    }
}

private struct MacSongTable: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    @State private var selection = Set<String>()
    @State private var sortOrder: [KeyPathComparator<Row>] = []
    @State private var rows: [Row] = []
    @State private var playlistSongs: [Song] = []
    @State private var addingToPlaylist = false
    let songs: [Song]

    private struct Row: Identifiable {
        let song: Song
        let plays: Int
        var id: String { song.id }
        var track: Int { song.trackNumber ?? 0 }
        var title: String { song.titleSort }
        var artist: String { song.artistSort }
        var album: String { song.albumSort }
        var duration: TimeInterval { song.duration }
        var format: String { song.formatName }
    }

    private struct RowInputs: Equatable {
        var songs: [Song]
        var revision: Int
        var playStats: [String: PlayStats]
        var sortOrder: [KeyPathComparator<Row>]
    }

    var body: some View {
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("MacSongTable body")
        #endif
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("#", sortUsing: KeyPathComparator(\Row.track)) { row in
                Text(row.song.trackNumber.map(String.init) ?? "–")
            }
                .width(min: 32, ideal: 44, max: 60)
            TableColumn("Title", value: \.title) { row in
                HStack {
                    if player.currentSong?.id == row.id {
                        Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel(player.isPlaying ? "Now playing" : "Playback paused")
                    }
                    Text(row.song.title).fontWeight(.medium).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .draggable(MacLibraryDrag.encode([row.song]))
                .opacity(row.song.isAvailable ? 1 : 0.5)
                .accessibilityHint(row.song.isAvailable ? "" : "Source unavailable")
            }.width(min: 100, ideal: 175)
            TableColumn("Artist", value: \.artist) { Text($0.song.artist) }.width(min: 70, ideal: 120)
            TableColumn("Album", value: \.album) { Text($0.song.album) }.width(min: 70, ideal: 120)
            TableColumn("Time", sortUsing: KeyPathComparator(\Row.duration)) { Text($0.song.durationFormatted).monospacedDigit() }
                .width(min: 52, ideal: 60, max: 80)
            TableColumn("Format", value: \.format).width(min: 50, ideal: 62)
            TableColumn("Plays", sortUsing: KeyPathComparator(\Row.plays)) { Text(String($0.plays)).monospacedDigit() }
                .width(min: 44, ideal: 54, max: 70)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            let selected = rows.filter { ids.contains($0.id) }.map(\.song)
            if !selected.isEmpty {
                Button("Play") { play(rows, ids: ids) }
                Button("Play Next") { player.playNext(selected) }
                Button("Add to Queue") { player.addToQueue(selected) }
                Button("Add to Playlist…") { playlistSongs = selected; addingToPlaylist = true }
            }
        } primaryAction: { ids in
            play(rows, ids: ids)
        }
        .onKeyPress(.return) {
            guard !selection.isEmpty else { return .ignored }
            play(rows, ids: selection)
            return .handled
        }
        .overlay {
            if rows.isEmpty { ContentUnavailableView("No Songs", systemImage: "music.note").allowsHitTesting(false) }
        }
        .sheet(isPresented: $addingToPlaylist) { AddToPlaylistView(songs: playlistSongs) }
        .onChange(of: RowInputs(songs: songs, revision: library.songsRevision, playStats: library.playStats,
                                 sortOrder: sortOrder), initial: true) { _, inputs in
            #if DEBUG
            let interval = PlaybackUITrace.signposter.beginInterval("MacSongTable build rows")
            defer { PlaybackUITrace.signposter.endInterval("MacSongTable build rows", interval) }
            #endif
            let updated = inputs.songs.map { Row(song: $0, plays: inputs.playStats[$0.id]?.playCount ?? 0) }
            rows = inputs.sortOrder.isEmpty ? updated : updated.sorted(using: inputs.sortOrder)
            selection.formIntersection(Set(rows.map(\.id)))
        }
    }

    private func play(_ rows: [Row], ids: Set<String>) {
        let picked = rows.filter { ids.contains($0.id) && $0.song.isAvailable }
        if picked.count > 1 { player.play(songs: picked.map(\.song)) }
        else if let id = picked.first?.id, let index = rows.firstIndex(where: { $0.id == id }) {
            player.play(songs: rows.map(\.song), startAt: index)
        }
    }
}

private struct MacNowPlaying: View {
    @Environment(FLACPlayer.self) private var player
    @State private var addingToPlaylist = false
    @State private var backdrop: CGImage?

    private struct BackdropRequest: Hashable {
        let id: String
        let modified: Date?
    }

    var body: some View {
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("MacNowPlaying body")
        #endif
        GeometryReader { geometry in
            if let song = player.currentSong {
                ScrollView {
                    VStack(spacing: 16) {
                        ArtworkView(artwork: player.currentArtwork,
                                    size: min(player.isPlaying ? 380 : 308, max(0, geometry.size.width - 56)), cornerRadius: 12)
                            .shadow(color: .black.opacity(0.32), radius: 18, y: 9)
                            .animation(.easeInOut(duration: 0.22), value: player.isPlaying)
                            .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                                if value.translation.width < -50 { player.next() }
                                else if value.translation.width > 50 { player.previous() }
                            })
                        Text(song.title).font(.title2.bold())
                        Text("\(song.artist) · \(song.album)").foregroundStyle(.secondary)
                        Text("\(song.formatName) · \(song.bitDepth)-bit / \(String(format: "%g", song.sampleRate / 1000)) kHz")
                            .font(.caption).foregroundStyle(.secondary)
                        nowPlayingOptions
                        if let lyrics = song.lyrics, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(lyrics).font(.title3).lineSpacing(7).textSelection(.enabled)
                        } else {
                            Text("No lyrics available").foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(28).frame(maxWidth: .infinity)
                }
                .background {
                    ZStack {
                        Color.black
                        if let art = backdrop {
                            Image(decorative: art, scale: 1).resizable().scaledToFill()
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .clipped().overlay(Color.black.opacity(0.62))
                        }
                    }.clipped().accessibilityHidden(true)
                }
                .environment(\.colorScheme, .dark)
                .task(id: BackdropRequest(id: song.id, modified: song.modified)) {
                    backdrop = nil
                    let image = await Task.detached(priority: .utility) { song.loadArtworkBackdrop() }.value
                    if !Task.isCancelled { backdrop = image }
                }
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "music.note")
            }
        }.navigationTitle("Now Playing")
            .sheet(isPresented: $addingToPlaylist) {
                if let song = player.currentSong { AddToPlaylistView(songs: [song]) }
            }
    }

    private var nowPlayingOptions: some View {
        HStack {
            Button { player.toggleShuffle() } label: {
                Label("Shuffle", systemImage: "shuffle")
                    .foregroundStyle(player.shuffleEnabled ? Color.primary : Color.secondary)
            }
            Button { player.cycleRepeatMode() } label: {
                Label(player.repeatMode == .one ? "Repeat One" : "Repeat", systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(player.repeatMode == .off ? Color.secondary : Color.primary)
            }
            Menu("Playback Options", systemImage: "ellipsis.circle") {
                Button("Add to Playlist…") { addingToPlaylist = true }
                Menu("Sleep Timer", systemImage: "moon") {
                    Button("Off") { player.cancelSleepTimer() }
                    ForEach([15, 30, 45, 60], id: \.self) { minutes in
                        Button("\(minutes) minutes") { player.setSleepTimer(minutes: Double(minutes)) }
                    }
                    Button("End of Track") { player.sleepAfterCurrentTrack() }
                }
                Menu("ReplayGain", systemImage: "waveform") {
                    Picker("ReplayGain", selection: Binding(get: { player.replayGainMode }, set: { player.replayGainMode = $0 })) {
                        ForEach(ReplayGainMode.allCases, id: \.self) { mode in Text(mode.rawValue.capitalized).tag(mode) }
                    }
                }
            }.labelsHidden().accessibilityLabel("More playback options")
            if let end = player.sleepTimerEndDate {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, end.timeIntervalSince(context.date))
                    Text(remaining > 0 ? "Sleep in \(MusicFormatting.duration(remaining))" : "Fading out…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if player.sleepAtEndOfTrack {
                Text("Sleep at end of track").font(.caption).foregroundStyle(.secondary)
            }
        }.labelStyle(.iconOnly).buttonStyle(MacPlayBarButtonStyle())
    }
}

private struct MacPlayBar: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let openPlayer: () -> Void
    let toggleQueue: () -> Void

    private let shape = RoundedRectangle(cornerRadius: 16)

    var body: some View {
        if reduceTransparency {
            controls.background(Color(nsColor: .windowBackgroundColor), in: shape)
        } else if #available(macOS 26.0, *) {
            GlassEffectContainer {
                controls.glassEffect(.regular, in: shape)
            }
        } else {
            controls.background(.regularMaterial, in: shape)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            nowPlaying.frame(minWidth: 124, maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    transportButton("Previous track", icon: "backward.end.fill", size: 17) { player.previous() }
                    transportButton(player.isPlaying ? "Pause" : "Play", icon: player.isPlaying ? "pause.fill" : "play.fill", size: 24) {
                        player.togglePlayPause()
                    }
                    transportButton("Next track", icon: "forward.end.fill", size: 17) { player.next() }
                }
                .disabled(player.currentSong == nil)
                if let song = player.currentSong {
                    PlaybackScrubber(song: song, compact: true)
                }
            }
            .frame(minWidth: 160, maxWidth: 340)
            MacOutputControls(toggleQueue: toggleQueue)
                .frame(width: 260)
        }
        .padding(.horizontal, 12)
        .frame(height: 68)
        .foregroundStyle(.primary)
    }

    @ViewBuilder private var nowPlaying: some View {
        if let song = player.currentSong {
            Button(action: openPlayer) {
                HStack(spacing: 8) {
                    ThumbnailArtworkView(song: song, size: 44, cornerRadius: 6)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(MacPlayBarButtonStyle())
            .accessibilityLabel("Open player: \(song.title), \(song.artist)")
        } else {
            Text("Nothing playing").foregroundStyle(.secondary).font(.subheadline)
        }
    }

    private func transportButton(_ title: String, icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size)).frame(width: 30, height: 32) }
            .buttonStyle(MacPlayBarButtonStyle())
            .accessibilityLabel(title)
    }
}

struct MacPlayBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Highlight(configuration: configuration)
    }

    private struct Highlight: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.4)
        }
    }
}
#endif
