#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os

struct MacOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let physical: Bool
    let builtIn: Bool
    let wireless: Bool
    let airPlay: Bool
}

@MainActor
final class MacOutputBackend: OutputBackend {
    private(set) var devices: [MacOutputDevice] = []
    private(set) var device: MacOutputDevice?
    private(set) var manualUID = UserDefaults.standard.string(forKey: "MacOutputDeviceUID")
    private(set) var exclusive = false
    private(set) var exclusiveEnabled = UserDefaults.standard.object(forKey: "MacExclusiveOutput") as? Bool ?? true
    private(set) var releaseWhenPaused = UserDefaults.standard.object(forKey: "MacReleasePausedDevice") as? Bool ?? true
    private(set) var muteOtherOutputs = UserDefaults.standard.object(forKey: "MacMuteOtherOutputs") as? Bool ?? true
    var onChange: ((Bool, Bool, Bool) -> Void)?
    var isPlaybackRequested: (() -> Bool)?
    var willRebind: (() -> Void)?
    var onHogChange: ((Bool) -> Void)?
    private var hoggedDevice: AudioDeviceID?
    private var configuredRate: (device: AudioDeviceID, source: Double, depth: Int, nominal: Double?)?
    private var systemListeners: [HALListener] = []
    private var deviceListeners: [HALListener] = []
    private var jackListeners: [AudioDeviceID: HALListener] = [:]
    private var jackStates: [AudioDeviceID: Bool] = [:]
    private var observedDefault: AudioDeviceID?
    private var pendingTopology: (added: Set<AudioDeviceID>, jackChanged: Bool, deadline: DispatchTime)?
    private var refreshTask: Task<Void, Never>?
    private let muter = OtherOutputsMuter()
    private struct DefaultExpectation {
        let outputs: Set<AudioDeviceID>
        let previousDefault: AudioDeviceID
        let deadline: DispatchTime
        let observedResult: AudioDeviceID?
    }
    private var expectedDefault: DefaultExpectation?
    private let configurationQueue = DispatchQueue(label: "flac.hal.configure", qos: .userInitiated)

