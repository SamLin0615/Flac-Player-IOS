#if os(macOS)
import SwiftUI
import AppKit
import os

final class MacLibraryActions: Equatable {
    var search: () -> Void = {}
    var queue: () -> Void = {}
    var currentSong: () -> Void = {}

    static func == (lhs: MacLibraryActions, rhs: MacLibraryActions) -> Bool { lhs === rhs }
}

extension FocusedValues {
    @Entry var macLibraryActions: MacLibraryActions?
}

private enum MacLibraryDestination: Hashable {
    case album(Album.ID)
    case artist(String)
}

private struct MacSongReveal: Equatable {
    let songID: String
    let requestID = UUID()
}

struct MacLibraryView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    let toggleEqualizer: () -> Void
    @AppStorage("MacLibrarySelection") private var selected = "albums"
    @State private var showingPlayer = false
    @State private var showingQueue = false
    @State private var showingFolders = false
    @State private var pendingFolderRemoval: MusicFolder?
    @State private var searchPresented = false
    @State private var query = ""
    @State private var editingPlaylist = false
    @State private var renamingPlaylist: Playlist?
    @State private var playlistName = ""
    @State private var detailPath: [MacLibraryDestination] = []
    @State private var focusedSong: MacSongReveal?
    @State private var mountedSongSection: String?
    @State private var actions = MacLibraryActions()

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
            NavigationStack(path: $detailPath) {
                let tableTitle = term.isEmpty && !showingPlayer ? songSectionTitle : nil
                let tableVisible = tableTitle != nil
                ZStack {
                    if let section = tableVisible ? selected : mountedSongSection {
                        MacSongTable(songs: songs(in: section), reveal: tableVisible ? focusedSong : nil,
                                     scope: section, active: tableVisible)
                            .opacity(tableVisible ? 1 : 0)
                            .allowsHitTesting(tableVisible)
                            .accessibilityHidden(!tableVisible)
                            .disabled(!tableVisible)
                    }
                    if !term.isEmpty { searchResults }
                    else if showingPlayer { MacNowPlaying() }
                    else if let tableTitle {
                        Color.clear.allowsHitTesting(false).navigationTitle(tableTitle)
                    } else { libraryContent }
                }
                .onChange(of: tableVisible ? selected : nil, initial: true) { _, section in
                    if let section { mountedSongSection = section }
                }
                .navigationDestination(for: MacLibraryDestination.self) { destination in
                    switch destination {
                    case .album(let id):
                        if let album = library.albums.first(where: { $0.id == id }) {
                            MacAlbumPage(album: album)
                        } else {
                            ContentUnavailableView("Album Unavailable", systemImage: "music.note")
                        }
                    case .artist(let artist):
                        MacArtistTracks(artist: artist)
                    }
                }
                .toolbar {
                    ToolbarItemGroup {
                        Button(showingPlayer ? "Back to Library" : "Now Playing", systemImage: showingPlayer ? "square.stack" : "music.note") {
                            toggleNowPlaying()
                        }
                        Button(showingQueue ? "Hide Queue" : "Show Queue", systemImage: "list.bullet") { showingQueue.toggle() }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MacPlayBar(showingPlayer: showingPlayer, togglePlayer: toggleNowPlaying,
                           toggleQueue: { showingQueue.toggle() }, toggleEqualizer: toggleEqualizer)
                    .padding([.horizontal, .bottom], 12)
            }
        }
        .searchable(text: $query, isPresented: $searchPresented, prompt: "Songs, albums, artists")
        .inspector(isPresented: $showingQueue) {
            if showingQueue {
                QueueView(closeInspector: { showingQueue = false })
                    .inspectorColumnWidth(min: 250, ideal: 300, max: 450)
            }
        }
        .focusedSceneValue(\.macLibraryActions, actions)
        .onAppear {
            actions.search = {
                detailPath.removeAll()
                searchPresented = true
            }
            actions.queue = { showingQueue.toggle() }
            actions.currentSong = goToCurrentSong
        }
        .onDisappear {
            actions.search = {}
            actions.queue = {}
            actions.currentSong = {}
        }
        .background(MacLibraryKeys(onSpace: {
            guard !editingPlaylist, !showingFolders, player.currentSong != nil else { return false }
            player.togglePlayPause(source: .keyboard)
            return true
        }, onEscape: {
            guard showingPlayer, !editingPlaylist else { return false }
            closeNowPlaying()
            return true
        }))
        .sheet(isPresented: $showingFolders) { MusicFoldersView() }
        .confirmFolderRemoval($pendingFolderRemoval) { folder in
            if selected == sourceKey(folder) { selectSection(SectionID.albums.rawValue) }
            library.removeFolder(folder)
        }
        .onChange(of: library.folders.map(\.id)) {
            if selected.hasPrefix("source:"), !library.folders.contains(where: { sourceKey($0) == selected }) {
                selectSection(SectionID.albums.rawValue)
            }
        }
        .alert(renamingPlaylist == nil ? "New Playlist" : "Rename Playlist", isPresented: $editingPlaylist) {
            TextField("Playlist name", text: $playlistName)
            Button(renamingPlaylist == nil ? "Create" : "Save") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let playlist = renamingPlaylist { library.renamePlaylist(playlist, name: name) }
                else { selectSection(playlistKey(library.createPlaylist(name: name))) }
            }.disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .frame(minWidth: 620, minHeight: 480)
    }

    private var sidebar: some View {
        List(selection: Binding<String?>(get: { selected }, set: { choice in
            guard let choice, choice != selected else { return }
            DispatchQueue.main.async {
                guard choice != selected else { return }
                selectSection(choice)
            }
        })) {
            Section("Library") {
                ForEach(SectionID.allCases, id: \.self) { section in
                    Label(section.label.title, systemImage: section.label.icon)
                        .modifier(reselectSidebarRow(section.rawValue))
                        .tag(section.rawValue)
                }
            }
            Section("Playlists") {
                ForEach(library.playlists) { playlist in
                    Label(playlist.name, systemImage: "music.note.list")
                        .modifier(reselectSidebarRow(playlistKey(playlist)))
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
                                if selected == playlistKey(playlist) { selectSection(SectionID.albums.rawValue) }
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
                    .modifier(reselectSidebarRow(sourceKey(folder)))
                    .tag(sourceKey(folder))
                    .contextMenu {
                        Button("Remove from Library…", role: .destructive) { pendingFolderRemoval = folder }
                    }
                }
                Button("Manage Folders", systemImage: "folder.badge.plus") { showingFolders = true }.buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
    }

    private func reselectSidebarRow(_ section: String) -> some ViewModifier {
        MacSidebarRowReselection {
            guard selected == section else { return }
            DispatchQueue.main.async {
                guard selected == section,
                      showingPlayer || !detailPath.isEmpty || searchPresented || !term.isEmpty else { return }
                selectSection(section)
            }
        }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchResults: some View {
        let songs = library.songs.filter { song in
            [song.title, song.artist, song.album].contains { $0.localizedCaseInsensitiveContains(term) }
        }
        let albums = library.albums.filter { $0.title.localizedCaseInsensitiveContains(term) || $0.artist.localizedCaseInsensitiveContains(term) }
        let artists = library.artists.filter { $0.localizedCaseInsensitiveContains(term) }
        return VStack(alignment: .leading) {
            if !artists.isEmpty {
                Text("Artists").font(.headline).padding(.horizontal, 12)
                ScrollView(.horizontal) {
                    LazyHStack {
                        ForEach(artists, id: \.self) { artist in
                            NavigationLink(artist, value: MacLibraryDestination.artist(artist))
                        }
                    }.padding(.horizontal, 12)
                }
            }
            if !albums.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(albums) { album in albumLink(album).frame(width: 130) }
                    }.padding(12)
                }.frame(height: 190)
            }
            if !songs.isEmpty { MacSongTable(songs: songs) }
            else if albums.isEmpty && artists.isEmpty { ContentUnavailableView.search(text: term) }
        }.navigationTitle("Search")
    }

    @ViewBuilder private var libraryContent: some View {
        if let playlist = library.playlists.first(where: { playlistKey($0) == selected }) {
            MacPlaylistPage(playlist: playlist).id(playlist.id)
        } else {
            switch SectionID(rawValue: selected) ?? .albums {
            case .albums, .recentlyAdded:
                let recent = selected == SectionID.recentlyAdded.rawValue
                albumGrid(recent ? library.albums(containing: library.recentlyAdded) : library.albums)
                    .navigationTitle(recent ? "Recently Added" : "Albums")
            case .artists:
                MacArtistsPage()
            case .songs, .recentlyPlayed, .mostPlayed:
                EmptyView()
            }
        }
    }

    private var songSectionTitle: String? {
        if let folder = library.folders.first(where: { sourceKey($0) == selected }) { return folder.name }
        switch SectionID(rawValue: selected) {
        case .songs, .recentlyPlayed, .mostPlayed: return SectionID(rawValue: selected)?.label.title
        default: return nil
        }
    }

    private func songs(in section: String) -> [Song] {
        if section.hasPrefix("source:") {
            let id = String(section.dropFirst("source:".count))
            return library.songs.filter { $0.sourceID == id }
        }
        switch SectionID(rawValue: section) {
        case .recentlyPlayed: return library.recentlyPlayed
        case .mostPlayed: return library.mostPlayed
        default: return library.songs
        }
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
        NavigationLink(value: MacLibraryDestination.album(album.id)) { AlbumCard(album: album) }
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
        detailPath.removeAll()
        showingPlayer = true
    }

    private func toggleNowPlaying() {
        if showingPlayer { closeNowPlaying() } else { showNowPlaying() }
    }

    private func closeNowPlaying() {
        showingPlayer = false
        detailPath.removeAll()
    }

    private func goToCurrentSong() {
        guard let song = player.currentSong else { return }
        selectSection(SectionID.songs.rawValue)
        focusedSong = MacSongReveal(songID: song.id)
    }

    private func selectSection(_ section: String) {
        selected = section
        query = ""
        searchPresented = false
        showingPlayer = false
        focusedSong = nil
        detailPath.removeAll()
    }
}

