import SwiftUI

struct QueueView: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClear = false
    #if os(macOS)
    @State private var selection: Set<UUID> = []
    var closeInspector: (() -> Void)? = nil
    #else
    var embedded = false
    #endif

    var body: some View {
        #if os(iOS)
        if embedded {
            VStack(spacing: 0) {
                HStack {
                    Text("Up Next").font(.headline)
                    Spacer()
                    EditButton().disabled(player.upcomingQueueIDs.isEmpty).frame(minHeight: 44)
                    clearButton
                }.padding(.horizontal)
                List { sections }.listStyle(.plain).scrollContentBackground(.hidden)
            }.confirmationDialog("Clear Up Next?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive) { player.clearUpNext() }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            window
        }
        #else
        window
        #endif
    }

    private var window: some View {
        NavigationStack {
            #if os(macOS)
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
            #else
            List { sections }
                .navigationTitle("Queue")
                .toolbar { queueToolbar }
            #endif
        }
        .confirmationDialog("Clear Up Next?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { player.clearUpNext() }
            Button("Cancel", role: .cancel) {}
        }
        #if os(macOS)
        .frame(minWidth: closeInspector == nil ? 480 : nil, minHeight: closeInspector == nil ? 480 : nil)
        #endif
    }

    @ToolbarContentBuilder private var queueToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
                #if os(macOS)
                if let closeInspector { closeInspector() } else { dismiss() }
                #else
                dismiss()
                #endif
            }
        }
        ToolbarItem(placement: .cancellationAction) { clearButton }
        #if os(iOS)
        ToolbarItem(placement: .primaryAction) { EditButton().disabled(player.upcomingSongs.isEmpty) }
        #endif
    }

    private var clearButton: some View {
        Button("Clear") { confirmingClear = true }.disabled(player.upcomingQueueIDs.isEmpty)
    }

    #if os(macOS)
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
    #endif

    @ViewBuilder private var sections: some View {
        Section("Now Playing") {
            if let song = player.currentSong {
                #if os(macOS)
                SongRow(song: song).contentShape(Rectangle()).onTapGesture(count: 2) {
                    if song.isAvailable, let index = player.currentIndex { player.jump(toQueueIndex: index) }
                }.songActions(song)
                #else
                Button { if let index = player.currentIndex { player.jump(toQueueIndex: index) } } label: { SongRow(song: song) }
                    .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song, allowsQueueSwipes: false)
                #endif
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
                #if os(macOS)
                SongRow(song: row.item).contentShape(Rectangle()).tag(row.id)
                #else
                let offset = row.offset
                let song = row.item
                Button { player.jump(toQueueIndex: (player.currentIndex ?? -1) + 1 + offset) } label: { SongRow(song: song) }
                    .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song, allowsQueueSwipes: false)
                    .swipeActions {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            player.removeUpcoming(at: IndexSet(integer: offset))
                        }
                    }
                #endif
            }
            .onMove { player.moveUpcoming(from: $0, to: $1) }
            #if os(iOS)
            .onDelete { player.removeUpcoming(at: $0) }
            #endif
            if player.upcomingSongs.isEmpty { Text("Nothing up next").foregroundStyle(.secondary) }
        } header: { Text("Up Next") }
    }
}
