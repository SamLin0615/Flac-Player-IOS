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

    enum RouteKind: Hashable {
        case external, builtInHeadphones, builtInSpeakers, manualOnly, airPlay, display
    }

    enum Transport: Hashable {
        case usb, thunderbolt, fireWire, bluetooth, builtIn, other

        var isWiredExternal: Bool {
            self == .usb || self == .thunderbolt || self == .fireWire
        }
    }

    struct RouteDevice: Hashable {
        let uid: String
        let id: UInt32
        let kind: RouteKind
        let transport: Transport

        init(uid: String, id: UInt32, kind: RouteKind, transport: Transport = .other) {
            self.uid = uid
            self.id = id
            self.kind = kind
            self.transport = transport
        }

        func allowsHog(enabled: Bool) -> Bool {
            enabled && kind == .external && transport.isWiredExternal
        }
    }

    struct RouteTarget: Equatable {
        let device: RouteDevice
        let jackConnected: Bool
    }

    enum RouteEvent {
        case snapshot([RouteDevice], jacks: [String: Bool], deviceIDs: Set<UInt32>? = nil)
        case evaluate
        case pick(String?)
        case exclusiveChanged(Bool)
        case startFailed(uid: String, generation: UInt64)
        case probeSucceeded(ProbeTarget)
        case resetFailures
    }

    enum RouteAction: Equatable {
        case bind(RouteTarget?, dropOutput: Bool)
        case changeExclusive(Bool)
    }

    @discardableResult
    static func replaceBinding(releaseHog: () -> Bool, bind: () -> Void) -> Bool {
        guard releaseHog() else { return false }
        bind()
        return true
    }

    struct Router {
        private(set) var manualUID: String?
        private(set) var target: RouteTarget?
        private(set) var reason = "no physical output"
        private(set) var topologyGeneration: UInt64 = 0
        private(set) var deviceIDs: Set<UInt32> = []
        private var devices: [RouteDevice] = []
        private var jacks: [String: Bool] = [:]
        private var connectionOrder: [String: Int] = [:]
        private var jackConnectionOrder: Int?
        private var sequence = 0
        private var hasSnapshot = false
        private var activeRouteWasLost = false
        private var failedUIDs: Set<String> = []

        init(manualUID: String?) { self.manualUID = manualUID }

        mutating func invalidateBinding() { target = nil }

        mutating func receive(_ event: RouteEvent) -> [RouteAction] {
            switch event {
            case .snapshot(let current, let jackStates, let allIDs):
                let ids = allIDs ?? Set(current.map(\.id))
                if Set(devices) != Set(current) || jacks != jackStates || deviceIDs != ids {
                    topologyGeneration += 1
                    failedUIDs.removeAll()
                }
                deviceIDs = ids
                let previousJack = jackTarget
                if hasSnapshot {
                    let previous = Dictionary(uniqueKeysWithValues: devices.filter { $0.kind == .external }.map { ($0.uid, $0.id) })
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
                if let uid { failedUIDs.remove(uid) }
                return evaluate(explicitPick: true)
            case .exclusiveChanged(let enabled):
                return evaluate() + [.changeExclusive(enabled)]
            case .startFailed(let uid, let generation):
                if generation == topologyGeneration { failedUIDs.insert(uid) }
                return evaluate()
            case .probeSucceeded(let probe):
                guard probe == preferredProbe else { return evaluate() }
                failedUIDs.remove(probe.device.uid)
                return evaluate()
            case .resetFailures:
                failedUIDs.removeAll()
                return evaluate()
            }
        }

        func isAvailable(_ route: RouteTarget) -> Bool {
            guard devices.contains(route.device), isEligible(route.device) else { return false }
            return route.device.kind != .builtInSpeakers || !route.jackConnected || jackConnected(for: route.device)
        }

        private func jackConnected(for device: RouteDevice) -> Bool {
            if let connected = jacks[device.uid] { return connected }
            if device.kind == .builtInHeadphones { return true }
            return jacks.values.contains(true)
        }

        private func isEligible(_ device: RouteDevice) -> Bool {
            device.kind != .builtInHeadphones || jackConnected(for: device)
        }

        private var jackTarget: RouteDevice? { jackTarget(in: devices) }

        private func jackTarget(in candidates: [RouteDevice]) -> RouteDevice? {
            candidates.filter { $0.kind == .builtInHeadphones && isEligible($0) }.max { $0.id < $1.id } ??
                candidates.filter { $0.kind == .builtInSpeakers && jacks[$0.uid] == true }.max { $0.id < $1.id }
        }

        var preferredProbe: ProbeTarget? {
            guard let target, let preferred = preferredRoute(allowFailed: true).device,
                  target.device.uid != preferred.uid, failedUIDs.contains(preferred.uid) else { return nil }
            return ProbeTarget(device: preferred, generation: topologyGeneration)
        }

        private func preferredRoute(allowFailed: Bool = false, explicitPick: Bool = false) -> (device: RouteDevice?, reason: String) {
            let candidates = allowFailed ? devices : devices.filter { !failedUIDs.contains($0.uid) }
            let manual = (explicitPick ? devices : candidates).first { $0.uid == manualUID && isEligible($0) }
            let external = candidates.filter { $0.kind == .external }.max {
                let left = connectionOrder[$0.uid] ?? 0
                let right = connectionOrder[$1.uid] ?? 0
                return left == right ? $0.id < $1.id : left < right
            }
            let jack = jackTarget(in: candidates)
            let externalOrder = external.flatMap { connectionOrder[$0.uid] } ?? 0
            let speakers = candidates.filter { $0.kind == .builtInSpeakers }.max { $0.id < $1.id }
            let useJack = jack != nil && (externalOrder == 0 || (jackConnectionOrder ?? 0) > externalOrder)
            let selected = manual ?? (useJack ? jack : external) ?? speakers
            let reason = manual != nil ? "manual selection" :
                     useJack ? "built-in jack connected" :
                     externalOrder != 0 ? "most recent external connection" :
                     external != nil ? "external output present at launch" :
                     speakers != nil ? "built-in speakers" :
                     failedUIDs.isEmpty ? "no physical output" : "no remaining Automatic output"
            return (selected, reason)
        }

        private mutating func evaluate(explicitPick: Bool = false) -> [RouteAction] {
            let selection = preferredRoute(explicitPick: explicitPick)
            reason = selection.reason
            let next = selection.device.map {
                RouteTarget(device: $0, jackConnected: $0.kind == .builtInSpeakers && jackConnected(for: $0))
            }
            guard next != target || activeRouteWasLost else { return [] }
            let drop = activeRouteWasLost
            target = next
            activeRouteWasLost = false
            return [.bind(next, dropOutput: drop)]
        }
    }

    struct ProbeTarget: Equatable {
        let device: RouteDevice
        let generation: UInt64
    }

    struct ProbeSchedule {
        private(set) var target: ProbeTarget?
        private var delayIndex = 0

        mutating func nextDelay(for target: ProbeTarget) -> Int {
            if self.target != target {
                self.target = target
                delayIndex = 0
            }
            let delays = [2, 5, 10]
            let delay = delays[delayIndex]
            delayIndex = min(delayIndex + 1, delays.count - 1)
            return delay
        }

        mutating func cancel() { self = ProbeSchedule() }
    }

    static func startRetryDelay(afterAttempt attempt: Int) -> Int? {
        let delays = [100, 250, 500, 1_000]
        return delays.indices.contains(attempt) ? delays[attempt] : nil
    }

    struct MuteState {
        struct Output: Hashable {
            let uid: String
            let id: UInt32
        }

        private var present: Set<Output> = []
        private var muted: Set<Output> = []
        private var preparedTarget: Output?
        private(set) var waitingForStart = false

        mutating func beginSwitch() {
            preparedTarget = nil
            deferReconciliation()
        }

        mutating func deferReconciliation() { waitingForStart = true }
        mutating func finishTransition() { waitingForStart = false }

        mutating func prepareTarget(_ target: Output, restore: () -> Bool) -> Bool {
            guard preparedTarget != target else { return true }
            guard restore() else { return false }
            preparedTarget = target
            muted.remove(target)
            present.insert(target)
            return true
        }

        mutating func reconcile(_ outputs: Set<Output>, hoggedUID: String?) -> (mute: Set<Output>, restore: Set<Output>) {
            guard !waitingForStart else { return ([], []) }
            let desired: Set<Output> = if let hoggedUID { outputs.filter { $0.uid != hoggedUID } } else { [] }
            let restore = muted.union(outputs.subtracting(present)).intersection(outputs).subtracting(desired)
            let mute = desired.subtracting(muted)
            present = outputs
            muted = desired
            return (mute, restore)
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

    mutating func restore(uid: String, read: (Control) -> UInt32?, write: (Control, UInt32) -> Bool) -> [Control] {
        var restored: [Control] = []
        for control in controls(for: uid) {
            guard let value = read(control) else { continue }
            if value != control.priorValue {
                guard write(control, value), read(control) == control.priorValue else { continue }
            }
            remove(control)
            restored.append(control)
        }
        return restored
    }
}
