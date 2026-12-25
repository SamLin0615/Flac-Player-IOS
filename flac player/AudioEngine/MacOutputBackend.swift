#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import Synchronization
import os

struct MacOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let physical: Bool
    let builtIn: Bool
    let wireless: Bool
    let airPlay: Bool
    let routeKind: OutputPolicy.RouteKind
    let transport: OutputPolicy.Transport

    var route: OutputPolicy.RouteDevice {
        .init(uid: uid, id: id, kind: routeKind, transport: transport)
    }

    var supportsHog: Bool { route.allowsHog(enabled: true) }
}

@MainActor
final class MacOutputBackend: OutputBackend {
    private(set) var devices: [MacOutputDevice] = []
    private(set) var device: MacOutputDevice?
    var manualUID: String? { router.manualUID }
    var isUsingBuiltInJack: Bool { router.target?.jackConnected == true || device?.routeKind == .builtInHeadphones }
    private(set) var exclusive = false
    private(set) var exclusiveEnabled = UserDefaults.standard.object(forKey: "MacExclusiveOutput") as? Bool ?? true
    private(set) var releaseWhenPaused = UserDefaults.standard.object(forKey: "MacReleasePausedDevice") as? Bool ?? true
    private(set) var muteOtherOutputs = UserDefaults.standard.object(forKey: "MacMuteOtherOutputs") as? Bool ?? true
    var onChange: ((Bool, Bool) -> Void)?
    var onTopologyChange: (() -> Void)?
    var isPlaybackRequested: (() -> Bool)?
    var isPreparingPlayback: (() -> Bool)?
    var willRebind: ((Bool) -> Void)?
    var onHogChange: ((Bool) -> Void)?
    private var hoggedDevice: MacOutputDevice?
    private var configuredRate: (device: AudioDeviceID, source: Double, depth: Int, nominal: Double?)?
    private var systemListeners: [HALListener] = []
    private var deviceListeners: [HALListener] = []
    private var jackListeners: [AudioDeviceID: HALListener] = [:]
    private let configurationQueue = DispatchQueue(label: "flac.hal.configure", qos: .userInitiated)
    nonisolated private let routeGeneration = Atomic<UInt64>(0)
    var generation: UInt64 { routeGeneration.load(ordering: .acquiring) }
    private var restartPreparation = false
    private var refreshTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var pendingDiscovery: Set<AudioDeviceID> = []
    private var pendingTriggers: Set<String> = []
    private let muter = OtherOutputsMuter()
    private var muteState = OutputPolicy.MuteState()
    private struct UnitTrace {
        let device: MacOutputDevice
        let generation: UInt64
        var binding: OSStatus?
        var format: OSStatus?
        var initialize: OSStatus?
    }
    private var unitOrigins: [AudioComponentInstance: UnitTrace] = [:]
    private let logger = Logger(subsystem: "sam.flac-player", category: "CoreAudio")
    private var router = OutputPolicy.Router(manualUID: UserDefaults.standard.string(forKey: "MacOutputDeviceUID"))
    var onRouteLost: (() -> Void)?

    func startMonitoring() {
        guard systemListeners.isEmpty else { return }
        muter.restoreAtLaunch(generation: generation)
        if let listener = HALListener(id: HAL.system, address: HAL.address(kAudioHardwarePropertyDevices), changed: { [weak self] in
            self?.scheduleRouting("device list")
        }) { systemListeners.append(listener) }
        evaluate(.evaluate, trigger: "launch")
    }

    func stopMonitoring() {
        refreshTask?.cancel()
        discoveryTask?.cancel()
        pendingDiscovery.removeAll()
        deviceListeners.removeAll()
        jackListeners.removeAll()
        systemListeners.removeAll()
        releaseHog(restoringMutes: false)
        muter.restore(HAL.outputDevices(), generation: generation)
    }

    func select(_ uid: String?) {
        UserDefaults.standard.set(uid, forKey: "MacOutputDeviceUID")
        evaluate(.pick(uid), trigger: "picker")
    }