private struct MacSidebarRowReselection: ViewModifier {
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { action() })
    }
}

private struct MacLibraryKeys: NSViewRepresentable {
    var onSpace: () -> Bool
    var onEscape: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard let window = view?.window, event.window == window, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            if event.keyCode == 49, !event.isARepeat, coordinator?.onSpace() == true { return nil }
            if event.keyCode == 53, coordinator?.onEscape() == true { return nil }
            return event
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onSpace = onSpace
        context.coordinator.onEscape = onEscape
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var monitor: Any?
        var onSpace: () -> Bool = { false }
        var onEscape: () -> Bool = { false }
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
    @State private var appliedScope: String?
    @State private var appliedReveal: MacSongReveal?
    @State private var playlistSongs: [Song] = []
    @State private var addingToPlaylist = false
    let songs: [Song]
    var reveal: MacSongReveal? = nil
    var scope: String? = nil
    var active = true
    var showDiscHeaders = false
    var onRemove: ((Set<String>) -> Void)? = nil
    var onReorder: (([String], String) -> Bool)? = nil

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
        var scope: String?
    }

    var body: some View {
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("MacSongTable body")
        #endif
        ScrollViewReader { proxy in
            let inputs = RowInputs(songs: songs, revision: library.songsRevision,
                                   playStats: library.playStats, sortOrder: sortOrder, scope: scope)
            let readyReveal = reveal.flatMap { request in
                appliedScope == scope && rows.contains(where: { $0.id == request.songID }) ? request : nil
            }
            table
                .task(id: active ? inputs : nil) {
                    await Task.yield()
                    guard active, !Task.isCancelled else { return }
                    rebuildRows(inputs)
                }
                .task(id: readyReveal) {
                    guard let readyReveal, readyReveal != appliedReveal else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    appliedReveal = readyReveal
                    selection = [readyReveal.songID]
                    proxy.scrollTo(readyReveal.songID, anchor: .center)
                }
        }
    }

    private var table: some View {
        let tableSelection = Binding(get: { selection }, set: { ids in
            DispatchQueue.main.async {
                guard active, appliedScope == scope, ids != selection else { return }
                selection = Set(rows.lazy.map(\.id).filter { ids.contains($0) })
            }
        })
        let tableSort = Binding(get: { sortOrder }, set: { order in
            DispatchQueue.main.async {
                guard active, appliedScope == scope, order != sortOrder else { return }
                sortOrder = order
            }
        })
        return Table(of: Row.self, selection: tableSelection, sortOrder: tableSort) {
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
                .draggable(MacLibraryDrag.encode(selection.contains(row.id) ? rows.filter { selection.contains($0.id) }.map(\.song) : [row.song]))
                .dropDestination(for: String.self) { values, _ -> Bool in
                    onReorder?(values.flatMap { MacLibraryDrag.songIDs(from: $0) }, row.id) ?? false
                }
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
        } rows: {
            if showDiscHeaders {
                let discs = Dictionary(grouping: rows) { $0.song.discNumber ?? 1 }
                if discs.count > 1 {
                    ForEach(discs.keys.sorted(), id: \.self) { number in
                        Section("Disc \(number)") {
                            ForEach(discs[number] ?? []) { row in TableRow(row) }
                        }
                    }
                } else {
                    ForEach(rows) { row in TableRow(row) }
                }
            } else {
                ForEach(rows) { row in TableRow(row) }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            let selected = rows.filter { ids.contains($0.id) }.map(\.song)
            if !selected.isEmpty {
                Button("Play") { play(rows, ids: ids) }
                Button("Play Next") { player.playNext(selected) }
                Button("Add to Queue") { player.addToQueue(selected) }
                Button("Add to Playlist…") { playlistSongs = selected; addingToPlaylist = true }
                if let onRemove {
                    Divider()
                    Button("Remove from Playlist", role: .destructive) { onRemove(ids) }
                }
            }
        } primaryAction: { ids in
            guard active else { return }
            DispatchQueue.main.async { play(rows, ids: ids) }
        }
        .onKeyPress(.return) {
            guard active, !selection.isEmpty else { return .ignored }
            let ids = selection
            DispatchQueue.main.async { play(rows, ids: ids) }
            return .handled
        }
        .onDeleteCommand { if active, !selection.isEmpty { onRemove?(selection) } }
        .overlay {
            if rows.isEmpty { ContentUnavailableView("No Songs", systemImage: "music.note").allowsHitTesting(false) }
        }
        .sheet(isPresented: $addingToPlaylist) { AddToPlaylistView(songs: playlistSongs) }
    }

    private func rebuildRows(_ inputs: RowInputs) {
        #if DEBUG
        let interval = PlaybackUITrace.signposter.beginInterval("MacSongTable build rows")
        defer { PlaybackUITrace.signposter.endInterval("MacSongTable build rows", interval) }
        #endif
        let updated = inputs.songs.map { Row(song: $0, plays: inputs.playStats[$0.id]?.playCount ?? 0) }
        let sorted = inputs.sortOrder.isEmpty ? updated : updated.sorted(using: inputs.sortOrder)
        if appliedScope != inputs.scope {
            appliedScope = inputs.scope
            selection = []
        } else if !selection.isEmpty {
            let kept = Set(sorted.lazy.map(\.id).filter { selection.contains($0) })
            if kept != selection { selection = kept }
        }
        if showDiscHeaders {
            let discs = Dictionary(grouping: sorted) { $0.song.discNumber ?? 1 }
            rows = discs.keys.sorted().flatMap { discs[$0] ?? [] }
        } else {
            rows = sorted
        }
    }

    private func play(_ rows: [Row], ids: Set<String>) {
        let picked = rows.filter { ids.contains($0.id) && $0.song.isAvailable }
        if picked.count > 1 { player.play(songs: picked.map(\.song)) }
        else if let id = picked.first?.id {
            let order = rows.map(\.song)
            if let index = order.firstIndex(where: { $0.id == id }) { player.play(songs: order, startAt: index) }
        }
    }
}

