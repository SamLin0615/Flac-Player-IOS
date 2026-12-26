import SwiftUI

struct SearchView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    @State private var query = ""
    @State private var songs: [Song] = []
    @State private var albums: [Album] = []
    @State private var artists: [String] = []
    @State private var completedTerm = ""

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private struct SearchRequest: Equatable {
        let term: String
        let revision: Int
    }

    var body: some View {
        List {
            if !term.isEmpty, completedTerm == term {
                if !artists.isEmpty {
                    Section("Artists") {
                        ForEach(artists, id: \.self) { artist in NavigationLink(artist) { ArtistDetailView(artist: artist) } }
                    }
                }
                if !albums.isEmpty {
                    Section("Albums") {
                        ForEach(albums) { album in
                            NavigationLink { AlbumDetailView(album: album) } label: {
                                HStack { ThumbnailArtworkView(song: album.artworkSong); VStack(alignment: .leading) { Text(album.title); Text(album.artist).font(.caption).foregroundStyle(.secondary) } }
                            }.collectionActions(album.songs)
                        }
                    }
                }
                if !songs.isEmpty {
                    Section("Songs") {
                        ForEach(songs) { song in
                            Button { player.play(songs: songs, startAt: songs.firstIndex(of: song)) } label: { SongRow(song: song) }
                                .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song)
                        }
                    }
                }
            }
        }
        .overlay {
            if term.isEmpty { ContentUnavailableView("Find Your Music", systemImage: "magnifyingglass", description: Text("Search songs, albums, and artists.")) }
            else if completedTerm == term && songs.isEmpty && albums.isEmpty && artists.isEmpty { ContentUnavailableView.search(text: term) }
        }
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Songs, albums, artists")
        .task(id: SearchRequest(term: term, revision: library.songsRevision)) { [term] in
            guard !term.isEmpty else { completedTerm = ""; return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled else { return }
            artists = library.artists.filter { $0.localizedCaseInsensitiveContains(term) }
            albums = library.albums.filter { $0.title.localizedCaseInsensitiveContains(term) || $0.artist.localizedCaseInsensitiveContains(term) }
            songs = library.songs.filter {
                $0.title.localizedCaseInsensitiveContains(term) || $0.artist.localizedCaseInsensitiveContains(term)
                    || $0.album.localizedCaseInsensitiveContains(term)
            }
            completedTerm = term
        }
    }
}