    func setExclusiveEnabled(_ enabled: Bool) {
        exclusiveEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "MacExclusiveOutput")
        evaluate(.exclusiveChanged(enabled), trigger: "exclusive toggle")
    }

    func setReleaseWhenPaused(_ release: Bool) {
        releaseWhenPaused = release
        UserDefaults.standard.set(release, forKey: "MacReleasePausedDevice")
    }

    func setMuteOtherOutputs(_ enabled: Bool) {
        muteOtherOutputs = enabled
        UserDefaults.standard.set(enabled, forKey: "MacMuteOtherOutputs")
        if !enabled && muteState.waitingForStart {
            muter.restore(HAL.outputDevices(), generation: generation)
            muteState = OutputPolicy.MuteState()
            muteState.deferReconciliation()
        } else {
            updateOtherMutes()
        }
    }

    func restoreAllOutputs() {
        releaseHog(restoringMutes: false)
        muter.restore(HAL.outputDevices(), generation: generation)
        muteState = OutputPolicy.MuteState()
        router.invalidateBinding()
        evaluate(.resetFailures, trigger: "Restore All Outputs", notifyChange: false)
    }

    private func updateOtherMutes() {
        guard !muteState.waitingForStart else { return }
        let outputs = HAL.outputDevices()
        func identity(_ output: MacOutputDevice) -> OutputPolicy.MuteState.Output {
            .init(uid: output.uid, id: output.id)
        }
        let activeUID = muteOtherOutputs && exclusive && device?.supportsHog == true &&
            device?.id == hoggedDevice?.id ? device?.uid : nil
        let changes = muteState.reconcile(Set(outputs.map(identity)), hoggedUID: activeUID)
        if !changes.restore.isEmpty {
            muter.restore(outputs.filter { changes.restore.contains(identity($0)) }, generation: generation)
        }
        if !changes.mute.isEmpty {
            muter.mute(outputs.filter { changes.mute.contains(identity($0)) }, generation: generation)
        }
    }

    private func snapshot() -> [String: Bool] {
        let ids = Set(HAL.deviceIDs())
        devices = HAL.outputDevices()
        let jacks = Dictionary(uniqueKeysWithValues: devices.filter(\.builtIn).compactMap { device in
            HAL.jackConnected(device.id).map { (device.uid, $0) }
        })
        let previousGeneration = router.topologyGeneration
        _ = router.receive(.snapshot(devices.map(\.route), jacks: jacks, deviceIDs: ids))
        if router.topologyGeneration != previousGeneration {
            _ = routeGeneration.wrappingAdd(1, ordering: .releasing)
            onTopologyChange?()
            restartPreparation = restartPreparation || isPreparingPlayback?() == true
        }
        if let active = router.target, !router.isAvailable(active) { onRouteLost?() }
        watchJacks()
        return jacks
    }

    private func scheduleRouting(_ trigger: String) {
        let previous = router.deviceIDs
        _ = snapshot()
        let unlisted = router.deviceIDs.subtracting(previous).subtracting(devices.map(\.id))
        if !unlisted.isEmpty { watchNewDevices(unlisted) }
        pendingTriggers.insert(trigger)
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.evaluate(.evaluate, trigger: self.pendingTriggers.sorted().joined(separator: ", "))
        }
    }

    private func watchNewDevices(_ ids: Set<AudioDeviceID>) {
        pendingDiscovery.formUnion(ids)
        discoveryTask?.cancel()
        discoveryTask = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                self.pendingDiscovery.formIntersection(HAL.deviceIDs())
                let pending = self.pendingDiscovery
                guard !pending.isEmpty else { return }
                let ready: [AudioDeviceID] = await withCheckedContinuation { continuation in
                    self.configurationQueue.async {
                        continuation.resume(returning: HAL.outputDevices(restrictingTo: pending).map(\.id))
                    }
                }
                guard !Task.isCancelled else { return }
                if !ready.isEmpty {
                    self.pendingDiscovery.subtract(ready)
                    self.scheduleRouting("new output became available")
                }
                if self.pendingDiscovery.isEmpty { return }
            }
            self?.pendingDiscovery.removeAll()
        }
    }

    func selectFallback(afterFailureOf uid: String) -> MacOutputDevice? {
        let failedGeneration = router.topologyGeneration
        evaluate(.startFailed(uid: uid, generation: failedGeneration), trigger: "output failed", notifyChange: false)
        if device?.uid == uid && router.topologyGeneration == failedGeneration { return nil }
        return device
    }

    var preferredProbe: (target: OutputPolicy.ProbeTarget, device: MacOutputDevice)? {
        guard let target = router.preferredProbe,
              let device = devices.first(where: { $0.route == target.device }) else { return nil }
        return (target, device)
    }

    func acceptProbe(_ target: OutputPolicy.ProbeTarget) {
        evaluate(.probeSucceeded(target), trigger: "preferred output probe succeeded")
    }

    func probe(_ target: OutputPolicy.ProbeTarget, device: MacOutputDevice, channels: UInt32) async throws {
        let expected = generation
        try await waitUntilReady(for: device, generation: expected)
        guard router.preferredProbe == target else { throw CancellationError() }
        guard device.routeKind != .builtInSpeakers || hoggedDevice == nil else {
            throw PlaybackFailure("The built-in speakers cannot be probed while another output is hogged.")
        }
        let unit = try makeUnit(for: device, isProbe: true)
        defer { disposeUnit(unit) }
        let rate = try renderRate(for: 0, unit: unit)
        var format = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels,
            mBitsPerChannel: 32, mReserved: 0)
        try setStreamFormat(&format, on: unit)
        var callback = AURenderCallbackStruct(inputProc: { _, _, _, _, _, data in
            if let data {
                for buffer in UnsafeMutableAudioBufferListPointer(data) {
                    if let bytes = buffer.mData { memset(bytes, 0, Int(buffer.mDataByteSize)) }
                }
            }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                                  "Could not connect the output probe.")
        try initialize(unit)
        try requireCurrentGeneration(expected)
        try PlaybackFailure.check(start(unit), "Could not start the output probe.")
        AudioOutputUnitStop(unit)
    }

    private func evaluate(_ event: OutputPolicy.RouteEvent, trigger: String, notifyChange: Bool = true) {
        refreshTask?.cancel()
        refreshTask = nil
        pendingTriggers.removeAll()
        let jacks = snapshot()
        var next = router
        let actions = next.receive(event)
        #if DEBUG
        let list = devices.map { "\($0.name)/\($0.uid)/\($0.id) (\($0.routeKind))" }.joined(separator: ", ")
        let jackStates = jacks.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        let target = next.target.map { "\($0.device.uid)/\($0.device.id)" } ?? "none"
        Logger(subsystem: "sam.flac-player", category: "Routing").debug("Routing: trigger=\(trigger, privacy: .public) devices=[\(list, privacy: .public)] jacks=[\(jackStates, privacy: .public)] target=\(target, privacy: .public) reason=\(next.reason, privacy: .public)")
        #else
        _ = jacks
        #endif
        let shouldResume = isPlaybackRequested?() == true
        var switched = restartPreparation
        var refreshNeeded = false
        restartPreparation = false
        for action in actions {
            switch action {
            case .bind(let route, let dropOutput):
                if device != nil { willRebind?(dropOutput) }
                _ = routeGeneration.wrappingAdd(1, ordering: .releasing)
                let bound = OutputPolicy.replaceBinding(releaseHog: { releaseHog(restoringMutes: false) }, bind: {
                    device = route.flatMap { HAL.outputDevice(uid: $0.device.uid) }
                })
                if !bound { device = nil }
                muteState.beginSwitch()
                if !bound || !shouldResume || device == nil { muteState.finishTransition() }
                if route != nil && device == nil {
                    next.invalidateBinding()
                    refreshNeeded = bound
                }
                watchDevice()
                switched = true
            case .changeExclusive(let enabled):
                if !enabled { releaseHog() }
                else if !switched && shouldResume { switched = true }
            }
        }
        router = next
        if refreshNeeded { scheduleRouting("device changed during switch") }
        updateOtherMutes()
        if notifyChange { onChange?(switched, shouldResume) }
    }

    private func watchDevice() {
        deviceListeners.removeAll()
        guard let device else { return }
        if let listener = HALListener(id: device.id, address: HAL.address(kAudioDevicePropertyDeviceIsAlive), changed: { [weak self] in
            self?.scheduleRouting("active device availability")
        }) { deviceListeners.append(listener) }
        let addresses = [HAL.address(kAudioDevicePropertyNominalSampleRate)] + HAL.volumeAddresses(device.id) + HAL.muteAddresses(device.id)
        for address in addresses {
            if let listener = HALListener(id: device.id, address: address, changed: { [weak self] in self?.onChange?(false, false) }) {
                deviceListeners.append(listener)
            }
        }
        for stream in HAL.outputStreams(device.id) {
            let address = HAL.address(kAudioStreamPropertyPhysicalFormat)
            if let listener = HALListener(id: stream, address: address, changed: { [weak self] in self?.onChange?(false, false) }) {
                deviceListeners.append(listener)
            }
        }
    }

    private func watchJacks() {
        let ids = Set(devices.filter(\.builtIn).map(\.id))
        jackListeners = jackListeners.filter { ids.contains($0.key) }
        let jack = HAL.address(kAudioDevicePropertyJackIsConnected, scope: kAudioDevicePropertyScopeOutput)
        for id in ids where jackListeners[id] == nil && HAL.has(id, jack) {
            jackListeners[id] = HALListener(id: id, address: jack, changed: { [weak self] in self?.scheduleRouting("built-in jack") })
        }
    }

    func requireCurrentGeneration(_ expected: UInt64) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
        if Set(HAL.deviceIDs()) != router.deviceIDs {
            scheduleRouting("device list changed during playback setup")
            throw CancellationError()
        }
    }

    func waitUntilReady(generation expected: UInt64) async throws {
        guard let device else { throw PlaybackFailure("No Mac audio output is available.") }
        try await waitUntilReady(for: device, generation: expected)
    }

    private func waitUntilReady(for device: MacOutputDevice, generation expected: UInt64) async throws {
        let id = device.id
        let uid = device.uid
        let ids = router.deviceIDs
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            try requireCurrentGeneration(expected)
            let ready: Bool = await withCheckedContinuation { continuation in
                configurationQueue.async { [self] in
                    let current = routeGeneration.load(ordering: .acquiring) == expected && Set(HAL.deviceIDs()) == ids
                    continuation.resume(returning: current && HAL.deviceUID(id) == uid &&
                                        !HAL.outputStreams(id).isEmpty && HAL.nominalRate(id) != nil)
                }
            }
            try requireCurrentGeneration(expected)
            if ready { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        try requireCurrentGeneration(expected)
        throw PlaybackFailure("The selected Mac audio output is not ready.")
    }

    func configure(for sampleRate: Double, bitDepth: Int, activate: Bool) async throws {
        guard let device else { throw PlaybackFailure("No Mac audio output is available.") }
        let id = device.id
        try Task.checkCancellation()
        if let configuredRate, configuredRate.device == id, configuredRate.source == sampleRate, configuredRate.depth == bitDepth,
           configuredRate.nominal == HAL.nominalRate(id) { return }
        let generation = routeGeneration.load(ordering: .acquiring)
        let expectedIDs = router.deviceIDs
        let uid = device.uid
        let configured: (Double?, OSStatus) = await withCheckedContinuation { continuation in
            configurationQueue.async { [self] in
                let isCurrent: @Sendable () -> Bool = { [self] in
                    routeGeneration.load(ordering: .acquiring) == generation && Set(HAL.deviceIDs()) == expectedIDs
                }
                guard isCurrent(), HAL.deviceUID(id) == uid, isCurrent() else {
                    continuation.resume(returning: (nil, kAudioHardwareBadDeviceError))
                    return
                }
                let status = HAL.configureRate(id, source: sampleRate, isCurrent: isCurrent)
                guard status == noErr, isCurrent() else {
                    continuation.resume(returning: (nil, status))
                    return
                }
                let formatStatus = HAL.selectPhysicalFormat(id, bitDepth: bitDepth, isCurrent: isCurrent)
                continuation.resume(returning: (isCurrent() ? HAL.nominalRate(id) : nil, formatStatus))
            }
        }
        try requireCurrentGeneration(generation)
        guard self.device?.id == id else { throw CancellationError() }
        try PlaybackFailure.check(configured.1, "Could not configure the selected Mac output.")
        guard let nominal = configured.0 else { throw PlaybackFailure("Could not read the selected Mac output's sample rate.") }
        configuredRate = (id, sampleRate, bitDepth, nominal)
    }

    func activate(for sampleRate: Double) async throws {
        try Task.checkCancellation()
        guard let device, HAL.deviceUID(device.id) == device.uid else {
            throw PlaybackFailure("The selected Mac audio output is disconnected.")
        }
        muteState.deferReconciliation()
        let canHog = device.route.allowsHog(enabled: exclusiveEnabled)
        if !canHog || (hoggedDevice != nil && hoggedDevice?.id != device.id) {
            guard releaseHog(restoringMutes: false) else {
                throw PlaybackFailure("Could not release the previous exclusive output.")
            }
        }
        guard canHog else { return }
        let address = HAL.address(kAudioDevicePropertyHogMode)
        let pid = getpid()
        let prior = HAL.get(device.id, address, initial: pid_t(-1))
        let attemptingHog = prior == -1
        let owner = attemptingHog ? writeHog(pid, device: device, prior: prior) : prior
        exclusive = owner == pid
        let unconfirmed = owner == nil && (attemptingHog || hoggedDevice?.id == device.id)
        hoggedDevice = exclusive || unconfirmed ? device : nil
        onHogChange?(exclusive)
    }

    func pause() {
        if releaseWhenPaused || muteState.waitingForStart { releaseHog() }
    }

    func deactivate() { releaseHog() }

    func prepareStartRetry() throws {
        muteState.deferReconciliation()
        guard releaseHog(restoringMutes: false) else {
            throw PlaybackFailure("Could not release the previous exclusive output.")
        }
    }

    func playbackStarted() {
        muteState.finishTransition()
        updateOtherMutes()
    }

    private func writeHog(_ owner: pid_t, device: MacOutputDevice, prior: pid_t?) -> pid_t? {
        let address = HAL.address(kAudioDevicePropertyHogMode)
        let status = HAL.set(device.id, address, value: owner, onDevice: device.id)
        let readback = HAL.get(device.id, address, initial: pid_t(-1))
        let action = owner == -1 ? "release" : "take"
        logger.notice("Hog \(action, privacy: .public): \(device.name, privacy: .public) ID \(device.id), prior PID \(Self.pidText(prior), privacy: .public), OSStatus \(status), readback PID \(Self.pidText(readback), privacy: .public)")
        return readback
    }

    private static func pidText(_ pid: pid_t?) -> String { pid.map { String($0) } ?? "unavailable" }

    @discardableResult
    private func releaseHog(restoringMutes: Bool = true) -> Bool {
        let hadHog = hoggedDevice != nil
        if let device = hoggedDevice, HAL.isPresent(device.id) {
            let address = HAL.address(kAudioDevicePropertyHogMode)
            guard let currentUID = HAL.deviceUID(device.id) else {
                logger.error("Could not verify device identity for hog release: \(device.name, privacy: .public) ID \(device.id)")
                return false
            }
            if currentUID == device.uid {
                var owner = HAL.get(device.id, address, initial: pid_t(-1))
                for attempt in 1...2 {
                    guard HAL.deviceUID(device.id) == device.uid, owner == nil || owner == getpid() else { break }
                    owner = writeHog(-1, device: device, prior: owner)
                    guard HAL.isPresent(device.id), owner == nil || owner == getpid() else { break }
                    logger.error("Could not confirm hog release for \(device.name, privacy: .public) ID \(device.id), attempt \(attempt), readback PID \(Self.pidText(owner), privacy: .public)")
                }
                guard !HAL.isPresent(device.id) || (owner != nil && owner != getpid()) else { return false }
            } else {
                logger.notice("Hog release skipped for replaced \(device.name, privacy: .public) ID \(device.id)")
            }
        } else if let device = hoggedDevice {
            logger.notice("Hog release skipped for unavailable \(device.name, privacy: .public) ID \(device.id)")
        }
        hoggedDevice = nil
        exclusive = false
        configuredRate = nil
        if hadHog { onHogChange?(false) }
        if restoringMutes {
            muteState.finishTransition()
            updateOtherMutes()
        }
        return true
    }

    var actualRate: Double? {
        guard let device else { return nil }
        return HAL.nominalRate(device.id)
    }

    var physicalBitDepth: Int? {
        guard let device else { return nil }
        return HAL.physicalBitDepth(device.id)
    }

    var hardwareVolume: Double? {
        guard let device else { return nil }
        let levels = HAL.volumeAddresses(device.id).compactMap { HAL.get(device.id, $0, initial: Float32(0)) }
        guard !levels.isEmpty else { return nil }
        return Double(levels.reduce(0, +)) / Double(levels.count)
    }

    var volumeIsAltered: Bool {
        guard let device else { return false }
        let levels = HAL.volumeAddresses(device.id)
        return levels.contains { (HAL.get(device.id, $0, initial: Float32(1)) ?? 1) != 1 } ||
            ([kAudioObjectPropertyElementMain] + levels.map(\.mElement)).contains {
                HAL.get(device.id, HAL.address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: $0),
                        initial: UInt32(0)) == 1
            }
    }

    var hardwareMute: Bool? {
        guard let device else { return nil }
        let states = HAL.muteAddresses(device.id).compactMap { HAL.get(device.id, $0, initial: UInt32(0)) }
        guard !states.isEmpty else { return nil }
        return states.allSatisfy { $0 != 0 }
    }

    func setHardwareMute(_ muted: Bool) {
        guard let device, HAL.isPresent(device.id) else { return }
        let desired = UInt32(muted ? 1 : 0)
        for address in HAL.muteAddresses(device.id) {
            guard let current = HAL.get(device.id, address, initial: UInt32(0)), current != desired else { continue }
            HAL.log(HAL.setMute(device, address, from: current, to: desired, generation: generation), "Could not set hardware mute")
        }
        onChange?(false, false)
    }

    func setHardwareVolume(_ volume: Double) {
        guard let device, HAL.isPresent(device.id) else { return }
        for address in HAL.volumeAddresses(device.id) {
            HAL.log(HAL.set(device.id, address, value: Float32(OutputPolicy.boundedHardwareVolume(volume)), onDevice: device.id),
                    "Could not set hardware volume")
        }
        onChange?(false, false)
    }

    func makeUnit() throws -> AudioComponentInstance {
        guard let device else { throw PlaybackFailure("No Mac audio output is available.") }
        return try makeUnit(for: device)
    }

    private func makeUnit(for device: MacOutputDevice, isProbe: Bool = false) throws -> AudioComponentInstance {
        guard let current = HAL.outputDevice(uid: device.uid), current.id == device.id else {
            scheduleRouting("device changed before binding")
            throw CancellationError()
        }
        if !isProbe {
            let identity = OutputPolicy.MuteState.Output(uid: current.uid, id: current.id)
            let muter = self.muter
            let generation = self.generation
            guard muteState.prepareTarget(identity, restore: { muter.restore(uid: current.uid, generation: generation) }) else {
                throw PlaybackFailure("Could not restore the selected Mac output's mute setting.")
            }
        }
        let unit = try instantiateOutputUnit(subtype: kAudioUnitSubType_HALOutput)
        unitOrigins[unit] = UnitTrace(device: current, generation: generation)
        logger.notice("AUHAL created: device ID \(current.id), generation \(self.generation)")
        var disabled: UInt32 = 0
        do {
            try enableOutputIO(on: unit)
            try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                          &disabled, UInt32(MemoryLayout<UInt32>.size)),
                                      "Could not configure the Mac audio output.")
            try bind(unit, device: current)
        } catch {
            disposeUnit(unit)
            throw error
        }
        return unit
    }

    func disposeUnit(_ unit: AudioComponentInstance) {
        let origin = unitOrigins.removeValue(forKey: unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        logger.notice("AUHAL disposed: device ID \(origin?.device.id ?? 0), generation \(origin?.generation ?? self.generation)")
    }

    private func bind(_ unit: AudioComponentInstance, device: MacOutputDevice) throws {
        for attempt in 0...1 {
            guard let current = HAL.outputDevice(uid: device.uid), current.id == device.id else {
                scheduleRouting("device ID changed during binding")
                throw CancellationError()
            }
            var expected = device.id
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &expected, size)
            unitOrigins[unit]?.binding = status
            if status != noErr { logStartDiagnostics(unit) }
            try PlaybackFailure.check(status, "Could not connect to the selected Mac audio output.")
            var actual = AudioDeviceID(kAudioObjectUnknown)
            try PlaybackFailure.check(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                          &actual, &size), "Could not verify the selected Mac audio output.")
            if actual == expected { return }
            Logger(subsystem: "sam.flac-player", category: "Routing")
                .warning("AUHAL bind mismatch for \(device.uid, privacy: .public): expected \(expected), got \(actual); retrying: \(attempt == 0)")
        }
        throw PlaybackFailure("Could not verify the selected Mac audio output.")
    }

    func setStreamFormat(_ format: inout AudioStreamBasicDescription, on unit: AudioComponentInstance) throws {
        let status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                          &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        unitOrigins[unit]?.format = status
        if status != noErr { logStartDiagnostics(unit) }
        try PlaybackFailure.check(status, "Could not set the audio output format.")
    }

    func initialize(_ unit: AudioComponentInstance) throws {
        let status = AudioUnitInitialize(unit)
        unitOrigins[unit]?.initialize = status
        if status != noErr { logStartDiagnostics(unit) }
        try PlaybackFailure.check(status, "Could not initialize the audio output.")
    }

    func start(_ unit: AudioComponentInstance) -> OSStatus {
        if let target = unitOrigins[unit]?.device, target.builtIn {
            let outputs = HAL.outputDevices()
            for kind: OutputPolicy.RouteKind in [.builtInSpeakers, .builtInHeadphones] {
                let builtIns = outputs.filter { $0.routeKind == kind }
                if builtIns.isEmpty {
                    logger.notice("Before AUHAL start on ID \(target.id): \(String(describing: kind), privacy: .public) unavailable")
                }
                for device in builtIns {
                    let running = HAL.get(device.id, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere), initial: UInt32(0))
                    let owner = HAL.get(device.id, HAL.address(kAudioDevicePropertyHogMode), initial: pid_t(-1))
                    logger.notice("Before AUHAL start on ID \(target.id): \(device.name, privacy: .public) ID \(device.id), runningSomewhere \(running.map { String($0) } ?? "unavailable", privacy: .public), hog PID \(Self.pidText(owner), privacy: .public)")
                }
            }
        }
        let status = AudioOutputUnitStart(unit)
        if status != noErr { logStartDiagnostics(unit, startStatus: status) }
        return status
    }

    private func logStartDiagnostics(_ unit: AudioComponentInstance, startStatus: OSStatus? = nil) {
        guard let trace = unitOrigins[unit] else { return }
        let device = trace.device
        let present = HAL.deviceUID(device.id) == device.uid
        let running = present ? HAL.get(device.id, HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere), initial: UInt32(0)) : nil
        let hog = present ? HAL.get(device.id, HAL.address(kAudioDevicePropertyHogMode), initial: pid_t(-1)) : nil
        let ownership = hog.map { $0 == getpid() ? "ours" : $0 == -1 ? "unowned" : "other process" } ?? "unavailable"
        func statusText(_ status: OSStatus?) -> String { status.map { String($0) } ?? "not attempted" }
        logger.notice("AUHAL start diagnostics: \(device.name, privacy: .public) UID \(device.uid, privacy: .public), ID \(device.id), generation \(trace.generation); readiness passed: alive=1, output streams present, nominal rate readable; runningSomewhere=\(running.map { String($0) } ?? "unavailable", privacy: .public), hogPID=\(hog.map { String($0) } ?? "unavailable", privacy: .public) (\(ownership, privacy: .public)); set CurrentDevice=\(statusText(trace.binding), privacy: .public), set stream format=\(statusText(trace.format), privacy: .public), AudioUnitInitialize=\(statusText(trace.initialize), privacy: .public), AudioOutputUnitStart=\(statusText(startStatus), privacy: .public)")
    }

    func renderRate(for fileRate: Double, unit: AudioComponentInstance) throws -> Double {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try PlaybackFailure.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, &size),
                                  "Could not read the audio output format.")
        guard format.mSampleRate.isFinite, format.mSampleRate > 0 else {
            throw PlaybackFailure("The audio output reported an invalid sample rate.")
        }
        return format.mSampleRate
    }
}

