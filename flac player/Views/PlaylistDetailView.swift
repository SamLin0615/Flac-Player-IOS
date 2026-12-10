import SwiftUI

struct PlaylistDetailView: View {
    @EnvironmentObject private var library: MusicLibrary
    @EnvironmentObject private var player: FLACPlayer
    let playlist: Playlist
    @State private var addingSongs = false

    private var current: Playlist { library.playlists.first { $0.id == playlist.id } ?? playlist }
    private var songs: [Song] { library.songsForPlaylist(current) }

    var body: some View {
        List {
            Section {
                CollectionPlaybackHeader(songs: songs).collectionActions(songs)
                Button("Add Songs", systemImage: "plus") { addingSongs = true }.frame(minHeight: 44)
            }
            Section("Songs") {
                ForEach(Array(current.songIDs.enumerated()), id: \.offset) { index, id in
                    if let song = library.song(withID: id) {
                        Button { player.play(songs: songs, startAt: current.songIDs[..<index].filter { library.song(withID: $0) != nil }.count) } label: { SongRow(song: song) }
                            .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song)
                    } else {
                        Label("Unavailable track", systemImage: "music.note").foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    library.removeSongs(at: offsets, from: current)
                }
                .onMove { offsets, destination in
                    library.moveSongs(from: offsets, to: destination, in: current)
                }
            }
        }
        .navigationTitle(current.name)
        #if os(iOS)
        .toolbar { EditButton() }
        #endif
        .sheet(isPresented: $addingSongs) { LibrarySongPicker(playlist: current) }
    }
}

struct LibrarySongPicker: View {
    @EnvironmentObject private var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    let playlist: Playlist
    @State private var search = ""
    @State private var selection: Set<String> = []

    private var songs: [Song] {
        library.songs.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.artist.localizedCaseInsensitiveContains(search) || $0.album.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            List(songs) { song in
                Button {
                    if !selection.insert(song.id).inserted { selection.remove(song.id) }
                } label: {
                    HStack {
                        SongRow(song: song)
                        Image(systemName: selection.contains(song.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(song.id) ? Color.accentColor : Color.secondary)
                    }
                }.buttonStyle(.plain)
                    .accessibilityLabel("\(song.title), \(selection.contains(song.id) ? "selected" : "not selected")")
                    .songActions(song)
            }
            .navigationTitle("Add Songs")
            .searchable(text: $search, prompt: "Search your library")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selection.count))") {
                        library.addSongs(library.songs.filter { selection.contains($0.id) }, to: playlist)
                        dismiss()
                    }.disabled(selection.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 440)
        #endif
    }
}
