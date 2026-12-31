#if os(iOS)
import SwiftUI

struct ContentView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    @ScaledMetric(relativeTo: .subheadline) private var accessoryClearance: CGFloat = 56
    @State private var showingPlayer = false
    @State private var showingOpenedPreset = false
    @State private var openedPreset: HeadphoneEQ.TextImport.Summary?
    @State private var tab: Page = .songs
    @State private var libraryPath: [Destination] = []

    private enum Page: Hashable { case songs, library, search }
    private enum Destination: Hashable { case album(Album.ID), artist(String) }

    var body: some View {
        let hasAccessory = player.currentSong != nil
        let clearance = hasAccessory ? min(104, accessoryClearance) : 0
        TabView(selection: $tab) {
            Tab("Songs", systemImage: "music.note", value: .songs) {
                NavigationStack { MusicSongsView() }
                    .tint(.primary)
                    .safeAreaPadding(.bottom, clearance)
            }
            Tab("Library", systemImage: "music.note.list", value: .library) {
                NavigationStack(path: $libraryPath) {
                    LibraryView()
                        .navigationDestination(for: Destination.self) { destination in
                            switch destination {
                            case .album(let id):
                                if let album = library.albums.first(where: { $0.id == id }) {
                                    AlbumDetailView(album: album)
                                }
                            case .artist(let artist): ArtistDetailView(artist: artist)
                            }
                        }
                }
                .tint(.primary)
                .safeAreaPadding(.bottom, clearance)
            }
            Tab(value: .search, role: .search) {
                NavigationStack { SearchView() }
                    .tint(.primary)
                    .safeAreaPadding(.bottom, clearance)
            }
        }
        .tabViewBottomAccessory(isEnabled: hasAccessory) {
            MiniPlayerView { showingPlayer = true }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .fullScreenCover(isPresented: $showingPlayer, onDismiss: {
            if openedPreset != nil { showingOpenedPreset = true }
        }) {
            FullPlayerView(goToAlbum: { song in
                if let album = library.albums.first(where: { $0.songs.contains(song) }) {
                    show(.album(album.id))
                }
            }, goToArtist: { song in
                show(.artist(library.artists.contains(song.artist) ? song.artist : song.albumArtist))
            })
        }
        .onOpenURL { url in
            guard url.isFileURL, url.pathExtension.lowercased() == "txt" else { return }
            Task {
                openedPreset = await player.importTextPresets([url], openedDocument: true)
                if showingPlayer { showingPlayer = false }
                else { showingOpenedPreset = true }
            }
        }
        .sheet(isPresented: $showingOpenedPreset, onDismiss: { openedPreset = nil }) {
            EQPresetBrowser(openedImport: openedPreset).playerSheetIndicator()
        }
    }

    private func show(_ destination: Destination) {
        tab = .library
        libraryPath = [destination]
        showingPlayer = false
    }
}

private struct MusicSongsView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player

    var body: some View {
        let sections = MusicLibrary.songsSections(albums: library.albums)
        let songs = sections.flatMap(\.songs)
        List {
            HStack(spacing: 0) {
                Button { player.play(songs: songs) } label: {
                    Label("Play", systemImage: "play.fill")
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                Button { player.play(songs: songs, shuffle: true) } label: {
                    Label("Shuffle", systemImage: "shuffle")
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .font(.subheadline)
            .disabled(songs.isEmpty)
            .listRowSeparator(.hidden, edges: .top)
            if songs.isEmpty {
                ContentUnavailableView("Nothing to Play Yet", systemImage: "music.note",
                                       description: Text("Add music from the Library tab."))
            }
            ForEach(sections) { section in
                Section(section.id) {
                    ForEach(section.songs) { song in
                        Button {
                            guard let index = songs.firstIndex(where: { $0.id == song.id }) else { return }
                            player.play(songs: songs, startAt: index)
                        } label: {
                            HStack(spacing: 10) {
                                ThumbnailArtworkView(song: song, size: 36, cornerRadius: 5).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.title).font(.subheadline).lineLimit(1)
                                    Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!song.isAvailable)
                        .songActions(song)
                    }
                }
                .sectionIndexLabel(section.id)
            }
        }
        .listStyle(.plain)
        .listSectionIndexVisibility(.visible)
        .tint(.secondary)
        .navigationTitle("Songs")
    }
}
#endif
