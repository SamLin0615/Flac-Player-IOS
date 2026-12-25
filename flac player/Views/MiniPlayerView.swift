import SwiftUI

struct MiniPlayerView: View {
    @Environment(FLACPlayer.self) private var player
    let openPlayer: () -> Void
    #if os(iOS)
    @GestureState private var drag = PlayerDragPolicy()
    @Environment(\.tabViewBottomAccessoryPlacement) private var accessoryPlacement
    #endif

    private var inline: Bool {
        #if os(iOS)
        accessoryPlacement == .inline
        #else
        false
        #endif
    }

    var body: some View {
        if let song = player.currentSong {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button(action: openPlayer) {
                        HStack(spacing: 10) {
                            ThumbnailArtworkView(song: song, size: inline ? 28 : 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if !inline { Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Open player: \(song.title), \(song.artist)")
                    #if os(macOS)
                    if let path = player.signalPath { SignalPathBadge(path: path).frame(maxWidth: 260) }
                    #endif
                    Button { player.togglePlayPause() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 44, height: 44)
                    }.accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                    Button { player.next() } label: {
                        Image(systemName: "forward.end.fill").font(.title3).frame(width: 44, height: 44)
                    }.accessibilityLabel("Next track")
                }.padding(.horizontal, inline ? 4 : 12)
                #if os(macOS)
                MiniPlayerProgress(duration: song.duration)
                #endif
            }
            #if os(iOS)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: PlayerDragPolicy.lockDistance)
                .updating($drag) { value, state, _ in
                    state.update(x: value.translation.width, y: value.translation.height)
                }
                .onEnded { value in
                    var policy = drag
                    let x = Double(value.translation.width)
                    let y = Double(value.translation.height)
                    policy.update(x: x, y: y)
                    switch policy.action(surface: .miniPlayer, x: x, y: y, verticalVelocity: value.velocity.height) {
                    case .open: openPlayer()
                    case .next: player.swipeTrack(forward: true)
                    case .previous: player.swipeTrack(forward: false)
                    default: break
                    }
                })
            .accessibilityAction(named: Text("Next track")) { player.swipeTrack(forward: true) }
            .accessibilityAction(named: Text("Previous track")) { player.swipeTrack(forward: false) }
            #endif
        }
    }
}

private struct MiniPlayerProgress: View {
    @Environment(FLACPlayer.self) private var player
    let duration: TimeInterval

    var body: some View {
        let fraction = min(1, max(0, player.currentTime / max(duration, 1)))
        #if os(iOS)
        GeometryReader { geometry in
            Rectangle().fill(Color.accentColor).frame(width: geometry.size.width * fraction)
        }.frame(height: 2).accessibilityHidden(true)
        #else
        ProgressView(value: fraction).tint(.accentColor).frame(height: 2).accessibilityHidden(true)
        #endif
    }
}

extension View {
    func playbackErrorBanner(_ message: String?) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
                    .accessibilityLabel("Playback error: \(message)")
            }
        }
    }
}
