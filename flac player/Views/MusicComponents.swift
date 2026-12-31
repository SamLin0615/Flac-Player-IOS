import SwiftUI
import CoreGraphics
import os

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
    var cornerRadius: CGFloat = 8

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
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }
}

struct SongRow: View {
    @Environment(FLACPlayer.self) private var player
    let song: Song
    var showTrackNumber = false

    private var isCurrent: Bool { player.currentSong?.id == song.id }

    var body: some View {
        HStack(spacing: 8) {
            if showTrackNumber {
                Text(song.trackNumber.map(String.init) ?? "–")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 24)
            }
            ThumbnailArtworkView(song: song, size: 48).id(song.id)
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

struct ThumbnailArtworkView: View {
    let song: Song?
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 8
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (Request, CGImage)?

    private struct Request: Equatable {
        let id: String?
        let modified: Date?
        let pixels: Int
    }

    var body: some View {
        let request = Request(id: song?.id, modified: song?.modified, pixels: max(1, Int((size * displayScale).rounded(.up))))
        ArtworkView(artwork: loaded?.0 == request ? loaded?.1 : song?.cachedArtwork(maxPixels: request.pixels),
                    size: size, cornerRadius: cornerRadius)
            .task(id: request) {
                guard let song, song.hasArtwork else { return }
                let image = await Task.detached(priority: .utility) { song.loadArtwork(maxPixels: request.pixels) }.value
                if !Task.isCancelled, let image { loaded = (request, image) }
            }
    }
}

struct CollectionPlaybackHeader: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize
    let songs: [Song]

    var body: some View {
        VStack(spacing: 8) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Button { player.play(songs: songs) } label: {
                    Label("Play", systemImage: "play.fill").lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
                }
                Button { player.play(songs: songs, shuffle: true) } label: {
                    Label("Shuffle", systemImage: "shuffle").lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
                }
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
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("AlbumCard body")
        #endif
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ThumbnailArtworkView(song: album.artworkSong, size: geometry.size.width)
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
    @Environment(FLACPlayer.self) private var player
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
                    Button { player.playNext([song]) } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
                        #if os(iOS)
                        .tint(.gray)
                        #else
                        .tint(.indigo)
                        #endif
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
    @Environment(FLACPlayer.self) private var player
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
    @Environment(FLACPlayer.self) private var player
    let title: String
    let songs: [Song]

    var body: some View {
        List {
            CollectionPlaybackHeader(songs: songs)
            ForEach(songs) { song in
                Button { player.play(songs: songs, startAt: songs.firstIndex(of: song)) } label: { SongRow(song: song) }
                    .buttonStyle(.plain).songActions(song)
            }
        }
        .overlay { if songs.isEmpty { ContentUnavailableView("No Songs Yet", systemImage: "music.note", description: Text("Songs will appear here as you build and listen to your library.")) } }
        .navigationTitle(title)
    }
}
