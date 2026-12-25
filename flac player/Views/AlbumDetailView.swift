import SwiftUI

struct AlbumDetailView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    let album: Album

    private var currentAlbum: Album { library.albums.first { $0.id == album.id } ?? album }
    private var songs: [Song] { currentAlbum.songs }

    var body: some View {
        List {
            VStack(spacing: 8) {
                ThumbnailArtworkView(song: currentAlbum.artworkSong, size: 240)
                    .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
                    .padding(.bottom, 8)
                Text(currentAlbum.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                NavigationLink { ArtistDetailView(artist: currentAlbum.artist) } label: {
                    Text(currentAlbum.artist).foregroundStyle(.secondary).frame(minHeight: 44)
                }.buttonStyle(.plain)
                if let year = currentAlbum.year { Text(String(year)).font(.caption).foregroundStyle(.secondary) }
                CollectionPlaybackHeader(songs: songs)
            }.frame(maxWidth: .infinity).padding(.vertical, 16).listRowSeparator(.hidden).collectionActions(songs)
            let discs = Dictionary(grouping: songs, by: { $0.discNumber ?? 1 })
            ForEach(discs.keys.sorted(), id: \.self) { disc in
                Section {
                    ForEach(discs[disc] ?? []) { song in
                        Button { player.play(songs: songs, startAt: songs.firstIndex(of: song)) } label: {
                            SongRow(song: song, showTrackNumber: true)
                        }
                        .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    }
                } header: {
                    if discs.count > 1 { Text("Disc \(disc)") }
                }
            }
        }.listStyle(.plain).navigationTitle(currentAlbum.title).inlineNavigationTitle()
    }
}
