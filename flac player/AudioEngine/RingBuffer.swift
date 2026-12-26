import Synchronization
import os
import Darwin
#if os(iOS)
import Foundation
#endif

enum AudioLog {
    static let logger = OSLog(subsystem: "sam.flac-player", category: "audio")

    static func event(_ name: String, position: Double, detail: String = "") {
        os_log("%{public}@ position=%.6f s %{public}@", log: logger, type: .default, name, position, detail)
    }

    #if os(iOS)
    private static let mainCalls = Mutex(AudioCallHistory())

    static func activity(_ name: String) {
        os_log("%{public}@ hostTime=%llu main=%d", log: logger, type: .default,
               name, mach_absolute_time(), Thread.isMainThread ? 1 : 0)
    }

    static func api<T>(_ name: String, _ operation: () throws -> T) rethrows -> T {
        let start = mach_absolute_time()
        let main = Thread.isMainThread
        if main { mainCalls.withLock { $0.append(name: name, time: start) } }
        os_log("audio API begin %{public}@ hostTime=%llu main=%d", log: logger, type: .default, name, start, main ? 1 : 0)
        defer {
            os_log("audio API end %{public}@ hostTime=%llu main=%d", log: logger, type: .default, name, mach_absolute_time(), main ? 1 : 0)
        }
        return try operation()
    }

    static func lastMainCall(before time: UInt64, secondsPerTick: Double) -> String {
        guard let call = mainCalls.withLock({ $0.last(atOrBefore: time) }) else { return "none in retained history" }
        return "\(call.name) (\(Double(time - call.time) * secondsPerTick * 1000) ms before)"
    }
    #else
    @inline(__always)
    static func api<T>(_ name: String, _ operation: () throws -> T) rethrows -> T { try operation() }
    #endif
}

#if os(iOS)
enum AudioDiagnostics {
    static let key = "AudioDiagnostics.enabled"
    static let enabled = Atomic<Bool>(false)
    static func setEnabled(_ value: Bool) { enabled.store(value, ordering: .relaxed) }
}

enum AudioABTest: String, CaseIterable, Identifiable {
    case routePicker, signalPathQueries, nowPlayingUpdates, waveform, playerBlur

    var id: Self { self }
    var key: String { "AudioABTest.\(rawValue)" }
    var disabled: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: key)
        #else
        false
        #endif
    }

    var label: String {
        switch self {
        case .routePicker: "Disable Now Playing AirPlay picker"
        case .signalPathQueries: "Disable signal-path route and volume queries"
        case .nowPlayingUpdates: "Disable system Now Playing updates"
        case .waveform: "Disable waveform computation"
        case .playerBlur: "Disable Now Playing blur and material"
        }
    }
}
#endif

struct AudioCallHistory {
    private var calls: [(name: String, time: UInt64)] = []

    mutating func append(name: String, time: UInt64) {
        calls.append((name, time))
        if calls.count > 512 { calls.removeFirst(128) }
    }

    func last(atOrBefore time: UInt64) -> (name: String, time: UInt64)? {
        calls.last { $0.time <= time }
    }
}

struct RenderStallTracker {
    struct Stall {
        let start: UInt64
        let wallGap: Double
        var lostFrames: Double
    }

    private var previousEntry: UInt64?
    private var previousFrames: UInt32 = 0
    private var pending: Stall?

    mutating func inspect(entry: UInt64, frames: UInt32, rate: Double, secondsPerTick: Double,
                          sampleGap: Double) -> Stall? {
        defer { previousEntry = entry; previousFrames = frames }
        guard let previousEntry, entry >= previousEntry, previousFrames > 0, rate > 0, secondsPerTick > 0 else { return nil }
        let expected = Double(previousFrames) / rate
        let wallGap = Double(entry - previousEntry) * secondsPerTick
        if wallGap > expected * 1.25 {
            let completed = pending
            let expectedTicks = UInt64(expected / secondsPerTick)
            pending = Stall(start: min(entry, previousEntry &+ expectedTicks), wallGap: wallGap,
                            lostFrames: sampleGap.isFinite ? max(0, sampleGap) : 0)
            return completed
        }
        if wallGap < expected * 0.75, pending != nil {
            if sampleGap.isFinite { pending?.lostFrames += max(0, sampleGap) }
            return nil
        }
        defer { pending = nil }
        return pending
    }
}