    func startMonitoring() {
        guard systemListeners.isEmpty else { return }
        muter.start(devices: HAL.outputDevices())
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            if let listener = HALListener(id: HAL.system, address: HAL.address(selector), changed: { [weak self] in
                self?.scheduleRefresh()
            }) { systemListeners.append(listener) }
        }
        refreshDevices()
    }

    func stopMonitoring() {
        refreshTask?.cancel()
        refreshTask = nil
        deviceListeners.removeAll()
        jackListeners.removeAll()
        systemListeners.removeAll()
        releaseHog()
        muter.finish(devices: HAL.outputDevices())
    }

    func select(_ uid: String?) {
        manualUID = uid
        UserDefaults.standard.set(uid, forKey: "MacOutputDeviceUID")
        refreshDevices(event: .pickerChanged)
    }

    func setExclusiveEnabled(_ enabled: Bool) {
        exclusiveEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "MacExclusiveOutput")
        if !enabled { refreshDevices(event: .exclusiveDisabled) }
    }

    func setReleaseWhenPaused(_ release: Bool) {
        releaseWhenPaused = release
        UserDefaults.standard.set(release, forKey: "MacReleasePausedDevice")
    }

    func setMuteOtherOutputs(_ enabled: Bool) {
        muteOtherOutputs = enabled
        UserDefaults.standard.set(enabled, forKey: "MacMuteOtherOutputs")
        updateOtherMutes()
    }

    private func trackDefaultEffect(_ action: () -> Bool) {
        let ids = Set(HAL.outputDevices().map(\.id))
        let before = HAL.defaultOutput()
        guard action() else { return }
        let after = HAL.defaultOutput()
        expectedDefault = DefaultExpectation(outputs: ids, previousDefault: before,
                                             deadline: .now() + .seconds(1),
                                             observedResult: before != after ? after : expectedDefault.flatMap {
                                                 $0.outputs == ids && $0.observedResult == before ? before : nil
                                             })
    }

    private func updateOtherMutes() {
        let outputs = HAL.outputDevices()
        trackDefaultEffect {
            if muteOtherOutputs, let hoggedDevice {
                return muter.mute(outputs.filter { $0.id != hoggedDevice })
            } else {
                return muter.restore(outputs)
            }
        }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            // The default and device-alive events may be published in either order.
            try? await Task.sleep(for: .milliseconds(100))
            if !Task.isCancelled { self?.refreshDevices() }
        }
    }

    private func refreshDevices(event: OutputPolicy.DeviceEvent = .hardwareChanged) {
        let previous = device
        let previousIDs = Set(devices.map(\.id))
        devices = HAL.outputDevices()
        let ids = Set(devices.map(\.id))
        let currentDefault = HAL.defaultOutput()
        let defaultChanged = observedDefault != currentDefault
        observedDefault = currentDefault
        let defaultUID = devices.first { $0.id == currentDefault }?.uid
        let boundAlive = previous.map { bound in
            devices.contains { $0.id == bound.id } && HAL.isAlive(bound.id)
        } ?? true
        let newJackStates = Dictionary(uniqueKeysWithValues: devices.filter { $0.builtIn || $0.id == previous?.id }.compactMap { device in
            HAL.jackConnected(device.id).map { (device.id, $0) }
        })
        let jackChanged = newJackStates.contains { id, connected in
            jackStates[id].map { $0 != connected } ?? false
        }
        let jackRemoved = previous.map { jackStates[$0.id] == true && newJackStates[$0.id] == false } ?? false
        jackStates = newJackStates
        let now = DispatchTime.now()
        if let pendingTopology, pendingTopology.deadline < now { self.pendingTopology = nil }
        let defaultFollowsTopology = defaultChanged && pendingTopology.map {
            $0.added.contains(currentDefault) || $0.jackChanged
        } == true
        if previous != nil, !defaultChanged {
            let added = ids.subtracting(previousIDs)
            let jackAwaitsDefault = jackChanged && previous?.id == currentDefault
            if !added.isEmpty || jackAwaitsDefault {
                pendingTopology = (added.union(pendingTopology?.added ?? []),
                                   jackAwaitsDefault || pendingTopology?.jackChanged == true, now + .seconds(1))
            }
        } else if defaultFollowsTopology {
            pendingTopology = nil
        }
        let topologyChanged = ids != previousIDs || jackChanged || !boundAlive || defaultFollowsTopology
        let expected = expectedDefault
        if topologyChanged || defaultChanged { expectedDefault = nil }
        let possiblySelfCaused = expected.map {
            now <= $0.deadline && $0.outputs == ids &&
            ($0.observedResult.map { $0 == currentDefault } ?? ($0.previousDefault != currentDefault))
        } ?? false
        let defaultWasAdded = ids.contains(currentDefault) && !previousIDs.contains(currentDefault)
        let manualIsAvailable = manualUID.map { uid in devices.contains { $0.uid == uid } } ?? true
        if event == .hardwareChanged, previous != nil, boundAlive,
           manualIsAvailable, !defaultChanged, !jackChanged, !defaultWasAdded {
            watchJacks()
            updateOtherMutes()
            onChange?(false, false, false)
            return
        }
        let decision = OutputPolicy.deviceChange(jackRemoved ? .jackUnplugged : event,
            state: .init(manualUID: manualUID, defaultUID: defaultUID, available: Set(devices.map(\.uid)),
                         boundUID: previous?.uid, boundIsAlive: boundAlive, wasPlaying: isPlaybackRequested?() == true,
                         holdsHog: hoggedDevice != nil, defaultChangeMayBeSelfCaused: possiblySelfCaused,
                         topologyChanged: topologyChanged))
        let target = devices.first { $0.uid == decision.targetUID }
        if previous != nil && (decision.shouldPause || previous?.id != target?.id) { willRebind?() }
        if decision.releaseHog || previous?.id != target?.id {
            releaseHog()
            if hoggedDevice != nil && target?.id != previous?.id {
                onChange?(false, true, false)
                return
            }
        }
        if decision.selectedUID != manualUID {
            manualUID = decision.selectedUID
            UserDefaults.standard.set(manualUID, forKey: "MacOutputDeviceUID")
        }
        device = target
        let changed = previous?.id != device?.id
        if changed {
            watchDevice()
        }
        watchJacks()
        updateOtherMutes()
        onChange?(changed, decision.shouldPause, decision.shouldResume)
    }

    private func watchDevice() {
        deviceListeners.removeAll()
        guard let device else { return }
        if let listener = HALListener(id: device.id, address: HAL.address(kAudioDevicePropertyDeviceIsAlive), changed: { [weak self] in
            self?.scheduleRefresh()
        }) { deviceListeners.append(listener) }
        let volume = HAL.volumeAddresses(device.id)
        let mute = HAL.muteAddresses(device.id)
        let addresses = [HAL.address(kAudioDevicePropertyNominalSampleRate)] + volume + mute
        for address in addresses {
            if let listener = HALListener(id: device.id, address: address, changed: { [weak self] in self?.onChange?(false, false, false) }) {
                deviceListeners.append(listener)
            }
        }
    }

    private func watchJacks() {
        let ids = Set(devices.filter { $0.builtIn || $0.id == device?.id }.map(\.id))
        jackListeners = jackListeners.filter { ids.contains($0.key) }
        jackStates = jackStates.filter { ids.contains($0.key) }
        let jack = HAL.address(kAudioDevicePropertyJackIsConnected, scope: kAudioDevicePropertyScopeOutput)
        for id in ids where jackListeners[id] == nil && HAL.has(id, jack) {
            jackStates[id] = HAL.jackConnected(id)
            jackListeners[id] = HALListener(id: id, address: jack, changed: { [weak self] in self?.scheduleRefresh() })
        }
    }

    func rebindAfterFailedStart(alreadyRetried: Bool) -> Bool {
        let refreshed = HAL.outputDevices()
        let currentDefault = HAL.defaultOutput()
        let defaultUID = refreshed.first { $0.id == currentDefault }?.uid
        guard let uid = OutputPolicy.startRetryTarget(defaultUID: defaultUID, alreadyRetried: alreadyRetried),
              let target = refreshed.first(where: { $0.uid == uid }) else { return false }
        devices = refreshed
        releaseHog()
        guard hoggedDevice == nil, HAL.isPresent(target.id) else { return false }
        device = target
        observedDefault = currentDefault
        watchDevice()
        watchJacks()
        return true
    }

    func configure(for sampleRate: Double, bitDepth: Int, activate: Bool) async throws {
        guard let device else { throw PlaybackFailure("No Mac audio output is available.") }
        let id = device.id
        if activate { try await self.activate(for: sampleRate) }
        try Task.checkCancellation()
        if let configuredRate, configuredRate.device == id, configuredRate.source == sampleRate, configuredRate.depth == bitDepth,
           configuredRate.nominal == HAL.nominalRate(id) { return }
        let nominal: Double? = await withCheckedContinuation { continuation in
            configurationQueue.async {
                HAL.configureRate(id, source: sampleRate)
                HAL.selectPhysicalFormat(id, bitDepth: bitDepth)
                continuation.resume(returning: HAL.nominalRate(id))
            }
        }
        try Task.checkCancellation()
        guard self.device?.id == id else { throw PlaybackFailure("The Mac audio output changed during setup.") }
        configuredRate = (id, sampleRate, bitDepth, nominal)
    }

    func activate(for sampleRate: Double) async throws {
        try Task.checkCancellation()
        guard let device, HAL.isPresent(device.id) else { throw PlaybackFailure("The selected Mac audio output is disconnected.") }
        guard exclusiveEnabled, device.physical else { releaseHog(); return }
        if hoggedDevice != nil && hoggedDevice != device.id {
            releaseHog()
            guard hoggedDevice == nil else { throw PlaybackFailure("Could not release the previous exclusive output.") }
        }
        let address = HAL.address(kAudioDevicePropertyHogMode)
        let pid = getpid()
        if hoggedDevice == device.id && HAL.get(device.id, address, initial: pid_t(-1)) == pid { return }
        if HAL.get(device.id, address, initial: pid_t(-1)) == -1 {
            trackDefaultEffect {
                let status = HAL.set(device.id, address, value: pid, onDevice: device.id)
                HAL.log(status, "Could not take exclusive audio output")
                return status == noErr
            }
        }
        exclusive = HAL.get(device.id, address, initial: pid_t(-1)) == pid
        hoggedDevice = exclusive ? device.id : nil
        onHogChange?(exclusive)
        updateOtherMutes()
    }

    func pause() {
        if releaseWhenPaused { releaseHog() }
    }

    func deactivate() { releaseHog() }

    private func releaseHog() {
        let hadHog = hoggedDevice != nil
        if let id = hoggedDevice {
            let address = HAL.address(kAudioDevicePropertyHogMode)
            if HAL.isPresent(id), HAL.get(id, address, initial: pid_t(-1)) == getpid() {
                trackDefaultEffect {
                    let status = HAL.set(id, address, value: pid_t(-1), onDevice: id)
                    HAL.log(status, "Could not release exclusive audio output")
                    return status == noErr
                }
                if HAL.isPresent(id), HAL.get(id, address, initial: pid_t(-1)) == getpid() { return }
            }
        }
        hoggedDevice = nil
        exclusive = false
        configuredRate = nil
        if hadHog { onHogChange?(false) }
        updateOtherMutes()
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
        trackDefaultEffect {
            let desired = UInt32(muted ? 1 : 0)
            var changed = false
            for address in HAL.muteAddresses(device.id) {
                guard let current = HAL.get(device.id, address, initial: UInt32(0)), current != desired else { continue }
                let status = HAL.set(device.id, address, value: desired, onDevice: device.id)
                HAL.log(status, "Could not set hardware mute")
                if status == noErr { changed = true }
            }
            return changed
        }
        onChange?(false, false, false)
    }

    func setHardwareVolume(_ volume: Double) {
        guard let device, HAL.isPresent(device.id) else { return }
        for address in HAL.volumeAddresses(device.id) {
            HAL.log(HAL.set(device.id, address, value: Float32(OutputPolicy.boundedHardwareVolume(volume)), onDevice: device.id),
                    "Could not set hardware volume")
        }
        onChange?(false, false, false)
    }

    func makeUnit() throws -> AudioComponentInstance {
        guard let device else { throw PlaybackFailure("No Mac audio output is available.") }
        var id = device.id
        let unit = try makeOutputUnit(subtype: kAudioUnitSubType_HALOutput)
        var disabled: UInt32 = 0
        do {
            try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                          &disabled, UInt32(MemoryLayout<UInt32>.size)),
                                      "Could not configure the Mac audio output.")
            try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size)),
                                      "Could not connect to the selected Mac audio output.")
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        return unit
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
        guard id == HAL.system || HAL.isPresent(id) else { return nil }
        let status = AudioObjectAddPropertyListenerBlock(id, &self.address, .main, block)
        guard status == noErr else {
            HAL.log(status, "Could not monitor a Core Audio property")
            return nil
        }
        installed = true
    }

    isolated deinit {
        if installed, id == HAL.system || HAL.isPresent(id) {
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
        }
    }
}

