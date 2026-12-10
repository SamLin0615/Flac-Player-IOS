#if os(macOS)
import SwiftUI

struct MacLibraryView: View {
    @State private var showingPlayer = false

    var body: some View {
        TabView {
            NavigationStack { LibraryView() }
                .tabItem { Label("Library", systemImage: "music.note.house") }
            NavigationStack { PlaylistsListView() }
                .tabItem { Label("Playlists", systemImage: "music.note.list") }
            NavigationStack { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MacPlayBar { showingPlayer = true }
        }
        .sheet(isPresented: $showingPlayer) { FullPlayerView() }
        .frame(minWidth: 620, minHeight: 480)
    }
}

private struct MacPlayBar: View {
    @EnvironmentObject private var player: FLACPlayer
    @Environment(\.displayScale) private var displayScale
    @State private var seekTime: TimeInterval = 0
    @State private var seeking = false
    @State private var hoveringScrubber = false
    let openPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 1 / displayScale)
            HStack(spacing: 12) {
                nowPlaying.frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 3) {
                    HStack(spacing: 8) {
                        transportButton("Previous track", icon: "backward.end.fill") { player.previous() }
                        transportButton(player.isPlaying ? "Pause" : "Play", icon: player.isPlaying ? "pause.fill" : "play.fill") {
                            player.togglePlayPause()
                        }
                        transportButton("Next track", icon: "forward.end.fill") { player.next() }
                    }
                    .disabled(player.currentSong == nil)
                    if let song = player.currentSong {
                        HStack(spacing: 5) {
                            Text(MusicFormatting.duration(seekTime))
                            WaveformScrubber(duration: song.duration, amplitudes: player.currentAmplitude,
                                            currentTime: $seekTime, seeking: $seeking, height: 28) { player.seek(to: $0) }
                                .background(Color.white.opacity(seeking ? 0.14 : hoveringScrubber ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 4))
                                .onHover { hoveringScrubber = $0 }
                            Text(MusicFormatting.duration(song.duration))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 175, maxWidth: 340)
                MacOutputControls()
                    .frame(width: 244)
            }
            .padding(.horizontal, 12)
            .frame(height: 156)
        }
        .background(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
        .environment(\.colorScheme, .dark)
        .onChange(of: player.currentTime, initial: true) { _, time in if !seeking { seekTime = time } }
    }

    @ViewBuilder private var nowPlaying: some View {
        if let song = player.currentSong {
            Button(action: openPlayer) {
                HStack(spacing: 8) {
                    ArtworkView(artwork: song.artwork, size: 42)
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

    private func transportButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 30, height: 28) }
            .buttonStyle(MacPlayBarButtonStyle())
            .accessibilityLabel(title)
            .help(title)
    }
}

struct MacPlayBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Highlight(configuration: configuration)
    }

    private struct Highlight: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .background(Color.white.opacity(configuration.isPressed ? 0.2 : hovered && enabled ? 0.1 : 0),
                            in: RoundedRectangle(cornerRadius: 5))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovered = $0 }
        }
    }
}
#endif
