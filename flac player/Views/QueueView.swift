import SwiftUI

#if os(macOS)
struct QueueView: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClear = false
    @State private var selection: Set<UUID> = []
    var closeInspector: (() -> Void)? = nil

    var body: some View {
        NavigationStack {
            List(selection: $selection) { sections }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if !ids.isEmpty {
                        Button("Play") { playFirst(ids) }
                        Button("Play Next") {
                            player.moveUpcoming(from: offsets(ids), to: 0)
                        }
                        Button("Remove from Queue", role: .destructive) { remove(ids) }
                    }
                } primaryAction: { playFirst($0) }
                .onKeyPress(.return) {
                    guard !selection.isEmpty else { return .ignored }
                    playFirst(selection)
                    return .handled
                }
                .onDeleteCommand {
                    remove(selection)
                }
                .navigationTitle("Queue")
                .toolbar { queueToolbar }
        }
        .confirmationDialog("Clear Up Next?", isPresented: $confirmingClear, titleVisibility: .visible) { clearActions }
        .frame(minWidth: closeInspector == nil ? 480 : nil, minHeight: closeInspector == nil ? 480 : nil)
    }

    @ViewBuilder private var clearActions: some View {
        Button("Clear", role: .destructive) { player.clearUpNext() }
        Button("Cancel", role: .cancel) {}
    }

    @ToolbarContentBuilder private var queueToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
                if let closeInspector { closeInspector() } else { dismiss() }
            }
        }
        ToolbarItem(placement: .cancellationAction) { clearButton }
    }

    private var clearButton: some View {
        Button("Clear") { confirmingClear = true }.disabled(player.upcomingQueueIDs.isEmpty)
    }

    private func offsets(_ ids: Set<UUID>) -> IndexSet {
        QueueSelection.offsets(ids: player.upcomingQueueIDs, selection: ids)
    }

    private func playFirst(_ ids: Set<UUID>) {
        if let offset = offsets(ids).first {
            player.jump(toQueueIndex: (player.currentIndex ?? -1) + 1 + offset)
        }
    }

    private func remove(_ ids: Set<UUID>) {
        player.removeUpcoming(at: offsets(ids))
        selection.subtract(ids)
    }

    @ViewBuilder private var sections: some View {
        Section("Now Playing") {
            if let song = player.currentSong {
                SongRow(song: song).contentShape(Rectangle()).onTapGesture(count: 2) {
                    if song.isAvailable, let index = player.currentIndex { player.jump(toQueueIndex: index) }
                }.songActions(song)
            }
        }
        Section {
            HStack {
                Button { player.toggleShuffle() } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(player.shuffleEnabled ? Color.accentColor : Color.secondary)
                }
                Button { player.cycleRepeatMode() } label: {
                    Label(player.repeatMode == .one ? "Repeat One" : "Repeat", systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(player.repeatMode == .off ? Color.secondary : Color.accentColor)
                }
            }.buttonStyle(.borderless)
            let rows = QueueSelection.entries(ids: player.upcomingQueueIDs, items: player.upcomingSongs)
            ForEach(rows) { row in
                SongRow(song: row.item).contentShape(Rectangle()).tag(row.id)
            }
            .onMove { player.moveUpcoming(from: $0, to: $1) }
            if player.upcomingSongs.isEmpty { Text("Nothing up next").foregroundStyle(.secondary) }
        } header: { Text("Up Next") }
    }
}
#else
struct QueueView: View {
    @Environment(FLACPlayer.self) private var player
    @State private var confirmingClear = false
    @GestureState private var drag = PlayerDragPolicy()
    let backToPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text("Now Playing").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { player.toggleShuffle() } label: {
                        Image(systemName: "shuffle").foregroundStyle(player.shuffleEnabled ? Color.orange : .secondary)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Shuffle").accessibilityValue(player.shuffleEnabled ? "On" : "Off")
                    Button { player.cycleRepeatMode() } label: {
                        Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                            .foregroundStyle(player.repeatMode == .off ? Color.secondary : .orange)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Repeat")
                    .accessibilityValue(player.repeatMode == .one ? "One" : player.repeatMode == .all ? "All" : "Off")
                }.buttonStyle(.plain)
                if let song = player.currentSong {
                    HStack {
                        trackRow(song)
                        Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .accessibilityLabel(player.isPlaying ? "Playing" : "Paused")
                    }
                    .padding(.vertical, 8)
                }
                Divider()
                HStack {
                    Text("Up Next").accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Clear Queue") { confirmingClear = true }
                        .buttonStyle(.plain).disabled(player.upcomingQueueIDs.isEmpty)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .simultaneousGesture(returnDrag)

            List {
                let rows = QueueSelection.entries(ids: player.upcomingQueueIDs, items: player.upcomingSongs)
                if rows.isEmpty {
                    Text("Queue is empty").font(.subheadline).foregroundStyle(.secondary)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                ForEach(rows) { row in
                    Button { player.jump(toQueueIndex: (player.currentIndex ?? -1) + 1 + row.offset) } label: {
                        trackRow(row.item).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!row.item.isAvailable)
                    .listRowBackground(Color.clear)
                    .swipeActions {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            player.removeUpcoming(at: IndexSet(integer: row.offset))
                        }
                    }
                }
                .onMove { player.moveUpcoming(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            HStack {
                EditButton().disabled(player.upcomingQueueIDs.isEmpty)
                Spacer()
                Button("Back to Player", action: backToPlayer)
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .simultaneousGesture(returnDrag)
        }
        .alert("Clear Up Next?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) { player.clearUpNext() }
            Button("Cancel", role: .cancel) {}
        }
        .tint(.primary)
    }

    private func trackRow(_ song: Song) -> some View {
        HStack(spacing: 12) {
            ThumbnailArtworkView(song: song, size: 48, cornerRadius: 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title).font(.subheadline).lineLimit(1)
                Text("\(song.artist) · \(MusicFormatting.duration(song.duration))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var returnDrag: some Gesture {
        DragGesture(minimumDistance: PlayerDragPolicy.lockDistance, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state.update(x: value.translation.width, y: value.translation.height)
            }
            .onEnded { value in
                var policy = drag
                let x = Double(value.translation.width), y = Double(value.translation.height)
                policy.update(x: x, y: y)
                if policy.action(surface: .queue, x: x, y: y, verticalVelocity: value.velocity.height) == .closeQueue {
                    backToPlayer()
                }
            }
    }
}
#endif