@MainActor
private final class OtherOutputsMuter {
    private let defaults = UserDefaults.standard
    private let key = "MacOtherOutputMuteJournal.v1"
    private var ledger = OutputMuteLedger()

    func start(devices: [MacOutputDevice]) {
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(OutputMuteLedger.self, from: data) {
            ledger = saved
            if !ledger.recoveryControls.isEmpty { _ = restore(devices) }
        }
        ledger.beginSession()
        persist()
    }

    func finish(devices: [MacOutputDevice]) {
        _ = restore(devices)
        ledger.endSession()
        persist()
    }

    func mute(_ devices: [MacOutputDevice]) -> Bool {
        var changed = false
        for device in devices where HAL.isPresent(device.id) {
            for address in HAL.muteAddresses(device.id) {
                let control = OutputMuteLedger.Control(uid: device.uid, element: address.mElement)
                guard HAL.get(device.id, address, initial: UInt32(0)) == 0 else { continue }
                ledger.record(control)
                persist()
                let status = HAL.set(device.id, address, value: UInt32(1), onDevice: device.id)
                if status != noErr {
                    HAL.log(status, "Could not mute another output")
                    ledger.remove(control)
                    persist()
                } else {
                    changed = true
                }
            }
        }
        return changed
    }

    func restore(_ devices: [MacOutputDevice]) -> Bool {
        var changed = false
        for control in ledger.controls {
            guard let device = devices.first(where: { $0.uid == control.uid }), HAL.isPresent(device.id) else { continue }
            let address = HAL.address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: control.element)
            guard let muted = HAL.get(device.id, address, initial: UInt32(0)) else { continue }
            if muted != 0 {
                let status = HAL.set(device.id, address, value: UInt32(0), onDevice: device.id)
                HAL.log(status, "Could not restore another output's mute")
                guard status == noErr else { continue }
                changed = true
            }
            ledger.remove(control)
            persist()
        }
        return changed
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