struct SampleStepDetector {
    private var previousInput: Float = 0
    private var previousOutput: Float = 0
    private var average: Float = 0
    private var hasPrevious = false
    private var maxStepRatio: Double = 0
    private var maxDifference: Float = -.infinity

    mutating func takeWindow() -> (ratio: Double, difference: Float?) {
        let result = (maxStepRatio, maxDifference.isFinite ? maxDifference : nil)
        maxStepRatio = 0
        maxDifference = -.infinity
        return result
    }

    mutating func inspect(input: Float, output: Float) -> (input: Float, output: Float, average: Float)? {
        let inputStep = abs(input - previousInput)
        let outputStep = abs(output - previousOutput)
        let baseline = average
        let flagged = hasPrevious && outputStep > 12 * max(baseline, 0.004)
        if hasPrevious {
            let denominator = baseline > 0 ? Double(baseline) : 0.004
            if Double(outputStep) > maxStepRatio * denominator {
                maxStepRatio = Double(outputStep) / denominator
            }
            maxDifference = max(maxDifference, outputStep - inputStep)
            average += (outputStep - average) / 128
        }
        hasPrevious = true
        previousInput = input
        previousOutput = output
        return flagged ? (inputStep, outputStep, baseline) : nil
    }
}

struct RenderTimestampContinuity {
    private var sampleTime: Double?
    private var hostTime: UInt64?
    private var frames: UInt32 = 0

    mutating func inspect(sampleTime: Double?, hostTime: UInt64?, frames: UInt32,
                          rate: Double, secondsPerTick: Double) -> (gap: Double, expected: Double, lateInterval: Double?) {
        var gap = 0.0
        if let previous = self.sampleTime, let sampleTime {
            gap = sampleTime - (previous + Double(self.frames))
        }
        let expected = Double(self.frames) / rate
        var interval: Double?
        if let previous = self.hostTime, let hostTime, expected > 0, secondsPerTick > 0 {
            let ticks = hostTime >= previous ? Double(hostTime - previous) : -Double(previous - hostTime)
            let actual = ticks * secondsPerTick
            if abs(actual - expected) > expected * 0.25 { interval = actual }
        }
        self.sampleTime = sampleTime
        self.hostTime = hostTime
        self.frames = frames
        return (gap, expected, interval)
    }
}

func slowRenderDuration(entry: UInt64, exit: UInt64, secondsPerTick: Double, bufferDuration: Double) -> Double? {
    guard exit >= entry, secondsPerTick > 0, bufferDuration > 0 else { return nil }
    let duration = Double(exit - entry) * secondsPerTick
    return duration > bufferDuration * 0.25 ? duration : nil
}

struct CallbackCost {
    private(set) var frames: Int64 = 0
    private var count = 0
    private var seconds = 0.0
    private var peak = 0.0
    private var peakFraction = 0.0

    mutating func record(duration: Double, frames: UInt32, rate: Double) {
        guard frames > 0, rate > 0 else { return }
        self.frames += Int64(frames)
        count += 1
        seconds += duration
        peak = max(peak, duration)
        peakFraction = max(peakFraction, duration * rate / Double(frames))
    }

    func snapshot(rate: Double, ioBuffer: Double, underruns: Int64, stalls: Int64) -> Snapshot {
        Snapshot(avgMs: count > 0 ? seconds * 1000 / Double(count) : 0,
                 avgPct: frames > 0 ? seconds * rate * 100 / Double(frames) : 0,
                 maxMs: peak * 1000, maxPct: peakFraction * 100,
                 ioBufferMs: ioBuffer * 1000, underruns: underruns, stalls: stalls)
    }

