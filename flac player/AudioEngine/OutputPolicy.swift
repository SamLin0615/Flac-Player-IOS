import Foundation

enum OutputPolicy {
    static func hardwareVolumeStep(fine: Bool = false) -> Double {
        fine ? 1.0 / 64 : 1.0 / 16
    }

    static func boundedHardwareVolume(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    static func sampleRate(for source: Double, supported: [ClosedRange<Double>]) -> Double? {
        let rates = supported.filter { $0.lowerBound.isFinite && $0.upperBound.isFinite && $0.lowerBound > 0 }
        guard source.isFinite, source > 0 else { return nil }
        if rates.contains(where: { $0.contains(source) }) { return source }
        let multiples = rates.compactMap { range -> Double? in
            let candidate = (range.upperBound / source).rounded(.down) * source
            return range.contains(candidate) ? candidate : nil
        }
        return multiples.max() ?? rates.map(\.upperBound).max()
    }

    enum DeviceEvent {
        case hardwareChanged, jackUnplugged, pickerChanged, exclusiveDisabled
    }

    static func startRetryTarget(defaultUID: String?, alreadyRetried: Bool) -> String? {
        alreadyRetried ? nil : defaultUID
    }

    struct DeviceState {
        let manualUID: String?
        let defaultUID: String?
        let available: Set<String>
        let boundUID: String?
        let boundIsAlive: Bool
        let wasPlaying: Bool
        var holdsHog = false
        var defaultChangeMayBeSelfCaused = false
        var topologyChanged = false
    }

    struct DeviceDecision: Equatable {
        let selectedUID: String?
        let targetUID: String?
        let shouldPause: Bool
        let shouldResume: Bool
        var releaseHog = false
    }

    static func deviceChange(_ event: DeviceEvent, state: DeviceState) -> DeviceDecision {
        let selected = state.manualUID.flatMap { state.available.contains($0) ? $0 : nil }
        let removed = (state.boundUID != nil && !state.boundIsAlive) || (state.manualUID != nil && selected == nil)
        let shouldPause = removed || event == .jackUnplugged
        let holdBinding = state.defaultChangeMayBeSelfCaused && !state.topologyChanged &&
                          event == .hardwareChanged && !removed
        let target = holdBinding ? state.boundUID : selected ?? state.defaultUID.flatMap { state.available.contains($0) ? $0 : nil }
        let rebind = target != state.boundUID
        return DeviceDecision(selectedUID: selected, targetUID: target, shouldPause: shouldPause,
                              shouldResume: state.wasPlaying && !shouldPause && target != nil && rebind,
                              releaseHog: state.holdsHog && (shouldPause || rebind || event == .exclusiveDisabled))
    }
}

struct OutputMuteLedger: Codable {
    struct Control: Codable, Hashable {
        let uid: String
        let element: UInt32
    }

    private(set) var controls: Set<Control> = []
    private(set) var cleanExit = true

    mutating func beginSession() { cleanExit = false }
    mutating func endSession() { cleanExit = controls.isEmpty }

    mutating func record(_ control: Control) { controls.insert(control) }
    mutating func remove(_ control: Control) { controls.remove(control) }

    var recoveryControls: Set<Control> { cleanExit ? [] : controls }
}
