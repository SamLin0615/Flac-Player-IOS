import Foundation
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum EQHapticEvent: Equatable {
    case grab, gainTick, zeroDetent, frequencyTick, bandSelection, limit, fineMode
}

@MainActor
protocol EQHapticsSink {
    func emit(_ event: EQHapticEvent)
}

#if os(iOS)
@MainActor
final class PlatformEQHapticsSink: EQHapticsSink {
    private let selection = UISelectionFeedbackGenerator()
    private let grab = UIImpactFeedbackGenerator(style: .light)
    private let detent = UIImpactFeedbackGenerator(style: .heavy)
    private let limit = UIImpactFeedbackGenerator(style: .rigid)

    func emit(_ event: EQHapticEvent) {
        switch event {
        case .grab: grab.impactOccurred()
        case .zeroDetent: detent.impactOccurred()
        case .limit: limit.impactOccurred()
        case .gainTick, .frequencyTick, .bandSelection, .fineMode: selection.selectionChanged()
        }
    }
}
#elseif os(macOS)
@MainActor
final class PlatformEQHapticsSink: EQHapticsSink {
    func emit(_ event: EQHapticEvent) {
        let pattern: NSHapticFeedbackManager.FeedbackPattern
        switch event {
        case .grab, .limit: pattern = .generic
        case .gainTick, .frequencyTick, .bandSelection, .fineMode: pattern = .levelChange
        case .zeroDetent: pattern = .alignment
        }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
#endif

struct EQEditorBand: Equatable {
    enum Kind: String, CaseIterable, Codable {
        case peak = "Peak"
        case lowShelf = "Low Shelf"
        case highShelf = "High Shelf"

        var filterType: EQFilterType {
            switch self {
            case .peak: return .peaking
            case .lowShelf: return .lowShelf
            case .highShelf: return .highShelf
            }
        }

        static func legacyKind(at index: Int) -> Kind {
            index == 0 ? .lowShelf : index == 9 ? .highShelf : .peak
        }
    }

    var kind: Kind = .peak
    var frequency: Double
    var gainDB: Double
    var q: Double
    var isEnabled = true

}

@MainActor
@Observable
final class EQEditorModel {
    static let gainRange = -12.0...12.0
    static let frequencyRange = 20.0...20_000.0
    static let qRange = 0.1...10.0
    static let preampRange = -12.0...6.0
    private static let frequencyTicks: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630,
        800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000
    ]

    private struct Values: Equatable {
        var bands: [EQEditorBand]
        var preampDB: Double
        var automaticHeadroom: Bool
    }

    enum DragAxis { case horizontal, vertical }

    private struct Drag {
        let band: Int
        let origin: CGPoint
        let size: CGSize
        let initial: Values
        var lastPoint: CGPoint
        var lastMoveAt: TimeInterval
        var axis: DragAxis?
        var rawValue: Double = 0
        var limit: Double?
        var inFineMode = false
    }

    private let haptics: (any EQHapticsSink)?
    private var values: Values
    private var undoStack: [Values] = []
    private var redoStack: [Values] = []
    private var drag: Drag?
    private var adjustmentStart: Values?
    private(set) var selectedBand: Int?
    private(set) var isBypassed: Bool
    var bands: [EQEditorBand] { values.bands }
    var preampDB: Double { values.preampDB }
    var automaticHeadroom: Bool { values.automaticHeadroom }
    var canUndo: Bool { drag == nil && adjustmentStart == nil && !undoStack.isEmpty }
    var canRedo: Bool { drag == nil && adjustmentStart == nil && !redoStack.isEmpty }
    var draggedBand: Int? { drag?.band }
    var dragAxis: DragAxis? { drag?.axis }
    var isInFineMode: Bool { drag?.inFineMode == true }

    init(bands: [EQEditorBand], preampDB: Double = 0, isBypassed: Bool = false, automaticHeadroom: Bool = false,
         haptics: (any EQHapticsSink)? = nil) {
        values = Values(bands: bands, preampDB: preampDB, automaticHeadroom: automaticHeadroom)
        self.isBypassed = isBypassed
        self.haptics = haptics
    }

    func loadPreset(bands: [EQEditorBand], preampDB: Double, automaticHeadroom: Bool = false) {
        guard drag == nil, adjustmentStart == nil else { return }
        let previous = values
        values = Values(bands: bands, preampDB: preampDB, automaticHeadroom: automaticHeadroom)
        recordChange(from: previous)
        repairSelection()
    }

    func setBypass(_ isBypassed: Bool) { self.isBypassed = isBypassed }

    func setPreamp(_ preampDB: Double) {
        guard drag == nil, preampDB.isFinite else { return }
        let previous = values
        values.preampDB = Self.clamp(preampDB, to: Self.preampRange)
        values.automaticHeadroom = false
        recordChange(from: previous)
    }

    func editBand(_ index: Int, frequency: Double? = nil, gainDB: Double? = nil, q: Double? = nil,
                  kind: EQEditorBand.Kind? = nil, isEnabled: Bool? = nil, exact: Bool = false) {
        guard drag == nil, bands.indices.contains(index) else { return }
        let previous = values
        var band = bands[index]
        if let frequency, frequency.isFinite, frequency != band.frequency {
            band.frequency = exact ? Self.clamp(frequency, to: Self.frequencyRange) : Self.quantizedFrequency(frequency)
        }
        if let gainDB, gainDB.isFinite, gainDB != band.gainDB {
            band.gainDB = exact ? Self.clamp(gainDB, to: Self.gainRange) : Self.quantizedGain(gainDB)
        }
        if let q, q.isFinite, q != band.q {
            band.q = exact ? Self.clamp(q, to: Self.qRange) : Self.quantizedQ(q)
        }
        if let kind { band.kind = kind }
        if let isEnabled { band.isEnabled = isEnabled }
        values.bands[index] = band
        if adjustmentStart == nil { recordChange(from: previous) }
    }

    func beginAdjustment() {
        guard drag == nil, adjustmentStart == nil else { return }
        adjustmentStart = values
    }

    func endAdjustment() {
        guard let previous = adjustmentStart else { return }
        adjustmentStart = nil
        recordChange(from: previous)
    }

    func undo() {
        guard canUndo, let previous = undoStack.popLast() else { return }
        redoStack.append(values)
        values = previous
        repairSelection()
    }

    func redo() {
        guard canRedo, let next = redoStack.popLast() else { return }
        undoStack.append(values)
        values = next
        repairSelection()
    }

    private func recordChange(from previous: Values) {
        guard previous != values else { return }
        undoStack.append(previous)
        redoStack.removeAll()
    }

    private func repairSelection() {
        if let selectedBand, !bands.indices.contains(selectedBand) { self.selectedBand = nil }
    }

    func selectBand(_ index: Int) {
        guard drag == nil, bands.indices.contains(index), selectedBand != index else { return }
        selectedBand = index
        haptics?.emit(.bandSelection)
    }

    func autoPreamp(sampleRate: Double = 44_100) -> Double {
        let lower = Self.frequencyRange.lowerBound
        let upper = min(Self.frequencyRange.upperBound, sampleRate * 0.499)
        guard sampleRate.isFinite, upper >= lower else { return 0 }
        let coefficients = bands.filter { $0.isEnabled && $0.gainDB != 0 }.map {
            EQEngine.coefficients(type: $0.kind.filterType, frequency: $0.frequency,
                                  sampleRate: sampleRate, gainDB: $0.gainDB, q: $0.q)
        }
        guard !coefficients.isEmpty else { return 0 }
        func response(_ logFrequency: Double) -> Double {
            EQEngine.magnitudeResponseDB(at: exp(logFrequency), sampleRate: sampleRate, coefficients: coefficients)
        }
        let start = log(lower), end = log(upper)
        let step = (end - start) / 1024
        var previous = response(start)
        var current = response(start + step)
        var boost = max(previous, current)
        for index in 2...1024 {
            let x = start + Double(index) * step
            let next = response(x)
            boost = max(boost, next)
            if current > previous && current > next {
                var left = x - 2 * step, right = x
                for _ in 0..<20 {
                    let third = (right - left) / 3
                    if response(left + third) < response(right - third) { left += third }
                    else { right -= third }
                }
                boost = max(boost, response((left + right) / 2))
            }
            previous = current
            current = next
        }
        return boost > 1e-9 ? Self.clamp(-boost, to: Self.preampRange) : 0
    }

    static func frequencyLabel(_ frequency: Double) -> String {
        frequency < 1000 ? formatted("%.0f Hz", frequency) : formatted("%.2f kHz", frequency / 1000)
    }

    func voiceOverLabel(for index: Int) -> String? {
        guard bands.indices.contains(index) else { return nil }
        let band = bands[index]
        let gain = Self.formatted("%.1f", band.gainDB).replacingOccurrences(of: "-", with: "−")
        return "Band \(index + 1), \(band.kind.rawValue), \(Self.frequencyLabel(band.frequency)), \(gain) dB, Q \(Self.formatted("%.2f", band.q))"
            + (band.isEnabled ? "" : ", Disabled")
    }

    private static func formatted(_ format: String, _ value: Double) -> String {
        String(format: format, locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value))
    }

