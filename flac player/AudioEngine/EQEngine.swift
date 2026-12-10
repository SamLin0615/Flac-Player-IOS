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
    let bandTypes: [EQFilterType] = [.lowShelf, .peaking, .peaking, .peaking, .peaking, .peaking, .peaking, .peaking, .peaking, .highShelf]
    private(set) var bypassed = false
    private(set) var sampleRate: Double = 44100
    private(set) var effectivePreampDB: Double = 0
    var bandCount: Int { 10 }
    var preampGainDB: Double = 0 { didSet { requireMain(); publish(); persist() } }
    var autoPreamp = true { didSet { requireMain(); publish(); persist() } }
    var selectedPresetID: UUID? { didSet { requireMain(); persist() } }

    private let maxChannels = 2
    private let defaults: UserDefaults
    private struct Settings {
        var gain: Float = 1
        var bypass = false
        var count = 0
    }
    private var imported: (bands: [EQRenderBand], preampDB: Double)?
    private let coefficients = UnsafeMutablePointer<BiquadCoefficients>.allocate(capacity: 3 * EQEngine.maxRenderBands)
    private let settings = UnsafeMutablePointer<Settings>.allocate(capacity: 3)
    // One producer slot, one render slot, and one exchange slot (bit 2 = new snapshot).
    private let exchangeSlot = Atomic<Int>(1)
    private let resetVersion = Atomic<Int>(0)
    private var publishSlot = 2
    private var renderSlot = 0
    private var renderResetVersion = -1
    private struct History {
        var x1: Double = 0, x2: Double = 0, y1: Double = 0, y2: Double = 0
    }
    private let histories = UnsafeMutablePointer<History>.allocate(capacity: 2 * EQEngine.maxRenderBands)

    private struct SavedState: Codable {
        let frequencies: [Double]
        let gains: [Double]
        let qs: [Double]
        let preamp: Double
        let autoPreamp: Bool
        let bypass: Bool
        let presetID: UUID?
    }

    init(defaults: UserDefaults = .standard) {
        precondition(Thread.isMainThread)
        self.defaults = defaults
        coefficients.initialize(repeating: BiquadCoefficients(), count: 3 * Self.maxRenderBands)
        settings.initialize(repeating: Settings(), count: 3)
        histories.initialize(repeating: History(), count: maxChannels * Self.maxRenderBands)
        if let data = defaults.data(forKey: "EQState.v1"),
           let saved = try? JSONDecoder().decode(SavedState.self, from: data),
           Self.valid(frequencies: saved.frequencies, gains: saved.gains, qs: saved.qs), saved.preamp.isFinite {
            bandFreqs = saved.frequencies; bandGains = saved.gains; bandQs = saved.qs
            preampGainDB = saved.preamp; autoPreamp = saved.autoPreamp; bypassed = saved.bypass; selectedPresetID = saved.presetID
        }
        publish()
    }

    deinit {
        coefficients.deinitialize(count: 3 * Self.maxRenderBands); coefficients.deallocate()
        settings.deinitialize(count: 3); settings.deallocate()
        histories.deinitialize(count: maxChannels * Self.maxRenderBands); histories.deallocate()
    }

    private func requireMain() { precondition(Thread.isMainThread, "EQ controls must run on main") }
    private static func valid(frequencies: [Double], gains: [Double], qs: [Double]) -> Bool {
        frequencies.count == 10 && gains.count == 10 && qs.count == 10 &&
        frequencies.allSatisfy { $0.isFinite && $0 >= 20 && $0 <= 20000 } &&
        gains.allSatisfy { $0.isFinite && abs($0) <= 24 } && qs.allSatisfy { $0.isFinite && $0 >= 0.1 && $0 <= 10 }
    }
    private func persist() {
        let state = SavedState(frequencies: bandFreqs, gains: bandGains, qs: bandQs, preamp: preampGainDB,
                               autoPreamp: autoPreamp, bypass: bypassed, presetID: selectedPresetID)
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: "EQState.v1") }
    }
    private func publish() {
        let coefficients = imported?.bands.map { $0.coefficients(at: sampleRate) } ?? (0..<bandCount).map {
            Self.coefficients(type: bandTypes[$0], frequency: bandFreqs[$0], sampleRate: sampleRate, gainDB: bandGains[$0], q: bandQs[$0])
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
        for band in coefficients.indices { self.coefficients[publishSlot * Self.maxRenderBands + band] = coefficients[band] }
        settings[publishSlot] = Settings(gain: Float(pow(10, effectivePreampDB / 20)), bypass: bypassed, count: coefficients.count)
        publishSlot = exchangeSlot.exchange(publishSlot | 4, ordering: .acquiringAndReleasing) & 3
    }

    func setImportedEQ(bands: [EQRenderBand]?, preampDB: Double = 0) {
        requireMain()
        guard preampDB.isFinite, (bands?.count ?? 0) <= Self.maxRenderBands else { return }
        imported = bands.map { ($0, preampDB) }
        publish()
        reset()
    }

    func setSampleRate(_ rate: Double) {
        requireMain(); guard rate.isFinite, rate > 40 else { return }
        sampleRate = rate; publish(); reset()
    }
    func setBypass(_ bypass: Bool) { requireMain(); bypassed = bypass; publish(); persist() }
    func reset() { requireMain(); _ = resetVersion.wrappingAdd(1, ordering: .releasing) }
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
        bandFreqs = frequencies; bandGains = gains; bandQs = qs
        selectedPresetID = nil
        preampGainDB = preamp
        publish(); persist()
    }

    // Called once per render quantum, before any channels are processed.
    func beginRender(resetHistory: Bool) {
        if exchangeSlot.load(ordering: .relaxed) & 4 != 0 {
            renderSlot = exchangeSlot.exchange(renderSlot, ordering: .acquiringAndReleasing) & 3
        }
        let version = resetVersion.load(ordering: .acquiring)
        if resetHistory || renderResetVersion != version {
            histories.update(repeating: History(), count: maxChannels * Self.maxRenderBands)
            renderResetVersion = version
        }
    }
    func process(channel: Int, buffer: UnsafeMutablePointer<Float>, frames: Int) {
        let setting = settings[renderSlot]
        guard channel >= 0, channel < maxChannels, frames > 0, !setting.bypass else { return }
        if setting.gain != 1 {
            for frame in 0..<frames { buffer[frame] *= setting.gain }
        }
        for band in 0..<setting.count {
            let coefficient = coefficients[renderSlot * Self.maxRenderBands + band]
            if coefficient.b0 == 1 && coefficient.b1 == 0 && coefficient.b2 == 0 && coefficient.a1 == 0 && coefficient.a2 == 0 { continue }
            let index = channel * Self.maxRenderBands + band
            var state = histories[index]
            for frame in 0..<frames {
                let input = Double(buffer[frame])
                let output = coefficient.b0 * input + coefficient.b1 * state.x1 + coefficient.b2 * state.x2 - coefficient.a1 * state.y1 - coefficient.a2 * state.y2
                buffer[frame] = Float(output)
                state.x2 = state.x1; state.x1 = input; state.y2 = state.y1; state.y1 = output
            }
            histories[index] = state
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