private struct MacArtistsPage: View {
    @Environment(MusicLibrary.self) private var library
    @State private var selection: String?

    var body: some View {
        HSplitView {
            List(library.artists, id: \.self, selection: Binding(get: { selection }, set: { artist in
                DispatchQueue.main.async {
                    if artist != selection { selection = artist }
                }
            })) { artist in
                Text(artist).tag(artist)
            }.frame(minWidth: 120, idealWidth: 185, maxWidth: 250)
            if let artist = selection ?? library.artists.first {
                MacArtistTracks(artist: artist)
            } else {
                ContentUnavailableView("No Artists", systemImage: "music.mic")
            }
        }.navigationTitle("Artists")
    }
}

private struct MacArtistTracks: View {
    @Environment(MusicLibrary.self) private var library
    let artist: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(artist).font(.title2.bold()).padding(.horizontal)
            let albums = library.albums.filter { $0.artist == artist }
            if !albums.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(albums) { album in
                            NavigationLink(value: MacLibraryDestination.album(album.id)) {
                                AlbumCard(album: album).frame(width: 128)
                            }.buttonStyle(.plain).collectionActions(album.songs)
                        }
                    }.padding(.horizontal)
                }.frame(height: 178)
            }
            MacSongTable(songs: library.songs.filter { $0.albumArtist == artist || $0.artist == artist }, scope: artist)
        }.navigationTitle(artist)
    }
}

