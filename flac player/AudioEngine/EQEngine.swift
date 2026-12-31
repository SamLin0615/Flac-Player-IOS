import Accelerate
import Foundation
import Synchronization

enum EQFilterType: Equatable { case lowShelf, peaking, highShelf, lowPass, highPass, notch, bandPass }

struct EQRenderBand: Equatable {
    let type: EQFilterType
    let frequency: Double
    let gain: Double
    let q: Double

    func coefficients(at rate: Double) -> BiquadCoefficients {
        EQEngine.coefficients(type: type, frequency: frequency, sampleRate: rate, gainDB: gain, q: q)
    }
}

struct BiquadCoefficients {
    var b0: Double = 1, b1: Double = 0, b2: Double = 0
    var a1: Double = 0, a2: Double = 0
}

final class EQEngine {
    static let maxRenderBands = 64
    static let defaultFrequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    private(set) var bandFreqs = EQEngine.defaultFrequencies
    private(set) var bandGains = [Double](repeating: 0, count: 10)
    private(set) var bandQs = [Double](repeating: 0.707, count: 10)
    private var bandKinds = (0..<10).map { EQEditorBand.Kind.legacyKind(at: $0) }
    private var bandEnabled = [Bool](repeating: true, count: 10)
    var editorBands: [EQEditorBand] {
        (0..<bandCount).map {
            EQEditorBand(kind: bandKinds[$0], frequency: bandFreqs[$0], gainDB: bandGains[$0], q: bandQs[$0],
                         isEnabled: bandEnabled[$0])
        }
    }
    private(set) var bypassed = false
    private(set) var sampleRate: Double = 44100
    var diagnosticPosition: () -> Double = { 0 }
    private(set) var effectivePreampDB: Double = 0
    var bandCount: Int { 10 }
    private(set) var preampGainDB: Double = 0
    private(set) var autoPreamp = true
    private(set) var selectedPresetID: UUID?

