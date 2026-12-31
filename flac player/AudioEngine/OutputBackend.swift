import AudioToolbox

@MainActor
protocol OutputBackend {
    func configure(for sampleRate: Double, bitDepth: Int, activate: Bool) async throws
    func activate(for sampleRate: Double) async throws
    func pause()
    func deactivate()
    func makeUnit() throws -> AudioComponentInstance
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) throws -> Double
}

#if os(iOS)
struct IOSOutputBackend: OutputBackend {
    func configure(for sampleRate: Double, bitDepth: Int, activate: Bool) async throws {
        try await AudioSessionManager.shared.configure(for: sampleRate, activate: activate)
    }
    func activate(for sampleRate: Double) async throws { try await AudioSessionManager.shared.configure(for: sampleRate, activate: true) }
    func pause() { AudioSessionManager.shared.pause() }
    func deactivate() { AudioSessionManager.shared.deactivate() }
    func makeUnit() throws -> AudioComponentInstance { try makeOutputUnit(subtype: kAudioUnitSubType_RemoteIO) }
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) throws -> Double { fileRate }
}
#endif

func instantiateOutputUnit(subtype: OSType) throws -> AudioComponentInstance {
    var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: subtype,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    var instance: AudioComponentInstance?
    let found = AudioLog.api("AudioComponentFindNext.output") { AudioComponentFindNext(nil, &description) }
    guard let component = found else {
        throw PlaybackFailure("The system audio output is unavailable.")
    }
    try PlaybackFailure.check(AudioLog.api("AudioComponentInstanceNew.output") { AudioComponentInstanceNew(component, &instance) },
                              "Could not create the audio output.")
    guard let unit = instance else { throw PlaybackFailure("The system did not return an audio output.") }
    return unit
}

func enableOutputIO(on unit: AudioComponentInstance) throws {
    var enabled: UInt32 = 1
    try PlaybackFailure.check(AudioLog.api("AudioUnitSetProperty.EnableIO") {
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                             &enabled, UInt32(MemoryLayout<UInt32>.size))
    },
                              "Could not enable the audio output.")
}

func makeOutputUnit(subtype: OSType) throws -> AudioComponentInstance {
    let unit = try instantiateOutputUnit(subtype: subtype)
    do {
        try enableOutputIO(on: unit)
    } catch {
        _ = AudioLog.api("AudioComponentInstanceDispose.output") { AudioComponentInstanceDispose(unit) }
        throw error
    }
    return unit
}