    struct Snapshot {
        let avgMs: Double
        let avgPct: Double
        let maxMs: Double
        let maxPct: Double
        let ioBufferMs: Double
        let underruns: Int64
        let stalls: Int64
    }
}

final class RenderAudioEvents: @unchecked Sendable {
    enum Kind: Int {
        case eqSwap, eqReset, declickCompleted, fadeCompleted, outputStep, sampleTimeGap, hostTimeDeviation, detectorHeartbeat
        case slowCallback, ioThreadScheduling, ioStall
    }
    private struct Event {
        var kind = Kind.eqSwap
        var hostTime: UInt64 = 0
        var position: Double = 0
        var value: Int64 = 0
        var step: Float = 0
        var average: Float = 0
        var inputStep: Float = 0
        var flags: UInt8 = 0
        var measurement: Double = 0
        var reference: Double = 0
        var entryHostTime: UInt64 = 0
        var lostFrames: Double = 0
        var cost: CallbackCost.Snapshot?
    }
    private static let capacity = 64
    private let storage = UnsafeMutablePointer<Event>.allocate(capacity: capacity)
    private let write = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    private let lost = Atomic<Int>(0)

    init() { storage.initialize(repeating: Event(), count: Self.capacity) }
    deinit { storage.deinitialize(count: Self.capacity); storage.deallocate() }

    func record(_ kind: Kind, position: Double, value: Int64 = 0, step: Float = 0, average: Float = 0,
                inputStep: Float = 0, flags: UInt8 = 0, measurement: Double = 0, reference: Double = 0,
                hostTime: UInt64? = nil, entryHostTime: UInt64 = 0, lostFrames: Double = 0,
                cost: CallbackCost.Snapshot? = nil) {
        let index = write.load(ordering: .relaxed)
        guard index &- read.load(ordering: .acquiring) < Self.capacity else {
            _ = lost.wrappingAdd(1, ordering: .relaxed)
            return
        }
        storage[index & (Self.capacity - 1)] = Event(kind: kind, hostTime: hostTime ?? mach_absolute_time(),
                                                    position: position, value: value, step: step, average: average,
                                                    inputStep: inputStep, flags: flags,
                                                    measurement: measurement, reference: reference,
                                                    entryHostTime: entryHostTime, lostFrames: lostFrames, cost: cost)
        write.store(index &+ 1, ordering: .releasing)
    }

    func drain(position: Double) {
        var index = read.load(ordering: .relaxed)
        let end = write.load(ordering: .acquiring)
        while index != end {
            let event = storage[index & (Self.capacity - 1)]
            index &+= 1
            let detail: String
            switch event.kind {
            case .outputStep:
                detail = "channel=\(event.value) inputStep=\(event.inputStep) outputStep=\(event.step) avgStep=\(event.average) declick=\(event.flags & 1 != 0) fade=\(event.flags & 2 != 0) eqTransition=\(event.flags & 4 != 0)"
            case .sampleTimeGap:
                detail = "sampleTimeGap=\(event.measurement) frames"
            case .hostTimeDeviation:
                detail = "expectedInterval=\(event.reference) s actualInterval=\(event.measurement) s"
            case .detectorHeartbeat:
                let stats = "framesInspected=\(event.value) maxStepRatio=\(event.measurement) maxOutputMinusInputStep=\(event.reference)"
                if let cost = event.cost {
                    detail = "\(stats) avgCallbackMs=\(cost.avgMs) avgCallbackPct=\(cost.avgPct) maxCallbackMs=\(cost.maxMs) maxCallbackPct=\(cost.maxPct) ioBufferMs=\(cost.ioBufferMs) underruns=\(cost.underruns) stalls=\(cost.stalls)"
                } else { detail = stats }
            case .slowCallback:
                detail = "entryHostTime=\(event.entryHostTime) exitHostTime=\(event.hostTime) durationMs=\(event.measurement * 1000) bufferDurationMs=\(event.reference * 1000)"
            case .ioThreadScheduling:
                detail = Self.schedulingDetails(thread: thread_t(event.value))
            #if os(iOS)
            case .ioStall:
                let call = AudioLog.lastMainCall(before: event.entryHostTime, secondsPerTick: event.reference)
                AudioLog.activity("IO stall: start hostTime=\(event.entryHostTime), wall gap=\(event.measurement * 1000) ms, frames lost=\(event.lostFrames), last main-thread audio API call before it=\(call)")
                continue
            #endif
            default:
                detail = "value=\(event.value)"
            }
            let name = event.kind == .detectorHeartbeat ? "detector heartbeat" : "render \(event.kind)"
            AudioLog.event(name, position: event.position, detail: "hostTime=\(event.hostTime) \(detail)")
        }
        read.store(index, ordering: .releasing)
        let dropped = lost.exchange(0, ordering: .relaxed)
        if dropped > 0 { AudioLog.event("render diagnostic overflow", position: position, detail: "count=\(dropped)") }
    }

