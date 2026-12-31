import SwiftUI
import os

#if os(iOS)
import UIKit

private struct MenuTouchObserver: UIGestureRecognizerRepresentable {
    let onTouch: () -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer { Recognizer(onTouch: onTouch) }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        recognizer.onTouch = onTouch
    }

    final class Recognizer: UIGestureRecognizer {
        var onTouch: () -> Void

        init(onTouch: @escaping () -> Void) {
            self.onTouch = onTouch
            super.init(target: nil, action: nil)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onTouch()
            state = .failed
        }
    }
}

private struct ArtworkTap: UIGestureRecognizerRepresentable {
    let action: () -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer { Recognizer() }

    func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        if recognizer.state == .recognized { action() }
    }

    final class Recognizer: UIGestureRecognizer {
        private var origin: CGPoint?
        private var start = 0.0
        private var policy = PlayerDragPolicy()

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard origin == nil, touches.count == 1, let touch = touches.first, let window = view?.window else {
                state = .failed
                return
            }
            origin = touch.location(in: window)
            start = touch.timestamp
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if let touch = touches.first, !isTap(touch) { state = .failed }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            state = touches.first.map(isTap) == true ? .recognized : .failed
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
        }

        override func reset() {
            super.reset()
            origin = nil
            policy = PlayerDragPolicy()
        }

        private func isTap(_ touch: UITouch) -> Bool {
            guard let origin, let window = view?.window else { return false }
            let point = touch.location(in: window)
            policy.update(x: point.x - origin.x, y: point.y - origin.y)
            return policy.isArtworkTap(surface: .upperPlayer, duration: touch.timestamp - start)
        }
    }
}

