import AudioToolbox
#if os(macOS)
import CoreAudio
#endif

protocol OutputBackend {
    func configure(for sampleRate: Double, activate: Bool) throws
    func activate(for sampleRate: Double) throws
    func deactivate()
    func makeUnit() throws -> AudioComponentInstance
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) throws -> Double
}

#if os(macOS)
struct MacOutputBackend: OutputBackend {
    func configure(for sampleRate: Double, activate: Bool) throws {}
    func activate(for sampleRate: Double) throws {}
    func deactivate() {}

    func makeUnit() throws -> AudioComponentInstance {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        try PlaybackFailure.check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &deviceSize, &device),
                                  "Could not find the Mac's default audio output.")
        guard device != kAudioObjectUnknown else { throw PlaybackFailure("No default audio output is available.") }
        let unit = try makeOutputUnit(subtype: kAudioUnitSubType_HALOutput)
        var disabled: UInt32 = 0
        do {
            try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                          &disabled, UInt32(MemoryLayout<UInt32>.size)),
                                      "Could not configure the Mac audio output.")
            try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                          &device, deviceSize),
                                      "Could not connect to the Mac's default audio output.")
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
#else
struct IOSOutputBackend: OutputBackend {
    func configure(for sampleRate: Double, activate: Bool) throws {
        try AudioSessionManager.shared.configure(for: sampleRate, activate: activate)
    }
    func activate(for sampleRate: Double) throws { try configure(for: sampleRate, activate: true) }
    func deactivate() { AudioSessionManager.shared.deactivate() }
    func makeUnit() throws -> AudioComponentInstance { try makeOutputUnit(subtype: kAudioUnitSubType_RemoteIO) }
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) throws -> Double { fileRate }
}
#endif

private func makeOutputUnit(subtype: OSType) throws -> AudioComponentInstance {
    var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: subtype,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    var instance: AudioComponentInstance?
    guard let component = AudioComponentFindNext(nil, &description) else {
        throw PlaybackFailure("The system audio output is unavailable.")
    }
    try PlaybackFailure.check(AudioComponentInstanceNew(component, &instance), "Could not create the audio output.")
    guard let unit = instance else { throw PlaybackFailure("The system did not return an audio output.") }
    var enabled: UInt32 = 1
    do {
        try PlaybackFailure.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                                      &enabled, UInt32(MemoryLayout<UInt32>.size)),
                                  "Could not enable the audio output.")
    } catch {
        AudioComponentInstanceDispose(unit)
        throw error
    }
    return unit
}
