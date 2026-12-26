import Synchronization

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

    func request(up: Bool, frames: Int) {
        command.publish(Int64(up ? frames : -frames))
    }

    var isSilent: Bool {
        guard let next = command.load(), next.frames < 0 else { return false }
        return completed.load(ordering: .acquiring) == next.generation
    }

    func process(_ output: UnsafePointer<UnsafeMutablePointer<Float>>, channels: Int, frames: Int, ready: Bool = true) {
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
        if moving > 0 {
            for frame in 0..<moving {
                remaining -= 1
                gain = remaining == 0 ? target : gain + step
                for channel in 0..<channels { output[channel][frame] *= gain }
            }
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
    func pull(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) -> Int {
        let count = readPCM(destination, frames: frames)
        if count < frames {
            for channel in 0..<ring.channels {
                (destination[channel] + count).update(repeating: 0, count: frames - count)
            }
        }
        return count
    }

    private func readPCM(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) -> Int {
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
            count = readSegment(destination, offset: 0, frames: min(distance, available))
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
                    count += readSegment(destination, offset: count, frames: available - count)
                    crossedToken.store(token, ordering: .releasing)
                } else if boundaryState.load(ordering: .relaxed) == token * 4 + 1 {
                    endedGeneration.store(generation, ordering: .releasing)
                    finishFade(frames: frames)
                    return count
                }
            }
        } else {
            count = readSegment(destination, offset: 0, frames: available)
        }
        if eofGeneration.load(ordering: .acquiring) == generation && ring.isEmpty {
            endedGeneration.store(generation, ordering: .releasing)
        } else if count < frames && seek.load()?.generation == generation {
            _ = dropouts.wrappingAdd(1, ordering: .relaxed)
        }
        finishFade(frames: frames)
        return count
    }

    private func readSegment(_ destination: UnsafePointer<UnsafeMutablePointer<Float>>, offset: Int, frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        let count = ring.read(destination, count: frames, destinationOffset: offset)
        _ = elapsedFrames.wrappingAdd(Int64(count), ordering: .relaxed)
        _ = playedFrames.wrappingAdd(Int64(count), ordering: .relaxed)

        let gain = Float(bitPattern: gain.load(ordering: .relaxed))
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