    private static func schedulingDetails(thread: thread_t) -> String {
        var posixPolicy: Int32 = 0
        var param = sched_param()
        let posixStatus = pthread_from_mach_thread_np(thread).map {
            pthread_getschedparam($0, &posixPolicy, &param)
        } ?? ESRCH
        var info = thread_extended_info_data_t()
        let infoCount = MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(infoCount)
        let infoStatus = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: infoCount) {
                thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
            }
        }
        var policy = thread_time_constraint_policy_data_t()
        let policyCount = MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.stride
        count = mach_msg_type_number_t(policyCount)
        var isDefault: boolean_t = 0
        let policyStatus = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: policyCount) {
                thread_policy_get(thread, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, &count, &isDefault)
            }
        }
        let priority = infoStatus == KERN_SUCCESS
            ? "policy=\(info.pth_policy) currentPriority=\(info.pth_curpri) basePriority=\(info.pth_priority) maxPriority=\(info.pth_maxpriority)"
            : "threadInfoStatus=\(infoStatus)"
        let constraint = policyStatus == KERN_SUCCESS
            ? "timeConstraintDefault=\(isDefault != 0) periodTicks=\(policy.period) computationTicks=\(policy.computation) constraintTicks=\(policy.constraint) preemptible=\(policy.preemptible != 0)"
            : "timeConstraintStatus=\(policyStatus)"
        let posix = posixStatus == 0 ? "posixPolicy=\(posixPolicy) posixPriority=\(param.sched_priority)"
            : "posixSchedulingStatus=\(posixStatus)"
        return "threadPort=\(thread) \(posix) \(priority) \(constraint)"
    }
}

final class RingBuffer: @unchecked Sendable {
    let channels: Int
    let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let readIndex = Atomic<Int64>(0)
    private let writeIndex = Atomic<Int64>(0)

    init(capacityInFrames: Int, channels: Int) {
        precondition(capacityInFrames > 0 && channels > 0)
        self.capacity = capacityInFrames
        self.channels = channels
        samples = .allocate(capacity: capacityInFrames * channels)
        samples.initialize(repeating: 0, count: capacityInFrames * channels)
    }

    deinit {
        samples.deinitialize(count: capacity * channels)
        samples.deallocate()
    }

    // Producer only.
    var availableSpace: Int {
        capacity - Int(producerIndex - readIndex.load(ordering: .acquiring))
    }
    func refillDelay(availableSpace: Int, sampleRate: Double) -> Double {
        Double(max(0, capacity - availableSpace - capacity / 2)) / sampleRate
    }
    var producerIndex: Int64 { writeIndex.load(ordering: .relaxed) }