private struct MacAlbumPage: View {
    @Environment(MusicLibrary.self) private var library
    let album: Album

    var body: some View {
        let current = library.albums.first { $0.id == album.id } ?? album
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 24) {
                ThumbnailArtworkView(song: current.artworkSong, size: 240)
                VStack(alignment: .leading, spacing: 8) {
                    Text(current.title).font(.largeTitle.bold())
                    NavigationLink(current.artist, value: MacLibraryDestination.artist(current.artist))
                    if let year = current.year { Text(String(year)).foregroundStyle(.secondary) }
                    CollectionPlaybackHeader(songs: current.songs).frame(maxWidth: 300)
                }
                Spacer(minLength: 0)
            }.padding(20)
            MacSongTable(songs: current.songs, showDiscHeaders: true)
        }.navigationTitle(current.title)
    }
}

private struct MacPlaylistPage: View {
    @Environment(MusicLibrary.self) private var library
    @State private var addingSongs = false
    let playlist: Playlist

    var body: some View {
        let current = library.playlists.first { $0.id == playlist.id } ?? playlist
        let songs = current.songIDs.map { library.song(withID: $0) ?? Song(unavailableID: $0) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 24) {
                ThumbnailArtworkView(song: songs.first { $0.hasArtwork }, size: 160)
                VStack(alignment: .leading, spacing: 8) {
                    Text(current.name).font(.largeTitle.bold())
                    Text("\(songs.count) songs").foregroundStyle(.secondary)
                    CollectionPlaybackHeader(songs: songs).frame(maxWidth: 300)
                    Button("Add Songs", systemImage: "plus") { addingSongs = true }
                }
                Spacer(minLength: 0)
            }.padding(16)
            MacSongTable(songs: songs, onRemove: { ids in
                library.removeSongs(at: IndexSet(current.songIDs.indices.filter { ids.contains(current.songIDs[$0]) }), from: current)
            }, onReorder: { ids, target in
                guard !ids.contains(target), let destination = current.songIDs.firstIndex(of: target) else { return false }
                let offsets = current.songIDs.indices.filter { ids.contains(current.songIDs[$0]) }
                guard !offsets.isEmpty else { return false }
                library.moveSongs(from: IndexSet(offsets), to: destination, in: current)
                return true
            })
        }.navigationTitle(current.name)
            .sheet(isPresented: $addingSongs) { LibrarySongPicker(playlist: current) }
    }
}

