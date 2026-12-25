#if os(iOS)
import SwiftUI

struct ContentView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    @State private var showingPlayer = false
    @State private var tab: Page = .home
    @State private var libraryPath: [Destination] = []

    private enum Page: Hashable { case home, library, search }
    private enum Destination: Hashable { case album(Album.ID), artist(String) }

    var body: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house", value: .home) {
                NavigationStack { MusicHomeView() }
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
            }
            Tab(value: .search, role: .search) {
                NavigationStack { SearchView() }
            }
        }
        .tabViewBottomAccessory {
            if player.currentSong != nil {
                MiniPlayerView { showingPlayer = true }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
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

private struct MusicHomeView: View {
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        ScrollView {
            if library.songs.isEmpty {
                ContentUnavailableView("Nothing to Play Yet", systemImage: "music.note",
                                       description: Text("Add music from the Library tab."))
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    shelf("Recently Played", albums: library.albums(containing: library.recentlyPlayed))
                    shelf("Recently Added", albums: library.albums(containing: library.recentlyAdded))
                    shelf("Most Played", albums: library.albums(containing: library.mostPlayed))
                }.padding(.vertical)
            }
        }.navigationTitle("Home")
    }

    @ViewBuilder private func shelf(_ title: String, albums: [Album]) -> some View {
        if !albums.isEmpty {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader).padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        NavigationLink { AlbumDetailView(album: album) } label: {
                            AlbumCard(album: album).frame(width: 148)
                        }.buttonStyle(.plain).collectionActions(album.songs)
                    }
                }.padding(.horizontal)
            }.scrollIndicators(.hidden)
        }
    }
}
#endif
