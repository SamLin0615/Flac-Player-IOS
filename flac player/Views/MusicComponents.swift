import SwiftUI
import CoreGraphics

extension View {
    @ViewBuilder func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder func playerSheetIndicator() -> some View {
        #if os(iOS)
        presentationDragIndicator(.visible)
        #else
        self
        #endif
    }
}

struct ArtworkView: View {
    let artwork: CGImage?
    var size: CGFloat = 56

    var body: some View {
        Group {
            if let artwork = artwork {
                Image(decorative: artwork, scale: 1).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                    .overlay { Image(systemName: "music.note").font(.title).foregroundStyle(.secondary) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size > 100 ? 16 : 8))
        .accessibilityHidden(true)
    }
}

struct SongRow: View {
    @EnvironmentObject private var player: FLACPlayer
    let song: Song
    var showTrackNumber = false

    private var isCurrent: Bool { player.currentSong?.id == song.id }

    var body: some View {
        HStack(spacing: 8) {
            if showTrackNumber {
                Text(song.trackNumber.map(String.init) ?? "–")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24)
            }
            SongRowArtwork(song: song).id(song.id)
            VStack(alignment: .leading, spacing: 4) {
                Text(song.title).font(.body.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary).lineLimit(1)
                Text(song.isAvailable ? song.artist : "\(song.artist) · Source unavailable")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if isCurrent {
                Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel(player.isPlaying ? "Now playing" : "Playback paused")
            }
            Text(song.durationFormatted).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4).frame(minHeight: 56).contentShape(Rectangle())
        .opacity(song.isAvailable ? 1 : 0.5)
    }
}

private struct SongRowArtwork: View {
    let song: Song
    @State private var artwork: CGImage?

    var body: some View {
        ArtworkView(artwork: artwork ?? song.cachedArtwork, size: 48)
            .task(id: song.modified) {
                artwork = nil
                guard song.hasArtwork, song.cachedArtwork == nil else { return }
                let image = await Task.detached(priority: .utility) { [song] in song.artwork }.value
                if !Task.isCancelled { artwork = image }
            }
    }
}

struct CollectionPlaybackHeader: View {
    @EnvironmentObject private var player: FLACPlayer
    let songs: [Song]

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button { player.play(songs: songs) } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44) }
                Button { player.play(songs: songs, shuffle: true) } label: { Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 44) }
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(songs.isEmpty)
            Text("\(songs.count) songs · \(MusicFormatting.duration(songs.reduce(0) { $0 + $1.duration }))")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 8)
    }
}

struct AlbumCard: View {
    let album: Album
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ArtworkView(artwork: album.artwork, size: geometry.size.width)
            }.aspectRatio(1, contentMode: .fit)
            Text(album.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

enum MusicFormatting {
    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct SongActions: ViewModifier {
    @EnvironmentObject private var player: FLACPlayer
    let song: Song
    let allowsQueueSwipes: Bool
    @State private var addingToPlaylist = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button { player.playNext([song]) } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
                    .disabled(!song.isAvailable)
                Button { player.addToQueue([song]) } label: { Label("Add to Queue", systemImage: "text.badge.plus") }
                    .disabled(!song.isAvailable)
                Button { addingToPlaylist = true } label: { Label("Add to Playlist…", systemImage: "music.note.list") }
            }
            .swipeActions(edge: .leading) {
                if allowsQueueSwipes {
                    Button { player.playNext([song]) } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }.tint(.indigo)
                }
            }
            .swipeActions(edge: .trailing) {
                if allowsQueueSwipes {
                    Button { player.addToQueue([song]) } label: { Label("Add to Queue", systemImage: "text.badge.plus") }.tint(.orange)
                }
            }
            .sheet(isPresented: $addingToPlaylist) { AddToPlaylistView(songs: [song]) }
    }
}

private struct CollectionActions<Extra: View>: ViewModifier {
    @EnvironmentObject private var player: FLACPlayer
    let songs: [Song]
    @ViewBuilder let extra: () -> Extra
    @State private var addingToPlaylist = false

    func body(content: Content) -> some View {
        content.contextMenu {
            Button { player.play(songs: songs) } label: { Label("Play", systemImage: "play.fill") }
            Button { player.play(songs: songs, shuffle: true) } label: { Label("Shuffle", systemImage: "shuffle") }
            Button { player.playNext(songs) } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { player.addToQueue(songs) } label: { Label("Add to Queue", systemImage: "text.badge.plus") }
            Button { addingToPlaylist = true } label: { Label("Add to Playlist…", systemImage: "music.note.list") }
            extra()
        }
        .sheet(isPresented: $addingToPlaylist) { AddToPlaylistView(songs: songs) }
    }
}

extension View {
    func songActions(_ song: Song, allowsQueueSwipes: Bool = true) -> some View {
        modifier(SongActions(song: song, allowsQueueSwipes: allowsQueueSwipes))
    }
    func collectionActions(_ songs: [Song]) -> some View { collectionActions(songs) { EmptyView() } }
    func collectionActions<Extra: View>(_ songs: [Song], @ViewBuilder extra: @escaping () -> Extra) -> some View {
        modifier(CollectionActions(songs: songs, extra: extra))
    }
}

struct SongListView: View {
    @EnvironmentObject private var player: FLACPlayer
    let title: String
    let songs: [Song]

    var body: some View {
        List {
            CollectionPlaybackHeader(songs: songs)
            ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                Button { player.play(songs: songs, startAt: index) } label: { SongRow(song: song) }
                    .buttonStyle(.plain).songActions(song)
            }
        }
        .overlay { if songs.isEmpty { ContentUnavailableView("No Songs Yet", systemImage: "music.note", description: Text("Songs will appear here as you build and listen to your library.")) } }
        .navigationTitle(title)
    }
}