@MainActor
private final class HALListener {
    let id: AudioObjectID
    var address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock
    private var installed = false

    init?(id: AudioObjectID, address: AudioObjectPropertyAddress, changed: @escaping @MainActor () -> Void) {
        self.id = id
        self.address = address
        block = { _, _ in
            DispatchQueue.main.async { changed() }
        }
        let status = HAL.addListener(id, &self.address, queue: .main, block: block)
        guard status == noErr else {
            HAL.log(status, "Could not monitor a Core Audio property")
            return nil
        }
        installed = true
    }

    isolated deinit {
        if installed { HAL.removeListener(id, &address, queue: .main, block: block) }
    }
}

@MainActor
private final class OtherOutputsMuter {
    private let defaults = UserDefaults.standard
    private let key = "MacOtherOutputMuteJournal.v1"
    private var ledger = OutputMuteLedger()

    func restoreAtLaunch(generation: UInt64) {
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(OutputMuteLedger.self, from: data) {
            ledger = saved
        }
        restore(HAL.outputDevices(), generation: generation)
    }

    func mute(_ devices: [MacOutputDevice], generation: UInt64) {
        for device in devices where HAL.isPresent(device.id) {
            for address in HAL.muteAddresses(device.id) {
                guard let prior = HAL.get(device.id, address, initial: UInt32(0)), prior == 0 else { continue }
                let control = OutputMuteLedger.Control(uid: device.uid, scope: address.mScope,
                                                       element: address.mElement, priorValue: prior)
                ledger.record(control)
                persist()
                let status = HAL.setMute(device, address, from: prior, to: 1, generation: generation)
                if status != noErr {
                    HAL.log(status, "Could not mute another output")
                    ledger.remove(control)
                    persist()
                }
            }
        }
    }