    func bufferedFrames(from boundary: Int64) -> Int64 {
        max(0, writeIndex.load(ordering: .acquiring) - max(boundary, readIndex.load(ordering: .acquiring)))
    }

    @discardableResult
    func write(_ source: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int) -> Int {
        let write = producerIndex
        let count = min(count, availableSpace)
        guard count > 0 else { return 0 }
        let offset = Int(write % Int64(capacity))
        let first = min(capacity - offset, count)
        for channel in 0..<channels {
            let plane = samples + channel * capacity
            (plane + offset).update(from: source[channel], count: first)
            if first < count { plane.update(from: source[channel] + first, count: count - first) }
        }
        writeIndex.store(write + Int64(count), ordering: .releasing)
        return count
    }

    // Consumer only. A flush marker is a producer index published before new samples.
    func discard(upTo index: Int64) {
        if index > readIndex.load(ordering: .relaxed) {
            readIndex.store(index, ordering: .releasing)
        }
    }

    var isEmpty: Bool { readIndex.load(ordering: .relaxed) == writeIndex.load(ordering: .acquiring) }
    var consumerIndex: Int64 { readIndex.load(ordering: .relaxed) }
    var readableFrames: Int { Int(writeIndex.load(ordering: .acquiring) - consumerIndex) }

    @discardableResult
    func read(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, destinationOffset: Int = 0) -> Int {
        let read = readIndex.load(ordering: .relaxed)
        let count = min(count, Int(writeIndex.load(ordering: .acquiring) - read))
        guard count > 0 else { return 0 }
        let offset = Int(read % Int64(capacity))
        let first = min(capacity - offset, count)
        for channel in 0..<channels {
            let plane = samples + channel * capacity
            let output = destination[channel] + destinationOffset
            output.update(from: plane + offset, count: first)
            if first < count { (output + first).update(from: plane, count: count - first) }
        }
        readIndex.store(read + Int64(count), ordering: .releasing)
        return count
    }
}

// One writer; readers take a bounded attempt and never wait for a publication.
final class FrameCommand: Sendable {
    private let version = Atomic<Int64>(2)
    private let frames: Atomic<Int64>

    init(_ frames: Int64) { self.frames = Atomic(frames) }

    func publish(_ value: Int64) {
        let next = version.load(ordering: .sequentiallyConsistent) + 2
        version.store(next - 1, ordering: .sequentiallyConsistent)
        frames.store(value, ordering: .sequentiallyConsistent)
        version.store(next, ordering: .sequentiallyConsistent)
    }

    func load() -> (generation: Int64, frames: Int64)? {
        let start = version.load(ordering: .sequentiallyConsistent)
        guard start.isMultiple(of: 2) else { return nil }
        let value = frames.load(ordering: .sequentiallyConsistent)
        guard version.load(ordering: .sequentiallyConsistent) == start else { return nil }
        return (start, value)
    }
}

final class DeclickRamp: @unchecked Sendable {
    private let command = FrameCommand(0)
    private let completed = Atomic<Int64>(0)
    private var applied: Int64 = 0
    private var gain: Float = 1
    private var step: Float = 0
    private var target: Float = 1
    private var remaining = 0
    var renderCompletion: Int64 = 0
    private(set) var renderRampFrames = 0

    func request(up: Bool, frames: Int) {
        command.publish(Int64(up ? frames : -frames))
    }

    var isSilent: Bool {
        guard let next = command.load(), next.frames < 0 else { return false }
        return completed.load(ordering: .acquiring) == next.generation
    }

