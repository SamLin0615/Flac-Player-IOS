#if os(iOS)
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var library: MusicLibrary
    @EnvironmentObject private var player: FLACPlayer
    @State private var showingPlayer = false
    @State private var tab: Page = .library
    @State private var libraryPath: [Destination] = []

    private enum Page: Hashable { case library, playlists, search }
    private enum Destination: Hashable { case album(Album.ID), artist(String) }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Library", systemImage: "music.note.house", value: .library) {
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
            }
            Tab("Playlists", systemImage: "music.note.list", value: .playlists) {
                NavigationStack { PlaylistsListView() }
            }
            Tab(value: .search, role: .search) {
                NavigationStack { SearchView() }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if player.currentSong != nil {
                MiniPlayerView { showingPlayer = true }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
        }
        .fullScreenCover(isPresented: $showingPlayer) {
            FullPlayerView(goToAlbum: { song in
                if let album = library.albums.first(where: { $0.songs.contains(song) }) {
                    show(.album(album.id))
                }
            }, goToArtist: { song in
                show(.artist(library.artists.contains(song.artist) ? song.artist : song.albumArtist))
            })
        }
    }

    private func show(_ destination: Destination) {
        tab = .library
        libraryPath = [destination]
        showingPlayer = false
    }
}
#endif
