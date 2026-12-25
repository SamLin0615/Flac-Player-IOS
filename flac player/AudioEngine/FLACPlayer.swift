import Foundation
import Combine
import AudioToolbox
import MediaPlayer
#if os(macOS)
import AppKit
#else
import AVFAudio
import UIKit
#endif
import Synchronization
import os

enum RepeatMode: String, Codable {
    case off, all, one
    var next: RepeatMode {
        switch self { case .off: return .all; case .all: return .one; case .one: return .off }
    }
}

enum ReplayGainMode: String, CaseIterable { case off, track, album }

private final class PlaybackContext: @unchecked Sendable {
    let file: ExtAudioFileRef
    let sampleRate: Double
    let channels: Int
    let totalFrames: Int64
    var renderRate: Double?
    let transport: PCMTransport
    let destinations: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let eq: EQEngine
    var rateConverter: AudioComponentInstance?
    let wake = DispatchSemaphore(value: 0)
    let readers = DispatchGroup()
    let exiting = Atomic<Bool>(false)
    let outputRunning = Atomic<Bool>(false)
    let outputQuantum = Atomic<UInt32>(0)
    #if os(macOS)
    let declick = DeclickRamp()
    let routeSilent = Atomic<Bool>(false)

    func silenceIfRouteLost(_ data: UnsafeMutablePointer<AudioBufferList>?) -> Bool {
        guard routeSilent.load(ordering: .acquiring) else { return false }
        if let data {
            for buffer in UnsafeMutableAudioBufferListPointer(data) {
                if let bytes = buffer.mData { memset(bytes, 0, Int(buffer.mDataByteSize)) }
            }
        }
        return true
    }

    func applyDeclick(_ data: UnsafeMutablePointer<AudioBufferList>?, frames: Int) {
        guard let data else { return }
        let output = UnsafeMutableAudioBufferListPointer(data)
        guard output.count == channels else { return }
        for channel in 0..<channels {
            let buffer = output[channel]
            guard let pointer = buffer.mData, Int(buffer.mDataByteSize) >= frames * MemoryLayout<Float>.stride else { return }
            (destinations + channel).initialize(to: pointer.assumingMemoryBound(to: Float.self))
        }
        declick.process(destinations, channels: channels, frames: frames, ready: transport.isReadyToRender)
    }
    #endif
    private var eqGeneration: Int64 = 0
    #if DEBUG
    var lastLoggedDropouts: Int64 = -1
    var lastLoggedOverruns: Int64 = -1
    var deadlineRate: Double = 0
    let overruns = Atomic<Int64>(0)
    let longestRenderNS = Atomic<UInt64>(0)

    func recordRender(start: UInt64, frames: Int) {
        guard frames > 0, deadlineRate > 0 else { return }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        if elapsed > longestRenderNS.load(ordering: .relaxed) { longestRenderNS.store(elapsed, ordering: .relaxed) }
        if Double(elapsed) > Double(frames) / deadlineRate * 1_000_000_000 {
            _ = overruns.wrappingAdd(1, ordering: .relaxed)
        }
    }
    #endif

    init(file: ExtAudioFileRef, sampleRate: Double, channels: Int, totalFrames: Int64,
         position: Int64, played: Int64, eq: EQEngine) {
        self.file = file
        self.sampleRate = sampleRate
        self.channels = channels
        self.totalFrames = totalFrames
        transport = PCMTransport(capacity: max(4096, Int(sampleRate) * 4), channels: channels,
                                 position: position, played: played)
        destinations = .allocate(capacity: channels)
        self.eq = eq
    }
    deinit { destinations.deallocate() }

    func render(data: UnsafeMutablePointer<AudioBufferList>?, frames: Int) -> OSStatus {
        guard let data else { return kAudio_ParamError }
        let output = UnsafeMutableAudioBufferListPointer(data)
        guard output.count == channels else { return kAudio_ParamError }
        for channel in 0..<channels {
            let buffer = output[channel]
            guard let pointer = buffer.mData, Int(buffer.mDataByteSize) >= frames * MemoryLayout<Float>.stride else {
                return kAudio_ParamError
            }
            (destinations + channel).initialize(to: pointer.assumingMemoryBound(to: Float.self))
        }
        let count = transport.pull(destinations, frames: frames)
        if count > 0 {
            let generation = transport.renderGeneration
            eq.beginRender(resetHistory: generation != eqGeneration)
            eqGeneration = generation
            for channel in 0..<channels { eq.process(channel: channel, buffer: destinations[channel], frames: count) }
        }
        return noErr
    }
}

@MainActor
final class FLACPlayer: ObservableObject {
    private final class RenderBinding {
        var context: Unmanaged<PlaybackContext>?
    }

    @Published private(set) var playbackError: String?
    @Published private(set) var signalPath: SignalPath?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentSong: Song?
    @Published private(set) var currentIndex: Int?
    @Published private(set) var queue: [Song] = []
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var currentAmplitude: [Float] = []
    @Published var shuffleEnabled = false {
        didSet {
            requireMain()
            if oldValue != shuffleEnabled && !changingQueue { reorderForShuffle(); persistSession() }
        }
    }
    @Published var repeatMode: RepeatMode = .off { didSet { requireMain(); persistSession() } }
    @Published var replayGainMode: ReplayGainMode {
        didSet { requireMain(); UserDefaults.standard.set(replayGainMode.rawValue, forKey: "ReplayGainMode"); publishReplayGain() }
    }
    @Published var replayGainPreampDB: Double {
        didSet { requireMain(); UserDefaults.standard.set(replayGainPreampDB, forKey: "ReplayGainPreampDB"); publishReplayGain() }
    }
    @Published private(set) var currentEQPresetID: UUID?
    @Published private(set) var sleepTimerEndDate: Date?
    @Published private(set) var sleepAtEndOfTrack = false
    private let logger = Logger(subsystem: "sam.flac-player", category: "Playback")
    private(set) var originalQueue: [Song] = []
    var onTrackPlayed: ((Song) -> Void)? { didSet { requireMain() } }
    var resolveSong: ((String) -> Song?)?
    var onAmplitudeComputed: ((Song, [Float]) -> Void)?

    private var queueTokens: [UUID] = []
    private var originalTokens: [UUID] = []
    private var changingQueue = false
    private var restored = false
    private var audioUnit: AudioComponentInstance?
    private let renderBinding = RenderBinding()
    private var rateConverter: AudioComponentInstance?
    private var unitRenderRate: Double?
    #if os(macOS)
    @Published private(set) var isSwitchingOutput = false
    @Published private(set) var outputNotice: String?
    @Published private(set) var retryingOutputName: String?
    @Published private(set) var headphoneEQSelection: HeadphoneEQ.Selection?
    @Published private(set) var headphoneEQError: String?
    @Published private(set) var onlyEQIsRunning = false
    @Published private var onlyEQExcludesPlayer = false
    private var headphoneEQ: HeadphoneEQ?
    private var headphoneEQChoices: [String: HeadphoneEQ.Choice] =
        UserDefaults.standard.data(forKey: "HeadphoneEQChoices").flatMap {
            try? JSONDecoder().decode([String: HeadphoneEQ.Choice].self, from: $0)
        } ?? [:]
    private var headphoneEQDeviceKey: String?
    private var headphoneEQOutputUID: String?
    private var failedOutputName: String?
    private var probeSchedule = OutputPolicy.ProbeSchedule()
    private var probeTask: Task<Void, Never>?
    private var probeToken = UUID()
    private struct OutputSetupFailure: Error { let underlying: Error }
    private let output = MacOutputBackend()
    private var unitDeviceID: UInt32?
    private let volumeKeys = MacVolumeKeys()
    private let volumeHUD = MacVolumeHUD()
    #else
    private let output: OutputBackend = IOSOutputBackend()
    #endif
    private var context: PlaybackContext?
    private var operation: Task<Void, Never>?
    private var operationToken = UUID()
    private var wantsPlayback = false
    private let readerQueue = DispatchQueue(label: "flac.reader", qos: .userInitiated)
    private let waveformQueue = DispatchQueue(label: "player.waveform", qos: .utility)
    private struct WaveformRequest: Hashable {
        let id: String
        let url: URL
        let modified: Date?
        let size: Int?

        init(_ song: Song) {
            id = song.id
            url = song.url
            modified = song.modified
            size = song.fileSize
        }
    }
    private var pendingWaveforms: Set<WaveformRequest> = []
    private let eqEngine = EQEngine()
    private var uiTimer: AnyCancellable?
    #if os(iOS)
    private var backgroundTimer: AnyCancellable?
    private var isInBackground = UIApplication.shared.applicationState == .background
    #endif
    private var observers = Set<AnyCancellable>()
    private var sleepWork: DispatchWorkItem?
    private var sleepFadeWork: DispatchWorkItem?
    private var interruptionWasPlaying = false
    private var countedPlay = false
    private var endOfTrackWork: DispatchWorkItem?
    private var lastPersist = Date.distantPast