    private let maxChannels = 2
    private let defaults: UserDefaults
    private struct Settings {
        var setup: vDSP_biquad_SetupD?
        var gain: Double = 1
        var count = 0
        var transitionFrames = 662
    }
    private var imported: (bands: [EQRenderBand], preampDB: Double)?
    // The publisher, mailbox, and two crossfade banks can each own one setup.
    private static let slots = 4
    private let settings = UnsafeMutablePointer<Settings>.allocate(capacity: slots)
    private let mailbox = Atomic<Int>(-1)
    private let freeSlots = Atomic<Int>((1 << slots) - 1)
    private let resetVersion = Atomic<Int>(0)
    private var renderResetVersion = -1
    private var activeBank = 0
    private var transitionLength = 0
    private var transitionOffset = 0
    private var renderedFrames = 0
    private var activeSlot = -1
    private var incomingSlot = -1
    private static let delayStride = 2 * maxRenderBands + 2
    private static let scratchFrames = 1024
    private let delay = UnsafeMutablePointer<Double>.allocate(capacity: 4 * delayStride)
    private let scratchInput = UnsafeMutablePointer<Double>.allocate(capacity: scratchFrames)
    private let scratchOutput = UnsafeMutablePointer<Double>.allocate(capacity: scratchFrames)
    private let scratchOld = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames)

    private struct SavedState: Codable {
        let frequencies: [Double]
        let gains: [Double]
        let qs: [Double]
        let preamp: Double
        let autoPreamp: Bool
        let bypass: Bool
        let presetID: UUID?
        let kinds: [EQEditorBand.Kind]?
        let enabled: [Bool]?
    }

    init(defaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        self.defaults = defaults
        settings.initialize(repeating: Settings(), count: Self.slots)
        delay.initialize(repeating: 0, count: 2 * maxChannels * Self.delayStride)
        scratchInput.initialize(repeating: 0, count: Self.scratchFrames)
        scratchOutput.initialize(repeating: 0, count: Self.scratchFrames)
        scratchOld.initialize(repeating: 0, count: Self.scratchFrames)
        if let data = defaults.data(forKey: "EQState.v1"),
           let saved = try? JSONDecoder().decode(SavedState.self, from: data),
           Self.valid(frequencies: saved.frequencies, gains: saved.gains, qs: saved.qs), saved.preamp.isFinite {
            bandFreqs = saved.frequencies; bandGains = saved.gains; bandQs = saved.qs
            if let kinds = saved.kinds, kinds.count == bandCount { bandKinds = kinds }
            if let enabled = saved.enabled, enabled.count == bandCount { bandEnabled = enabled }
            preampGainDB = saved.preamp; autoPreamp = saved.autoPreamp; bypassed = saved.bypass; selectedPresetID = saved.presetID
        }
        publish()
    }

    deinit {
        for index in 0..<Self.slots {
            if let setup = settings[index].setup { vDSP_biquad_DestroySetupD(setup) }
        }
        settings.deinitialize(count: Self.slots); settings.deallocate()
        delay.deallocate()
        scratchInput.deallocate()
        scratchOutput.deallocate()
        scratchOld.deallocate()
    }

    private func requireMain() { precondition(Thread.isMainThread, "EQ controls must run on main") }
    private static func valid(frequencies: [Double], gains: [Double], qs: [Double]) -> Bool {
        frequencies.count == 10 && gains.count == 10 && qs.count == 10 &&
        frequencies.allSatisfy { $0.isFinite && $0 >= 20 && $0 <= 20000 } &&
        gains.allSatisfy { $0.isFinite && abs($0) <= 24 } && qs.allSatisfy { $0.isFinite && $0 >= 0.1 && $0 <= 10 }
    }
    private func persist() {
        let state = SavedState(frequencies: bandFreqs, gains: bandGains, qs: bandQs, preamp: preampGainDB,
                               autoPreamp: autoPreamp, bypass: bypassed, presetID: selectedPresetID,
                               kinds: bandKinds, enabled: bandEnabled)
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: "EQState.v1") }
    }
    private func publish() {
        let coefficients = imported?.bands.map { $0.coefficients(at: sampleRate) } ?? (0..<bandCount).map {
            bandEnabled[$0] ? Self.coefficients(type: bandKinds[$0].filterType, frequency: bandFreqs[$0],
                                                sampleRate: sampleRate, gainDB: bandGains[$0], q: bandQs[$0]) : BiquadCoefficients()
        }
        var boost = 0.0
        if autoPreamp && imported == nil {
            let upper = min(20000, sampleRate * 0.499)
            for point in 0..<200 {
                let frequency = exp(log(20) + Double(point) / 199 * (log(upper) - log(20)))
                boost = max(boost, Self.magnitudeResponseDB(at: frequency, sampleRate: sampleRate, coefficients: coefficients))
            }
        }
        effectivePreampDB = imported?.preampDB ?? ((preampGainDB.isFinite ? preampGainDB : 0) - boost)
        let hasFilters = !bypassed && coefficients.contains {
            $0.b0 != 1 || $0.b1 != 0 || $0.b2 != 0 || $0.a1 != 0 || $0.a2 != 0
        }
        var setup: vDSP_biquad_SetupD?
        if hasFilters {
            let taps = coefficients.flatMap { [$0.b0, $0.b1, $0.b2, $0.a1, $0.a2] }
            guard let created = vDSP_biquad_CreateSetupD(taps, vDSP_Length(coefficients.count)) else { return }
            Self.warmSetup(created, sections: coefficients.count)
            setup = created
        }
        let publishSlot = freeSlots.load(ordering: .acquiring).trailingZeroBitCount
        _ = freeSlots.bitwiseAnd(~(1 << publishSlot), ordering: .acquiringAndReleasing)
        if let previous = settings[publishSlot].setup { vDSP_biquad_DestroySetupD(previous) }
        settings[publishSlot] = Settings(setup: setup, gain: bypassed ? 1 : pow(10, effectivePreampDB / 20),
                                         count: coefficients.count,
                                         transitionFrames: max(1, Int(sampleRate * 0.015)))
        AudioLog.event("EQ publish", position: diagnosticPosition(),
                       detail: "slot=\(publishSlot) rate=\(sampleRate) bypass=\(bypassed) bands=\(coefficients.count) preamp=\(effectivePreampDB)")
        let superseded = mailbox.exchange(publishSlot, ordering: .acquiringAndReleasing)
        if superseded >= 0 { releaseSlot(superseded) }
    }

    private func releaseSlot(_ slot: Int) {
        _ = freeSlots.bitwiseOr(1 << slot, ordering: .releasing)
    }

    private static func warmSetup(_ setup: vDSP_biquad_SetupD, sections: Int) {
        var history = [Double](repeating: 0, count: 2 * sections + 2)
        let input = [Float](repeating: 0, count: scratchFrames)
        var output = input
        var converted = [Double](repeating: 0, count: scratchFrames)
        var filtered = converted
        var gain = 0.5
        let count = vDSP_Length(scratchFrames)
        vDSP_vspdp(input, 1, &converted, 1, count)
        converted.withUnsafeMutableBufferPointer { buffer in
            let samples = buffer.baseAddress!
            vDSP_vsmulD(samples, 1, &gain, samples, 1, count)
        }
        vDSP_biquadD(setup, &history, converted, 1, &filtered, 1, count)
        vDSP_vdpsp(filtered, 1, &output, 1, count)
    }

    func setImportedEQ(bands: [EQRenderBand]?, preampDB: Double = 0) {
        requireMain()
        guard preampDB.isFinite, (bands?.count ?? 0) <= Self.maxRenderBands else { return }
        imported = bands.map { ($0, preampDB) }
        publish()
    }

    func setSampleRate(_ rate: Double) {
        requireMain(); guard rate.isFinite, rate > 40, rate != sampleRate else { return }
        sampleRate = rate; publish()
    }
    func setBypass(_ bypass: Bool) { requireMain(); bypassed = bypass; publish(); persist() }
    func reset() {
        requireMain()
        let version = resetVersion.wrappingAdd(1, ordering: .releasing).newValue
        AudioLog.event("EQ resetVersion", position: diagnosticPosition(), detail: "version=\(version)")
    }
    func updateBand(index: Int, frequency: Double? = nil, gainDB: Double? = nil, q: Double? = nil) {
        requireMain(); guard (0..<bandCount).contains(index) else { return }
        if let frequency = frequency, frequency.isFinite { bandFreqs[index] = min(20000, max(20, frequency)) }
        if let gain = gainDB, gain.isFinite { bandGains[index] = min(24, max(-24, gain)) }
        if let q = q, q.isFinite { bandQs[index] = min(10, max(0.1, q)) }
        selectedPresetID = nil
        publish(); persist()
    }
    func loadPreset(preamp: Double, frequencies: [Double], gains: [Double], qs: [Double]) {
        requireMain(); guard preamp.isFinite, Self.valid(frequencies: frequencies, gains: gains, qs: qs) else { return }
        let bands = frequencies.indices.map {
            EQEditorBand(kind: .legacyKind(at: $0), frequency: frequencies[$0], gainDB: gains[$0], q: qs[$0])
        }
        applyEditor(bands: bands, preamp: preamp, automaticHeadroom: autoPreamp, presetID: nil)
    }

    func applyEditor(bands: [EQEditorBand], preamp: Double, automaticHeadroom: Bool, presetID: UUID?) {
        requireMain()
        let frequencies = bands.map(\.frequency), gains = bands.map(\.gainDB), qs = bands.map(\.q)
        guard preamp.isFinite, Self.valid(frequencies: frequencies, gains: gains, qs: qs) else { return }
        bandFreqs = frequencies; bandGains = gains; bandQs = qs
        bandKinds = bands.map(\.kind); bandEnabled = bands.map(\.isEnabled)
        preampGainDB = preamp; autoPreamp = automaticHeadroom; selectedPresetID = presetID
        publish(); persist()
    }

    // Called once per render quantum, before any channels are processed.
    func beginRender(resetHistory: Bool, position: Double = 0, events: RenderAudioEvents? = nil) {
        if transitionLength > 0 {
            transitionOffset += renderedFrames
            if transitionOffset >= transitionLength {
                activeBank = 1 - activeBank
                transitionLength = 0
                if activeSlot != incomingSlot { releaseSlot(activeSlot) }
                activeSlot = incomingSlot
            }
        }
        renderedFrames = 0
        if resetHistory { pendingReset = true }
        guard transitionLength == 0 else { return }
        let initial = renderResetVersion == -1
        let version = resetVersion.load(ordering: .acquiring)
        let resetting = pendingReset || renderResetVersion != version
        let published = mailbox.load(ordering: .relaxed) >= 0
            ? mailbox.exchange(-1, ordering: .acquiringAndReleasing) : -1
        guard published >= 0 || resetting else { return }
        let slot = published >= 0 ? published : activeSlot
        guard slot >= 0 else { return }
        if published >= 0 {
            events?.record(.eqSwap, position: position, value: Int64(slot))
        }
        let destination = initial ? activeBank : 1 - activeBank
        let setting = settings[slot]
        let incomingDelay = delay + destination * maxChannels * Self.delayStride
        incomingDelay.update(repeating: 0, count: maxChannels * Self.delayStride)
        if !initial {
            let overlap = 2 * min(setting.count, settings[activeSlot].count) + 2
            for channel in 0..<maxChannels {
                (incomingDelay + channel * Self.delayStride).update(
                    from: delay + (activeBank * maxChannels + channel) * Self.delayStride, count: overlap)
            }
        }
        events?.record(.eqReset, position: position, value: Int64(version))
        renderResetVersion = version
        pendingReset = false
        if initial { activeSlot = slot }
        else {
            incomingSlot = slot
            transitionOffset = 0
            transitionLength = setting.transitionFrames
        }
    }
    private var pendingReset = false
    var renderTransitionFrames: Int { max(0, transitionLength - transitionOffset) }

    func process(channel: Int, buffer: UnsafeMutablePointer<Float>, frames: Int) {
        guard channel >= 0, channel < maxChannels, frames > 0, activeSlot >= 0 else { return }
        renderedFrames = max(renderedFrames, frames)
        guard transitionLength > 0 else {
            processBank(settings[activeSlot], bank: activeBank, channel: channel, input: buffer, output: buffer, frames: frames)
            return
        }
        let old = settings[activeSlot], new = settings[incomingSlot]
        if old.setup == nil && new.setup == nil && old.gain == 1 && new.gain == 1 { return }
        let fadeFrames = min(frames, transitionLength - transitionOffset)
        var offset = 0
        while offset < fadeFrames {
            let count = min(Self.scratchFrames, fadeFrames - offset)
            let chunk = buffer + offset
            processBank(old, bank: activeBank, channel: channel, input: chunk, output: scratchOld, frames: count)
            processBank(new, bank: 1 - activeBank, channel: channel, input: chunk, output: chunk, frames: count)
            for index in 0..<count {
                let fraction = Float(transitionOffset + offset + index) / Float(transitionLength)
                chunk[index] = scratchOld[index] + (chunk[index] - scratchOld[index]) * fraction
            }
            offset += count
        }
        processBank(new, bank: 1 - activeBank, channel: channel,
                    input: buffer + offset, output: buffer + offset, frames: frames - offset)
    }

    private func processBank(_ setting: Settings, bank: Int, channel: Int, input: UnsafePointer<Float>,
                             output: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        guard let setup = setting.setup else {
            if setting.gain != 1 {
                var gain = Float(setting.gain)
                vDSP_vsmul(input, 1, &gain, output, 1, vDSP_Length(frames))
            } else if input != UnsafePointer(output) { output.update(from: input, count: frames) }
            return
        }
        let history = delay + (bank * maxChannels + channel) * Self.delayStride
        var offset = 0
        var gain = setting.gain
        while offset < frames {
            let count = min(Self.scratchFrames, frames - offset)
            let length = vDSP_Length(count)
            vDSP_vspdp(input + offset, 1, scratchInput, 1, length)
            if gain != 1 { vDSP_vsmulD(scratchInput, 1, &gain, scratchInput, 1, length) }
            vDSP_biquadD(setup, history, scratchInput, 1, scratchOutput, 1, length)
            vDSP_vdpsp(scratchOutput, 1, output + offset, 1, length)
            offset += count
        }
    }

    static func magnitudeResponseDB(at frequency: Double, sampleRate: Double, coefficients: [BiquadCoefficients]) -> Double {
        guard frequency.isFinite, sampleRate > 0 else { return 0 }
        let omega = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(omega), s1 = sin(omega), c2 = cos(2 * omega), s2 = sin(2 * omega)
        return coefficients.reduce(0) { result, c in
            let nr = c.b0 + c.b1 * c1 + c.b2 * c2
            let ni = -c.b1 * s1 - c.b2 * s2
            let dr = 1 + c.a1 * c1 + c.a2 * c2
            let di = -c.a1 * s1 - c.a2 * s2
            return result + 10 * log10(max(1e-30, nr * nr + ni * ni) / max(1e-30, dr * dr + di * di))
        }
    }

    static func coefficients(type: EQFilterType, frequency: Double, sampleRate: Double, gainDB: Double, q: Double) -> BiquadCoefficients {
        guard sampleRate > 0, frequency.isFinite, gainDB.isFinite, q.isFinite else { return BiquadCoefficients() }
        if gainDB == 0 && (type == .peaking || type == .lowShelf || type == .highShelf) { return BiquadCoefficients() }
        let frequency = min(max(1, frequency), sampleRate * 0.499)
        let omega = 2 * Double.pi * frequency / sampleRate
        let cosine = cos(omega), alpha = sin(omega) / (2 * max(0.1, q))
        let a = pow(10, gainDB / 40), root = 2 * sqrt(a) * alpha
        let b0, b1, b2, a0, a1, a2: Double
        switch type {
        case .peaking:
            b0 = 1 + alpha * a; b1 = -2 * cosine; b2 = 1 - alpha * a
            a0 = 1 + alpha / a; a1 = -2 * cosine; a2 = 1 - alpha / a
        case .lowShelf:
            b0 = a * ((a + 1) - (a - 1) * cosine + root)
            b1 = 2 * a * ((a - 1) - (a + 1) * cosine)
            b2 = a * ((a + 1) - (a - 1) * cosine - root)
            a0 = (a + 1) + (a - 1) * cosine + root
            a1 = -2 * ((a - 1) + (a + 1) * cosine)
            a2 = (a + 1) + (a - 1) * cosine - root
        case .highShelf:
            b0 = a * ((a + 1) + (a - 1) * cosine + root)
            b1 = -2 * a * ((a - 1) + (a + 1) * cosine)
            b2 = a * ((a + 1) + (a - 1) * cosine - root)
            a0 = (a + 1) - (a - 1) * cosine + root
            a1 = 2 * ((a - 1) - (a + 1) * cosine)
            a2 = (a + 1) - (a - 1) * cosine - root
        case .lowPass:
            b0 = (1 - cosine) / 2; b1 = 1 - cosine; b2 = b0
            a0 = 1 + alpha; a1 = -2 * cosine; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + cosine) / 2; b1 = -(1 + cosine); b2 = b0
            a0 = 1 + alpha; a1 = -2 * cosine; a2 = 1 - alpha
        case .notch:
            b0 = 1; b1 = -2 * cosine; b2 = 1
            a0 = 1 + alpha; a1 = -2 * cosine; a2 = 1 - alpha
        case .bandPass:
            b0 = alpha; b1 = 0; b2 = -alpha
            a0 = 1 + alpha; a1 = -2 * cosine; a2 = 1 - alpha
        }
        return BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}
