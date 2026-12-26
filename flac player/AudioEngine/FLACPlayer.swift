import Foundation
import Combine
import Observation
import CoreGraphics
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

@Observable
final class PlaybackClock {
    fileprivate(set) var time: TimeInterval = 0
}

private final class AudioFileSource: @unchecked Sendable {
    let file: ExtAudioFileRef
    let length: Int64

    init(file: ExtAudioFileRef, length: Int64) {
        self.file = file
        self.length = length
    }

    deinit { ExtAudioFileDispose(file) }
}

private struct GaplessCandidate: Sendable {
    let token: Int64
    let queueID: UUID
    let generation: Int64
    let song: Song
    let gain: Float
}

private final class PlaybackContext: @unchecked Sendable {
    let source: AudioFileSource
    let sampleRate: Double
    let channels: Int
    let bitDepth: Int
    var totalFrames: Int64
    let nextTrack = Mutex<GaplessCandidate?>(nil)
    let nextTrackLength = Atomic<Int64>(0)
    let selectedTrackToken = Atomic<Int64>(0)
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
    let declick = DeclickRamp()
    private let renderEvents = RenderAudioEvents()
    private var loggedDeclick: Int64 = 0
    private var loggedFade: Int64 = 0
    #if os(iOS)
    private let decoded: UnsafeMutablePointer<Float>
    private let stepDetectors: UnsafeMutablePointer<SampleStepDetector>
    private var decodedFrames = 0
    private var eqTransitionFrames = 0
    private var heartbeatFrames: Int64 = 0
    private var callbackCost = CallbackCost()
    private var stallCount: Int64 = 0
    private var diagnosticsEnabled = false
    let ioBufferDuration = Atomic<Double>(0)
    private let secondsPerHostTick: Double
    private let timingGeneration = Atomic<UInt64>(0)
    private var observedTimingGeneration: UInt64 = 0
    private var timing = RenderTimestampContinuity()
    private var stalls = RenderStallTracker()

    func resetRenderTiming() {
        _ = timingGeneration.wrappingAdd(1, ordering: .releasing)
    }

    func inspectRenderTiming(_ timestamp: AudioTimeStamp, entry: UInt64, frames: UInt32) {
        let generation = timingGeneration.load(ordering: .acquiring)
        if generation != observedTimingGeneration {
            timing = RenderTimestampContinuity()
            stalls = RenderStallTracker()
            observedTimingGeneration = generation
            callbackCost = CallbackCost()
            resetStepDetectors()
        }
        let diagnostics = AudioDiagnostics.enabled.load(ordering: .relaxed)
        if diagnostics != diagnosticsEnabled {
            diagnosticsEnabled = diagnostics
            resetStepDetectors()
        }
        if diagnostics && !loggedScheduling {
            let thread = pthread_mach_thread_np(pthread_self())
            renderEvents.record(.ioThreadScheduling, position: position, value: Int64(thread))
            loggedScheduling = true
        }
        let result = timing.inspect(
            sampleTime: timestamp.mFlags.contains(.sampleTimeValid) ? timestamp.mSampleTime : nil,
            hostTime: timestamp.mFlags.contains(.hostTimeValid) ? timestamp.mHostTime : nil,
            frames: frames, rate: renderRate ?? sampleRate, secondsPerTick: secondsPerHostTick)
        if diagnostics, result.gap != 0 {
            renderEvents.record(.sampleTimeGap, position: position, measurement: result.gap, hostTime: entry)
        }
        if diagnostics, let interval = result.lateInterval {
            renderEvents.record(.hostTimeDeviation, position: position, measurement: interval, reference: result.expected,
                                hostTime: entry)
        }
        if let stall = stalls.inspect(entry: entry, frames: frames, rate: renderRate ?? sampleRate,
                                      secondsPerTick: secondsPerHostTick, sampleGap: result.gap) {
            stallCount += 1
            renderEvents.record(.ioStall, position: position, measurement: stall.wallGap,
                                reference: secondsPerHostTick, entryHostTime: stall.start, lostFrames: stall.lostFrames)
        }
    }
    private var loggedScheduling = false

    private func resetStepDetectors() {
        heartbeatFrames = 0
        loggedScheduling = false
        stepDetectors.update(repeating: SampleStepDetector(), count: channels)
    }

    func recordCallbackDuration(entry: UInt64, exit: UInt64, frames: UInt32) {
        let rate = renderRate ?? sampleRate
        let bufferDuration = Double(frames) / rate
        let duration = Double(exit &- entry) * secondsPerHostTick
        callbackCost.record(duration: duration, frames: frames, rate: rate)
        if diagnosticsEnabled, let slow = slowRenderDuration(entry: entry, exit: exit, secondsPerTick: secondsPerHostTick,
                                                             bufferDuration: bufferDuration) {
            renderEvents.record(.slowCallback, position: position, measurement: slow, reference: bufferDuration,
                                hostTime: exit, entryHostTime: entry)
        }
        if callbackCost.frames >= Int64(rate * 5) {
            recordDetectorHeartbeat(position: position, rate: rate)
        }
    }
    #endif

    var position: Double { Double(transport.position) / sampleRate }

    func requestDeclick(up: Bool, frames: Int) {
        AudioLog.event("declick request", position: position, detail: "up=\(up) frames=\(frames)")
        if up { declick.request(up: true, frames: frames) }
        else { declick.requestDown(frames: frames) }
    }

    func requestFade(frames: Int64) {
        AudioLog.event("fade request", position: position, detail: "frames=\(frames)")
        transport.fade.publish(frames)
    }

    func drainRenderEvents() { renderEvents.drain(position: position) }
    #if os(macOS)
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
    #endif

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
        let position = position
        if declick.renderCompletion != loggedDeclick {
            loggedDeclick = declick.renderCompletion
            renderEvents.record(.declickCompleted, position: position, value: loggedDeclick)
        }
        let fade = transport.renderFadeCompletion
        if fade != loggedFade {
            loggedFade = fade
            renderEvents.record(.fadeCompleted, position: position, value: fade)
        }
        #if os(iOS)
        if diagnosticsEnabled {
            inspectOutput(frames: frames)
            heartbeatFrames += Int64(frames)
        }
        #endif
    }

    #if os(iOS)
    private func recordDetectorHeartbeat(position: Double, rate: Double) {
        var ratio = 0.0
        var difference: Float?
        if diagnosticsEnabled {
            for channel in 0..<channels {
                let window = stepDetectors[channel].takeWindow()
                ratio = max(ratio, window.ratio)
                if let step = window.difference { difference = max(difference ?? step, step) }
            }
        }
        renderEvents.record(.detectorHeartbeat, position: position, value: heartbeatFrames,
                            measurement: ratio, reference: Double(difference ?? 0),
                            cost: callbackCost.snapshot(rate: rate, ioBuffer: ioBufferDuration.load(ordering: .relaxed),
                                                        underruns: transport.dropouts.load(ordering: .relaxed), stalls: stallCount))
        callbackCost = CallbackCost()
        heartbeatFrames = 0
    }

    private func inspectOutput(frames: Int) {
        let start = transport.renderStartFrame
        let boundary = transport.renderBoundaryOffset
        for channel in 0..<channels {
            let input = decoded + channel * transport.ring.capacity
            let output = destinations[channel]
            for frame in 0..<frames {
                let sample = frame < decodedFrames ? input[frame] : 0
                guard let step = stepDetectors[channel].inspect(input: sample, output: output[frame]) else { continue }
                var flags: UInt8 = 0
                if frame < declick.renderRampFrames { flags |= 1 }
                if frame < transport.renderFadeFrames { flags |= 2 }
                if frame < eqTransitionFrames { flags |= 4 }
                let index = min(frame, decodedFrames)
                let position = boundary.flatMap { index >= $0 ? Int64(index - $0) : nil } ?? start + Int64(index)
                renderEvents.record(.outputStep, position: Double(position) / sampleRate,
                                    value: Int64(channel), step: step.output, average: step.average,
                                    inputStep: step.input, flags: flags)
            }
        }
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

    init(source: AudioFileSource, sampleRate: Double, channels: Int, bitDepth: Int,
         position: Int64, played: Int64, eq: EQEngine) {
        self.source = source
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.totalFrames = source.length
        transport = PCMTransport(capacity: max(4096, Int(sampleRate) * 4), channels: channels,
                                 position: position, played: played)
        destinations = .allocate(capacity: channels)
        #if os(iOS)
        var timebase = mach_timebase_info_data_t()
        let timebaseStatus = mach_timebase_info(&timebase)
        secondsPerHostTick = timebaseStatus == KERN_SUCCESS && timebase.denom != 0
            ? Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000 : 0
        decoded = .allocate(capacity: transport.ring.capacity * channels)
        stepDetectors = .allocate(capacity: channels)
        stepDetectors.initialize(repeating: SampleStepDetector(), count: channels)
        #endif
        self.eq = eq
    }
    deinit {
        destinations.deallocate()
        #if os(iOS)
        decoded.deallocate()
        stepDetectors.deinitialize(count: channels)
        stepDetectors.deallocate()
        #endif
    }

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
        #if os(iOS)
        let count = transport.pull(destinations, frames: frames, decoded: diagnosticsEnabled ? decoded : nil)
        if diagnosticsEnabled { decodedFrames = count; eqTransitionFrames = 0 }
        #else
        let count = transport.pull(destinations, frames: frames)
        #endif
        if count > 0 {
            let generation = transport.renderGeneration
            eq.beginRender(resetHistory: generation != eqGeneration, position: max(0, position - Double(count) / sampleRate),
                           events: renderEvents)
            #if os(iOS)
            if diagnosticsEnabled { eqTransitionFrames = eq.renderTransitionFrames }
            #endif
            eqGeneration = generation
            for channel in 0..<channels { eq.process(channel: channel, buffer: destinations[channel], frames: count) }
        }
        return noErr
    }
}

