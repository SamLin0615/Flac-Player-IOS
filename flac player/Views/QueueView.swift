import SwiftUI

struct QueueView: View {
    @EnvironmentObject private var player: FLACPlayer
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @State private var selection: Set<UUID> = []
    var closeInspector: (() -> Void)? = nil
    #endif

    var body: some View {
        NavigationStack {
            #if os(macOS)
            List(selection: $selection) { sections }
                .onDeleteCommand {
                    let offsets = player.upcomingQueueIDs.enumerated().compactMap { selection.contains($0.element) ? $0.offset : nil }
                    player.removeUpcoming(at: IndexSet(offsets))
                    selection.removeAll()
                }
                .navigationTitle("Queue")
                .toolbar { queueToolbar }
            #else
            List { sections }
                .navigationTitle("Queue")
                .toolbar { queueToolbar }
            #endif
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
        ToolbarItem(placement: .cancellationAction) { Button("Clear") { player.clearUpNext() }.disabled(player.upcomingSongs.isEmpty) }
        #if os(iOS)
        ToolbarItem(placement: .primaryAction) { EditButton().disabled(player.upcomingSongs.isEmpty) }
        #endif
    }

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
            #if os(macOS)
            let ids = player.upcomingQueueIDs
            let songs = player.upcomingSongs
            ForEach(ids, id: \.self) { id in
                if let offset = ids.firstIndex(of: id), songs.indices.contains(offset) {
                    let song = songs[offset]
                    SongRow(song: song)
                        .contentShape(Rectangle())
                        .tag(id)
                        .onTapGesture(count: 2) { player.jump(toQueueIndex: (player.currentIndex ?? -1) + 1 + offset) }
                        .contextMenu {
                            Button("Play Next") { player.moveUpcoming(from: IndexSet(integer: offset), to: 0) }
                                .disabled(offset == 0)
                            Button("Remove from Queue", role: .destructive) {
                                player.removeUpcoming(at: IndexSet(integer: offset))
                                selection.remove(id)
                            }
                        }
                }
            }
            .onMove { player.moveUpcoming(from: $0, to: $1) }
            #else
            ForEach(Array(player.upcomingSongs.enumerated()), id: \.offset) { offset, song in
                Button { player.jump(toQueueIndex: (player.currentIndex ?? -1) + 1 + offset) } label: { SongRow(song: song) }
                    .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song, allowsQueueSwipes: false)
                    .swipeActions {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            player.removeUpcoming(at: IndexSet(integer: offset))
                        }
                    }
            }
            .onMove { player.moveUpcoming(from: $0, to: $1) }
            .onDelete { player.removeUpcoming(at: $0) }
            #endif
            if player.upcomingSongs.isEmpty { Text("Nothing up next").foregroundStyle(.secondary) }
        } header: { Text("Up Next") }
    }
}