    private static func quantizedGain(_ value: Double) -> Double {
        (clamp(value, to: gainRange) * 10).rounded() / 10
    }

    private static func quantizedQ(_ value: Double) -> Double {
        let q = clamp(value, to: qRange)
        let steps = q < 2 ? 100.0 : 20.0
        return (q * steps).rounded() / steps
    }

    private static func quantizedFrequency(_ value: Double) -> Double {
        let lower = frequencyRange.lowerBound, upper = frequencyRange.upperBound
        let step = log2(clamp(value, to: frequencyRange) / lower) * 48
        let last = log2(upper / lower) * 48
        if step >= (last.rounded(.down) + last) / 2 { return upper }
        return lower * pow(2, step.rounded() / 48)
    }

    func nodePosition(for index: Int, in size: CGSize) -> CGPoint? {
        guard bands.indices.contains(index), size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        let band = bands[index]
        guard band.frequency.isFinite, band.gainDB.isFinite else { return nil }
        let frequency = Self.clamp(band.frequency, to: Self.frequencyRange)
        let gain = Self.clamp(band.gainDB, to: Self.gainRange)
        return CGPoint(x: Double(size.width) * log10(frequency / 20) / 3,
                       y: Double(size.height) * (12 - gain) / 24)
    }

    func hitTest(at point: CGPoint, in size: CGSize) -> Int? {
        var nearest: Int?
        var distance = 30.0
        for index in bands.indices {
            guard let node = nodePosition(for: index, in: size) else { continue }
            let candidate = hypot(Double(point.x - node.x), Double(point.y - node.y))
            guard candidate <= 30 else { continue }
            if index == selectedBand { return index }
            if nearest == nil || candidate < distance {
                nearest = index
                distance = candidate
            }
        }
        return nearest
    }