private struct MacNowPlaying: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(MusicLibrary.self) private var library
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
                        Text(song.title).font(.title2.bold())
                        HStack(spacing: 5) {
                            NavigationLink(song.artist, value: MacLibraryDestination.artist(song.artist))
                            if let album = library.albums(containing: [song]).first {
                                Text("·").accessibilityHidden(true)
                                NavigationLink(song.album, value: MacLibraryDestination.album(album.id))
                            }
                        }.buttonStyle(.plain).foregroundStyle(.secondary)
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
    let showingPlayer: Bool
    let togglePlayer: () -> Void
    let toggleQueue: () -> Void
    let toggleEqualizer: () -> Void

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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                artwork
                transport
                output
            }
            .frame(height: 68)

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 10) {
                    artwork
                    transport
                }
                output
            }
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 12)
        .foregroundStyle(.primary)
    }

    private var artwork: some View {
        nowPlaying.frame(minWidth: 124, maxWidth: .infinity, alignment: .leading)
    }

    private var transport: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                transportButton("Previous track", icon: "backward.end.fill", size: 17) { player.previous() }
                transportButton(player.isPlaying ? "Pause" : "Play", icon: player.isPlaying ? "pause.fill" : "play.fill", size: 24) {
                    player.togglePlayPause(source: .macPlayBar)
                }
                transportButton("Next track", icon: "forward.end.fill", size: 17) { player.next() }
            }
            .disabled(player.currentSong == nil)
            if let song = player.currentSong {
                PlaybackScrubber(song: song)
            }
        }
        .frame(minWidth: 160, maxWidth: 340)
    }

    private var output: some View {
        MacOutputControls(toggleQueue: toggleQueue, toggleEqualizer: toggleEqualizer)
            .frame(width: 260)
    }

    @ViewBuilder private var nowPlaying: some View {
        if let song = player.currentSong {
            Button(action: togglePlayer) {
                HStack(spacing: 8) {
                    ThumbnailArtworkView(song: song, size: 44, cornerRadius: 6)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MacPlayBarButtonStyle())
            .accessibilityLabel(showingPlayer ? "Close Now Playing" : "Open Now Playing: \(song.title), \(song.artist)")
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
