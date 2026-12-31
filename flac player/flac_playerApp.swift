import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@main
struct flac_playerApp: App {
    @State private var library = MusicLibrary()
    @State private var player = FLACPlayer()
    @StateObject private var presets = EQPresetManager()
    #if DEBUG
    @State private var openTestEQ = ProcessInfo.processInfo.arguments.contains("-UITestOpenEQEditor")
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var equalizer = EqualizerVisibility()
    private let equalizerID = "equalizer"
    #endif

    var body: some Scene {
        WindowGroup {
            platformRoot
                .playbackErrorBanner(player.playbackError)
                .environment(library)
                .environment(player)
                .environmentObject(presets)
                .onAppear {
                    #if os(macOS) && DEBUG
                    if openTestEQ {
                        openTestEQ = false
                        openWindow(id: equalizerID)
                    }
                    #endif
                    #if os(iOS)
                    AudioDiagnostics.setEnabled(UserDefaults.standard.bool(forKey: AudioDiagnostics.key))
                    #endif
                    let library = self.library
                    let player = self.player
                    player.onTrackPlayed = { [weak library] song in library?.recordPlay(song) }
                    player.resolveSong = { [weak library] id in
                        guard let library else { return nil }
                        return library.song(withID: library.migratedSongID(id))
                    }
                    player.onAmplitudeComputed = { [weak library] song, data in library?.cacheAmplitude(data, for: song) }
                    library.onScanFinished = { [weak library, weak player] in
                        guard let library, let player else { return }
                        player.migrateQueue(using: library)
                        player.migrateSavedSession(using: library)
                        player.restoreSession(using: library)
                        player.refreshCurrentSong()
                    }
                    library.refresh()
                }
                #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    player.systemWillTerminate()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                    player.systemWillSleep()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willUnmountNotification)) {
                    disconnectVolume($0)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) {
                    disconnectVolume($0)
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
                    library.volumeMounted()
                }
                #else
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    library.refresh()
                }
                #if DEBUG
                .fullScreenCover(isPresented: $openTestEQ) {
                    EQView().environment(player).environmentObject(presets).tint(.orange)
                }
                #endif
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1060, height: 720)
        .commands { MacPlaybackCommands(player: player, toggleEqualizer: toggleEqualizer) }
        #endif
        #if os(macOS)
        Window("Equalizer", id: equalizerID) {
            TabView {
                EQView(close: { dismissWindow(id: equalizerID) })
                    .tabItem { Label("Advanced EQ", systemImage: "slider.horizontal.3") }
                EQPresetBrowser(utilityWindow: true)
                    .tabItem { Label("Presets", systemImage: "headphones") }
            }
            .frame(minWidth: 470, minHeight: 490)
            .environment(player)
            .environmentObject(presets)
            .onAppear { equalizer.isOpen = true }
            .onDisappear { equalizer.isOpen = false }
        }
        .defaultSize(width: 620, height: 650)
        #endif
    }

    @ViewBuilder private var platformRoot: some View {
        #if os(macOS)
        MacLibraryView(toggleEqualizer: toggleEqualizer)
        #else
        ContentView()
            .accentColor(.orange)
            .tint(.orange)
        #endif
    }

    #if os(macOS)
    private func toggleEqualizer() {
        if equalizer.isOpen { dismissWindow(id: equalizerID) }
        else { openWindow(id: equalizerID) }
    }

    private func disconnectVolume(_ notification: Notification) {
        guard let volume = notification.userInfo?["NSWorkspaceVolumeURLKey"] as? URL else { return }
        library.disconnectVolume(volume) { player.sourceWillDisconnect($0) }
    }
    #endif
}

#if os(macOS)
private final class EqualizerVisibility {
    var isOpen = false
}

private struct MacPlaybackCommands: Commands {
    @FocusedValue(\.macLibraryActions) private var macLibraryActions
    let player: FLACPlayer
    let toggleEqualizer: () -> Void

    var body: some Commands {
        CommandMenu("Controls") {
            Button(player.isPlaying ? "Pause" : "Play") { player.togglePlayPause(source: .menu) }
                .disabled(player.currentSong == nil)
            Button("Previous Track") { player.previous() }
                .keyboardShortcut(.leftArrow, modifiers: .command).disabled(player.currentSong == nil)
            Button("Next Track") { player.next() }
                .keyboardShortcut(.rightArrow, modifiers: .command).disabled(player.currentSong == nil)
            Divider()
            Button("Search Library") { macLibraryActions?.search() }
                .keyboardShortcut("f", modifiers: .command).disabled(macLibraryActions == nil)
            Button("Equalizer", action: toggleEqualizer)
                .keyboardShortcut("e", modifiers: [.command, .option])
            Button("Go to Current Song") { macLibraryActions?.currentSong() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(macLibraryActions == nil || player.currentSong == nil)
            Button("Toggle Queue") { macLibraryActions?.queue() }.disabled(macLibraryActions == nil)
            Divider()
            Button("Volume Up") { player.handleVolumeKey(.adjust(OutputPolicy.hardwareVolumeStep())) }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Volume Down") { player.handleVolumeKey(.adjust(-OutputPolicy.hardwareVolumeStep())) }
                .keyboardShortcut(.downArrow, modifiers: .command)
            Button("Toggle Mute") { player.handleVolumeKey(.mute) }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Divider()
            Button("Restore All Outputs") { player.restoreAllOutputs() }
        }
    }
}
#endif
