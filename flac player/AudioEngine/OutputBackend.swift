import AudioToolbox
#if os(macOS)
import CoreAudio
#endif

protocol OutputBackend {
    func configure(for sampleRate: Double, activate: Bool) throws
    func activate(for sampleRate: Double) throws
    func deactivate()
    func makeUnit() -> AudioComponentInstance?
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) -> Double?
}

#if os(macOS)
struct MacOutputBackend: OutputBackend {
    func configure(for sampleRate: Double, activate: Bool) throws {}
    func activate(for sampleRate: Double) throws {}
    func deactivate() {}

    func makeUnit() -> AudioComponentInstance? {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &deviceSize, &device) == noErr,
              device != kAudioObjectUnknown,
              let unit = makeOutputUnit(subtype: kAudioUnitSubType_HALOutput) else { return nil }
        var disabled: UInt32 = 0
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &disabled, UInt32(MemoryLayout<UInt32>.size)) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &device, deviceSize) == noErr else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        return unit
    }

    func renderRate(for fileRate: Double, unit: AudioComponentInstance) -> Double? {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                                   &format, &size) == noErr, format.mSampleRate > 0 else { return nil }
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
    func makeUnit() -> AudioComponentInstance? { makeOutputUnit(subtype: kAudioUnitSubType_RemoteIO) }
    func renderRate(for fileRate: Double, unit: AudioComponentInstance) -> Double? { fileRate }
}
#endif

private func makeOutputUnit(subtype: OSType) -> AudioComponentInstance? {
    var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: subtype,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    var instance: AudioComponentInstance?
    guard let component = AudioComponentFindNext(nil, &description),
          AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else { return nil }
    var enabled: UInt32 = 1
    guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                               &enabled, UInt32(MemoryLayout<UInt32>.size)) == noErr else {
        AudioComponentInstanceDispose(unit)
        return nil
    }
    return unit
}
