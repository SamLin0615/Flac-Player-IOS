import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@main
struct flac_playerApp: App {
    @StateObject private var library = MusicLibrary()
    @StateObject private var player = FLACPlayer()
    @StateObject private var presets = EQPresetManager()

    var body: some Scene {
        WindowGroup {
            platformRoot
                .playbackErrorBanner(player.playbackError)
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(presets)
                .onAppear {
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
                #endif
        }
        #if os(macOS)
        .commands {
            CommandMenu("Controls") {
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
        #endif
    }

    @ViewBuilder private var platformRoot: some View {
        #if os(macOS)
        MacLibraryView()
        #else
        ContentView()
        #endif
    }

    #if os(macOS)
    private func disconnectVolume(_ notification: Notification) {
        guard let volume = notification.userInfo?["NSWorkspaceVolumeURLKey"] as? URL else { return }
        library.disconnectVolume(volume) { player.sourceWillDisconnect($0) }
    }
    #endif
}
