import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@main
struct flac_playerApp: App {
    @State private var library = MusicLibrary()
    @State private var player = FLACPlayer(eqDefaults: eqDefaults)
    @StateObject private var presets = EQPresetManager()
    #if DEBUG
    @State private var openTestEQ = false
    @State private var launchedTestEQ = false
    @State private var eqFixturePrepared = false
    private static let testFixture = ProcessInfo.processInfo.arguments.contains("-UITestEQFixture")
    private static let launchTestEQ = ProcessInfo.processInfo.arguments.contains("-UITestOpenEQEditor")
    #endif
    private static var eqDefaults: UserDefaults {
        #if DEBUG
        if testFixture, let defaults = UserDefaults(suiteName: "FlacPlayer.EQUIFixture") {
            defaults.removePersistentDomain(forName: "FlacPlayer.EQUIFixture")
            return defaults
        }
        #endif
        return .standard
    }
    #if DEBUG
    private func prepareEQFixture() {
        guard Self.testFixture, !eqFixturePrepared else { return }
        eqFixturePrepared = true
        var bands = player.eqEditorBands
        bands[2].frequency = 2500 / pow(2, 1.0 / 48)
        bands[2].gainDB = -2.4
        bands[2].q = 1.78
        bands[3].frequency = 500
        bands[3].gainDB = 0
        bands[4].frequency = 500 * pow(2, 1.0 / 3)
        bands[4].gainDB = -0.6
        player.applyEQEditor(bands: bands, preamp: -1.25, automaticHeadroom: false)
        presets.addEQTestPreset()
    }
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var equalizer = EqualizerVisibility()
    private let equalizerID = "eq"
    #endif

    var body: some Scene {
        WindowGroup {
            platformRoot
                .playbackErrorBanner(player.playbackError)
                .environment(library)
                .environment(player)
                .environmentObject(presets)
                .onAppear {
                    #if DEBUG
                    prepareEQFixture()
                    #endif
                    #if DEBUG
                    if Self.launchTestEQ, !launchedTestEQ {
                        launchedTestEQ = true
                        openTestEQ = true
                        #if os(macOS)
                        Task { @MainActor in
                            NSApp.activate(ignoringOtherApps: true)
                            openWindow(id: equalizerID)
                        }
                        #endif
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
                    if ProcessInfo.processInfo.arguments.contains("-UITestEQStandardText") {
                        EQView().environment(player).environmentObject(presets).tint(.orange).dynamicTypeSize(.large)
                    } else {
                        EQView().environment(player).environmentObject(presets).tint(.orange)
                    }
                }
                #endif
                #endif
        }
        #if os(macOS)
        .defaultLaunchBehavior(eqMainWindowLaunchBehavior)
        .defaultSize(width: 1060, height: 720)
        .commands { MacPlaybackCommands(player: player, toggleEqualizer: toggleEqualizer) }
        #endif
        #if os(macOS)
        Window("Equalizer", id: equalizerID) {
            equalizerContent
            .frame(minWidth: 470, minHeight: 490)
            .environment(player)
            .environmentObject(presets)
            .onAppear { equalizer.isOpen = true }
            .onDisappear { equalizer.isOpen = false }
        }
        .defaultLaunchBehavior(eqWindowLaunchBehavior)
        .defaultSize(width: 620, height: 650)
        #endif
    }

    @ViewBuilder private var platformRoot: some View {
        #if DEBUG
        if Self.testFixture {
            Button("Open EQ Editor") {
                #if os(macOS)
                openWindow(id: equalizerID)
                #else
                openTestEQ = true
                #endif
            }.accessibilityIdentifier("eq.test.open")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            normalRoot
        }
        #else
        normalRoot
        #endif
    }

    @ViewBuilder private var normalRoot: some View {
        #if os(macOS)
        MacLibraryView(toggleEqualizer: toggleEqualizer)
        #else
        ContentView()
            .accentColor(.orange)
            .tint(.orange)
        #endif
    }

    #if os(macOS)
    @ViewBuilder private var equalizerContent: some View {
        #if DEBUG
        if Self.testFixture && !eqFixturePrepared {
            ProgressView().onAppear { prepareEQFixture() }
        } else {
            equalizerTabs
        }
        #else
        equalizerTabs
        #endif
    }

    private var equalizerTabs: some View {
        TabView {
            EQView(close: { dismissWindow(id: equalizerID) })
                .tabItem { Label("Advanced EQ", systemImage: "slider.horizontal.3") }
            EQPresetBrowser(utilityWindow: true)
                .tabItem { Label("Presets", systemImage: "headphones") }
        }
    }

    private var eqWindowLaunchBehavior: SceneLaunchBehavior {
        #if DEBUG
        if Self.launchTestEQ { return .presented }
        #endif
        return .automatic
    }

    private var eqMainWindowLaunchBehavior: SceneLaunchBehavior {
        #if DEBUG
        if Self.testFixture { return .presented }
        #endif
        return .automatic
    }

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