enum PlaybackCommandSource: String {
    case artworkTap, miniPlayer, macPlayBar, keyboard, menu, remoteCommand, interruption, routeChange, sleepTimer, stop, failure, other
}

@MainActor
@Observable
final class FLACPlayer {
    private final class RenderBinding {
        private let context = Atomic<UnsafeRawPointer?>(nil)
        private let activeCallbacks = Atomic<Int>(0)

        func set(_ value: PlaybackContext?) {
            context.store(value.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }, ordering: .sequentiallyConsistent)
        }

        var isIdle: Bool { activeCallbacks.load(ordering: .sequentiallyConsistent) == 0 }
        var hasContext: Bool { context.load(ordering: .sequentiallyConsistent) != nil }

        func render(data: UnsafeMutablePointer<AudioBufferList>?, _ body: (PlaybackContext) -> OSStatus) -> OSStatus {
            _ = activeCallbacks.wrappingAdd(1, ordering: .sequentiallyConsistent)
            defer { _ = activeCallbacks.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
            if let address = context.load(ordering: .sequentiallyConsistent) {
                return body(Unmanaged<PlaybackContext>.fromOpaque(address).takeUnretainedValue())
            }
            if let data {
                for buffer in UnsafeMutableAudioBufferListPointer(data) {
                    if let bytes = buffer.mData { memset(bytes, 0, Int(buffer.mDataByteSize)) }
                }
            }
            return noErr
        }
    }

    private(set) var playbackError: String?
    private(set) var signalPath: SignalPath?
    private(set) var isPlaying = false
    private(set) var currentSong: Song? {
        get { access(keyPath: \.currentSong); return selectedSong }
        set { withMutation(keyPath: \.currentSong) { selectedSong = newValue } }
    }
    @ObservationIgnored private var selectedSong: Song?
    private(set) var currentArtwork: CGImage?
    private(set) var currentIndex: Int?
    private(set) var queue: [Song] = []
    let playbackClock = PlaybackClock()
    private var currentTime: TimeInterval {
        get { playbackClock.time }
        set { playbackClock.time = newValue }
    }
    private(set) var currentAmplitude: [Float] = []
    var shuffleEnabled = false {
        didSet {
            requireMain()
            if oldValue != shuffleEnabled && !changingQueue {
                invalidateGapless()
                reorderForShuffle()
                offerGapless()
            }
        }
    }
    var repeatMode: RepeatMode = .off {
        didSet {
            requireMain()
            if repeatMode != oldValue { invalidateGapless(); offerGapless() }
            persistSession()
        }
    }
    var replayGainMode: ReplayGainMode {
        didSet { requireMain(); UserDefaults.standard.set(replayGainMode.rawValue, forKey: "ReplayGainMode"); refreshReplayGain() }
    }
    var replayGainPreampDB: Double {
        didSet { requireMain(); UserDefaults.standard.set(replayGainPreampDB, forKey: "ReplayGainPreampDB"); refreshReplayGain() }
    }
    private(set) var currentEQPresetID: UUID?
    private(set) var sleepTimerEndDate: Date?
    private(set) var sleepAtEndOfTrack = false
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
    private(set) var headphoneEQSelection: HeadphoneEQ.Selection?
    private(set) var headphoneEQError: String?
    private(set) var headphoneEQGroups: [HeadphoneEQ.Group] = []
    private var headphoneEQ: HeadphoneEQ?
    private let presetWatcher = PresetFolderWatcher()
    private var presetLoad: Task<Void, Never>?
    #if os(iOS)
    private let presetImportQueue = DispatchQueue(label: "flac.eq-preset-import", qos: .utility)
    private(set) var presetImportIssues: [HeadphoneEQ.TextImport.Issue] = []
    #endif
    private var headphoneEQCatalogKey: String?
    private var headphoneEQChoices: [String: HeadphoneEQ.Choice] =
        UserDefaults.standard.data(forKey: "HeadphoneEQChoices").flatMap {
            try? JSONDecoder().decode([String: HeadphoneEQ.Choice].self, from: $0)
        } ?? [:]
    #if os(macOS)
    private(set) var isSwitchingOutput = false
    private(set) var outputNotice: String?
    private(set) var retryingOutputName: String?
    private(set) var onlyEQIsRunning = false
    private var onlyEQExcludesPlayer = false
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
    private var contextQueueID: UUID?
    private var diagnosticPosition: Double { context?.position ?? currentTime }
    #if os(iOS)
    func logPlaybackMenuTouch() {
        AudioLog.activity("Now Playing menu touch down position=\(diagnosticPosition) s")
    }
    #endif
    private var gaplessCandidate: GaplessCandidate?
    private var gaplessToken: Int64 = 0
    private var gaplessBlockedGeneration: Int64?
    private var hasSelectedContext: Bool {
        guard let currentIndex, queueTokens.indices.contains(currentIndex) else { return false }
        return contextQueueID == queueTokens[currentIndex]
    }
    private var operation: Task<Void, Never>?
    private var prepareGate = PlaybackPrepareGate()
    private var operationToken: UUID { prepareGate.generation }
    private let prepareClock = ContinuousClock.now
    private var wantsPlayback = false
    private let readerQueue = DispatchQueue(label: "flac.reader", qos: .userInitiated)
    private let decoderQueue = DispatchQueue(label: "flac.decoder", qos: .userInitiated)
    private let waveformQueue = DispatchQueue(label: "player.waveform", qos: .utility)
    private var artworkTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    private var pauseTask: Task<Void, Never>?
    private var rampDownTask: Task<Void, Never>?
    @ObservationIgnored private weak var rampDownContext: PlaybackContext?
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
    private let eqEngine: EQEngine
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

    private var eqRevision = 0
    var eqEditorBands: [EQEditorBand] { _ = eqRevision; return eqEngine.editorBands }
    var isEQBypassed: Bool { _ = eqRevision; return eqEngine.bypassed }
    var preampGainDB: Double { _ = eqRevision; return eqEngine.preampGainDB }
    var effectivePreampDB: Double { _ = eqRevision; return eqEngine.effectivePreampDB }
    var autoPreamp: Bool { _ = eqRevision; return eqEngine.autoPreamp }
    var eqSampleRate: Double { _ = eqRevision; return eqEngine.sampleRate }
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

