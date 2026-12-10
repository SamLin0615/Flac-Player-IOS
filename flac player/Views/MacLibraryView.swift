#if os(macOS)
import SwiftUI

struct MacLibraryView: View {
    @State private var showingPlayer = false
    @EnvironmentObject private var player: FLACPlayer

    var body: some View {
        TabView {
            NavigationStack { LibraryView() }
                .tabItem { Label("Library", systemImage: "music.note.house") }
            NavigationStack { PlaylistsListView() }
                .tabItem { Label("Playlists", systemImage: "music.note.list") }
            NavigationStack { SearchView() }
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                MacOutputControls()
                if player.currentSong != nil { MiniPlayerView { showingPlayer = true } }
            }
        }
        .sheet(isPresented: $showingPlayer) { FullPlayerView() }
        .frame(minWidth: 620, minHeight: 480)
    }
}
#endif