    func process(_ output: UnsafePointer<UnsafeMutablePointer<Float>>, channels: Int, frames: Int, ready: Bool = true) {
        renderRampFrames = 0
        if let next = command.load(), next.generation != applied {
            if next.frames > 0 && !ready {
                for channel in 0..<channels { output[channel].update(repeating: 0, count: frames) }
                return
            }
            applied = next.generation
            remaining = Int(abs(next.frames))
            if remaining > 0 {
                target = next.frames > 0 ? 1 : 0
                if next.frames > 0 { gain = 0 }
                step = (target - gain) / Float(remaining)
            }
        }
        let moving = min(remaining, frames)
        renderRampFrames = moving
        if moving > 0 {
            for frame in 0..<moving {
                remaining -= 1
                gain = remaining == 0 ? target : gain + step
                for channel in 0..<channels { output[channel][frame] *= gain }
            }
            if remaining == 0 { renderCompletion = applied }
        }
        if remaining == 0 && gain == 0 {
            for channel in 0..<channels { (output[channel] + moving).update(repeating: 0, count: frames - moving) }
            completed.store(applied, ordering: .releasing)
        }
    }
}

final class PCMTransport: @unchecked Sendable {
    let ring: RingBuffer
    let seek: FrameCommand
    let fade = FrameCommand(0)
    let gain = Atomic<UInt32>(Float(1).bitPattern)
    let playedFrames: Atomic<Int64>
    let dropouts = Atomic<Int64>(0)
    private let flushIndex = Atomic<Int64>(0)
    private let flushGeneration = Atomic<Int64>(0)
    private let readyGeneration = Atomic<Int64>(0)
    private let eofGeneration = Atomic<Int64>(0)
    private let endedGeneration = Atomic<Int64>(0)
    private let elapsedFrames: Atomic<Int64>
    private let elapsedGeneration = Atomic<Int64>(0)
    private let finishedFadeGeneration = Atomic<Int64>(0)
    private let boundaryState = Atomic<Int64>(0)
    private let boundaryToken = Atomic<Int64>(0)
    private let boundaryGeneration = Atomic<Int64>(0)
    private let boundaryIndex = Atomic<Int64>(0)
    private let boundaryGain = Atomic<UInt32>(0)
    let crossedToken = Atomic<Int64>(0)
    let previousPlayedFrames = Atomic<Int64>(0)
    // Consumer-owned.
    private var appliedSeek: Int64 = 0
    private var appliedFade: Int64 = 0
    private var fadeTotal: Int64 = 0
    private var fadeRemaining: Int64 = 0
    private(set) var renderFadeFrames = 0
    private(set) var renderStartFrame: Int64 = 0
    private(set) var renderBoundaryOffset: Int?
    private var appliedBoundary: Int64 = 0

    init(capacity: Int, channels: Int, position: Int64 = 0, played: Int64 = 0) {
        ring = RingBuffer(capacityInFrames: capacity, channels: channels)
        seek = FrameCommand(position)
        elapsedFrames = Atomic(position)
        playedFrames = Atomic(played)
    }

    var position: Int64 {
        guard let request = seek.load() else { return elapsedFrames.load(ordering: .relaxed) }
        return elapsedGeneration.load(ordering: .acquiring) == request.generation
            ? elapsedFrames.load(ordering: .relaxed) : request.frames
    }
    var ended: Bool { seek.load()?.generation == endedGeneration.load(ordering: .acquiring) }
    var fadeFinished: Bool { fade.load()?.generation == finishedFadeGeneration.load(ordering: .acquiring) }
    var fading: Bool { (fade.load()?.frames ?? 0) > 0 }
    var renderGeneration: Int64 { appliedSeek }
    var renderFadeCompletion: Int64 { finishedFadeGeneration.load(ordering: .relaxed) }
    func hasAppliedSeek(_ generation: Int64) -> Bool {
        elapsedGeneration.load(ordering: .acquiring) == generation
    }
    var isReadyToRender: Bool { seek.load()?.generation == readyGeneration.load(ordering: .acquiring) }

    // Producer publishes the boundary before it writes any frames from the new position.
    func beginSeek(generation: Int64) {
        flushIndex.store(ring.producerIndex, ordering: .sequentiallyConsistent)
        flushGeneration.store(generation, ordering: .sequentiallyConsistent)
    }