    init(eqDefaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        eqEngine = EQEngine(defaults: eqDefaults)
        replayGainMode = ReplayGainMode(rawValue: UserDefaults.standard.string(forKey: "ReplayGainMode") ?? "") ?? .off
        replayGainPreampDB = UserDefaults.standard.double(forKey: "ReplayGainPreampDB")
        currentEQPresetID = eqEngine.selectedPresetID
        eqEngine.diagnosticPosition = { [weak self] in self?.diagnosticPosition ?? 0 }
        observe(.remotePlay) { $0.resume(source: .remoteCommand) }
        observe(.remotePause) { $0.pause(source: .remoteCommand) }
        observe(.remoteTogglePlayPause) { $0.togglePlayPause(source: .remoteCommand) }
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
        AudioSessionManager.shared.diagnosticPosition = { [weak self] in self?.diagnosticPosition ?? 0 }
        observeNotification(AVAudioSession.interruptionNotification) { player, notification in
            let info = notification.userInfo
            AudioSessionManager.shared.logNotification("interruption",
                detail: "type=\(info?[AVAudioSessionInterruptionTypeKey] as? UInt ?? UInt.max) options=\(info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)")
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                player.interruptionWasPlaying = player.wantsPlayback
                AudioSessionManager.shared.interrupted()
                player.pause(source: .interruption)
            } else {
                let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                if player.interruptionWasPlaying && options.contains(.shouldResume) { player.resume(source: .interruption) }
                player.interruptionWasPlaying = false
            }
        }
        observeNotification(AVAudioSession.routeChangeNotification) { player, notification in
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let changed = AudioSessionManager.shared.outputRouteChanged(from: previous)
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)).map { String(describing: $0) } ?? "unknown"
            let duration = AudioSessionManager.shared.logPlaybackRoute(position: player.diagnosticPosition, event: "AVAudioSession routeChange",
                detail: "reason=\(reason) raw=\(raw.map(String.init) ?? "unknown") outputChanged=\(changed)")
            player.context?.ioBufferDuration.store(duration, ordering: .relaxed)
            if changed, let raw,
               AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable {
                player.interruptionWasPlaying = false
                player.pause(source: .routeChange)
            }
            player.refreshHeadphoneEQSelection()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { player in
            AudioSessionManager.shared.logNotification("mediaServicesWereReset")
            AudioSessionManager.shared.mediaServicesReset()
            guard let index = player.currentIndex else { return }
            let position = player.currentTime
            player.prepare(index: index, position: position, autoplay: player.wantsPlayback, continuingPlay: true,
                           forceOutputRebuild: true)
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { _ in
            AudioSessionManager.shared.logNotification("mediaServicesWereLost")
        }
        observe(UIApplication.willResignActiveNotification) { $0.persistSession() }
        observe(UIApplication.didEnterBackgroundNotification) { $0.setBackgrounded(true) }
        observe(UIApplication.willEnterForegroundNotification) {
            $0.setBackgrounded(false)
            $0.watchPresetFolders()
        }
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
        output.startMonitoring()
        #endif
        watchPresetFolders()
    }

    isolated deinit {
        operation?.cancel()
        artworkTask?.cancel()
        seekTask?.cancel()
        pauseTask?.cancel()
        presetLoad?.cancel()
        presetWatcher.stop()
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
    private var outputRevision = 0
    var outputDevices: [MacOutputDevice] { _ = outputRevision; return output.devices }
    var manualOutputUID: String? { _ = outputRevision; return output.manualUID }
    var selectedOutputName: String? { _ = outputRevision; return output.device?.name }
    var savedOutputName: String? {
        guard let uid = manualOutputUID else { return nil }
        return UserDefaults.standard.string(forKey: "MacOutputName.\(uid)")
    }
    var exclusiveOutputEnabled: Bool { _ = outputRevision; return output.exclusiveEnabled }
    var releasePausedOutput: Bool { _ = outputRevision; return output.releaseWhenPaused }
    var muteOtherOutputs: Bool { _ = outputRevision; return output.muteOtherOutputs }
    var hardwareVolume: Double? { _ = outputRevision; return output.hardwareVolume }
    var hardwareMute: Bool? { _ = outputRevision; return output.hardwareMute }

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
        outputRevision &+= 1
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
        pause(releaseOutput: true, immediate: true)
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
        stopOutput()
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
        outputRevision &+= 1
        refreshHeadphoneEQSelection()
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
        choosePresetFolder("Choose the OnlyEQ Data Folder", key: "HeadphoneEQFolder", current: headphoneEQFolder)
    }

    func choosePresetLibraryFolder() {
        choosePresetFolder("Choose Preset Library Folder", key: "PresetLibraryFolder", current: presetLibraryFolder)
    }

    private func choosePresetFolder(_ title: String, key: String, current: URL) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Use Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = FileManager.default.fileExists(atPath: current.path) ?
            current : FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: key)
        watchPresetFolders()
    }

    var showsHeadphoneQuickPicker: Bool {
        guard let route = headphoneEQRoute else { return false }
        let key = headphoneEQ?.deviceKey(uid: route.uid, name: route.name) ?? route.uid
        return output.isUsingBuiltInJack || headphoneEQ?.libraries[key]?.models?.count != 1
    }
    #endif

    var presetLibraryFolder: URL {
        #if os(macOS)
        return UserDefaults.standard.string(forKey: "PresetLibraryFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("coding projects/headphone-eq/presets", isDirectory: true)
        #else
        return URL.documentsDirectory.appendingPathComponent("EQ Presets", isDirectory: true)
        #endif
    }

    private var headphoneEQRoute: (uid: String, name: String)? {
        #if os(macOS)
        return output.device.map { ($0.uid, $0.name) }
        #else
        return AudioSessionManager.shared.presetRoute
        #endif
    }

    private func watchPresetFolders() {
        presetWatcher.stop()
        let library = presetLibraryFolder
        #if os(macOS)
        let onlyEQ: URL? = headphoneEQFolder
        presetWatcher.watch([library, onlyEQ].compactMap { $0 }) { [weak self] in
            self?.loadPresetFolders(library: library, onlyEQ: onlyEQ)
        }
        loadPresetFolders(library: library, onlyEQ: onlyEQ)
        #else
        presetWatcher.watch([library], shallow: [.documentsDirectory]) { [weak self] in
            self?.loadImportedPresets()
        }
        loadImportedPresets()
        #endif
    }

    #if os(macOS)
    private func loadPresetFolders(library: URL, onlyEQ: URL?) {
        presetLoad?.cancel()
        presetLoad = Task { [weak self] in
            let (data, error) = await Task.detached(priority: .utility) { () -> (HeadphoneEQ?, String?) in
                var errors: [String] = []
                var groups: [HeadphoneEQ.Group] = []
                do { groups = try HeadphoneEQ.readTextGroups(at: library) }
                catch { errors.append("Couldn’t read Preset Library Folder: \(error.localizedDescription)") }
                let data: HeadphoneEQ?
                do { data = try HeadphoneEQ(directory: onlyEQ, textGroups: groups) }
                catch {
                    errors.append("Couldn’t read OnlyEQ data: \(error.localizedDescription)")
                    data = try? HeadphoneEQ(textGroups: groups)
                }
                return (data, errors.isEmpty ? nil : errors.joined(separator: "\n"))
            }.value
            guard !Task.isCancelled, let self else { return }
            self.headphoneEQ = data
            self.headphoneEQError = error
            self.refreshHeadphoneEQSelection(rebuildCatalog: true)
        }
    }
    #else
    private func loadImportedPresets() {
        presetLoad?.cancel()
        presetLoad = Task { [weak self] in
            guard let self else { return }
            let result = await presetImportWork { importer in Result { try importer.scan() } }
            guard !Task.isCancelled else { return }
            applyPresetScan(result)
        }
    }

    private func presetImportWork<T: Sendable>(_ work: @escaping @Sendable (HeadphoneEQ.TextImport) -> T) async -> T {
        await withCheckedContinuation { continuation in
            presetImportQueue.async {
                continuation.resume(returning: work(HeadphoneEQ.TextImport(documents: .documentsDirectory)))
            }
        }
    }

    private func applyPresetScan(_ result: Result<HeadphoneEQ.TextImport.Scan, Error>) {
        switch result {
        case .success(let scan):
            presetImportIssues = scan.issues
            headphoneEQ = try? HeadphoneEQ(textGroups: scan.groups)
            headphoneEQError = nil
            refreshHeadphoneEQSelection(rebuildCatalog: true)
        case .failure(let error):
            headphoneEQError = "Couldn’t read EQ Presets: \(error.localizedDescription)"
        }
    }

    func importTextPresets(_ urls: [URL], openedDocument: Bool = false) async -> HeadphoneEQ.TextImport.Summary {
        let (summary, scan) = await presetImportWork { importer in
            let summary = importer.importFiles(urls, preserveInvalid: openedDocument)
            return (summary, Result { try importer.scan() })
        }
        applyPresetScan(scan)
        return summary
    }

    func assignTextPreset(_ file: URL, to headphone: String) async throws -> URL {
        let (assignment, scan) = await presetImportWork { importer in
            let assignment = Result { try importer.assign(file, to: headphone) }
            return (assignment, Result { try importer.scan() })
        }
        applyPresetScan(scan)
        return try assignment.get()
    }
    #endif

    var headphoneEQGroupID: String? {
        if let uid = headphoneEQRoute?.uid, let id = headphoneEQChoices[uid]?.groupID { return id }
        guard let selection = headphoneEQSelection else { return nil }
        return headphoneEQGroups.first { group in
            group.presets.contains { $0.preset.id == selection.presetID || ($0.model != nil && $0.model?.id == selection.modelID) }
        }?.id
    }

    func selectHeadphoneEQGroup(_ group: String) {
        changeHeadphoneEQChoice { $0.groupID = group; $0.usePlayerEQ = false }
    }

    func selectHeadphoneEQPreset(_ preset: String, in group: String) {
        guard headphoneEQRoute != nil else { return }
        changeHeadphoneEQChoice {
            $0.groupID = group
            $0.catalogPresets = ($0.catalogPresets ?? [:]).merging([group: preset]) { _, new in new }
            $0.usePlayerEQ = false
        }
        if headphoneEQSelection != nil, eqEngine.bypassed { setEQBypass(false) }
    }

    func usePlayerEQForOutput() {
        changeHeadphoneEQChoice { $0.usePlayerEQ = true }
    }

    func followHeadphoneEQForOutput() {
        guard let uid = headphoneEQRoute?.uid else { return }
        headphoneEQChoices[uid] = nil
        saveHeadphoneEQChoices()
    }

    private func changeHeadphoneEQChoice(_ update: (inout HeadphoneEQ.Choice) -> Void) {
        guard let uid = headphoneEQRoute?.uid else { return }
        update(&headphoneEQChoices[uid, default: .init()])
        saveHeadphoneEQChoices()
    }

    private func saveHeadphoneEQChoices() {
        if let data = try? JSONEncoder().encode(headphoneEQChoices) {
            UserDefaults.standard.set(data, forKey: "HeadphoneEQChoices")
        }
        refreshHeadphoneEQSelection()
    }

    private func refreshHeadphoneEQSelection(rebuildCatalog: Bool = false) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestEQFixture") { return }
        #endif
        let device = headphoneEQRoute
        let key = device.map { headphoneEQ?.deviceKey(uid: $0.uid, name: $0.name) ?? $0.uid } ?? ""
        if rebuildCatalog || key != headphoneEQCatalogKey {
            headphoneEQCatalogKey = key
            headphoneEQGroups = headphoneEQ?.catalog(for: key) ?? []
        }
        #if os(macOS)
        let autoPreamp = UserDefaults(suiteName: HeadphoneEQ.bundleID)?.object(forKey: "autoPreamp") as? Bool ?? true
        #else
        let autoPreamp = false
        #endif
        let selection = device.flatMap {
            headphoneEQ?.selection(uid: $0.uid, name: $0.name, choice: headphoneEQChoices[$0.uid],
                                   autoPreamp: autoPreamp, groups: headphoneEQGroups)
        }
        let changed = selection != headphoneEQSelection
        let published = HeadphoneEQ.renderSettingsChanged(from: headphoneEQSelection, to: selection)
        AudioLog.event("refreshHeadphoneEQSelection", position: diagnosticPosition,
                       detail: "selectionChanged=\(changed) published=\(published) preset=\(selection?.presetID.uuidString ?? "none")")
        if changed {
            headphoneEQSelection = selection
            if published { eqEngine.setImportedEQ(bands: selection?.bands, preampDB: selection?.preampDB ?? 0) }
            eqRevision &+= 1
        }
        publishSignalPath()
    }

    #if os(macOS)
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
        _ = outputRevision
        _ = eqRevision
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
                    guard !Task.isCancelled, self.isPlaying, self.hasSelectedContext else { return }
                    let operation = self.operationToken
                    if let context = self.context {
                        await self.declickDown(context)
                        if Task.isCancelled, self.operationToken == operation, self.wantsPlayback,
                           self.context === context {
                            context.requestDeclick(up: true, frames: self.declickFrames(context))
                        }
                    }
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
        invalidateGapless()
        updateTimeAndStats()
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
    func togglePlayPause(source: PlaybackCommandSource) {
        requireMain()
        AudioLog.event("togglePlayPause", position: diagnosticPosition, detail: "source=\(source.rawValue)")
        if wantsPlayback { pause(source: source) }
        else { resume(source: source) }
    }

    func pause(source: PlaybackCommandSource) {
        pause(releaseOutput: true, source: source)
    }

    private func pause(releaseOutput: Bool, immediate: Bool = false, source: PlaybackCommandSource = .other) {
        requireMain()
        AudioLog.event("pause", position: diagnosticPosition, detail: "source=\(source.rawValue)")
        #if os(iOS)
        if !immediate && !wantsPlayback && pauseTask != nil { return }
        #endif
        invalidateGapless()
        let cancelPendingActivation = operation != nil && wantsPlayback && !isPlaying
        cancelOperation()
        cancelEndOfTrack()
        wantsPlayback = false
        if releaseOutput && !immediate, let context, context.outputRunning.load(ordering: .acquiring) {
            let token = operationToken
            pauseTask = Task { [weak self] in
                guard let self else { return }
                await self.declickDown(context)
                guard self.operationToken == token, !Task.isCancelled else { return }
                self.finishPause(releaseOutput: true, cancelPendingActivation: cancelPendingActivation)
                self.pauseTask = nil
            }
        } else {
            finishPause(releaseOutput: releaseOutput, cancelPendingActivation: cancelPendingActivation)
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

    private func finishPause(releaseOutput: Bool, cancelPendingActivation: Bool) {
        stopOutput()
        context?.wake.signal()
        if releaseOutput {
            #if os(iOS)
            if isInBackground { output.deactivate() }
            else { output.pause() }
            #else
            if cancelPendingActivation { output.deactivate() }
            else { output.pause() }
            #endif
        }
        publishSignalPath()
    }

    func resume(source: PlaybackCommandSource) {
        requireMain()
        AudioLog.event("resume", position: diagnosticPosition, detail: "source=\(source.rawValue)")
        adoptGapless()
        guard let song = currentSong, isAvailable(song) else { return }
        if wantsPlayback { return }
        guard let unit = audioUnit, unitRenderRate != nil, hasSelectedContext,
              context != nil, renderBinding.hasContext else {
            if let currentIndex { prepare(index: currentIndex, position: currentTime, autoplay: true) }
            return
        }
        cancelOperation()
        wantsPlayback = true
        playbackError = nil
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
                try self.startOutput(unit, alreadyRunning: self.context?.outputRunning.load(ordering: .acquiring) == true)
            } catch {
                guard self.operationToken == token, !Task.isCancelled, !(error is CancellationError) else { return }
                self.failPlayback(error)
            }
        }
    }

    private func declickDown(_ context: PlaybackContext) async {
        guard context.outputRunning.load(ordering: .acquiring), !context.transport.ended,
              !context.declick.isSilent else { return }
        if rampDownContext === context, let rampDownTask {
            await rampDownTask.value
            return
        }
        rampDownContext = context
        context.requestDeclick(up: false, frames: declickFrames(context))
        #if os(iOS)
        // The ramp can span two callbacks.
        let timeoutMS = max(35, Int(ceil(2 * outputQuantumDuration(context) * 1000)))
        #else
        let timeoutMS = 35
        #endif
        let task = Task.detached(priority: .userInitiated) {
            let deadline = ContinuousClock.now + .milliseconds(timeoutMS)
            while !context.declick.isSilent && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        rampDownTask = task
        await task.value
        if rampDownContext === context {
            rampDownContext = nil
            rampDownTask = nil
        }
    }

    private func declickFrames(_ context: PlaybackContext) -> Int {
        max(1, Int((context.renderRate ?? context.sampleRate) * 0.01))
    }

    private func stopOutput() {
        if let unit = audioUnit { _ = AudioLog.api("AudioOutputUnitStop") { AudioOutputUnitStop(unit) } }
        context?.outputRunning.store(false, ordering: .releasing)
    }

    private func startOutput(_ unit: AudioComponentInstance, declick: Bool = true, startAttempt: Int = 0,
                             alreadyRunning: Bool = false) throws {
        if let context, context.transport.ended { completeSeek(0, context: context) }
        if declick, let context { context.requestDeclick(up: true, frames: declickFrames(context)) }
        renderBinding.set(context)
        let status: OSStatus
        if alreadyRunning {
            status = noErr
        } else {
            #if os(macOS)
            status = output.start(unit)
            #else
            context?.resetRenderTiming()
            status = AudioLog.api("AudioOutputUnitStart") { AudioOutputUnitStart(unit) }
            #endif
        }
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
        if !alreadyRunning { output.playbackStarted() }
        #else
        let duration = AudioSessionManager.shared.logPlaybackRoute(position: diagnosticPosition)
        context?.ioBufferDuration.store(duration, ordering: .relaxed)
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
        offerGapless()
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
        pause(releaseOutput: true, immediate: true, source: .stop)
        tearDown()
        output.deactivate()
        cancelSleepTimer()
        if clearSong {
            artworkTask?.cancel()
            currentArtwork = nil
            currentSong = nil; currentIndex = nil; currentTime = 0; currentAmplitude = []
            NowPlayingManager.shared.clear()
        }
        publishSignalPath()
    }

    func seek(to time: TimeInterval) {
        requireMain()
        guard time.isFinite else { return }
        invalidateGapless()
        guard let song = currentSong else { return }
        guard hasSelectedContext, let context else {
            currentTime = min(max(0, time), song.duration)
            return
        }
        let position = min(max(0, time), Double(context.totalFrames) / context.sampleRate)
        cancelEndOfTrack()
        currentTime = position
        seekTask?.cancel()
        if isPlaying {
            seekTask = Task { [weak self] in
                guard let self else { return }
                await self.declickDown(context)
                guard !Task.isCancelled, self.context === context, self.hasSelectedContext else { return }
                self.completeSeek(position, context: context)
            }
        } else {
            completeSeek(position, context: context)
        }
    }

    private func completeSeek(_ position: TimeInterval, context: PlaybackContext) {
        currentTime = position
        context.transport.seek.publish(Int64(position * context.sampleRate))
        offerGapless()
        if isPlaying { context.requestDeclick(up: true, frames: declickFrames(context)) }
        context.wake.signal()
        scheduleEndOfTrackFade()
        NowPlayingManager.shared.update(elapsed: position, isPlaying: isPlaying)
        persistSession()
    }

    func skip(by seconds: TimeInterval) { requireMain(); updateTimeAndStats(); seek(to: currentTime + seconds) }
    func next() { requireMain(); advance(natural: false) }
    func previous() {
        requireMain()
        invalidateGapless()
        if currentTime > 3 { seek(to: 0); return }
        guard let index = currentIndex else { return }
        if let previous = QueueSelection.previousIndex(before: index, count: queue.count, wraps: repeatMode == .all,
                                                       isAvailable: { isAvailable(queue[$0]) }) {
            prepare(index: previous, autoplay: true, debounce: true)
        }
    }
    func jump(toQueueIndex index: Int) { requireMain(); guard queue.indices.contains(index) else { return }; prepare(index: index, autoplay: true, debounce: true) }

    #if os(iOS)
    func swipePreview(forward: Bool, usesPreviousSemantics: Bool = false) -> Song? {
        if !forward, usesPreviousSemantics, currentTime > 3 { return currentSong }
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
        invalidateGapless()
        guard let index = currentIndex else { return }
        if natural && sleepAtEndOfTrack { pause(source: .sleepTimer); cancelSleepTimer(); return }
        if natural && repeatMode == .one && isAvailable(queue[index]) { prepare(index: index, autoplay: true, declick: false); return }
        if let next = QueueSelection.nextIndex(after: index, count: queue.count, isAvailable: { isAvailable(queue[$0]) }) {
            prepare(index: next, autoplay: true, declick: !natural, debounce: !natural)
        } else if let first = queue.indices.first(where: { isAvailable(queue[$0]) }) {
            prepare(index: first, autoplay: repeatMode == .all, declick: !natural, debounce: !natural)
        } else { stop(clearSong: false) }
    }

    func playNext(_ songs: [Song]) { requireMain(); insert(songs, next: true) }
    func addToQueue(_ songs: [Song]) { requireMain(); insert(songs, next: false) }
    private func insert(_ songs: [Song], next: Bool) {
        let songs = songs.filter(isAvailable)
        guard !songs.isEmpty else { return }
        invalidateGapless()
        let index = next ? (currentIndex ?? -1) + 1 : queue.count
        let tokens = songs.map { _ in UUID() }
        queue.insert(contentsOf: songs, at: index)
        queueTokens.insert(contentsOf: tokens, at: index)
        originalQueue.append(contentsOf: songs)
        originalTokens.append(contentsOf: tokens)
        if !shuffleEnabled { originalQueue = queue; originalTokens = queueTokens }
        if currentIndex == nil { prepare(index: 0, autoplay: false) }
        queueChanged()
        offerGapless()
    }

    func removeUpcoming(at offsets: IndexSet) {
        requireMain()
        invalidateGapless()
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
        offerGapless()
    }

    func moveUpcoming(from offsets: IndexSet, to destination: Int) {
        requireMain()
        invalidateGapless()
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
        offerGapless()
    }

    func clearUpNext() { requireMain(); removeUpcoming(at: IndexSet(integersIn: 0..<upcomingSongs.count)) }
    var upcomingQueueIDs: [UUID] { Array(queueTokens.dropFirst((currentIndex ?? queueTokens.count) + 1)) }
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

    private func offerGapless() {
        guard wantsPlayback, !sleepAtEndOfTrack, hasSelectedContext, let context,
              let generation = context.transport.seek.load()?.generation,
              gaplessCandidate == nil, gaplessBlockedGeneration != generation,
              let index = currentIndex else { return }
        let next: Int?
        if repeatMode == .one && isAvailable(queue[index]) { next = index }
        else {
            next = QueueSelection.nextIndex(after: index, count: queue.count, isAvailable: { isAvailable(queue[$0]) })
                ?? (repeatMode == .all ? queue.indices.first(where: { isAvailable(queue[$0]) }) : nil)
        }
        guard let next else { context.wake.signal(); return }
        let song = resolveSong?(queue[next].id) ?? queue[next]
        guard song.sampleRate == context.sampleRate, song.channels == context.channels,
              song.bitDepth == context.bitDepth else { context.wake.signal(); return }
        gaplessToken += 1
        let candidate = GaplessCandidate(token: gaplessToken, queueID: queueTokens[next], generation: generation,
                                         song: song, gain: replayGain(for: song))
        gaplessCandidate = candidate
        context.nextTrack.withLock { nextTrack in
            context.transport.reserveBoundary(candidate.token)
            nextTrack = candidate
        }
        context.wake.signal()
    }

    private func invalidateGapless() {
        guard let context, let candidate = gaplessCandidate else { return }
        let taken = context.nextTrack.withLock { nextTrack in
            let taken = nextTrack?.token != candidate.token
            nextTrack = nil
            _ = context.transport.cancelBoundary(candidate.token)
            return taken
        }
        if context.transport.hasCrossedBoundary(candidate.token) {
            adoptGapless(offerNext: false)
        } else {
            gaplessCandidate = nil
            if taken { gaplessBlockedGeneration = candidate.generation }
            if taken, isPlaying { scheduleEndOfTrack(context, generation: candidate.generation) }
        }
        context.wake.signal()
    }

    private func adoptGapless(offerNext: Bool = true) {
        guard let context, hasSelectedContext, let candidate = gaplessCandidate,
              context.transport.hasCrossedBoundary(candidate.token),
              let index = queueTokens.firstIndex(of: candidate.queueID) else { return }
        gaplessCandidate = nil
        let previousSong = currentSong
        let previousPlayed = context.transport.previousPlayedFrames.load(ordering: .relaxed)
        let countPrevious = !countedPlay && previousSong.map {
            $0.duration > 0 && Double(previousPlayed) / context.sampleRate >= min(30, $0.duration * 0.5)
        } == true
        context.totalFrames = context.nextTrackLength.load(ordering: .acquiring)
        currentIndex = index
        contextQueueID = candidate.queueID
        currentSong = candidate.song
        countedPlay = false
        currentAmplitude = candidate.song.amplitudeData
        currentTime = context.transport.crossedToken.load(ordering: .acquiring) == candidate.token
            ? Double(context.transport.position) / context.sampleRate : 0
        requestArtwork(for: candidate.song)
        requestWaveform(for: candidate.song)
        NowPlayingManager.shared.setNowPlaying(song: candidate.song, elapsed: currentTime, isPlaying: isPlaying,
                                               queueIndex: index, queueCount: queue.count)
        if let currentArtwork { NowPlayingManager.shared.setArtwork(currentArtwork) }
        publishSignalPath()
        if offerNext { offerGapless() }
        context.selectedTrackToken.store(candidate.token, ordering: .releasing)
        context.wake.signal()
        if countPrevious, let previousSong { onTrackPlayed?(previousSong) }
    }

    private func refreshReplayGain() {
        let candidate = gaplessCandidate
        invalidateGapless()
        if let candidate, let context, context.selectedTrackToken.load(ordering: .acquiring) == candidate.token,
           context.transport.crossedToken.load(ordering: .acquiring) != candidate.token {
            DispatchQueue.main.async { [weak self, weak context] in
                guard let self, self.context === context else { return }
                self.publishReplayGainAfterCrossing(candidate.token)
            }
            return
        }
        publishReplayGain()
        offerGapless()
    }

    private func publishReplayGainAfterCrossing(_ token: Int64) {
        guard let context, context.selectedTrackToken.load(ordering: .acquiring) == token else { return }
        guard context.transport.crossedToken.load(ordering: .acquiring) == token else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(1)) { [weak self] in
                self?.publishReplayGainAfterCrossing(token)
            }
            return
        }
        publishReplayGain()
        offerGapless()
    }

    private func prepare(index: Int, position: TimeInterval = 0, autoplay: Bool, continuingPlay: Bool = false,
                         declick: Bool = true, startAttempt: Int = 0, forceOutputRebuild: Bool = false,
                         debounce: Bool = false) {
        requireMain()
        guard queue.indices.contains(index), queueTokens.indices.contains(index), isAvailable(queue[index]) else { return }
        invalidateGapless()
        updateTimeAndStats()
        cancelOperation(debounce: debounce)
        cancelEndOfTrack()
        cancelSleepFadeWork()
        wantsPlayback = autoplay
        let previouslyCounted = countedPlay
        var playedSeconds = 0.0
        if continuingPlay, let context = context {
            playedSeconds = Double(context.transport.playedFrames.load(ordering: .relaxed)) / context.sampleRate
        }
        contextQueueID = nil
        let song = resolveSong?(queue[index].id) ?? queue[index]
        let queueID = queueTokens[index]
        if !autoplay { isPlaying = false }
        stopTimers()
        currentIndex = index
        let preserveArtwork = currentSong?.id == song.id && currentSong?.modified == song.modified && currentArtwork != nil
        currentSong = song
        if !preserveArtwork { requestArtwork(for: song) }
        currentAmplitude = song.amplitudeData
        currentTime = max(0, min(position, song.duration))
        countedPlay = continuingPlay && previouslyCounted
        NowPlayingManager.shared.setNowPlaying(song: song, elapsed: currentTime, isPlaying: isPlaying, queueIndex: index, queueCount: queue.count)
        if let currentArtwork { NowPlayingManager.shared.setArtwork(currentArtwork) }
        persistSession()
        publishSignalPath()
        let token = operationToken
        if autoplay { playbackError = nil }
        #if os(macOS)
        let generation = output.generation
        isSwitchingOutput = autoplay && (forceOutputRebuild || startAttempt > 0 || unitDeviceID != output.device?.id || audioUnit == nil)
        if autoplay { outputNotice = nil }
        #endif
        operation = Task { [weak self] in
            guard let self, self.operationToken == token else { return }
            defer { self.finishOutputOperation(token) }
            #if os(macOS)
            var configuringOutput = false
            #endif
            do {
                guard let delay = self.prepareGate.remaining(for: token, now: self.prepareClock.duration(to: .now)) else { return }
                if delay > .zero { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                guard song.sampleRate.isFinite, song.sampleRate > 0 else { throw PlaybackFailure("This track has an invalid sample rate.") }
                let source = try await self.openAudio(for: song)
                guard self.operationToken == token, !Task.isCancelled else { return }
                let matchesFormat = self.audioUnit != nil && !forceOutputRebuild && startAttempt == 0 &&
                    self.context?.sampleRate == song.sampleRate && self.context?.channels == song.channels
                #if os(macOS)
                let keepOutput = matchesFormat && self.unitDeviceID == self.output.device?.id &&
                    self.context?.renderRate == self.output.actualRate
                let physicalFormatChanged = self.context?.bitDepth != song.bitDepth
                #else
                let keepOutput = matchesFormat
                let physicalFormatChanged = false
                #endif
                let keepRunning = autoplay && keepOutput && self.context?.outputRunning.load(ordering: .acquiring) == true
                if declick, let context = self.context { await self.declickDown(context) }
                guard self.operationToken == token, !Task.isCancelled else { return }
                if keepRunning {
                    // New callbacks render silence while the last callback using the old decoder drains.
                    self.renderBinding.set(nil)
                    while !self.renderBinding.isIdle {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    guard self.operationToken == token, !Task.isCancelled else { return }
                }
                self.tearDown(keepOutput: keepOutput, keepRunning: keepRunning)
                self.isPlaying = keepRunning
                #if os(macOS)
                if !autoplay { self.output.pause() }
                configuringOutput = true
                if !keepRunning {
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
                }
                #endif
                if !keepRunning || physicalFormatChanged {
                    try await self.output.configure(for: song.sampleRate, bitDepth: song.bitDepth, activate: autoplay)
                }
                guard self.operationToken == token, !Task.isCancelled else { return }
                #if os(macOS)
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = false
                #endif
                try self.prepareAudio(for: song, source: source, queueID: queueID, playedSeconds: playedSeconds)
                #if os(macOS)
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = true
                if autoplay && !keepRunning { try await self.output.activate(for: song.sampleRate) }
                guard self.operationToken == token, !Task.isCancelled else { return }
                try self.output.requireCurrentGeneration(generation)
                configuringOutput = false
                #endif
                if autoplay, let unit = self.audioUnit {
                    try self.startOutput(unit, declick: declick, startAttempt: startAttempt, alreadyRunning: keepRunning)
                } else {
                    self.renderBinding.set(self.context)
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

    private func cancelOperation(debounce: Bool = false) {
        prepareGate.replace(now: prepareClock.duration(to: .now), debounce: debounce)
        operation?.cancel()
        operation = nil
        seekTask?.cancel()
        pauseTask?.cancel()
        pauseTask = nil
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
        refreshHeadphoneEQSelection()
        guard let fallback else { return false }
        if fallback.uid != failed.uid { failedOutputName = failedOutputName ?? failed.name }
        prepare(index: index, position: currentTime, autoplay: true, continuingPlay: true, forceOutputRebuild: true)
        return true
    }
    #endif

    private func openAudio(for song: Song) async throws -> AudioFileSource {
        try await withCheckedThrowingContinuation { continuation in
            decoderQueue.async {
                do { continuation.resume(returning: try Self.openAudioFile(song)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private nonisolated static func openAudioFile(_ song: Song, requireNativeFormat: Bool = false) throws -> AudioFileSource {
        guard song.sampleRate.isFinite, song.sampleRate > 0, let channels = UInt32(exactly: song.channels), channels > 0 else {
            throw PlaybackFailure("This track has an invalid audio format.")
        }
        var file: ExtAudioFileRef?
        try PlaybackFailure.check(ExtAudioFileOpenURL(song.url as CFURL, &file), "Could not open the audio file.")
        guard let opened = file else { throw PlaybackFailure("The audio file could not be opened.") }
        var format = Self.format(sampleRate: song.sampleRate, channels: channels)
        do {
            if requireNativeFormat {
                var native = AudioStreamBasicDescription()
                var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                try PlaybackFailure.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileDataFormat, &size, &native),
                                          "Could not read the next track's audio format.")
                guard native.mSampleRate == format.mSampleRate, native.mChannelsPerFrame == channels else {
                    throw PlaybackFailure("The next track has a different audio format.")
                }
            }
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
        return AudioFileSource(file: opened, length: length)
    }

    private func prepareAudio(for song: Song, source: AudioFileSource, queueID: UUID, playedSeconds: Double) throws {
        let channels = UInt32(song.channels)
        let context = PlaybackContext(source: source, sampleRate: song.sampleRate, channels: song.channels, bitDepth: song.bitDepth,
                                      position: min(source.length, Int64(currentTime * song.sampleRate)),
                                      played: Int64(playedSeconds * song.sampleRate), eq: eqEngine)
        self.context = context
        contextQueueID = queueID
        gaplessBlockedGeneration = nil
        eqEngine.setSampleRate(song.sampleRate)
        eqRevision &+= 1
        eqEngine.reset()
        publishReplayGain()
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
                try PlaybackFailure.check(AudioLog.api("AudioUnitReset.converter") { AudioUnitReset(rateConverter, kAudioUnitScope_Global, 0) },
                                          "Could not reset the sample-rate converter.")
            }
            #if DEBUG
            context.deadlineRate = context.renderRate ?? context.sampleRate
            #endif
        }
        let onReadFailure: @Sendable (PlaybackFailure, Int64) -> Void = { [weak self] failure, generation in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.hasSelectedContext, self.context === context,
                      context.transport.seek.load()?.generation == generation else { return }
                self.adoptGapless(offerNext: false)
                self.failPlayback(failure)
            }
        }
        let onEOF: @Sendable (Int64) -> Void = { [weak self] generation in
            DispatchQueue.main.async { [weak self] in
                self?.scheduleEndOfTrack(context, generation: generation)
            }
        }
        let onBoundary: @Sendable (Int64) -> Void = { [weak self] generation in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.context === context else { return }
                self.pollGaplessBoundary(context, generation: generation)
            }
        }
        offerGapless()
        context.readers.enter()
        readerQueue.async {
            defer { context.readers.leave() }
            Self.readFileLoop(context, onFailure: onReadFailure, onEOF: onEOF, onBoundary: onBoundary)
        }
    }

    private func failPlayback(_ error: Error) {
        let failure = (error as? PlaybackFailure) ?? PlaybackFailure("Could not start playback.", underlying: error)
        let cause = failure.cause
        logger.error("\(failure.reason, privacy: .public) \(cause.domain, privacy: .public) code \(cause.code, privacy: .public): \(cause.localizedDescription, privacy: .private)")
        if isPlaying { pause(releaseOutput: true, immediate: true, source: .failure) }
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

    private func tearDown(keepOutput: Bool = false, keepRunning: Bool = false) {
        cancelEndOfTrack()
        cancelSleepFadeWork()
        if !keepRunning, let unit = audioUnit { _ = AudioLog.api("AudioOutputUnitStop") { AudioOutputUnitStop(unit) } }
        renderBinding.set(nil)
        if let context = context {
            logRenderDiagnostics(context)
            context.exiting.store(true, ordering: .releasing)
            context.wake.signal()
        }
        if !keepOutput {
            unitRenderRate = nil
            #if os(macOS)
            unitDeviceID = nil
            #endif
            if let unit = audioUnit {
                #if os(macOS)
                output.disposeUnit(unit)
                #else
                _ = AudioLog.api("AudioUnitUninitialize.output") { AudioUnitUninitialize(unit) }
                _ = AudioLog.api("AudioComponentInstanceDispose.output") { AudioComponentInstanceDispose(unit) }
                #endif
                audioUnit = nil
            }
            if let converter = rateConverter {
                _ = AudioLog.api("AudioUnitUninitialize.converter") { AudioUnitUninitialize(converter) }
                _ = AudioLog.api("AudioComponentInstanceDispose.converter") { AudioComponentInstanceDispose(converter) }
                rateConverter = nil
            }
        }
        context = nil
        contextQueueID = nil
        gaplessCandidate = nil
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
        try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.output.StreamFormat") {
            AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                 &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        },
                                  "Could not set the audio output format.")
        #endif
        var callback = AURenderCallbackStruct(inputProc: { ref, _, timestamp, _, frames, data in
            #if os(iOS)
            let entry = mach_absolute_time()
            #endif
            let binding = Unmanaged<RenderBinding>.fromOpaque(ref).takeUnretainedValue()
            return binding.render(data: data) { context in
                #if os(iOS)
                defer {
                    if context.rateConverter == nil {
                        context.recordCallbackDuration(entry: entry, exit: mach_absolute_time(), frames: frames)
                    }
                }
                #endif
                #if os(macOS)
                if context.silenceIfRouteLost(data) { return noErr }
                #else
                if context.rateConverter == nil { context.inspectRenderTiming(timestamp.pointee, entry: entry, frames: frames) }
                #endif
                if context.rateConverter == nil { context.outputQuantum.store(frames, ordering: .relaxed) }
                #if DEBUG
                let start = DispatchTime.now().uptimeNanoseconds
                defer { if context.rateConverter == nil { context.recordRender(start: start, frames: Int(frames)) } }
                #endif
                let status = context.render(data: data, frames: Int(frames))
                #if os(macOS)
                if context.silenceIfRouteLost(data) { return noErr }
                #endif
                if status == noErr && context.rateConverter == nil { context.applyDeclick(data, frames: Int(frames)) }
                return status
            }
        }, inputProcRefCon: Unmanaged.passUnretained(renderBinding).toOpaque())
        if renderRate != sampleRate {
            var description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
                componentSubType: kAudioUnitSubType_AUConverter, componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0, componentFlagsMask: 0)
            let found = AudioLog.api("AudioComponentFindNext.converter") { AudioComponentFindNext(nil, &description) }
            guard let component = found else {
                throw PlaybackFailure("The system sample-rate converter is unavailable.")
            }
            try PlaybackFailure.check(AudioLog.api("AudioComponentInstanceNew.converter") { AudioComponentInstanceNew(component, &rateConverter) },
                                      "Could not create the sample-rate converter.")
            context.rateConverter = rateConverter
            guard let converter = context.rateConverter else { throw PlaybackFailure("The system did not return a sample-rate converter.") }
            var source = Self.format(sampleRate: sampleRate, channels: channels)
            let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.converter.InputStreamFormat") {
                AudioUnitSetProperty(converter, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &source, size)
            },
                                      "Could not set the sample-rate converter's input format.")
            try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.converter.OutputStreamFormat") {
                AudioUnitSetProperty(converter, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, size)
            },
                                      "Could not set the sample-rate converter's output format.")
            try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.converter.RenderCallback") {
                AudioUnitSetProperty(converter, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                     &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            },
                                      "Could not connect the sample-rate converter.")
            try PlaybackFailure.check(AudioLog.api("AudioUnitInitialize.converter") { AudioUnitInitialize(converter) },
                                      "Could not initialize the sample-rate converter.")
            callback = AURenderCallbackStruct(inputProc: { ref, flags, timestamp, _, frames, data in
                #if os(iOS)
                let entry = mach_absolute_time()
                #endif
                let binding = Unmanaged<RenderBinding>.fromOpaque(ref).takeUnretainedValue()
                return binding.render(data: data) { context in
                    #if os(macOS)
                    if context.silenceIfRouteLost(data) { return noErr }
                    #else
                    defer { context.recordCallbackDuration(entry: entry, exit: mach_absolute_time(), frames: frames) }
                    context.inspectRenderTiming(timestamp.pointee, entry: entry, frames: frames)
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
                    #endif
                    if status == noErr { context.applyDeclick(data, frames: Int(frames)) }
                    return status
                }
            }, inputProcRefCon: Unmanaged.passUnretained(renderBinding).toOpaque())
        }
        try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.output.RenderCallback") {
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                 &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        },
                                  "Could not connect the audio output.")
        #if os(macOS)
        try output.initialize(unit)
        #else
        try PlaybackFailure.check(AudioLog.api("AudioUnitInitialize.output") { AudioUnitInitialize(unit) },
                                  "Could not initialize the audio output.")
        #endif
    }

    private nonisolated static func readFileLoop(_ context: PlaybackContext, onFailure: (PlaybackFailure, Int64) -> Void,
                                                onEOF: (Int64) -> Void, onBoundary: (Int64) -> Void) {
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
        var source = context.source
        var staged: (token: Int64, source: AudioFileSource)?
        while !context.exiting.load(ordering: .acquiring) {
            guard let request = transport.seek.load() else { continue }
            if let pending = staged,
               context.selectedTrackToken.load(ordering: .acquiring) == pending.token {
                source = pending.source
                staged = nil
            }
            if request.generation != generation {
                generation = request.generation
                transport.beginSeek(generation: generation)
                staged = nil
                let status = ExtAudioFileSeek(source.file, request.frames)
                eof = status != noErr
                prefilled = 0
                refilling = true
                if eof {
                    onFailure(PlaybackFailure("Could not seek in the audio file.", status: status), generation)
                    continue
                }
            }
            if !eof, let staged, transport.isBoundaryCancelled(staged.token) {
                eof = true
                onEOF(generation)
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
            let status = ExtAudioFileRead((staged?.source ?? source).file, &frames, list.unsafeMutablePointer)
            if status != noErr {
                if let staged, transport.cancelBoundary(staged.token) || transport.isBoundaryCancelled(staged.token) {
                    eof = true
                    onEOF(generation)
                    continue
                }
                eof = true
                onFailure(PlaybackFailure("Could not decode the audio file.", status: status), generation)
            } else if frames == 0 {
                if let pending = staged {
                    // A short B can finish decoding before A has reached the output.
                    // Wait for the main thread to adopt B and offer its successor.
                    if transport.isBoundaryCancelled(pending.token) {
                        eof = true
                        onEOF(generation)
                    } else {
                        context.wake.wait()
                    }
                    continue
                }
                let next = context.nextTrack.withLock { nextTrack -> GaplessCandidate? in
                    guard nextTrack?.generation == generation else { return nil }
                    defer { nextTrack = nil }
                    return nextTrack
                }
                if let next, prefilled > 0, let file = try? openAudioFile(next.song, requireNativeFormat: true),
                   transport.isBoundaryPending(next.token), transport.seek.load()?.generation == generation {
                    // Decode the first B frames before publishing its marker.
                    frames = UInt32(min(chunkFrames, space))
                    for channel in 0..<context.channels { list[channel].mDataByteSize = frames * UInt32(MemoryLayout<Float>.stride) }
                    if ExtAudioFileRead(file.file, &frames, list.unsafeMutablePointer) == noErr, frames > 0 {
                        context.nextTrackLength.store(file.length, ordering: .releasing)
                        transport.stageBoundary(next.token, generation: generation, gain: next.gain)
                        transport.ring.write(pointers, count: Int(frames))
                        staged = (next.token, file)
                        onBoundary(generation)
                        continue
                    }
                }
                eof = true
                if prefilled == 0 && (request.frames == 0 || request.frames < source.length) {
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

    private func pollGaplessBoundary(_ context: PlaybackContext, generation: Int64) {
        guard isPlaying, hasSelectedContext, self.context === context,
              context.transport.seek.load()?.generation == generation,
              let candidate = gaplessCandidate, candidate.generation == generation else { return }
        if context.transport.crossedToken.load(ordering: .acquiring) == candidate.token {
            adoptGapless()
            return
        }
        guard let delay = context.transport.boundaryDrainDelay(candidate.token, pullRate: context.sampleRate) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, outputQuantumDuration(context))) { [weak self, weak context] in
            guard let self, let context else { return }
            self.pollGaplessBoundary(context, generation: generation)
        }
    }

    private func outputQuantumDuration(_ context: PlaybackContext) -> Double {
        let frames = context.outputQuantum.load(ordering: .relaxed)
        return frames > 0 ? Double(frames) / (context.renderRate ?? context.sampleRate) : 0.01
    }

    private func scheduleEndOfTrack(_ context: PlaybackContext, generation: Int64, retry: Bool = false) {
        // Ring frames are in file-rate PCM, including when the converter pulls them.
        guard isPlaying, hasSelectedContext, self.context === context,
              let remaining = context.transport.eofDrainDelay(generation: generation, pullRate: context.sampleRate) else { return }
        cancelEndOfTrack()
        let delay = retry ? max(remaining, outputQuantumDuration(context)) : remaining
        let work = DispatchWorkItem { [weak self, weak context] in
            guard let self, let context, self.isPlaying, self.hasSelectedContext, self.context === context,
                  context.transport.seek.load()?.generation == generation else { return }
            if context.transport.ended {
                self.endOfTrackWork = nil
                self.invalidateGapless()
                if context.transport.fadeFinished { self.pause(source: .sleepTimer); self.cancelSleepTimer() }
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
        if backgrounded {
            persistSession()
            if !wantsPlayback && pauseTask == nil { output.deactivate() }
        }
        else if isPlaying { refreshPlaybackUI() }
        if isPlaying { startTimers() }
        else { stopTimers() }
    }
    #endif

    private func updateTimeAndStats() {
        adoptGapless()
        guard hasSelectedContext, let context else { return }
        currentTime = Double(context.transport.position) / context.sampleRate
        recordPlayIfNeeded(context)
    }

    private func recordPlayIfNeeded(_ context: PlaybackContext) {
        let played = context.transport.playedFrames.load(ordering: .relaxed)
        if let candidate = gaplessCandidate, context.transport.hasCrossedBoundary(candidate.token) {
            adoptGapless()
            return
        }
        if hasSelectedContext, !countedPlay, let song = currentSong, song.duration > 0,
           Double(played) / context.sampleRate >= min(30, song.duration * 0.5) {
            countedPlay = true
            onTrackPlayed?(song)
        }
    }
    private func refreshPlaybackUI() {
        #if DEBUG
        let interval = PlaybackUITrace.signposter.beginInterval("Playback UI tick")
        defer { PlaybackUITrace.signposter.endInterval("Playback UI tick", interval) }
        #endif
        adoptGapless()
        if hasSelectedContext, let context {
            currentTime = Double(context.transport.position) / context.sampleRate
            logRenderDiagnostics(context)
        }
        servicePlayback()
        #if os(iOS)
        publishSignalPath()
        #endif
    }

    private func servicePlayback() {
        adoptGapless()
        guard let context else { return }
        context.drainRenderEvents()
        recordPlayIfNeeded(context)
        if Date().timeIntervalSince(lastPersist) >= 10 { persistSession() }
    }

    private func logRenderDiagnostics(_ context: PlaybackContext) {
        context.drainRenderEvents()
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
        #if os(iOS) && DEBUG
        guard !AudioABTest.waveform.disabled else { return }
        #endif
        let request = WaveformRequest(song)
        guard currentAmplitude.isEmpty, pendingWaveforms.insert(request).inserted else { return }
        waveformQueue.async { [weak self] in
            #if os(iOS)
            let data = AmplitudeEngine.compute(for: song.url, rms: true)
            #else
            let data = AmplitudeEngine.compute(for: song.url)
            #endif
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingWaveforms.remove(request)
                self.onAmplitudeComputed?(song, data)
                if let current = self.currentSong, WaveformRequest(current) == request { self.currentAmplitude = data }
            }
        }
    }

    private func requestArtwork(for song: Song) {
        artworkTask?.cancel()
        currentArtwork = song.cachedArtwork()
        guard song.hasArtwork, currentArtwork == nil else { return }
        artworkTask = Task { [weak self] in
            let artwork = await Task.detached(priority: .userInitiated) { song.loadArtwork() }.value
            guard !Task.isCancelled, let self, self.currentSong?.id == song.id else { return }
            self.currentArtwork = artwork
            if let artwork { NowPlayingManager.shared.setArtwork(artwork) }
        }
    }

    private func isAvailable(_ song: Song) -> Bool {
        if let resolveSong { return resolveSong(song.id)?.isAvailable == true }
        return song.isAvailable
    }

    func sourceWillDisconnect(_ sources: Set<String>) {
        invalidateGapless()
        if var song = currentSong, sources.contains(song.sourceID) {
            stop(clearSong: false)
            decoderQueue.sync {}
            readerQueue.sync {}
            song.isAvailable = false
            currentSong = song
        }
        waveformQueue.sync {}
    }

    func refreshCurrentSong() {
        if let currentSong, let song = resolveSong?(currentSong.id) {
            self.currentSong = song
            if song.hasArtwork != currentSong.hasArtwork || song.modified != currentSong.modified {
                requestArtwork(for: song)
                if let currentArtwork { NowPlayingManager.shared.setArtwork(currentArtwork) }
            }
        }
    }

    private func publishReplayGain() {
        guard hasSelectedContext, let context = context, let song = currentSong else { return }
        context.transport.gain.store(replayGain(for: song).bitPattern, ordering: .relaxed)
        publishSignalPath()
    }

    private func replayGain(for song: Song) -> Float {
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
        return Float(gain)
    }

    private func publishSignalPath() {
        #if os(iOS) && DEBUG
        if AudioABTest.signalPathQueries.disabled {
            if signalPath != nil { signalPath = nil }
            return
        }
        #endif
        guard let song = currentSong else {
            if signalPath != nil { signalPath = nil }
            return
        }
        var alterations: [String] = []
        if let selection = headphoneEQSelection, selection.altersSignal, !eqEngine.bypassed {
            alterations.append("EQ: \(selection.label)")
            alterations.append(String(format: "Headphone trim %+.1f dB", selection.trimDB))
        } else if !eqEngine.bypassed && headphoneEQSelection == nil &&
                    (eqEngine.effectivePreampDB != 0 || eqEngine.bandGains.contains { $0 != 0 }) {
            alterations.append("EQ")
        }
        if hasSelectedContext, let transport = context?.transport {
            if transport.gain.load(ordering: .relaxed) != Float(1).bitPattern { alterations.append("ReplayGain") }
            if transport.fading { alterations.append("Fade") }
        }
        let name: String, route: String, rate: Double?, exclusive: Bool
        #if os(macOS)
        let device = output.device
        name = device?.name ?? "No output"
        route = device?.supportsHog == false ? "Shared output" :
            device?.physical == true ? "Physical device" : "Virtual, aggregate, or unverified device"
        rate = hasSelectedContext ? output.actualRate : nil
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
        rate = hasSelectedContext ? info.rate : nil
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
        path.headphoneTrimDB = eqEngine.bypassed ? nil : headphoneEQSelection?.trimDB
        if signalPath != path { signalPath = path }
    }

    func setEQBypass(_ bypass: Bool) { requireMain(); eqEngine.setBypass(bypass); eqRevision &+= 1; publishSignalPath() }
    func applyEQEditor(bands: [EQEditorBand], preamp: Double, automaticHeadroom: Bool, presetID: UUID? = nil) {
        requireMain()
        eqEngine.applyEditor(bands: bands, preamp: preamp, automaticHeadroom: automaticHeadroom, presetID: presetID)
        currentEQPresetID = eqEngine.selectedPresetID
        eqRevision &+= 1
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
        requireMain(); invalidateGapless(); cancelSleepTimer(); sleepAtEndOfTrack = true; scheduleEndOfTrackFade()
    }
    func cancelSleepTimer() {
        requireMain(); sleepWork?.cancel(); sleepWork = nil; sleepTimerEndDate = nil; sleepAtEndOfTrack = false; resetFade()
    }
    private func beginFade() {
        guard isPlaying, let context = context else { cancelSleepTimer(); return }
        context.requestFade(frames: Int64(context.sampleRate * 5))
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
            if context.transport.fadeFinished { self.pause(source: .sleepTimer); self.cancelSleepTimer() }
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
        context.requestFade(frames: 0)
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
    func migrateQueue(using library: MusicLibrary) {
        guard (queue + originalQueue).contains(where: { song in
            let id = library.migratedSongID(song.id)
            return id != song.id || library.isUnlinkedSongID(id)
        }) else { return }
        invalidateGapless()
        let selected = currentIndex.flatMap { queueTokens.indices.contains($0) ? queueTokens[$0] : nil }
        func migrate(_ songs: [Song], tokens: [UUID]) -> [(Song, UUID)] {
            zip(songs, tokens).compactMap { song, token in
                let id = library.migratedSongID(song.id)
                guard !library.isUnlinkedSongID(id) else { return nil }
                return (library.song(withID: id) ?? song, token)
            }
        }
        let updated = migrate(queue, tokens: queueTokens)
        let original = migrate(originalQueue, tokens: originalTokens)
        if let selected, !updated.contains(where: { $0.1 == selected }) { stop() }
        queue = updated.map(\.0)
        queueTokens = updated.map(\.1)
        originalQueue = original.map(\.0)
        originalTokens = original.map(\.1)
        currentIndex = selected.flatMap { queueTokens.firstIndex(of: $0) }
        NowPlayingManager.shared.updateQueue(index: currentIndex ?? 0, count: queue.count)
        offerGapless()
    }

    func migrateSavedSession(using library: MusicLibrary) {
        guard let data = UserDefaults.standard.data(forKey: "PlaybackSession.v1"),
              let session = try? JSONDecoder().decode(SavedSession.self, from: data) else { return }
        func migrate(_ entry: SavedEntry) -> SavedEntry? {
            let id = library.migratedSongID(entry.songID)
            return library.isUnlinkedSongID(id) ? nil : SavedEntry(songID: id, token: entry.token)
        }
        let selected = session.queue.indices.contains(session.currentIndex) ? session.queue[session.currentIndex].token : nil
        let entries = session.queue.compactMap(migrate)
        guard !entries.isEmpty else {
            UserDefaults.standard.removeObject(forKey: "PlaybackSession.v1")
            return
        }
        let index = selected.flatMap { token in entries.firstIndex { $0.token == token } }
        let updated = SavedSession(queue: entries, originalQueue: session.originalQueue.compactMap(migrate),
            currentIndex: index ?? 0, position: index == nil ? 0 : session.position, shuffle: session.shuffle, repeatMode: session.repeatMode)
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

#if DEBUG
enum PlaybackUITrace {
    static let signposter = OSSignposter(subsystem: "sam.flac-player", category: "Playback UI")
}
#endif