    func restore(_ devices: [MacOutputDevice], generation: UInt64) {
        for output in devices { restore(uid: output.uid, generation: generation) }
    }

    @discardableResult
    func restore(uid: String, generation: UInt64) -> Bool {
        guard !ledger.controls(for: uid).isEmpty else { return true }
        guard let device = HAL.outputDevice(uid: uid) else { return false }
        func address(_ control: OutputMuteLedger.Control) -> AudioObjectPropertyAddress {
            HAL.address(kAudioDevicePropertyMute, scope: control.scope, element: control.element)
        }
        let restored = ledger.restore(uid: uid, read: { control in
            HAL.get(device.id, address(control), initial: UInt32(0))
        }, write: { control, observed in
            let status = HAL.setMute(device, address(control), from: observed, to: control.priorValue, generation: generation)
            HAL.log(status, "Could not restore another output's mute")
            return status == noErr
        })
        if !restored.isEmpty { persist() }
        return ledger.controls(for: uid).isEmpty
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(ledger) {
            defaults.set(data, forKey: key)
            defaults.synchronize()
        }
    }
}

private enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    private struct Availability {
        var alive: Set<AudioDeviceID> = []
        var dead: Set<AudioDeviceID> = []
    }
    private static let availability = Mutex(Availability())

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func get<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T,
                       onDevice device: AudioDeviceID? = nil) -> T? {
        guard canAccess(device ?? id) else { return nil }
        return read(id, address, initial: initial)
    }

    private static func read<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    static func set<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, value: T, onDevice device: AudioDeviceID) -> OSStatus {
        guard canAccess(device) else { return kAudioHardwareBadDeviceError }
        var address = address
        var value = value
        return withUnsafePointer(to: &value) { AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
    }

    static func setMute(_ device: MacOutputDevice, _ address: AudioObjectPropertyAddress,
                        from prior: UInt32, to new: UInt32, generation: UInt64) -> OSStatus {
        let status = set(device.id, address, value: new, onDevice: device.id)
        Logger(subsystem: "sam.flac-player", category: "CoreAudio")
            .notice("Hardware mute: UID \(device.uid, privacy: .public), ID \(device.id), element \(address.mElement), \(prior) -> \(new), generation \(generation), OSStatus \(status)")
        return status
    }

    static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        guard canAccess(id) else { return false }
        var address = address
        return AudioObjectHasProperty(id, &address)
    }

    static func jackConnected(_ id: AudioDeviceID) -> Bool? {
        get(id, address(kAudioDevicePropertyJackIsConnected, scope: kAudioDevicePropertyScopeOutput), initial: UInt32(0)).map { $0 != 0 }
    }

    static func addListener(_ id: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
                            queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) -> OSStatus {
        guard canAccess(id) else { return kAudioHardwareBadDeviceError }
        return AudioObjectAddPropertyListenerBlock(id, &address, queue, block)
    }

    static func removeListener(_ id: AudioObjectID, _ address: inout AudioObjectPropertyAddress,
                               queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        guard canAccess(id) else { return }
        AudioObjectRemovePropertyListenerBlock(id, &address, queue, block)
    }

    static func array<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T,
                         onDevice device: AudioDeviceID? = nil) -> [T] {
        let owner = device ?? id
        guard canAccess(owner) else { return [] }
        var address = address
        var size: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, Int(size) >= stride else { return [] }
        guard canAccess(owner) else { return [] }
        var values = [T](repeating: initial, count: Int(size) / stride)
        let status = values.withUnsafeMutableBufferPointer { data in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, data.baseAddress!)
        }
        return status == noErr ? Array(values.prefix(Int(size) / stride)) : []
    }

    static func log(_ status: OSStatus, _ operation: String) {
        guard status != noErr else { return }
        Logger(subsystem: "sam.flac-player", category: "CoreAudio")
            .warning("\(operation, privacy: .public): \(NSOSStatusErrorDomain, privacy: .public) code \(status, privacy: .public)")
    }

    static func isPresent(_ id: AudioDeviceID) -> Bool {
        guard deviceIDs().contains(id), !availability.withLock({ $0.dead.contains(id) }) else { return false }
        let alive = read(id, address(kAudioDevicePropertyDeviceIsAlive), initial: UInt32(0))
        return availability.withLock {
            guard !$0.dead.contains(id) else { return false }
            if alive == 1 { $0.alive.insert(id); return true }
            if $0.alive.remove(id) != nil { $0.dead.insert(id) }
            return false
        }
    }

    private static func canAccess(_ id: AudioObjectID) -> Bool { id == system || isPresent(id) }

    static func deviceIDs() -> [AudioDeviceID] {
        let ids = array(system, address(kAudioHardwarePropertyDevices), initial: AudioDeviceID(kAudioObjectUnknown))
        availability.withLock {
            $0.alive.formIntersection(ids)
            $0.dead.formIntersection(ids)
        }
        return ids
    }

    static func nominalRate(_ id: AudioDeviceID) -> Double? {
        guard let rate = get(id, address(kAudioDevicePropertyNominalSampleRate), initial: 0.0), rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    static func outputDevices(restrictingTo candidateIDs: Set<AudioDeviceID>? = nil) -> [MacOutputDevice] {
        deviceIDs().compactMap { id in
            guard candidateIDs?.contains(id) != false, isPresent(id),
                  let uid = deviceUID(id),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let transport = get(id, address(kAudioDevicePropertyTransportType), initial: UInt32(0)) ?? 0
            let transportKind: OutputPolicy.Transport
            switch transport {
            case kAudioDeviceTransportTypeUSB: transportKind = .usb
            case kAudioDeviceTransportTypeThunderbolt: transportKind = .thunderbolt
            case kAudioDeviceTransportTypeFireWire: transportKind = .fireWire
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: transportKind = .bluetooth
            case kAudioDeviceTransportTypeBuiltIn: transportKind = .builtIn
            default: transportKind = .other
            }
            let physical = transport != 0 && transport != kAudioDeviceTransportTypeVirtual && transport != kAudioDeviceTransportTypeAggregate
            let builtIn = transport == kAudioDeviceTransportTypeBuiltIn ||
                uid == "BuiltInHeadphoneOutputDevice" || uid == "BuiltInSpeakerDevice"
            let streams = outputStreams(id)
            guard !streams.isEmpty || uid == "BuiltInHeadphoneOutputDevice" else { return nil }
            let terminals = streams.compactMap {
                get($0, address(kAudioStreamPropertyTerminalType), initial: UInt32(0), onDevice: id)
            }
            let wireless = transportKind == .bluetooth
            let airPlay = transport == kAudioDeviceTransportTypeAirPlay
            let routeKind: OutputPolicy.RouteKind
            let label = "\(uid) \(name)".lowercased()
            if transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI ||
                terminals.contains(kAudioStreamTerminalTypeDisplayPort) || terminals.contains(kAudioStreamTerminalTypeHDMI) ||
                ["display", "hdmi", "monitor"].contains(where: { label.contains($0) }) {
                routeKind = .display
            } else if airPlay {
                routeKind = .airPlay
            } else if builtIn && (uid == "BuiltInHeadphoneOutputDevice" || terminals.contains(kAudioStreamTerminalTypeHeadphones)) {
                routeKind = .builtInHeadphones
            } else if builtIn && (uid == "BuiltInSpeakerDevice" || terminals.contains(kAudioStreamTerminalTypeSpeaker)) {
                routeKind = .builtInSpeakers
            } else if wireless || transportKind.isWiredExternal {
                routeKind = .external
            } else {
                routeKind = .manualOnly
            }
            return MacOutputDevice(id: id, uid: uid, name: name,
                                   physical: physical, builtIn: builtIn, wireless: wireless, airPlay: airPlay,
                                   routeKind: routeKind, transport: transportKind)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func outputDevice(uid: String) -> MacOutputDevice? {
        outputDevices().first { $0.uid == uid }
    }

    static func deviceUID(_ id: AudioDeviceID) -> String? {
        string(id, kAudioDevicePropertyDeviceUID)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        guard let result = get(id, address(selector), initial: nil as Unmanaged<CFString>?), let value = result else { return nil }
        return value.takeRetainedValue() as String
    }

    static func configureRate(_ id: AudioDeviceID, source: Double, isCurrent: @escaping @Sendable () -> Bool) -> OSStatus {
        guard isCurrent(), isPresent(id) else { return kAudioHardwareBadDeviceError }
        let available = array(id, address(kAudioDevicePropertyAvailableNominalSampleRates), initial: AudioValueRange()).compactMap { range in
            range.mMinimum <= range.mMaximum ? range.mMinimum...range.mMaximum : nil
        }
        guard isCurrent(), let target = OutputPolicy.sampleRate(for: source, supported: available),
              nominalRate(id) != target else { return noErr }
        var property = address(kAudioDevicePropertyNominalSampleRate)
        let ready = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "flac.hal.rate-listener", qos: .userInitiated)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if !isCurrent() || nominalRate(id) == target { ready.signal() }
        }
        guard isCurrent() else { return kAudioHardwareBadDeviceError }
        let status = addListener(id, &property, queue: queue, block: listener)
        log(status, "Could not listen for the hardware rate change")
        guard status == noErr else { return status }
        defer {
            removeListener(id, &property, queue: queue, block: listener)
        }
        // Another process may have switched the device since the first read.
        guard isCurrent(), nominalRate(id) != target, isCurrent() else { return noErr }
        let setStatus = set(id, property, value: target, onDevice: id)
        log(setStatus, "Could not set the hardware sample rate")
        if setStatus == noErr, ready.wait(timeout: .now() + .seconds(1)) == .timedOut, isCurrent(), nominalRate(id) != target {
            Logger(subsystem: "sam.flac-player", category: "CoreAudio").warning("Hardware sample rate did not settle at \(target, privacy: .public) Hz")
            return kAudioHardwareUnspecifiedError
        }
        return setStatus
    }

    static func outputStreams(_ id: AudioDeviceID) -> [AudioStreamID] {
        array(id, address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput), initial: AudioStreamID(0))
    }

    static func selectPhysicalFormat(_ id: AudioDeviceID, bitDepth: Int, isCurrent: () -> Bool) -> OSStatus {
        guard isCurrent(), isPresent(id), let rate = nominalRate(id) else { return kAudioHardwareBadDeviceError }
        let property = address(kAudioStreamPropertyPhysicalFormat)
        for stream in outputStreams(id) {
            guard isCurrent() else { return kAudioHardwareBadDeviceError }
            guard let current = get(stream, property, initial: AudioStreamBasicDescription(), onDevice: id),
                  current.mBitsPerChannel != bitDepth || current.mFormatID != kAudioFormatLinearPCM else { continue }
            let formats = array(stream, address(kAudioStreamPropertyAvailablePhysicalFormats), initial: AudioStreamRangedDescription(), onDevice: id)
            let match = formats.first {
                let format = $0.mFormat
                return format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == bitDepth &&
                    format.mChannelsPerFrame == current.mChannelsPerFrame &&
                    $0.mSampleRateRange.mMinimum <= rate && rate <= $0.mSampleRateRange.mMaximum
            }
            if var format = match?.mFormat {
                guard isCurrent() else { return kAudioHardwareBadDeviceError }
                format.mSampleRate = rate
                let status = set(stream, property, value: format, onDevice: id)
                log(status, "Could not select the matching physical format")
                if status != noErr { return status }
            }
        }
        return noErr
    }

    static func physicalBitDepth(_ id: AudioDeviceID) -> Int? {
        let streams = outputStreams(id)
        let depths = streams.compactMap { stream -> Int? in
            guard let format = get(stream, address(kAudioStreamPropertyPhysicalFormat), initial: AudioStreamBasicDescription(), onDevice: id),
                  format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel > 0 else { return nil }
            if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                if format.mBitsPerChannel == 32 { return 24 }
                if format.mBitsPerChannel == 64 { return 53 }
                return nil
            }
            return Int(format.mBitsPerChannel)
        }
        return depths.count == streams.count ? depths.min() : nil
    }

    static func volumeAddresses(_ id: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        settableOutputAddresses(id, selector: kAudioDevicePropertyVolumeScalar)
    }

    static func muteAddresses(_ id: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        settableOutputAddresses(id, selector: kAudioDevicePropertyMute)
    }

    private static func settableOutputAddresses(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> [AudioObjectPropertyAddress] {
        func control(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress? {
            guard canAccess(id) else { return nil }
            var property = address(selector, scope: kAudioDevicePropertyScopeOutput, element: element)
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &property, &settable) == noErr && settable.boolValue ? property : nil
        }
        if let master = control(kAudioObjectPropertyElementMain) { return [master] }
        var configuration = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard canAccess(id), AudioObjectGetPropertyDataSize(id, &configuration, 0, nil, &size) == noErr, size > 0 else { return [] }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard canAccess(id), AudioObjectGetPropertyData(id, &configuration, 0, nil, &size, storage) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        let count = list.reduce(0) { $0 + $1.mNumberChannels }
        return (0..<count).compactMap { control($0 + 1) }
    }
}
#endif