    func markReady(generation: Int64) { readyGeneration.store(generation, ordering: .releasing) }
    func markEOF(generation: Int64) {
        eofGeneration.store(generation, ordering: .releasing)
        markReady(generation: generation)
    }

    // Reserve before the reader opens the file. A cancellation and a render crossing
    // compete on the same word; neither may overwrite the other's decision.
    func reserveBoundary(_ token: Int64) {
        boundaryState.store(token * 4, ordering: .releasing)
    }

    @discardableResult
    func cancelBoundary(_ token: Int64) -> Bool {
        boundaryState.compareExchange(expected: token * 4, desired: token * 4 + 1,
                                      ordering: .acquiringAndReleasing).exchanged
    }

    func hasCrossedBoundary(_ token: Int64) -> Bool {
        boundaryState.load(ordering: .acquiring) == token * 4 + 2 ||
            crossedToken.load(ordering: .acquiring) == token
    }

    func isBoundaryPending(_ token: Int64) -> Bool {
        boundaryState.load(ordering: .acquiring) == token * 4
    }

    func isBoundaryCancelled(_ token: Int64) -> Bool {
        boundaryState.load(ordering: .acquiring) == token * 4 + 1
    }

    // Producer only, before publishing any PCM from the next track.
    func stageBoundary(_ token: Int64, generation: Int64, gain: Float) {
        boundaryIndex.store(ring.producerIndex, ordering: .relaxed)
        boundaryGain.store(gain.bitPattern, ordering: .relaxed)
        boundaryGeneration.store(generation, ordering: .relaxed)
        boundaryToken.store(token, ordering: .releasing)
        markReady(generation: generation)
    }

    func boundaryDrainDelay(_ token: Int64, pullRate: Double) -> Double? {
        guard boundaryToken.load(ordering: .acquiring) == token else { return nil }
        return Double(max(0, boundaryIndex.load(ordering: .relaxed) - ring.consumerIndex)) / pullRate
    }

    func eofDrainDelay(generation: Int64, pullRate: Double) -> Double? {
        guard seek.load()?.generation == generation else { return nil }
        if endedGeneration.load(ordering: .acquiring) == generation { return 0 }
        let token = boundaryToken.load(ordering: .acquiring)
        if token > 0, boundaryGeneration.load(ordering: .relaxed) == generation,
           boundaryState.load(ordering: .acquiring) == token * 4 + 1 {
            return Double(max(0, boundaryIndex.load(ordering: .relaxed) - ring.consumerIndex)) / pullRate
        }
        guard eofGeneration.load(ordering: .acquiring) == generation else { return nil }
        let boundary = flushIndex.load(ordering: .sequentiallyConsistent)
        return Double(ring.bufferedFrames(from: boundary)) / pullRate
    }

    // Consumer only. Returns the number of PCM frames, excluding the zeroed tail.
    func pull(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int,
              decoded: UnsafeMutablePointer<Float>? = nil) -> Int {
        renderFadeFrames = 0
        renderBoundaryOffset = nil
        renderStartFrame = elapsedFrames.load(ordering: .relaxed)
        let count = readPCM(destination, frames: frames, decoded: decoded)
        if count < frames {
            for channel in 0..<ring.channels {
                (destination[channel] + count).update(repeating: 0, count: frames - count)
            }
        }
        return count
    }

