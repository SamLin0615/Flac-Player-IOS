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

    enum RouteKind: Equatable {
        case external, builtInHeadphones, builtInSpeakers, manualOnly, airPlay
    }

    struct RouteDevice: Equatable {
        let uid: String
        let id: UInt32
        let kind: RouteKind

        func shouldMute(whileHogging activeUID: String) -> Bool {
            uid != activeUID
        }
    }

    struct RouteTarget: Equatable {
        let device: RouteDevice
        let jackConnected: Bool
    }

    enum RouteEvent {
        case snapshot([RouteDevice], jacks: [String: Bool])
        case evaluate
        case pick(String?)
        case exclusiveChanged(Bool)
        case startFailed(alreadyRetried: Bool)
    }

    enum RouteAction: Equatable {
        case bind(RouteTarget?, dropOutput: Bool)
        case changeExclusive(Bool)
    }

    struct Router {
        private(set) var manualUID: String?
        private(set) var target: RouteTarget?
        private(set) var reason = "no physical output"
        private var devices: [RouteDevice] = []
        private var jacks: [String: Bool] = [:]
        private var connectionOrder: [String: Int] = [:]
        private var jackConnectionOrder: Int?
        private var sequence = 0
        private var hasSnapshot = false
        private var activeRouteWasLost = false
        private var recoveringAutomatically = false

        init(manualUID: String?) { self.manualUID = manualUID }

        mutating func invalidateBinding() { target = nil }

        mutating func receive(_ event: RouteEvent) -> [RouteAction] {
            switch event {
            case .snapshot(let current, let jackStates):
                if devices != current || jacks != jackStates { recoveringAutomatically = false }
                let previousJack = jackTarget
                if hasSnapshot {
                    let previous = Dictionary(uniqueKeysWithValues: devices.map { ($0.uid, $0.id) })
                    let external = current.filter { $0.kind == .external }
                    let present = Set(external.map(\.uid))
                    connectionOrder = connectionOrder.filter { present.contains($0.key) }
                    for device in external.sorted(by: { $0.id < $1.id }) where previous[device.uid] != device.id {
                        sequence += 1
                        connectionOrder[device.uid] = sequence
                    }
                }
                devices = current
                jacks = jackStates
                if jackTarget == nil {
                    jackConnectionOrder = nil
                } else if hasSnapshot && jackTarget != previousJack {
                    sequence += 1
                    jackConnectionOrder = sequence
                }
                hasSnapshot = true
                if let target, !isAvailable(target) { activeRouteWasLost = true }
                return []
            case .evaluate:
                return evaluate()
            case .pick(let uid):
                manualUID = uid
                recoveringAutomatically = false
                return evaluate()
            case .exclusiveChanged(let enabled):
                return evaluate() + [.changeExclusive(enabled)]
            case .startFailed(let alreadyRetried):
                guard !alreadyRetried else { return [] }
                recoveringAutomatically = true
                return evaluate(force: true)
            }
        }

        func isAvailable(_ route: RouteTarget) -> Bool {
            guard devices.contains(route.device), isEligible(route.device) else { return false }
            return route.device.kind != .builtInSpeakers || !route.jackConnected || jackConnected(for: route.device)
        }

        private func jackConnected(for device: RouteDevice) -> Bool {
            if let connected = jacks[device.uid] { return connected }
            return jacks.values.contains(true) || (jacks.isEmpty && device.kind == .builtInHeadphones)
        }

        private func isEligible(_ device: RouteDevice) -> Bool {
            device.kind != .builtInHeadphones || jackConnected(for: device)
        }

        private var jackTarget: RouteDevice? {
            devices.filter { $0.kind == .builtInHeadphones && isEligible($0) }.max { $0.id < $1.id } ??
                devices.filter { $0.kind == .builtInSpeakers && jacks[$0.uid] == true }.max { $0.id < $1.id }
        }

        private mutating func evaluate(force: Bool = false) -> [RouteAction] {
            let manual = recoveringAutomatically ? nil : devices.first { $0.uid == manualUID && isEligible($0) }
            let external = devices.filter { $0.kind == .external }.max {
                let left = connectionOrder[$0.uid] ?? 0
                let right = connectionOrder[$1.uid] ?? 0
                return left == right ? $0.id < $1.id : left < right
            }
            let jack = jackTarget
            let externalOrder = external.flatMap { connectionOrder[$0.uid] } ?? 0
            let speakers = devices.filter { $0.kind == .builtInSpeakers }.max { $0.id < $1.id }
            let useJack = jack != nil && (externalOrder == 0 || (jackConnectionOrder ?? 0) > externalOrder)
            let selected = manual ?? (useJack ? jack : external) ?? speakers
            let next = selected.map {
                RouteTarget(device: $0, jackConnected: $0.kind == .builtInSpeakers && jackConnected(for: $0))
            }
            reason = manual != nil ? "manual selection" :
                     useJack ? "built-in jack connected" :
                     externalOrder != 0 ? "most recent external connection" :
                     external != nil ? "external output present at launch" :
                     speakers != nil ? "built-in speakers" : "no physical output"
            if force { reason = "start retry: " + reason }
            guard next != target || activeRouteWasLost || (force && next != nil) else { return [] }
            let drop = activeRouteWasLost
            target = next
            activeRouteWasLost = false
            return [.bind(next, dropOutput: drop)]
        }
    }
}

struct OutputMuteLedger: Codable {
    struct Control: Codable, Hashable {
        static let outputScope: UInt32 = 0x6F757470
        let uid: String
        let scope: UInt32
        let element: UInt32
        let priorValue: UInt32

        init(uid: String, scope: UInt32 = Self.outputScope, element: UInt32, priorValue: UInt32 = 0) {
            self.uid = uid
            self.scope = scope
            self.element = element
            self.priorValue = priorValue
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            uid = try fields.decode(String.self, forKey: .uid)
            scope = try fields.decodeIfPresent(UInt32.self, forKey: .scope) ?? Self.outputScope
            element = try fields.decode(UInt32.self, forKey: .element)
            priorValue = try fields.decodeIfPresent(UInt32.self, forKey: .priorValue) ?? 0
        }
    }

    private(set) var controls: Set<Control> = []

    mutating func record(_ control: Control) { controls.insert(control) }
    mutating func remove(_ control: Control) { controls.remove(control) }
    func controls(for uid: String) -> Set<Control> { controls.filter { $0.uid == uid } }

    mutating func restore(uid: String, read: (Control) -> UInt32?, write: (Control) -> Bool) -> [Control] {
        var restored: [Control] = []
        for control in controls(for: uid) {
            guard let value = read(control) else { continue }
            if value != control.priorValue {
                guard write(control), read(control) == control.priorValue else { continue }
            }
            remove(control)
            restored.append(control)
        }
        return restored
    }
}