    static func defaultOutput() -> AudioDeviceID {
        get(system, address(kAudioHardwarePropertyDefaultOutputDevice), initial: AudioDeviceID(kAudioObjectUnknown)) ?? AudioDeviceID(kAudioObjectUnknown)
    }

    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func get<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        return status == noErr ? value : nil
    }

    static func set<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, value: T, onDevice device: AudioDeviceID) -> OSStatus {
        guard isPresent(device) else { return kAudioHardwareBadDeviceError }
        var address = address
        var value = value
        return withUnsafePointer(to: &value) { AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
    }

    static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(id, &address)
    }

    static func jackConnected(_ id: AudioDeviceID) -> Bool? {
        get(id, address(kAudioDevicePropertyJackIsConnected, scope: kAudioDevicePropertyScopeOutput), initial: UInt32(0)).map { $0 != 0 }
    }

    static func array<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> [T] {
        var address = address
        var size: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, Int(size) >= stride else { return [] }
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

    static func isAlive(_ id: AudioDeviceID) -> Bool {
        get(id, address(kAudioDevicePropertyDeviceIsAlive), initial: UInt32(0)) == 1
    }

    static func isPresent(_ id: AudioDeviceID) -> Bool {
        deviceIDs().contains(id) && isAlive(id)
    }

    private static func deviceIDs() -> [AudioDeviceID] {
        array(system, address(kAudioHardwarePropertyDevices), initial: AudioDeviceID(kAudioObjectUnknown))
    }

    static func nominalRate(_ id: AudioDeviceID) -> Double? {
        guard let rate = get(id, address(kAudioDevicePropertyNominalSampleRate), initial: 0.0), rate.isFinite, rate > 0 else { return nil }
        return rate
    }

    static func outputDevices() -> [MacOutputDevice] {
        deviceIDs().compactMap { id in
            guard isAlive(id), !outputStreams(id).isEmpty,
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let transport = get(id, address(kAudioDevicePropertyTransportType), initial: UInt32(0)) ?? 0
            let physical = transport != 0 && transport != kAudioDeviceTransportTypeVirtual && transport != kAudioDeviceTransportTypeAggregate
            return MacOutputDevice(id: id, uid: uid, name: name,
                                   physical: physical, builtIn: transport == kAudioDeviceTransportTypeBuiltIn,
                                   wireless: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                                   airPlay: transport == kAudioDeviceTransportTypeAirPlay)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        guard let result = get(id, address(selector), initial: nil as Unmanaged<CFString>?), let value = result else { return nil }
        return value.takeRetainedValue() as String
    }

    static func configureRate(_ id: AudioDeviceID, source: Double) {
        guard isPresent(id) else { return }
        let available = array(id, address(kAudioDevicePropertyAvailableNominalSampleRates), initial: AudioValueRange()).compactMap { range in
            range.mMinimum <= range.mMaximum ? range.mMinimum...range.mMaximum : nil
        }
        guard let target = OutputPolicy.sampleRate(for: source, supported: available), nominalRate(id) != target else { return }
        var property = address(kAudioDevicePropertyNominalSampleRate)
        let ready = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "flac.hal.rate-listener", qos: .userInitiated)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if nominalRate(id) == target { ready.signal() }
        }
        let status = AudioObjectAddPropertyListenerBlock(id, &property, queue, listener)
        log(status, "Could not listen for the hardware rate change")
        guard status == noErr else { return }
        defer {
            if isPresent(id) { AudioObjectRemovePropertyListenerBlock(id, &property, queue, listener) }
        }
        // Another process may have switched the device since the first read.
        guard nominalRate(id) != target else { return }
        let setStatus = set(id, property, value: target, onDevice: id)
        log(setStatus, "Could not set the hardware sample rate")
        if setStatus == noErr, ready.wait(timeout: .now() + .seconds(1)) == .timedOut, nominalRate(id) != target {
            Logger(subsystem: "sam.flac-player", category: "CoreAudio").warning("Hardware sample rate did not settle at \(target, privacy: .public) Hz")
        }
    }

    private static func outputStreams(_ id: AudioDeviceID) -> [AudioStreamID] {
        array(id, address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput), initial: AudioStreamID(0))
    }

    static func selectPhysicalFormat(_ id: AudioDeviceID, bitDepth: Int) {
        guard isPresent(id), let rate = nominalRate(id) else { return }
        let property = address(kAudioStreamPropertyPhysicalFormat)
        for stream in outputStreams(id) {
            guard let current = get(stream, property, initial: AudioStreamBasicDescription()),
                  current.mBitsPerChannel != bitDepth || current.mFormatID != kAudioFormatLinearPCM else { continue }
            let formats = array(stream, address(kAudioStreamPropertyAvailablePhysicalFormats), initial: AudioStreamRangedDescription())
            let match = formats.first {
                let format = $0.mFormat
                return format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == bitDepth &&
                    format.mChannelsPerFrame == current.mChannelsPerFrame &&
                    $0.mSampleRateRange.mMinimum <= rate && rate <= $0.mSampleRateRange.mMaximum
            }
            if var format = match?.mFormat {
                format.mSampleRate = rate
                log(set(stream, property, value: format, onDevice: id), "Could not select the matching physical format")
            }
        }
    }

    static func physicalBitDepth(_ id: AudioDeviceID) -> Int? {
        let streams = outputStreams(id)
        let depths = streams.compactMap { stream -> Int? in
            guard let format = get(stream, address(kAudioStreamPropertyPhysicalFormat), initial: AudioStreamBasicDescription()),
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
            var property = address(selector, scope: kAudioDevicePropertyScopeOutput, element: element)
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &property, &settable) == noErr && settable.boolValue ? property : nil
        }
        if let master = control(kAudioObjectPropertyElementMain) { return [master] }
        var configuration = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &configuration, 0, nil, &size) == noErr, size > 0 else { return [] }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(id, &configuration, 0, nil, &size, storage) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        let count = list.reduce(0) { $0 + $1.mNumberChannels }
        return (0..<count).compactMap { control($0 + 1) }
    }
}
#endif