    private func readPCM(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int,
                         decoded: UnsafeMutablePointer<Float>?) -> Int {
        guard let request = seek.load() else { return 0 }
        let generation = request.generation
        if appliedSeek != generation {
            guard flushGeneration.load(ordering: .sequentiallyConsistent) == generation else { return 0 }
            let index = flushIndex.load(ordering: .sequentiallyConsistent)
            guard seek.load()?.generation == generation else { return 0 }
            ring.discard(upTo: index)
            appliedSeek = generation
            elapsedFrames.store(request.frames, ordering: .relaxed)
            elapsedGeneration.store(generation, ordering: .releasing)
        }
        guard readyGeneration.load(ordering: .acquiring) == generation else { return 0 }
        renderStartFrame = elapsedFrames.load(ordering: .relaxed)
        guard endedGeneration.load(ordering: .relaxed) != generation else { return 0 }
        // Snapshot availability before the marker: any B frames in this snapshot
        // must have been published after the corresponding marker.
        let available = min(frames, ring.readableFrames)
        guard seek.load()?.generation == generation else { return 0 }
        if let command = fade.load(), command.generation != appliedFade {
            appliedFade = command.generation
            fadeTotal = command.frames
            fadeRemaining = command.frames
        }
        let token = boundaryToken.load(ordering: .acquiring)
        var count = 0
        if token > 0, token != appliedBoundary, boundaryGeneration.load(ordering: .relaxed) == generation {
            let distance = Int(max(0, boundaryIndex.load(ordering: .relaxed) - ring.consumerIndex))
            count = readSegment(destination, offset: 0, frames: min(distance, available), decoded: decoded)
            if count == distance && count < frames {
                let newGain = boundaryGain.load(ordering: .relaxed)
                previousPlayedFrames.store(playedFrames.load(ordering: .relaxed), ordering: .relaxed)
                if available > count,
                   boundaryState.compareExchange(expected: token * 4, desired: token * 4 + 2,
                                                 ordering: .acquiringAndReleasing).exchanged {
                    gain.store(newGain, ordering: .relaxed)
                    appliedBoundary = token
                    elapsedFrames.store(0, ordering: .relaxed)
                    playedFrames.store(0, ordering: .relaxed)
                    renderBoundaryOffset = count
                    count += readSegment(destination, offset: count, frames: available - count, decoded: decoded)
                    crossedToken.store(token, ordering: .releasing)
                } else if boundaryState.load(ordering: .relaxed) == token * 4 + 1 {
                    endedGeneration.store(generation, ordering: .releasing)
                    finishFade(frames: frames)
                    return count
                }
            }
        } else {
            count = readSegment(destination, offset: 0, frames: available, decoded: decoded)
        }
        if eofGeneration.load(ordering: .acquiring) == generation && ring.isEmpty {
            endedGeneration.store(generation, ordering: .releasing)
        } else if count < frames && seek.load()?.generation == generation {
            _ = dropouts.wrappingAdd(1, ordering: .relaxed)
        }
        finishFade(frames: frames)
        return count
    }

    private func readSegment(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, offset: Int, frames: Int,
                             decoded: UnsafeMutablePointer<Float>?) -> Int {
        guard frames > 0 else { return 0 }
        let count = ring.read(destination, count: frames, destinationOffset: offset)
        if let decoded, count > 0 {
            for channel in 0..<ring.channels {
                (decoded + channel * ring.capacity + offset).update(from: destination[channel] + offset, count: count)
            }
        }
        _ = elapsedFrames.wrappingAdd(Int64(count), ordering: .relaxed)
        _ = playedFrames.wrappingAdd(Int64(count), ordering: .relaxed)

        let gain = Float(bitPattern: gain.load(ordering: .relaxed))
        renderFadeFrames = max(renderFadeFrames, Int(min(Int64(offset + count), fadeRemaining)))
        if fadeTotal > 0 || gain != 1 {
            for channel in 0..<ring.channels {
                let output = destination[channel] + offset
                for frame in 0..<count {
                    let fade: Float = fadeTotal > 0 ? Float(max(0, fadeRemaining - Int64(offset + frame))) / Float(fadeTotal) : 1
                    output[frame] *= gain * fade
                }
            }
        }
        return count
    }

    private func finishFade(frames: Int) {
        if fadeTotal > 0 {
            fadeRemaining = max(0, fadeRemaining - Int64(frames))
            if fadeRemaining == 0 { finishedFadeGeneration.store(appliedFade, ordering: .releasing) }
        }
    }
}