    @discardableResult
    func beginDrag(at point: CGPoint, in size: CGSize, time: TimeInterval) -> Bool {
        guard drag == nil, adjustmentStart == nil, time.isFinite, let band = hitTest(at: point, in: size) else { return false }
        haptics?.emit(.grab)
        selectBand(band)
        drag = Drag(band: band, origin: point, size: size, initial: values, lastPoint: point, lastMoveAt: time)
        return true
    }

    func advanceDragTime(to time: TimeInterval) {
        guard var drag, drag.axis != nil, !drag.inFineMode, time.isFinite,
              time >= drag.lastMoveAt + 0.4 else { return }
        drag.inFineMode = true
        self.drag = drag
        haptics?.emit(.fineMode)
    }

    func updateDrag(to point: CGPoint, time: TimeInterval) {
        guard point.x.isFinite, point.y.isFinite, time.isFinite,
              let previous = drag, time >= previous.lastMoveAt else { return }
        advanceDragTime(to: time)
        guard var drag, point != drag.lastPoint else { return }
        drag.lastMoveAt = time
        let initial = drag.initial.bands[drag.band]
        if drag.axis == nil {
            let dx = abs(point.x - drag.origin.x), dy = abs(point.y - drag.origin.y)
            guard hypot(dx, dy) >= 8 else {
                self.drag = drag
                return
            }
            drag.axis = dx >= dy ? .horizontal : .vertical
            drag.rawValue = drag.axis == .horizontal ? log2(initial.frequency) : initial.gainDB
        }
        let speed = drag.inFineMode ? 0.25 : 1
        let horizontal = drag.axis == .horizontal
        let delta = horizontal
            ? Double((point.x - drag.lastPoint.x) / drag.size.width) * log2(1000)
            : Double((drag.lastPoint.y - point.y) / drag.size.height) * 24
        var events: [EQHapticEvent] = []
        if delta.isFinite, delta != 0 {
            let range = horizontal ? log2(20)...log2(20_000) : Self.gainRange
            let raw = drag.rawValue + delta * speed
            drag.rawValue = raw
            let bounded = Self.clamp(raw, to: range)
            let band = bands[drag.band]
            if horizontal {
                let next = Self.quantizedFrequency(pow(2, bounded))
                events = Self.crossings(from: band.frequency, to: next, ticks: Self.frequencyTicks).map { _ in .frequencyTick }
                values.bands[drag.band].frequency = next
            } else {
                let next = abs(bounded) <= 0.3 + 1e-10 ? 0 : Self.quantizedGain(bounded)
                let ticks = (-12...12).map(Double.init)
                events = Self.crossings(from: band.gainDB, to: next, ticks: ticks).map { $0 == 0 ? .zeroDetent : .gainTick }
                values.bands[drag.band].gainDB = next
            }
            let limit = raw <= range.lowerBound ? range.lowerBound : raw >= range.upperBound ? range.upperBound : nil
            if let limit, limit != drag.limit { events.append(.limit) }
            drag.limit = limit
        }
        drag.lastPoint = point
        self.drag = drag
        for event in events { haptics?.emit(event) }
    }

    private static func crossings(from old: Double, to new: Double, ticks: [Double]) -> [Double] {
        if new > old { return ticks.filter { old < $0 && $0 <= new } }
        return ticks.reversed().filter { new <= $0 && $0 < old }
    }

    func endDrag() {
        guard let drag else { return }
        self.drag = nil
        recordChange(from: drag.initial)
    }

    func cancelDrag() {
        guard let drag else { return }
        values = drag.initial
        self.drag = nil
    }
}
