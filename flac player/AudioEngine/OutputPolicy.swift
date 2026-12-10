import Foundation

enum OutputPolicy {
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

    struct DeviceDecision: Equatable {
        let selectedUID: String?
        let targetUID: String?
        let shouldPause: Bool
        let shouldResume: Bool
    }

    static func deviceChange(manualUID: String?, defaultUID: String?, available: Set<String>,
                             boundUID: String?, boundIsAlive: Bool, wasPlaying: Bool) -> DeviceDecision {
        let selected = manualUID.flatMap { available.contains($0) ? $0 : nil }
        let target = selected ?? defaultUID.flatMap { available.contains($0) ? $0 : nil }
        let removed = (boundUID != nil && !boundIsAlive) || (manualUID != nil && selected == nil)
        return DeviceDecision(selectedUID: selected, targetUID: target, shouldPause: removed,
                              shouldResume: wasPlaying && !removed && target != nil && target != boundUID)
    }
}