    var eqFrequencies: [Double] { eqEngine.bandFreqs }
    var eqGains: [Double] { eqEngine.bandGains }
    var eqQs: [Double] { eqEngine.bandQs }
    var eqBandsCount: Int { eqEngine.bandCount }
    var isEQBypassed: Bool { eqEngine.bypassed }
    var preampGainDB: Double { eqEngine.preampGainDB }
    var effectivePreampDB: Double { eqEngine.effectivePreampDB }
    var autoPreamp: Bool { eqEngine.autoPreamp }
    var eqSampleRate: Double { eqEngine.sampleRate }
    var eqBandTypes: [EQFilterType] { eqEngine.bandTypes }
    var upcomingSongs: [Song] {
        guard let index = currentIndex else { return [] }
        return queue.dropFirst(index + 1).map { song in
            if let resolved = resolveSong?(song.id) { return resolved }
            if resolveSong == nil { return song }
            var offline = song
            offline.isAvailable = false
            return offline
        }
    }

    init() {
        precondition(Thread.isMainThread)
        replayGainMode = ReplayGainMode(rawValue: UserDefaults.standard.string(forKey: "ReplayGainMode") ?? "") ?? .off
        replayGainPreampDB = UserDefaults.standard.double(forKey: "ReplayGainPreampDB")
        currentEQPresetID = eqEngine.selectedPresetID
        observe(.remotePlay) { $0.resume() }
        observe(.remotePause) { $0.pause() }
        observe(.remoteTogglePlayPause) { $0.togglePlayPause() }
        observe(.remoteNext) { $0.next() }
        observe(.remotePrevious) { $0.previous() }
        observeNotification(.remoteSeek) { player, notification in
            if let time = notification.object as? TimeInterval { player.seek(to: time) }
        }
        observeNotification(.remoteRepeat) { player, notification in
            guard let raw = notification.object as? Int, let type = MPRepeatType(rawValue: raw) else { return }
            switch type { case .one: player.repeatMode = .one; case .all: player.repeatMode = .all; default: player.repeatMode = .off }
        }
        observeNotification(.remoteShuffle) { player, notification in
            guard let raw = notification.object as? Int, let type = MPShuffleType(rawValue: raw) else { return }
            player.shuffleEnabled = type != .off
        }
        #if os(iOS)
        observeNotification(AVAudioSession.interruptionNotification) { player, notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                player.interruptionWasPlaying = player.isPlaying
                player.pause()
            } else {
                let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                if player.interruptionWasPlaying && options.contains(.shouldResume) { player.resume() }
                player.interruptionWasPlaying = false
            }
        }
        observeNotification(AVAudioSession.routeChangeNotification) { player, notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let changed = AudioSessionManager.shared.outputRouteChanged(from: previous)
            #if DEBUG
            print("iOS audio route notification: reason \(raw.map(String.init) ?? "unknown"), output changed: \(changed)")
            #endif
            if changed, let raw,
               AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable {
                player.interruptionWasPlaying = false
                player.pause()
            }
            player.publishSignalPath()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { player in
            AudioSessionManager.shared.mediaServicesReset()
            guard let index = player.currentIndex else { return }
            let position = player.currentTime
            let playing = player.isPlaying
            player.prepare(index: index, position: position, autoplay: playing, continuingPlay: true)
        }
        observe(UIApplication.willResignActiveNotification) { $0.persistSession() }
        observe(UIApplication.didEnterBackgroundNotification) { $0.setBackgrounded(true) }
        observe(UIApplication.willEnterForegroundNotification) { $0.setBackgrounded(false) }
        #else
        observe(NSApplication.willResignActiveNotification) { $0.persistSession() }
        observe(NSApplication.didBecomeActiveNotification) { $0.volumeKeys.refresh() }
        output.isPlaybackRequested = { [weak self] in self?.wantsPlayback == true }
        output.isPreparingPlayback = { [weak self] in self?.operation != nil }
        output.onTopologyChange = { [weak self] in self?.cancelOutputProbe() }
        output.onRouteLost = { [weak self] in
            guard let self else { return }
            self.context?.routeSilent.store(true, ordering: .releasing)
            self.cancelOperation()
            self.cancelEndOfTrack()
        }
        output.willRebind = { [weak self] lost in self?.stopForRouteSwitch(lost: lost) }
        output.onHogChange = { [weak self] in self?.volumeKeys.setExclusive($0) }
        volumeKeys.onAction = { [weak self] in self?.handleVolumeKey($0) }
        output.onChange = { [weak self] changed, resume in
            self?.outputChanged(changed: changed, resume: resume)
        }
        for notification in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: notification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshOnlyEQStatus() }
                .store(in: &observers)
        }
        DistributedNotificationCenter.default().publisher(for: HeadphoneEQ.tapExclusionsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshOnlyEQStatus() }
            .store(in: &observers)
        refreshOnlyEQStatus()
        reloadHeadphoneEQ()
        output.startMonitoring()
        #endif
    }

    isolated deinit {
        operation?.cancel()
        #if os(macOS)
        probeTask?.cancel()
        #endif
        stopTimers()
        sleepWork?.cancel()
        tearDown()
        output.deactivate()
        #if os(macOS)
        output.stopMonitoring()
        #endif
    }

    #if os(macOS)
    var outputDevices: [MacOutputDevice] { output.devices }
    var manualOutputUID: String? { output.manualUID }
    var selectedOutputName: String? { output.device?.name }
    var savedOutputName: String? {
        guard let uid = manualOutputUID else { return nil }
        return UserDefaults.standard.string(forKey: "MacOutputName.\(uid)")
    }
    var exclusiveOutputEnabled: Bool { output.exclusiveEnabled }
    var releasePausedOutput: Bool { output.releaseWhenPaused }
    var muteOtherOutputs: Bool { output.muteOtherOutputs }
    var hardwareVolume: Double? { output.hardwareVolume }
    var hardwareMute: Bool? { output.hardwareMute }

    func selectOutput(_ uid: String?) {
        if let uid, let device = output.devices.first(where: { $0.uid == uid }) {
            UserDefaults.standard.set(device.name, forKey: "MacOutputName.\(uid)")
        }
        cancelOutputProbe()
        outputNotice = nil
        failedOutputName = nil
        output.select(uid)
        scheduleOutputProbe()
    }
    func setHardwareVolume(_ value: Double) { output.setHardwareVolume(value) }
    func handleVolumeKey(_ action: MacVolumeKeys.Action) {
        switch action {
        case .adjust(let adjustment):
            if let volume = hardwareVolume {
                if hardwareMute == true { output.setHardwareMute(false) }
                setHardwareVolume(volume + adjustment)
            }
        case .mute:
            if let muted = hardwareMute { output.setHardwareMute(!muted) }
        }
        volumeHUD.show(volume: hardwareVolume, muted: hardwareMute == true)
    }
    func setMuteOtherOutputs(_ enabled: Bool) {
        output.setMuteOtherOutputs(enabled)
        objectWillChange.send()
    }
    func restoreAllOutputs() {
        pause(releaseOutput: false)
        tearDown()
        playbackError = nil
        output.restoreAllOutputs()
        outputChanged(changed: false, resume: false)
    }
    func setExclusiveOutputEnabled(_ enabled: Bool) {
        cancelOutputProbe()
        output.setExclusiveEnabled(enabled)
        scheduleOutputProbe()
    }
    func setReleasePausedOutput(_ release: Bool) {
        output.setReleaseWhenPaused(release)
        if release && !wantsPlayback { output.pause() }
        outputChanged(changed: false, resume: false)
    }

    func systemWillSleep() {
        pause()
        output.deactivate()
        publishSignalPath()
    }

    func systemWillTerminate() {
        stop(clearSong: false)
        output.stopMonitoring()
    }

    private func stopForRouteSwitch(lost: Bool) {
        cancelOutputProbe()
        if lost { context?.routeSilent.store(true, ordering: .releasing) }
        stopOutput(declick: !lost)
        updateTimeAndStats()
        if lost, let context {
            context.exiting.store(true, ordering: .releasing)
            context.wake.signal()
            context.readers.wait()
            context.transport.ring.discard(upTo: context.transport.ring.producerIndex)
        }
    }

    private func outputChanged(changed: Bool, resume: Bool) {
        if let uid = manualOutputUID, let name = output.devices.first(where: { $0.uid == uid })?.name,
           savedOutputName != name {
            UserDefaults.standard.set(name, forKey: "MacOutputName.\(uid)")
        }
        objectWillChange.send()
        refreshHeadphoneEQSelection(reloadOnDeviceChange: true)
        if changed, let index = currentIndex, queue.indices.contains(index), isAvailable(queue[index]), output.device != nil {
            prepare(index: index, position: currentTime, autoplay: resume, continuingPlay: true, forceOutputRebuild: true)
        } else if changed {
            cancelOperation()
            tearDown()
            isPlaying = false
            stopTimers()
            NowPlayingManager.shared.update(elapsed: currentTime, isPlaying: false)
        }
        publishSignalPath()
    }

    private static var defaultHeadphoneEQFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OnlyEQ", isDirectory: true)
    }

    var headphoneEQFolder: URL {
        UserDefaults.standard.string(forKey: "HeadphoneEQFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? Self.defaultHeadphoneEQFolder
    }

    func chooseHeadphoneEQFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose the headphone-eq Data Folder"
        panel.prompt = "Use Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = FileManager.default.fileExists(atPath: headphoneEQFolder.path) ?
            headphoneEQFolder : Self.defaultHeadphoneEQFolder.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "HeadphoneEQFolder")
        reloadHeadphoneEQ()
    }

    func reloadHeadphoneEQ() {
        readHeadphoneEQ()
        refreshHeadphoneEQSelection()
    }

    private func readHeadphoneEQ() {
        guard FileManager.default.fileExists(atPath: headphoneEQFolder.path) else {
            headphoneEQ = nil
            headphoneEQError = "No headphone-eq data folder found. Choose the OnlyEQ folder to read your presets."
            return
        }
        do {
            headphoneEQ = try HeadphoneEQ(directory: headphoneEQFolder)
            headphoneEQError = nil
        } catch {
            headphoneEQ = nil
            headphoneEQError = "Couldn’t read headphone-eq data: \(error.localizedDescription)"
        }
    }

    var headphoneEQModels: [HeadphoneEQ.Model] {
        headphoneEQDeviceKey.flatMap { headphoneEQ?.models(for: $0) } ?? []
    }

    var headphoneEQPresets: [HeadphoneEQ.Preset] {
        guard let key = headphoneEQDeviceKey else { return [] }
        return headphoneEQ?.availablePresets(for: headphoneEQModelID, key: key) ?? []
    }

    private var headphoneEQModelID: UUID? {
        headphoneEQSelection?.modelID ?? output.device.flatMap { headphoneEQChoices[$0.uid]?.modelID } ??
            headphoneEQDeviceKey.flatMap { headphoneEQ?.libraries[$0]?.activeModelID }
    }

    var isUsingBuiltInJack: Bool { output.isUsingBuiltInJack }

    var showsHeadphoneQuickPicker: Bool {
        guard output.device != nil else { return false }
        let count = headphoneEQDeviceKey.flatMap { headphoneEQ?.libraries[$0]?.models?.count } ?? 0
        return isUsingBuiltInJack || count != 1
    }

    func selectHeadphoneEQModel(_ model: UUID) {
        changeHeadphoneEQChoice {
            $0.modelID = model
            $0.usePlayerEQ = false
        }
    }

    func selectHeadphoneEQPreset(_ preset: UUID) {
        let model = headphoneEQModelID
        changeHeadphoneEQChoice {
            $0.presetByModel[model?.uuidString ?? "device"] = preset
            $0.usePlayerEQ = false
        }
    }

    func usePlayerEQForOutput() {
        changeHeadphoneEQChoice { $0.usePlayerEQ = true }
    }

    func followHeadphoneEQForOutput() {
        guard let uid = output.device?.uid else { return }
        headphoneEQChoices[uid] = nil
        saveHeadphoneEQChoices()
    }

    private func changeHeadphoneEQChoice(_ update: (inout HeadphoneEQ.Choice) -> Void) {
        guard let uid = output.device?.uid else { return }
        update(&headphoneEQChoices[uid, default: .init()])
        saveHeadphoneEQChoices()
    }

    private func saveHeadphoneEQChoices() {
        if let data = try? JSONEncoder().encode(headphoneEQChoices) {
            UserDefaults.standard.set(data, forKey: "HeadphoneEQChoices")
        }
        refreshHeadphoneEQSelection()
    }

    private func refreshHeadphoneEQSelection(reloadOnDeviceChange: Bool = false) {
        let device = output.device
        if reloadOnDeviceChange {
            guard headphoneEQOutputUID != device?.uid else { return }
            readHeadphoneEQ()
        }
        headphoneEQOutputUID = device?.uid
        headphoneEQDeviceKey = device.flatMap { headphoneEQ?.deviceKey(uid: $0.uid, name: $0.name) }
        let selection = device.flatMap {
            headphoneEQ?.selection(uid: $0.uid, name: $0.name, choice: headphoneEQChoices[$0.uid],
                                   autoPreamp: UserDefaults(suiteName: HeadphoneEQ.bundleID)?.object(forKey: "autoPreamp") as? Bool ?? true)
        }
        if selection != headphoneEQSelection {
            headphoneEQSelection = selection
            eqEngine.setImportedEQ(bands: selection?.bands, preampDB: selection?.preampDB ?? 0)
        }
        publishSignalPath()
    }

    private func refreshOnlyEQStatus() {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: HeadphoneEQ.bundleID).map(\.processIdentifier))
        onlyEQIsRunning = !pids.isEmpty
        let path = Self.defaultHeadphoneEQFolder.appendingPathComponent("tap-exclusions.json")
        if !pids.isEmpty, let bundleID = Bundle.main.bundleIdentifier,
           let data = try? Data(contentsOf: path),
           let state = try? JSONDecoder().decode(HeadphoneEQ.TapExclusions.self, from: data) {
            onlyEQExcludesPlayer = state.contains(bundleID: bundleID, pid: ProcessInfo.processInfo.processIdentifier,
                                                  runningOnlyEQPIDs: pids)
        } else {
            onlyEQExcludesPlayer = false
        }
        publishSignalPath()
    }

    var headphoneEQWarning: String? {
        guard let device = output.device else { return nil }
        let appliesEQ = !eqEngine.bypassed && (headphoneEQSelection?.altersSignal ??
            (eqEngine.effectivePreampDB != 0 || eqEngine.bandGains.contains { $0 != 0 }))
        if device.uid.hasPrefix(HeadphoneEQ.aggregateUIDPrefix) || device.name == "OnlyEQ" {
            return appliesEQ ? "Possible double EQ: the selected output is an OnlyEQ device." :
                "The selected OnlyEQ output may alter the signal even when the player’s EQ is off."
        }
        guard !output.exclusive, onlyEQIsRunning, !onlyEQExcludesPlayer else { return nil }
        return appliesEQ ? "Possible double EQ: OnlyEQ can process this shared output. Disable its EQ or exclude this app in OnlyEQ." :
            "OnlyEQ may process this shared output even when the player’s EQ is off. Exclude this app in OnlyEQ for unprocessed playback."
    }

    private func scheduleOutputProbe() {
        guard probeTask == nil, isPlaying, let preferred = output.preferredProbe else { return }
        let token = probeToken
        probeTask = Task { [weak self] in
            defer {
                if let self, self.probeToken == token {
                    self.probeTask = nil
                    self.retryingOutputName = nil
                }
            }
            while let delay = self?.probeSchedule.nextDelay(for: preferred.target) {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                guard let self, !Task.isCancelled, self.isPlaying,
                      self.output.preferredProbe?.target == preferred.target,
                      let channelCount = self.context?.channels, let channels = UInt32(exactly: channelCount) else { return }
                self.retryingOutputName = preferred.device.name
                do {
                    try await self.output.probe(preferred.target, device: preferred.device, channels: channels)
                    guard !Task.isCancelled, self.isPlaying else { return }
                    self.outputNotice = nil
                    self.output.acceptProbe(preferred.target)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    self.logger.notice("Preferred output probe failed for \(preferred.device.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    self.retryingOutputName = nil
                }
            }
        }
    }

    private func cancelOutputProbe() {
        probeToken = UUID()
        probeTask?.cancel()
        probeTask = nil
        retryingOutputName = nil
        probeSchedule.cancel()
    }
    #endif

    private func requireMain() { precondition(Thread.isMainThread, "Playback API must run on the main thread") }
    private func observe(_ name: Notification.Name, action: @escaping @MainActor (FLACPlayer) -> Void) {
        observeNotification(name) { player, _ in action(player) }
    }
    private func observeNotification(_ name: Notification.Name, action: @escaping @MainActor (FLACPlayer, Notification) -> Void) {
        NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
            .sink { [weak self] notification in if let self = self { action(self, notification) } }.store(in: &observers)
    }

    func play(songs: [Song], startAt: Int? = nil, shuffle: Bool = false) {
        requireMain()
        let selected = startAt.flatMap { songs.indices.contains($0) ? songs[$0] : nil }
        if let selected, !isAvailable(selected) { return }
        let playable = songs.enumerated().filter { isAvailable($0.element) }
        guard !playable.isEmpty || songs.isEmpty else { return }
        let startAt = startAt.flatMap { index in playable.firstIndex { $0.offset == index } }
        let songs = playable.map(\.element)
        guard !songs.isEmpty else {
            stop()
            queue = []; queueTokens = []; originalQueue = []; originalTokens = []
            UserDefaults.standard.removeObject(forKey: "PlaybackSession.v1")
            return
        }
        changingQueue = true
        originalQueue = songs
        originalTokens = songs.map { _ in UUID() }
        queue = songs
        queueTokens = originalTokens
        let start = startAt ?? (shuffle ? Int.random(in: songs.indices) : 0)
        currentIndex = min(max(0, start), songs.count - 1)
        shuffleEnabled = shuffle
        changingQueue = false
        if shuffle { reorderForShuffle() }
        prepare(index: currentIndex ?? 0, autoplay: true)
    }

    func playQueue(songs: [Song], startIndex: Int = 0) { play(songs: songs, startAt: startIndex) }
    func play(song: Song) { play(songs: [song]) }
    func togglePlayPause() { requireMain(); wantsPlayback ? pause() : resume() }

    func pause() {
        pause(releaseOutput: true)
    }

    private func pause(releaseOutput: Bool) {
        requireMain()
        let cancelPendingActivation = operation != nil && wantsPlayback && !isPlaying
        cancelOperation()
        cancelEndOfTrack()
        wantsPlayback = false
        stopOutput(declick: true)
        if let context {
            context.wake.signal()
        }
        if releaseOutput {
            if cancelPendingActivation { output.deactivate() }
            else { output.pause() }
        }
        #if os(macOS)
        cancelOutputProbe()
        failedOutputName = nil
        outputNotice = nil
        #endif
        isPlaying = false
        updateTimeAndStats()
        if let context { logRenderDiagnostics(context) }
        resetFade()
        stopTimers()
        NowPlayingManager.shared.update(elapsed: currentTime, isPlaying: false)
        persistSession()
        publishSignalPath()
    }

    func resume() {
        requireMain()
        guard let song = currentSong, isAvailable(song) else { return }
        if wantsPlayback { return }
        guard let unit = audioUnit, unitRenderRate != nil, context != nil else {
            if let currentIndex { prepare(index: currentIndex, position: currentTime, autoplay: true) }
            return
        }
        cancelOperation()
        wantsPlayback = true
        let token = operationToken
        #if os(macOS)
        let generation = output.generation
        isSwitchingOutput = true
        #endif
        operation = Task { [weak self] in
            guard let self, self.operationToken == token else { return }
            defer { self.finishOutputOperation(token) }
            do {
                #if os(macOS)
                do {
                    try await self.output.waitUntilReady(generation: generation)
                    try self.output.requireCurrentGeneration(generation)
                    try await self.output.activate(for: song.sampleRate)
                } catch is CancellationError {
                    return
                } catch {
                    try self.output.requireCurrentGeneration(generation)
                    if self.recoverMacOutput() { return }
                    throw error
                }
                #else
                try await self.output.activate(for: song.sampleRate)
                #endif
                guard self.operationToken == token, !Task.isCancelled else { return }
                #if os(macOS)
                try self.output.requireCurrentGeneration(generation)
                #endif
                try self.startOutput(unit)
            } catch {
                guard self.operationToken == token, !Task.isCancelled, !(error is CancellationError) else { return }
                self.failPlayback(error)
            }
        }
    }

    private func declickDown() {
        #if os(macOS)
        guard let context, context.outputRunning.load(ordering: .acquiring), !context.transport.ended,
              !context.declick.isSilent else { return }
        context.declick.request(up: false, frames: declickFrames(context))
        let deadline = DispatchTime.now().uptimeNanoseconds + 30_000_000
        while !context.declick.isSilent && DispatchTime.now().uptimeNanoseconds < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        #endif
    }

    #if os(macOS)
    private func declickFrames(_ context: PlaybackContext) -> Int {
        max(1, Int((context.renderRate ?? context.sampleRate) * 0.01))
    }
    #endif

    private func stopOutput(declick: Bool) {
        if declick { declickDown() }
        if let unit = audioUnit { AudioOutputUnitStop(unit) }
        context?.outputRunning.store(false, ordering: .releasing)
    }

    private func startOutput(_ unit: AudioComponentInstance, declick: Bool = true, startAttempt: Int = 0) throws {
        if context?.transport.ended == true { seek(to: 0) }
        #if os(macOS)
        if declick, let context { context.declick.request(up: true, frames: declickFrames(context)) }
        #endif
        #if os(macOS)
        let status = output.start(unit)
        #else
        let status = AudioOutputUnitStart(unit)
        #endif
        #if os(macOS)
        if status != noErr {
            let name = output.device?.name ?? "Unknown"
            let uid = output.device?.uid ?? "Unknown"
            let id = output.device?.id ?? 0
            logger.error("AudioOutputUnitStart failed for \(name, privacy: .public) (UID \(uid, privacy: .public), ID \(id), attempt \(startAttempt + 1)), OSStatus \(status, privacy: .public)")
            if let index = currentIndex, queue.indices.contains(index), isAvailable(queue[index]),
               OutputPolicy.startRetryDelay(afterAttempt: startAttempt) != nil {
                prepare(index: index, position: currentTime, autoplay: true, continuingPlay: true,
                        declick: true, startAttempt: startAttempt + 1)
                return
            }
            if recoverMacOutput() { return }
        }
        #endif
        try PlaybackFailure.check(status, "Could not start the audio output.")
        #if os(macOS)
        output.playbackStarted()
        #endif
        if let context {
            context.outputRunning.store(true, ordering: .releasing)
            context.wake.signal()
        }
        playbackError = nil
        #if os(macOS)
        if let failedOutputName, let name = output.device?.name {
            outputNotice = "Couldn't start \(failedOutputName); playing on \(name)"
            self.failedOutputName = nil
        }
        #endif
        isPlaying = true
        #if os(macOS)
        scheduleOutputProbe()
        #endif
        NowPlayingManager.shared.update(elapsed: currentTime, isPlaying: true)
        startTimers()
        if let context, let generation = context.transport.seek.load()?.generation {
            scheduleEndOfTrack(context, generation: generation)
        }
        if let song = currentSong { requestWaveform(for: song) }
        if let end = sleepTimerEndDate, end <= Date() { beginFade() }
        else { scheduleEndOfTrackFade() }
        publishSignalPath()
    }

    func stop(clearSong: Bool = true) {
        requireMain()
        pause()
        tearDown()
        output.deactivate()
        cancelSleepTimer()
        if clearSong {
            currentSong = nil; currentIndex = nil; currentTime = 0; currentAmplitude = []
            NowPlayingManager.shared.clear()
        }
        publishSignalPath()
    }

    func seek(to time: TimeInterval) {
        requireMain()
        guard time.isFinite, let context = context else { return }
        let position = min(max(0, time), Double(context.totalFrames) / context.sampleRate)
        cancelEndOfTrack()
        if isPlaying { declickDown() }
        context.transport.seek.publish(Int64(position * context.sampleRate))
        #if os(macOS)
        if isPlaying { context.declick.request(up: true, frames: declickFrames(context)) }
        #endif
        currentTime = position
        context.wake.signal()
        scheduleEndOfTrackFade()
        NowPlayingManager.shared.update(elapsed: position, isPlaying: isPlaying)
        persistSession()
    }

    func skip(by seconds: TimeInterval) { requireMain(); seek(to: currentTime + seconds) }
    func next() { requireMain(); advance(natural: false) }
    func previous() {
        requireMain()
        if currentTime > 3 { seek(to: 0); return }
        guard let index = currentIndex else { return }
        if let previous = QueueSelection.previousIndex(before: index, count: queue.count, wraps: repeatMode == .all,
                                                       isAvailable: { isAvailable(queue[$0]) }) {
            prepare(index: previous, autoplay: true)
        }
    }
    func jump(toQueueIndex index: Int) { requireMain(); guard queue.indices.contains(index) else { return }; prepare(index: index, autoplay: true) }

    #if os(iOS)
    func swipePreview(forward: Bool) -> Song? {
        guard let index = swipeIndex(forward: forward) else { return nil }
        return resolveSong?(queue[index].id) ?? queue[index]
    }

    func swipeTrack(forward: Bool) {
        guard let index = swipeIndex(forward: forward) else { return }
        jump(toQueueIndex: index)
    }

    private func swipeIndex(forward: Bool) -> Int? {
        guard let index = currentIndex else { return nil }
        if forward {
            return QueueSelection.nextIndex(after: index, count: queue.count, isAvailable: { isAvailable(queue[$0]) })
                ?? (repeatMode == .all ? queue.indices.first(where: { isAvailable(queue[$0]) }) : nil)
        }
        return QueueSelection.previousIndex(before: index, count: queue.count, wraps: repeatMode == .all,
                                            isAvailable: { isAvailable(queue[$0]) })
    }
    #endif

    private func advance(natural: Bool) {
        guard let index = currentIndex else { return }
        if natural && sleepAtEndOfTrack { pause(); cancelSleepTimer(); return }
        if natural && repeatMode == .one && isAvailable(queue[index]) { prepare(index: index, autoplay: true, declick: false); return }
        if let next = QueueSelection.nextIndex(after: index, count: queue.count, isAvailable: { isAvailable(queue[$0]) }) {
            prepare(index: next, autoplay: true, declick: !natural)
        } else if let first = queue.indices.first(where: { isAvailable(queue[$0]) }) {
            prepare(index: first, autoplay: repeatMode == .all, declick: !natural)
        } else { stop(clearSong: false) }
    }

    func playNext(_ songs: [Song]) { requireMain(); insert(songs, at: (currentIndex ?? -1) + 1) }
    func addToQueue(_ songs: [Song]) { requireMain(); insert(songs, at: queue.count) }
    private func insert(_ songs: [Song], at index: Int) {
        let songs = songs.filter(isAvailable)
        guard !songs.isEmpty else { return }
        let tokens = songs.map { _ in UUID() }
        queue.insert(contentsOf: songs, at: index)
        queueTokens.insert(contentsOf: tokens, at: index)
        originalQueue.append(contentsOf: songs)
        originalTokens.append(contentsOf: tokens)
        if !shuffleEnabled { originalQueue = queue; originalTokens = queueTokens }
        if currentIndex == nil { prepare(index: 0, autoplay: false) }
        queueChanged()
    }

    func removeUpcoming(at offsets: IndexSet) {
        requireMain()
        guard let current = currentIndex else { return }
        for offset in offsets.sorted(by: >) {
            guard offset < queue.count - current - 1 else { continue }
            let index = current + 1 + offset
            let token = queueTokens.remove(at: index)
            queue.remove(at: index)
            if let original = originalTokens.firstIndex(of: token) { originalTokens.remove(at: original); originalQueue.remove(at: original) }
        }
        if !shuffleEnabled { originalQueue = queue; originalTokens = queueTokens }
        queueChanged()
    }

    func moveUpcoming(from offsets: IndexSet, to destination: Int) {
        requireMain()
        guard let current = currentIndex else { return }
        let start = current + 1
        let valid = offsets.filter { $0 < queue.count - start }.map { start + $0 }
        let songs = valid.map { queue[$0] }
        let tokens = valid.map { queueTokens[$0] }
        let target = start + min(max(0, destination), queue.count - start)
        for index in valid.reversed() { queue.remove(at: index); queueTokens.remove(at: index) }
        let insertion = target - valid.filter { $0 < target }.count
        queue.insert(contentsOf: songs, at: insertion); queueTokens.insert(contentsOf: tokens, at: insertion)
        if !shuffleEnabled { originalQueue = queue; originalTokens = queueTokens }
        queueChanged()
    }

    func clearUpNext() { requireMain(); removeUpcoming(at: IndexSet(integersIn: 0..<upcomingSongs.count)) }
    #if os(macOS)
    var upcomingQueueIDs: [UUID] { Array(queueTokens.dropFirst((currentIndex ?? queueTokens.count) + 1)) }
    #endif
    func toggleShuffle() { requireMain(); shuffleEnabled.toggle() }
    func cycleRepeatMode() { requireMain(); repeatMode = repeatMode.next }
    private func reorderForShuffle() {
        guard let index = currentIndex, queueTokens.indices.contains(index) else { return }
        let token = queueTokens[index]
        if shuffleEnabled {
            var indices = Array(queue.indices).filter { $0 != index }.shuffled()
            indices.insert(index, at: 0)
            let oldQueue = queue, oldTokens = queueTokens
            queue = indices.map { oldQueue[$0] }; queueTokens = indices.map { oldTokens[$0] }
            currentIndex = 0
        } else {
            queue = originalQueue; queueTokens = originalTokens
            currentIndex = queueTokens.firstIndex(of: token)
        }
        queueChanged()
    }
    private func queueChanged() {
        NowPlayingManager.shared.updateQueue(index: currentIndex ?? 0, count: queue.count)
        persistSession()
    }

    private func prepare(index: Int, position: TimeInterval = 0, autoplay: Bool, continuingPlay: Bool = false,
                         declick: Bool = true, startAttempt: Int = 0, forceOutputRebuild: Bool = false) {
        requireMain()
        guard queue.indices.contains(index), isAvailable(queue[index]) else { return }
        cancelOperation()
        wantsPlayback = autoplay
        stopOutput(declick: declick)
        updateTimeAndStats()
        let previouslyCounted = countedPlay
        var playedSeconds = 0.0
        if continuingPlay, let context = context {
            playedSeconds = Double(context.transport.playedFrames.load(ordering: .relaxed)) / context.sampleRate
        }
        let song = resolveSong?(queue[index].id) ?? queue[index]
        #if os(macOS)
        let keepOutput = !forceOutputRebuild && startAttempt == 0 && audioUnit != nil && unitDeviceID == output.device?.id &&
            context?.sampleRate == song.sampleRate && context?.channels == song.channels &&
            currentSong?.bitDepth == song.bitDepth && context?.renderRate == output.actualRate
        tearDown(keepOutput: keepOutput)
        if !autoplay { output.pause() }
        #else
        tearDown()
        output.deactivate()
        #endif
        isPlaying = false
        stopTimers()
        currentIndex = index
        currentSong = song
        currentAmplitude = song.amplitudeData
        currentTime = max(0, min(position, song.duration))
        countedPlay = continuingPlay && previouslyCounted
        NowPlayingManager.shared.setNowPlaying(song: song, elapsed: currentTime, isPlaying: false, queueIndex: index, queueCount: queue.count)
        persistSession()
        publishSignalPath()
        let token = operationToken
        #if os(macOS)
        let generation = output.generation
        isSwitchingOutput = autoplay
        if autoplay {
            playbackError = nil
            outputNotice = nil
        }
        #endif
        operation = Task { [weak self] in
            guard let self, self.operationToken == token else { return }
            defer { self.finishOutputOperation(token) }
            #if os(macOS)
            var configuringOutput = false
            #endif
            do {
                guard song.sampleRate.isFinite, song.sampleRate > 0 else { throw PlaybackFailure("This track has an invalid sample rate.") }
                #if os(macOS)
                configuringOutput = true
                if startAttempt > 0 {
                    try self.output.requireCurrentGeneration(generation)
                    try self.output.prepareStartRetry()
                }
                if let delay = OutputPolicy.startRetryDelay(afterAttempt: startAttempt - 1) {
                    try await Task.sleep(for: .milliseconds(delay))
                }
                try await self.output.waitUntilReady(generation: generation)
                if self.audioUnit == nil {
                    self.audioUnit = try self.output.makeUnit()
                    self.unitDeviceID = self.output.device?.id
                }
                #endif
                try await self.output.configure(for: song.sampleRate, bitDepth: song.bitDepth, activate: autoplay)
                guard self.operationToken == token, !Task.isCancelled else { return }
                #if os(macOS)
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = false
                #endif
                try self.prepareAudio(for: song, playedSeconds: playedSeconds)
                #if os(macOS)
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = true
                if autoplay { try await self.output.activate(for: song.sampleRate) }
                guard self.operationToken == token, !Task.isCancelled else { return }
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = false
                #endif
                if autoplay, let unit = self.audioUnit {
                    try self.startOutput(unit, declick: declick, startAttempt: startAttempt)
                }
                guard self.operationToken == token else { return }
                self.persistSession()
                self.publishSignalPath()
            } catch {
                guard self.operationToken == token, !Task.isCancelled, !(error is CancellationError) else { return }
                #if os(macOS)
                if autoplay && (configuringOutput || error is OutputSetupFailure) {
                    guard (try? self.output.requireCurrentGeneration(generation)) != nil else { return }
                    if self.recoverMacOutput() { return }
                }
                if let failure = error as? OutputSetupFailure {
                    self.failPlayback(failure.underlying)
                    return
                }
                #endif
                self.failPlayback(error)
            }
        }
    }

    private func cancelOperation() {
        operationToken = UUID()
        operation?.cancel()
        operation = nil
        #if os(macOS)
        isSwitchingOutput = false
        #endif
    }

    private func finishOutputOperation(_ token: UUID) {
        guard operationToken == token else { return }
        operation = nil
        #if os(macOS)
        isSwitchingOutput = false
        #endif
    }

    #if os(macOS)
    private func recoverMacOutput() -> Bool {
        guard let failed = output.device, let index = currentIndex,
              queue.indices.contains(index), isAvailable(queue[index]) else { return false }
        let fallback = output.selectFallback(afterFailureOf: failed.uid)
        refreshHeadphoneEQSelection(reloadOnDeviceChange: true)
        guard let fallback else { return false }
        if fallback.uid != failed.uid { failedOutputName = failedOutputName ?? failed.name }
        prepare(index: index, position: currentTime, autoplay: true, continuingPlay: true, forceOutputRebuild: true)
        return true
    }
    #endif

    private func prepareAudio(for song: Song, playedSeconds: Double) throws {
        guard song.sampleRate.isFinite, song.sampleRate > 0, let channels = UInt32(exactly: song.channels), channels > 0 else {
            throw PlaybackFailure("This track has an invalid audio format.")
        }
        var file: ExtAudioFileRef?
        try PlaybackFailure.check(ExtAudioFileOpenURL(song.url as CFURL, &file), "Could not open the audio file.")
        guard let opened = file else { throw PlaybackFailure("The audio file could not be opened.") }
        var format = Self.format(sampleRate: song.sampleRate, channels: channels)
        do {
            try PlaybackFailure.check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat,
                                                             UInt32(MemoryLayout.size(ofValue: format)), &format),
                                      "Could not configure the decoder for this track.")
        } catch {
            ExtAudioFileDispose(opened)
            throw error
        }
        var length: Int64 = 0
        var size = UInt32(MemoryLayout.size(ofValue: length))
        if ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &size, &length) != noErr { length = Int64(song.duration * song.sampleRate) }
        let context = PlaybackContext(file: opened, sampleRate: song.sampleRate, channels: song.channels,
                                      totalFrames: length, position: min(length, Int64(currentTime * song.sampleRate)),
                                      played: Int64(playedSeconds * song.sampleRate), eq: eqEngine)
        self.context = context
        eqEngine.setSampleRate(song.sampleRate)
        eqEngine.reset()
        publishReplayGain()
        renderBinding.context = Unmanaged.passUnretained(context)
        if unitRenderRate == nil {
            #if os(macOS)
            do { try setupAudioUnit(context, channels: channels) }
            catch is CancellationError { throw CancellationError() }
            catch { throw OutputSetupFailure(underlying: error) }
            #else
            try setupAudioUnit(context, channels: channels)
            #endif
        } else {
            context.renderRate = unitRenderRate
            context.rateConverter = rateConverter
            if let rateConverter {
                try PlaybackFailure.check(AudioUnitReset(rateConverter, kAudioUnitScope_Global, 0), "Could not reset the sample-rate converter.")
            }
            #if DEBUG
            context.deadlineRate = context.renderRate ?? context.sampleRate
            #endif
        }
        let onReadFailure: @Sendable (PlaybackFailure, Int64) -> Void = { [weak self] failure, generation in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.context === context, context.transport.seek.load()?.generation == generation else { return }
                self.failPlayback(failure)
            }
        }
        let onEOF: @Sendable (Int64) -> Void = { [weak self] generation in
            DispatchQueue.main.async { [weak self] in
                self?.scheduleEndOfTrack(context, generation: generation)
            }
        }
        context.readers.enter()
        readerQueue.async {
            defer { context.readers.leave() }
            Self.readFileLoop(context, onFailure: onReadFailure, onEOF: onEOF)
        }
    }

    private func failPlayback(_ error: Error) {
        let failure = (error as? PlaybackFailure) ?? PlaybackFailure("Could not start playback.", underlying: error)
        let cause = failure.cause
        logger.error("\(failure.reason, privacy: .public) \(cause.domain, privacy: .public) code \(cause.code, privacy: .public): \(cause.localizedDescription, privacy: .private)")
        if isPlaying { pause() }
        wantsPlayback = false
        #if os(macOS)
        cancelOutputProbe()
        failedOutputName = nil
        outputNotice = nil
        #endif
        tearDown()
        output.deactivate()
        playbackError = failure.reason
        publishSignalPath()
    }

    private func tearDown(keepOutput: Bool = false) {
        cancelEndOfTrack()
        cancelSleepFadeWork()
        if let unit = audioUnit { AudioOutputUnitStop(unit) }
        if let context = context {
            logRenderDiagnostics(context)
            context.exiting.store(true, ordering: .releasing)
            context.wake.signal()
            context.readers.wait()
        }
        renderBinding.context = nil
        if !keepOutput {
            unitRenderRate = nil
            #if os(macOS)
            unitDeviceID = nil
            #endif
            if let unit = audioUnit {
                #if os(macOS)
                output.disposeUnit(unit)
                #else
                AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit)
                #endif
                audioUnit = nil
            }
            if let converter = rateConverter {
                AudioUnitUninitialize(converter); AudioComponentInstanceDispose(converter); rateConverter = nil
            }
        }
        if let context = context { ExtAudioFileDispose(context.file) }
        context = nil
    }

    private nonisolated static func format(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    private func setupAudioUnit(_ context: PlaybackContext, channels: UInt32) throws {
        let unit = try audioUnit ?? output.makeUnit()
        audioUnit = unit
        #if os(macOS)
        unitDeviceID = output.device?.id
        #endif
        let sampleRate = context.sampleRate
        let renderRate = try output.renderRate(for: sampleRate, unit: unit)
        unitRenderRate = renderRate
        context.renderRate = renderRate
        #if DEBUG
        context.deadlineRate = renderRate
        #endif
        var format = Self.format(sampleRate: renderRate, channels: channels)
        #if os(macOS)
        try output.setStreamFormat(&format, on: unit)
        #else
        try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                       &format, UInt32(MemoryLayout.size(ofValue: format))),
                                  "Could not set the audio output format.")
        #endif
        var callback = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, data in
            let binding = Unmanaged<RenderBinding>.fromOpaque(ref).takeUnretainedValue()
            guard let context = binding.context?.takeUnretainedValue() else { return kAudio_ParamError }
            #if os(macOS)
            if context.silenceIfRouteLost(data) { return noErr }
            #endif
            if context.rateConverter == nil { context.outputQuantum.store(frames, ordering: .relaxed) }
            #if DEBUG
            let start = DispatchTime.now().uptimeNanoseconds
            defer { if context.rateConverter == nil { context.recordRender(start: start, frames: Int(frames)) } }
            #endif
            let status = context.render(data: data, frames: Int(frames))
            #if os(macOS)
            if context.silenceIfRouteLost(data) { return noErr }
            if status == noErr && context.rateConverter == nil { context.applyDeclick(data, frames: Int(frames)) }
            #endif
            return status
        }, inputProcRefCon: Unmanaged.passUnretained(renderBinding).toOpaque())
        if renderRate != sampleRate {
            var description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
                componentSubType: kAudioUnitSubType_AUConverter, componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0, componentFlagsMask: 0)
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw PlaybackFailure("The system sample-rate converter is unavailable.")
            }
            try PlaybackFailure.check(AudioComponentInstanceNew(component, &rateConverter), "Could not create the sample-rate converter.")
            context.rateConverter = rateConverter
            guard let converter = context.rateConverter else { throw PlaybackFailure("The system did not return a sample-rate converter.") }
            var source = Self.format(sampleRate: sampleRate, channels: channels)
            let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try PlaybackFailure.check(AudioUnitSetProperty(converter, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &source, size),
                                      "Could not set the sample-rate converter's input format.")
            try PlaybackFailure.check(AudioUnitSetProperty(converter, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, size),
                                      "Could not set the sample-rate converter's output format.")
            try PlaybackFailure.check(AudioUnitSetProperty(converter, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                                      "Could not connect the sample-rate converter.")
            try PlaybackFailure.check(AudioUnitInitialize(converter), "Could not initialize the sample-rate converter.")
            callback = AURenderCallbackStruct(inputProc: { ref, flags, timestamp, _, frames, data in
                let binding = Unmanaged<RenderBinding>.fromOpaque(ref).takeUnretainedValue()
                guard let context = binding.context?.takeUnretainedValue() else { return kAudio_ParamError }
                #if os(macOS)
                if context.silenceIfRouteLost(data) { return noErr }
                #endif
                guard let converter = context.rateConverter, let data else { return kAudio_ParamError }
                context.outputQuantum.store(frames, ordering: .relaxed)
                #if DEBUG
                let start = DispatchTime.now().uptimeNanoseconds
                defer { context.recordRender(start: start, frames: Int(frames)) }
                #endif
                let status = AudioUnitRender(converter, flags, timestamp, 0, frames, data)
                #if os(macOS)
                if context.silenceIfRouteLost(data) { return noErr }
                if status == noErr { context.applyDeclick(data, frames: Int(frames)) }
                #endif
                return status
            }, inputProcRefCon: Unmanaged.passUnretained(renderBinding).toOpaque())
        }
        try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                       &callback, UInt32(MemoryLayout.size(ofValue: callback))),
                                  "Could not connect the audio output.")
        #if os(macOS)
        try output.initialize(unit)
        #else
        try PlaybackFailure.check(AudioUnitInitialize(unit), "Could not initialize the audio output.")
        #endif
    }

    private nonisolated static func readFileLoop(_ context: PlaybackContext, onFailure: (PlaybackFailure, Int64) -> Void,
                                                onEOF: (Int64) -> Void) {
        let chunkFrames = 16_384
        let transport = context.transport
        let prefillTarget = min(chunkFrames, transport.ring.capacity)
        let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: context.channels)
        let list = AudioBufferList.allocate(maximumBuffers: context.channels)
        defer {
            for channel in 0..<context.channels { pointers[channel].deallocate() }
            pointers.deinitialize(count: context.channels)
            pointers.deallocate()
            free(list.unsafeMutablePointer)
        }
        for channel in 0..<context.channels {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: chunkFrames)
            (pointers + channel).initialize(to: pointer)
            list[channel].mNumberChannels = 1
            list[channel].mData = UnsafeMutableRawPointer(pointer)
        }
        var generation: Int64 = 0
        var eof = false
        var prefilled = 0
        var refilling = true
        while !context.exiting.load(ordering: .acquiring) {
            guard let request = transport.seek.load() else { continue }
            if request.generation != generation {
                generation = request.generation
                transport.beginSeek(generation: generation)
                let status = ExtAudioFileSeek(context.file, request.frames)
                eof = status != noErr
                prefilled = 0
                refilling = true
                if eof {
                    onFailure(PlaybackFailure("Could not seek in the audio file.", status: status), generation)
                    continue
                }
            }
            if eof { context.wake.wait(); continue }
            let seekApplied = transport.hasAppliedSeek(generation)
            let space = transport.ring.availableSpace
            if seekApplied && space == 0 { refilling = false }
            if space == 0 || !refilling {
                if !context.outputRunning.load(ordering: .acquiring) {
                    context.wake.wait()
                    continue
                }
                // A seek can discard a full ring on the next output callback.
                let delay = seekApplied ? transport.ring.refillDelay(availableSpace: space, sampleRate: context.sampleRate) : 0.02
                if delay > 0 {
                    _ = context.wake.wait(timeout: .now() + delay)
                    continue
                }
                refilling = true
            }
            var frames = UInt32(min(chunkFrames, space))
            for channel in 0..<context.channels { list[channel].mDataByteSize = frames * UInt32(MemoryLayout<Float>.stride) }
            let status = ExtAudioFileRead(context.file, &frames, list.unsafeMutablePointer)
            if status != noErr {
                eof = true
                onFailure(PlaybackFailure("Could not decode the audio file.", status: status), generation)
            } else if frames == 0 {
                eof = true
                if prefilled == 0 && (request.frames == 0 || request.frames < context.totalFrames) {
                    onFailure(PlaybackFailure("No audio could be decoded from this position."), generation)
                } else {
                    transport.markEOF(generation: generation)
                    onEOF(generation)
                }
            } else {
                let written = transport.ring.write(pointers, count: Int(frames))
                if prefilled < prefillTarget {
                    prefilled += written
                    if prefilled >= prefillTarget {
                        transport.markReady(generation: generation)
                    }
                }
            }
        }
    }

    private func cancelEndOfTrack() {
        endOfTrackWork?.cancel(); endOfTrackWork = nil
    }

    private func outputQuantumDuration(_ context: PlaybackContext) -> Double {
        let frames = context.outputQuantum.load(ordering: .relaxed)
        return frames > 0 ? Double(frames) / (context.renderRate ?? context.sampleRate) : 0.01
    }

    private func scheduleEndOfTrack(_ context: PlaybackContext, generation: Int64, retry: Bool = false) {
        // Ring frames are in file-rate PCM, including when the converter pulls them.
        guard isPlaying, self.context === context,
              let remaining = context.transport.eofDrainDelay(generation: generation, pullRate: context.sampleRate) else { return }
        cancelEndOfTrack()
        let delay = retry ? max(remaining, outputQuantumDuration(context)) : remaining
        let work = DispatchWorkItem { [weak self, weak context] in
            guard let self, let context, self.isPlaying, self.context === context,
                  context.transport.seek.load()?.generation == generation else { return }
            if context.transport.ended {
                self.endOfTrackWork = nil
                if context.transport.fadeFinished { self.pause(); self.cancelSleepTimer() }
                else { self.advance(natural: true) }
            } else {
                self.scheduleEndOfTrack(context, generation: generation, retry: true)
            }
        }
        endOfTrackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopTimers() {
        uiTimer?.cancel(); uiTimer = nil
        #if os(iOS)
        backgroundTimer?.cancel(); backgroundTimer = nil
        #endif
    }

    private func startTimers() {
        stopTimers()
        #if os(iOS)
        if isInBackground {
            backgroundTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in self?.servicePlayback() }
            return
        }
        #endif
        uiTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refreshPlaybackUI() }
    }

    #if os(iOS)
    private func setBackgrounded(_ backgrounded: Bool) {
        isInBackground = backgrounded
        if backgrounded { persistSession() }
        else if isPlaying { refreshPlaybackUI() }
        if isPlaying { startTimers() }
        else { stopTimers() }
    }
    #endif

    private func updateTimeAndStats() {
        guard let context else { return }
        currentTime = Double(context.transport.position) / context.sampleRate
        recordPlayIfNeeded(context)
    }

    private func recordPlayIfNeeded(_ context: PlaybackContext) {
        let played = context.transport.playedFrames.load(ordering: .relaxed)
        if !countedPlay, let song = currentSong, song.duration > 0,
           Double(played) / context.sampleRate >= min(30, song.duration * 0.5) {
            countedPlay = true
            onTrackPlayed?(song)
        }
    }
    private func refreshPlaybackUI() {
        if let context {
            currentTime = Double(context.transport.position) / context.sampleRate
            logRenderDiagnostics(context)
        }
        servicePlayback()
        publishSignalPath()
    }

    private func servicePlayback() {
        guard let context else { return }
        recordPlayIfNeeded(context)
        if Date().timeIntervalSince(lastPersist) >= 10 { persistSession() }
    }

    private func logRenderDiagnostics(_ context: PlaybackContext) {
        #if DEBUG
        let dropouts = context.transport.dropouts.load(ordering: .relaxed)
        if dropouts != context.lastLoggedDropouts {
            print("Playback underrun buffers: \(dropouts)")
            context.lastLoggedDropouts = dropouts
        }
        let overruns = context.overruns.load(ordering: .relaxed)
        if overruns != context.lastLoggedOverruns {
            let longest = context.longestRenderNS.load(ordering: .relaxed)
            print("Playback render deadline overruns: \(overruns), maximum \(longest) ns")
            context.lastLoggedOverruns = overruns
        }
        #endif
    }

    private func requestWaveform(for song: Song) {
        let request = WaveformRequest(song)
        guard currentAmplitude.isEmpty, pendingWaveforms.insert(request).inserted else { return }
        waveformQueue.async { [weak self] in
            let data = AmplitudeEngine.compute(for: song.url)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingWaveforms.remove(request)
                self.onAmplitudeComputed?(song, data)
                if let current = self.currentSong, WaveformRequest(current) == request { self.currentAmplitude = data }
            }
        }
    }

    private func isAvailable(_ song: Song) -> Bool {
        if let resolveSong { return resolveSong(song.id)?.isAvailable == true }
        return song.isAvailable
    }

    func sourceWillDisconnect(_ sources: Set<String>) {
        if var song = currentSong, sources.contains(song.sourceID) {
            stop(clearSong: false)
            song.isAvailable = false
            currentSong = song
        }
        waveformQueue.sync {}
    }

    func refreshCurrentSong() {
        if let currentSong, let song = resolveSong?(currentSong.id) { self.currentSong = song }
    }

    private func publishReplayGain() {
        guard let context = context, let song = currentSong else { return }
        let db: Double?, peak: Double?
        switch replayGainMode {
        case .off: db = nil; peak = nil
        case .track:
            db = song.replayGainTrackDB ?? song.replayGainAlbumDB
            peak = song.replayGainTrackDB != nil ? (song.replayGainTrackPeak ?? song.replayGainAlbumPeak) : (song.replayGainAlbumPeak ?? song.replayGainTrackPeak)
        case .album:
            db = song.replayGainAlbumDB ?? song.replayGainTrackDB
            peak = song.replayGainAlbumDB != nil ? (song.replayGainAlbumPeak ?? song.replayGainTrackPeak) : (song.replayGainTrackPeak ?? song.replayGainAlbumPeak)
        }
        var gain = 1.0
        if let db = db, db.isFinite, replayGainPreampDB.isFinite {
            gain = pow(10, min(120, max(-120, db + replayGainPreampDB)) / 20)
            if let peak = peak, peak.isFinite, peak > 0 { gain = min(gain, 1 / peak) }
        }
        context.transport.gain.store(Float(gain).bitPattern, ordering: .relaxed)
        publishSignalPath()
    }

    private func publishSignalPath() {
        guard let song = currentSong else {
            if signalPath != nil { signalPath = nil }
            return
        }
        var alterations: [String] = []
        #if os(macOS)
        if let selection = headphoneEQSelection, selection.altersSignal, !eqEngine.bypassed {
            alterations.append("EQ: \(selection.label)")
            alterations.append(String(format: "Headphone trim %+.1f dB", selection.trimDB))
        } else if !eqEngine.bypassed && headphoneEQSelection == nil &&
                    (eqEngine.effectivePreampDB != 0 || eqEngine.bandGains.contains { $0 != 0 }) {
            alterations.append("EQ")
        }
        #else
        if !eqEngine.bypassed && (eqEngine.effectivePreampDB != 0 || eqEngine.bandGains.contains { $0 != 0 }) {
            alterations.append("EQ")
        }
        #endif
        if let transport = context?.transport {
            if transport.gain.load(ordering: .relaxed) != Float(1).bitPattern { alterations.append("ReplayGain") }
            if transport.fading { alterations.append("Fade") }
        }
        let name: String, route: String, rate: Double?, exclusive: Bool
        #if os(macOS)
        let device = output.device
        name = device?.name ?? "No output"
        route = device?.supportsHog == false ? "Shared output" :
            device?.physical == true ? "Physical device" : "Virtual, aggregate, or unverified device"
        rate = context == nil ? nil : output.actualRate
        exclusive = output.exclusive
        if !exclusive { alterations.insert("Shared output", at: 0) }
        if let warning = headphoneEQWarning {
            alterations.insert(warning.hasPrefix("Possible double EQ") ? "Possible double EQ" : "Possible OnlyEQ processing", at: 0)
        }
        if device?.physical == false { alterations.append("Virtual or aggregate output") }
        if let depth = output.physicalBitDepth {
            if depth < song.bitDepth { alterations.append("Output limited to \(depth)-bit") }
        } else if context != nil && device?.physical == true {
            alterations.append("Unverified physical format")
        }
        if device?.wireless == true { alterations.append("Bluetooth") }
        if device?.airPlay == true { alterations.append("AirPlay") }
        if output.volumeIsAltered { alterations.append("Volume") }
        #else
        let info = AudioSessionManager.shared.output
        name = info.name
        route = info.route
        rate = context == nil ? nil : info.rate
        exclusive = false
        if info.bluetooth { alterations.append("Bluetooth") }
        if info.airPlay { alterations.append("AirPlay") }
        if info.volumeAltered { alterations.append("Volume") }
        #endif
        if let rate {
            if let change = SignalPath.resampling(from: song.sampleRate, to: rate) { alterations.append(change) }
            if let renderRate = context?.renderRate, renderRate != rate, renderRate != song.sampleRate {
                alterations.append("Converter at \(SignalPath.rateLabel(renderRate)) kHz")
            }
        } else {
            alterations.append("Unverified output rate")
        }
        if song.bitDepth > 24 { alterations.append("Float32 precision limit") }
        var path = SignalPath(codec: song.formatName, bitDepth: song.bitDepth, sourceRate: song.sampleRate, channels: song.channels,
                              outputName: name, outputRoute: route, outputRate: rate, exclusive: exclusive, alterations: alterations)
        #if os(macOS)
        path.headphoneTrimDB = eqEngine.bypassed ? nil : headphoneEQSelection?.trimDB
        #endif
        if signalPath != path { signalPath = path }
    }

    func setEQBand(index: Int, frequency: Double? = nil, gainDB: Double? = nil, q: Double? = nil) {
        requireMain(); eqEngine.updateBand(index: index, frequency: frequency, gainDB: gainDB, q: q); currentEQPresetID = nil
        publishSignalPath()
    }
    func updateEQBand(index: Int, frequency: Double, gainDB: Double, q: Double) { setEQBand(index: index, frequency: frequency, gainDB: gainDB, q: q) }
    func setEQBypass(_ bypass: Bool) { requireMain(); objectWillChange.send(); eqEngine.setBypass(bypass); publishSignalPath() }
    func setPreampGain(_ gain: Double) { requireMain(); objectWillChange.send(); eqEngine.preampGainDB = gain; publishSignalPath() }
    func setAutoPreamp(_ enabled: Bool) { requireMain(); objectWillChange.send(); eqEngine.autoPreamp = enabled; publishSignalPath() }
    func loadEQPreset(preamp: Double, frequencies: [Double], gains: [Double], qs: [Double]) {
        requireMain(); eqEngine.loadPreset(preamp: preamp, frequencies: frequencies, gains: gains, qs: qs); currentEQPresetID = nil
        publishSignalPath()
    }
    func apply(preset: EQPreset) {
        #if os(macOS)
        if headphoneEQSelection != nil { usePlayerEQForOutput() }
        #endif
        requireMain(); eqEngine.loadPreset(preamp: preset.preampGainDB, frequencies: preset.frequencies, gains: preset.gains, qs: preset.qs)
        eqEngine.selectedPresetID = preset.id; currentEQPresetID = preset.id
        publishSignalPath()
    }

    func setSleepTimer(minutes: Double) {
        requireMain(); cancelSleepTimer()
        guard minutes.isFinite, minutes > 0 else { return }
        sleepTimerEndDate = Date().addingTimeInterval(minutes * 60)
        let work = DispatchWorkItem { [weak self] in self?.beginFade() }
        sleepWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + minutes * 60, execute: work)
    }
    func sleepAfterCurrentTrack() {
        requireMain(); cancelSleepTimer(); sleepAtEndOfTrack = true; scheduleEndOfTrackFade()
    }
    func cancelSleepTimer() {
        requireMain(); sleepWork?.cancel(); sleepWork = nil; sleepTimerEndDate = nil; sleepAtEndOfTrack = false; resetFade()
    }
    private func beginFade() {
        guard isPlaying, let context = context else { cancelSleepTimer(); return }
        context.transport.fade.publish(Int64(context.sampleRate * 5))
        scheduleSleepFadeCheck(context, delay: 5)
        publishSignalPath()
    }

    private func scheduleEndOfTrackFade() {
        guard isPlaying, sleepAtEndOfTrack, let context, !context.transport.fading else { return }
        let untilFade = Double(context.totalFrames - context.transport.position) / context.sampleRate - 5
        if untilFade <= 0 { beginFade() }
        else { scheduleSleepFadeCheck(context, delay: max(untilFade, outputQuantumDuration(context))) }
    }

    private func scheduleSleepFadeCheck(_ context: PlaybackContext, delay: Double) {
        cancelSleepFadeWork()
        let work = DispatchWorkItem { [weak self, weak context] in
            guard let self, let context, self.isPlaying, self.context === context else { return }
            self.sleepFadeWork = nil
            if context.transport.fadeFinished { self.pause(); self.cancelSleepTimer() }
            else if context.transport.fading {
                self.scheduleSleepFadeCheck(context, delay: max(0.05, self.outputQuantumDuration(context)))
            } else { self.scheduleEndOfTrackFade() }
        }
        sleepFadeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelSleepFadeWork() {
        sleepFadeWork?.cancel(); sleepFadeWork = nil
    }

    private func resetFade() {
        cancelSleepFadeWork()
        guard let context = context else { return }
        context.transport.fade.publish(0)
        publishSignalPath()
    }

    private struct SavedEntry: Codable { let songID: String; let token: UUID }
    private struct SavedSession: Codable {
        let queue: [SavedEntry]
        let originalQueue: [SavedEntry]
        let currentIndex: Int
        let position: TimeInterval
        let shuffle: Bool
        let repeatMode: RepeatMode
    }
    func migrateSavedSession(using library: MusicLibrary) {
        guard let data = UserDefaults.standard.data(forKey: "PlaybackSession.v1"),
              let session = try? JSONDecoder().decode(SavedSession.self, from: data) else { return }
        func migrate(_ entry: SavedEntry) -> SavedEntry {
            SavedEntry(songID: library.migratedSongID(entry.songID), token: entry.token)
        }
        let updated = SavedSession(queue: session.queue.map(migrate), originalQueue: session.originalQueue.map(migrate),
            currentIndex: session.currentIndex, position: session.position, shuffle: session.shuffle, repeatMode: session.repeatMode)
        if let data = try? JSONEncoder().encode(updated) { UserDefaults.standard.set(data, forKey: "PlaybackSession.v1") }
    }
    private func persistSession() {
        guard !changingQueue, let index = currentIndex, queue.indices.contains(index) else { return }
        var position = currentTime
        if let context = context {
            position = Double(context.transport.position) / context.sampleRate
        }
        func entry(_ song: Song, _ token: UUID) -> SavedEntry {
            SavedEntry(songID: resolveSong?(song.id)?.id ?? song.id, token: token)
        }
        let session = SavedSession(queue: zip(queue, queueTokens).map { entry($0.0, $0.1) },
            originalQueue: zip(originalQueue, originalTokens).map { entry($0.0, $0.1) },
            currentIndex: index, position: position, shuffle: shuffleEnabled, repeatMode: repeatMode)
        if let data = try? JSONEncoder().encode(session) { UserDefaults.standard.set(data, forKey: "PlaybackSession.v1") }
        lastPersist = Date()
    }
    func restoreSession(using library: MusicLibrary) {
        requireMain()
        guard !restored else { return }; restored = true
        guard queue.isEmpty, let data = UserDefaults.standard.data(forKey: "PlaybackSession.v1"),
              let session = try? JSONDecoder().decode(SavedSession.self, from: data) else { return }
        guard !session.queue.isEmpty else { return }
        func song(for entry: SavedEntry) -> Song {
            library.song(withID: entry.songID) ?? Song(unavailableID: entry.songID)
        }
        let selected = session.queue.indices.contains(session.currentIndex) ? session.queue[session.currentIndex].token : nil
        changingQueue = true
        queue = session.queue.map(song(for:)); queueTokens = session.queue.map(\.token)
        originalQueue = session.originalQueue.map(song(for:)); originalTokens = session.originalQueue.map(\.token)
        if originalQueue.isEmpty { originalQueue = queue; originalTokens = queueTokens }
        shuffleEnabled = session.shuffle; repeatMode = session.repeatMode
        changingQueue = false
        let index = selected.flatMap { queueTokens.firstIndex(of: $0) } ?? 0
        if !isAvailable(queue[index]) {
            currentIndex = index
            currentSong = queue[index]
            currentTime = session.position.isFinite ? session.position : 0
            return
        }
        prepare(index: index, position: selected == queueTokens[index] && session.position.isFinite ? session.position : 0, autoplay: false)
    }
}