struct FullPlayerView: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingQueue = false
    @State private var showingEQ = false
    @State private var showingLyrics = false
    @State private var addingToPlaylist = false
    let goToAlbum: (Song) -> Void
    let goToArtist: (Song) -> Void
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.32, dampingFraction: 0.84)))
    private var drag = UpperDrag()
    @State private var showingAudioOutput = false
    #if DEBUG
    @AppStorage(AudioABTest.routePicker.key) private var disableRoutePicker = false
    @AppStorage(AudioABTest.playerBlur.key) private var disablePlayerBlur = false
    #else
    private let disableRoutePicker = false
    private let disablePlayerBlur = false
    #endif

    private struct UpperDrag {
        var policy = PlayerDragPolicy()
        var x: CGFloat = 0
        var y: CGFloat = 0
        var surface = PlayerDragPolicy.Surface.upperPlayer
        var preview: Song?

        var horizontal: CGFloat { policy.axis == .horizontal && surface == .upperPlayer ? x : 0 }
        var downward: CGFloat { policy.axis == .vertical && surface != .queuePreview ? max(0, y) : 0 }
    }

    var body: some View {
        playerContent
            .playbackErrorBanner(player.playbackError)
            .popover(isPresented: $showingEQ) { EQPresetBrowser().playerSheetIndicator() }
            .sheet(isPresented: $showingAudioOutput) {
                VStack(spacing: 12) {
                    Text("Audio Output").font(.headline)
                    if disableRoutePicker {
                        Text("AirPlay picker disabled for diagnostics").foregroundStyle(.secondary)
                    } else {
                        AirPlayButton().frame(width: 44, height: 44).accessibilityLabel("Choose audio output")
                    }
                }
                .padding()
                .presentationDetents([.height(145)])
            }
            .sheet(isPresented: $addingToPlaylist) { if let song = player.currentSong { AddToPlaylistView(songs: [song]) } }
    }

    private var playerContent: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, 600)
            let tight = geometry.size.height < 650 || typeSize.isAccessibilitySize
            ZStack {
                if showingQueue {
                    QueueView(backToPlayer: closeQueue)
                        .transition(.move(edge: .bottom))
                        .zIndex(1)
                } else if let song = player.currentSong {
                    VStack(spacing: tight ? 4 : 8) {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.down").font(.subheadline)
                                .foregroundStyle(.secondary).frame(width: 88, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss Now Playing")
                        .simultaneousGesture(playerDrag(.grabber))

                        if !showingLyrics {
                            playerArtwork(width: width, availableHeight: max(0, geometry.size.height - (typeSize.isAccessibilitySize ? 420 : 280)))
                        }
                        metadata(song).padding(.horizontal, 20)
                        if showingLyrics {
                            ScrollView {
                                Text(song.lyrics ?? "").font(.title2.bold())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 20).textSelection(.enabled)
                            }.frame(maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                        NowPlayingWaveform(song: song, onDismiss: { dismiss() }).id(song.id)
                        bottomBar(song)
                    }
                    .padding(.bottom, 4)
                    .offset(y: drag.downward)
                    .transition(.offset(y: -geometry.size.height * 0.38).combined(with: .opacity))
                } else {
                    ContentUnavailableView("Nothing Playing", systemImage: "music.note")
                }
            }
            .frame(width: width)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .background {
                ZStack {
                    Color(white: 0.08)
                    if !disablePlayerBlur, let art = player.currentArtwork {
                        Image(decorative: art, scale: 1).resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped().blur(radius: 80).opacity(0.25)
                    }
                    LinearGradient(stops: [.init(color: Color(white: 0.08), location: 0),
                                           .init(color: .clear, location: 0.42),
                                           .init(color: Color(white: 0.08), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }.ignoresSafeArea().accessibilityHidden(true)
            }
        }
        .presentationBackground(disablePlayerBlur ? Color(white: 0.08) : .clear)
        .sensoryFeedback(.impact(weight: .light),
                         trigger: abs(drag.horizontal) >= PlayerDragPolicy.skipDistance) { _, crossed in crossed }
        .preferredColorScheme(.dark)
    }

    private func metadata(_ song: Song) -> some View {
        let format = "\(song.formatName) \(SignalPath.rateLabel(song.sampleRate)) kHz \(song.bitDepth) bit"
        return VStack(alignment: .leading, spacing: 4) {
            Text(song.title).font(.title2.weight(.semibold)).lineLimit(1).foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Text("\(song.artist) - \(song.album)").font(.subheadline).lineLimit(1)
            if let path = player.signalPath {
                SignalPathBadge(path: path, minimumHeight: 28, plain: true, label: format)
            } else {
                Text(format).font(.caption).lineLimit(1).frame(minHeight: 28)
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bottomBar(_ song: Song) -> some View {
        HStack(spacing: 8) {
            Button(action: openQueue) {
                HStack(spacing: 10) {
                    Image(systemName: "list.bullet").foregroundStyle(.orange)
                    Text(player.upcomingSongs.first.map { "\($0.title) - \($0.artist)" } ?? "Queue is empty")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open queue")
            .simultaneousGesture(playerDrag(.queuePreview))
            moreMenu(song)
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
    }

    private func openQueue() {
        withAnimation(.easeInOut(duration: 0.28)) { showingQueue = true }
    }

    private func closeQueue() {
        withAnimation(.easeInOut(duration: 0.28)) { showingQueue = false }
    }

    private func playerArtwork(width: CGFloat, availableHeight: CGFloat) -> some View {
        let maximum = max(0, min(width - 32, availableHeight))
        let offset = drag.horizontal
        let step = maximum + 24
        return ZStack {
            if offset != 0, let preview = drag.preview {
                PreviewAlbumArt(song: preview) { artwork in albumImage(artwork, size: maximum) }
                    .id(preview.id).offset(x: offset + (offset < 0 ? step : -step))
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            albumImage(player.currentArtwork, size: maximum)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .accessibilityAction { player.togglePlayPause(source: .artworkTap) }
            .accessibilityAction(named: Text("Next track")) { player.swipeTrack(forward: true) }
            .accessibilityAction(named: Text("Previous track")) { player.previous() }
            .gesture(playerDrag(.upperPlayer))
            .gesture(ArtworkTap {
                player.togglePlayPause(source: .artworkTap)
            })
            .offset(x: offset)
        }
        .frame(width: width, height: maximum)
    }

    private func albumImage(_ artwork: CGImage?, size: CGFloat) -> some View {
        ZStack {
            if let art = artwork {
                Image(decorative: art, scale: 1).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.10).overlay { Image(systemName: "music.note").font(.largeTitle) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: player.isPlaying ? 14 : 22))
        .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
        .scaleEffect(player.isPlaying ? 1 : 0.85, anchor: .center)
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: player.isPlaying)
    }

    private struct PreviewAlbumArt<Content: View>: View {
        let song: Song
        @ViewBuilder let content: (CGImage?) -> Content
        @State private var artwork: CGImage?

        var body: some View {
            content(artwork ?? song.cachedArtwork()).task {
                guard song.hasArtwork, song.cachedArtwork() == nil else { return }
                let image = await Task.detached(priority: .userInitiated) { [song] in song.loadArtwork() }.value
                if !Task.isCancelled { artwork = image }
            }
        }
    }

    private func playerDrag(_ surface: PlayerDragPolicy.Surface) -> some Gesture {
        DragGesture(minimumDistance: PlayerDragPolicy.lockDistance, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state.surface = surface
                state.x = value.translation.width
                state.y = value.translation.height
                state.policy.update(x: state.x, y: state.y)
                if state.horizontal != 0 {
                    state.preview = player.swipePreview(forward: state.horizontal < 0, usesPreviousSemantics: true)
                }
            }
            .onEnded { value in
                var policy = drag.policy
                let x = Double(value.translation.width)
                let y = Double(value.translation.height)
                policy.update(x: x, y: y)
                switch policy.action(surface: surface, x: x, y: y, verticalVelocity: value.velocity.height) {
                case .dismiss: dismiss()
                case .next: player.swipeTrack(forward: true)
                case .previous: player.previous()
                case .openQueue: openQueue()
                default: break
                }
            }
    }

    private func moreMenu(_ song: Song) -> some View {
        Menu {
            Button(showingLyrics ? "Hide Lyrics" : "Lyrics", systemImage: "quote.bubble") { showingLyrics.toggle() }
                .disabled(song.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            Button("Equalizer", systemImage: "slider.horizontal.3") { showingEQ = true }
            Button("Audio Output", systemImage: "airplay.audio") { showingAudioOutput = true }
            Button("Add to Playlist…", systemImage: "music.note.list") { addingToPlaylist = true }
            Menu("Sleep Timer", systemImage: "moon") {
                Button("Off") { player.cancelSleepTimer() }
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) minutes") { player.setSleepTimer(minutes: Double(minutes)) }
                }
                Button("End of Track") { player.sleepAfterCurrentTrack() }
            }
            Menu("ReplayGain", systemImage: "waveform") {
                Picker("ReplayGain", selection: Binding(get: { player.replayGainMode }, set: { player.replayGainMode = $0 })) {
                    ForEach(ReplayGainMode.allCases, id: \.self) { mode in Text(mode.rawValue.capitalized).tag(mode) }
                }
            }
            Button("Go to Album", systemImage: "square.stack") { goToAlbum(song) }
            Button("Go to Artist", systemImage: "person.crop.circle") { goToArtist(song) }
        } label: { Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44) }
            .tint(.primary)
            .accessibilityLabel("More playback options")
            .gesture(MenuTouchObserver { player.logPlaybackMenuTouch() })
    }
}

private struct NowPlayingWaveform: View {
    @Environment(FLACPlayer.self) private var player
    @State private var seekTime: TimeInterval?
    let song: Song
    let onDismiss: () -> Void

    var body: some View {
        let range = PlaybackSeekRange(duration: song.duration)
        let time = range.clamp(seekTime ?? player.playbackClock.time)
        VStack(spacing: 4) {
            HStack {
                Text(MusicFormatting.duration(time))
                Spacer()
                Text("−" + MusicFormatting.duration(range.duration - time))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            .padding(.horizontal, 20)
            WaveformScrubber(duration: song.duration, amplitudes: player.currentAmplitude,
                             currentTime: time, seekTime: $seekTime, height: 58,
                             playedColor: .orange, unplayedColor: .white.opacity(0.32),
                             drawsReflection: true, onDismiss: onDismiss) { player.seek(to: $0) }
        }
    }
}
#endif

struct PlaybackScrubber: View {
    @Environment(FLACPlayer.self) private var player
    @State private var seekTime: TimeInterval?
    let song: Song

    var body: some View {
        #if DEBUG
        let _ = PlaybackUITrace.signposter.emitEvent("PlaybackScrubber body")
        #endif
        HStack(spacing: 5) {
            Text(MusicFormatting.duration(displayTime))
            waveform
            Text(MusicFormatting.duration(range.duration))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .onChange(of: song.id) { _, _ in seekTime = nil }
    }

    private var range: PlaybackSeekRange { PlaybackSeekRange(duration: song.duration) }
    private var displayTime: TimeInterval { range.clamp(seekTime ?? player.playbackClock.time) }

    private var waveform: some View {
        WaveformScrubber(duration: song.duration, amplitudes: player.currentAmplitude,
                         currentTime: displayTime, seekTime: $seekTime, height: 8,
                         playedColor: .primary, unplayedColor: .primary.opacity(0.3),
                         minimumHitHeight: 24) { player.seek(to: $0) }
    }
}

struct WaveformScrubber: View {
    let duration: TimeInterval
    let amplitudes: [Float]
    let currentTime: TimeInterval
    @Binding var seekTime: TimeInterval?
    var height: CGFloat = 64
    var playedColor: Color = .accentColor
    var unplayedColor: Color = .secondary.opacity(0.25)
    var minimumHitHeight: CGFloat = 0
    var drawsReflection = false
    var onDismiss: (() -> Void)? = nil
    let onSeek: (TimeInterval) -> Void
    #if os(iOS)
    @GestureState private var scrubPolicy: PlayerDragPolicy?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @AppStorage(AudioABTest.playerBlur.key) private var disablePlayerBlur = false
    #else
    private let disablePlayerBlur = false
    #endif
    #endif
    private var range: PlaybackSeekRange { PlaybackSeekRange(duration: duration) }

    private var bars: [Float] {
        guard !amplitudes.isEmpty else { return Array(repeating: 0.08, count: 50) }
        let count = min(50, amplitudes.count)
        return (0..<count).map { index in
            let lower = index * amplitudes.count / count
            let upper = (index + 1) * amplitudes.count / count
            let value = amplitudes[lower..<upper].max() ?? 0
            return value.isFinite ? min(1, max(0, value)) : 0
        }
    }

    var body: some View {
        #if os(iOS)
        if drawsReflection {
            touchWaveform.accessibilityRepresentation { accessibleSlider }
        } else {
            compactWaveform.accessibilityRepresentation { accessibleSlider }
        }
        #else
        compactWaveform.accessibilityRepresentation { accessibleSlider }
        #endif
    }

    private var compactWaveform: some View {
        GeometryReader { geometry in
            let progress = range.fraction(at: currentTime)
            let values = bars
            HStack(alignment: .center, spacing: 2) {
                ForEach(values.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Double(index) / Double(values.count) <= progress ? playedColor : unplayedColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: max(4, CGFloat(values[index]) * (height - 4)))
                }
            }
            .frame(height: max(height, minimumHitHeight)).contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 0)
                .onChanged { value in seekTime = position(value.location.x, width: geometry.size.width) }
                .onEnded { value in
                    onSeek(position(value.location.x, width: geometry.size.width))
                    seekTime = nil
                })
        }
        .frame(height: max(height, minimumHitHeight))
    }

    private var accessibleSlider: some View {
        Slider(value: Binding(get: { range.clamp(currentTime) }, set: { onSeek(range.clamp($0)) }),
               in: 0...(range.duration > 0 ? range.duration : 1)) {
            Text("Playback position")
        }
        .disabled(range.duration == 0)
        .accessibilityValue("\(MusicFormatting.duration(range.clamp(currentTime))) of \(MusicFormatting.duration(range.duration))")
    }

    #if os(iOS)
    private var touchWaveform: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                if amplitudes.isEmpty {
                    reflectedBars(progress: 0, placeholder: true)
                        .transition(.opacity)
                } else {
                    reflectedBars(progress: range.fraction(at: currentTime), placeholder: false)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: amplitudes.isEmpty)
            .frame(height: height)
            .padding(.vertical, 12)
            .overlay(alignment: .topLeading) {
                if let seekTime {
                    Text(MusicFormatting.duration(seekTime))
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background {
                            if disablePlayerBlur { Capsule().fill(Color(white: 0.15)) }
                            else { Capsule().fill(.regularMaterial) }
                        }
                        .position(x: min(max(32, width * range.fraction(at: seekTime)), max(32, width - 32)), y: 8)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($scrubPolicy) { value, state, _ in
                    state = updatingPolicy(state, for: value)
                }
                .onChanged { value in
                    guard updatingPolicy(scrubPolicy, for: value).axis == .horizontal else { return }
                    if seekTime == nil { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                    seekTime = position(value.location.x, width: width)
                }
                .onEnded { value in
                    let policy = updatingPolicy(scrubPolicy, for: value)
                    if policy.isWaveformSeek { onSeek(position(value.location.x, width: width)) }
                    else if policy.action(surface: .waveform, x: value.translation.width, y: value.translation.height,
                                          verticalVelocity: value.velocity.height) == .dismiss { onDismiss?() }
                    seekTime = nil
                })
            .onChange(of: scrubPolicy != nil) { _, active in
                if !active { seekTime = nil }
            }
        }
        .frame(height: height + 24)
    }

    private func updatingPolicy(_ previous: PlayerDragPolicy?, for value: DragGesture.Value) -> PlayerDragPolicy {
        var policy = previous ?? PlayerDragPolicy()
        policy.update(x: value.translation.width, y: value.translation.height, lockDistance: 4)
        return policy
    }

    private func reflectedBars(progress: Double, placeholder: Bool) -> some View {
        Canvas { context, size in
            let count = placeholder ? 120 : amplitudes.count
            let step = size.width / CGFloat(count)
            let baseline = size.height * 0.72
            let width = step * 0.72
            for index in 0..<count {
                let sample = placeholder ? Float(0.10 + 0.04 * sin(Double(index) * 0.27)) : amplitudes[index]
                let level = sample.isFinite ? CGFloat(min(1, max(0, sample))) : 0
                let barHeight = max(2, level * baseline)
                let x = step * CGFloat(index)
                let color = placeholder ? unplayedColor.opacity(0.55)
                    : ((Double(index) + 0.5) / Double(count) <= progress ? playedColor : unplayedColor)
                let bar = CGRect(x: x, y: baseline - barHeight, width: width, height: barHeight)
                context.fill(Path(bar), with: .color(color))
                let reflection = CGRect(x: x, y: baseline + 1, width: width, height: barHeight * 0.35)
                context.fill(Path(reflection), with: .linearGradient(
                    Gradient(colors: [color.opacity(0.24), color.opacity(0.02)]),
                    startPoint: CGPoint(x: x, y: reflection.minY), endPoint: CGPoint(x: x, y: reflection.maxY)
                ))
            }
        }
    }
    #endif

    private func position(_ x: CGFloat, width: CGFloat) -> TimeInterval {
        range.clamp(Double(x / max(1, width)) * range.duration)
    }
}
