import Foundation

struct PlaybackSeekRange {
    let duration: TimeInterval

    init(duration: TimeInterval) {
        self.duration = duration.isFinite ? min(Double(Int.max).nextDown, max(0, duration)) : 0
    }

    func clamp(_ time: TimeInterval) -> TimeInterval {
        time.isFinite ? min(duration, max(0, time)) : 0
    }

    func fraction(at time: TimeInterval) -> Double {
        duration > 0 ? clamp(time) / duration : 0
    }
}

struct PlaybackPrepareGate {
    static let skipDelay: Duration = .milliseconds(200)
    private(set) var generation = UUID()
    private(set) var readyAt: Duration = .zero

    mutating func replace(now: Duration = .zero, debounce: Bool = false) {
        generation = UUID()
        readyAt = now + (debounce ? Self.skipDelay : .zero)
    }

    func remaining(for token: UUID, now: Duration) -> Duration? {
        guard token == generation else { return nil }
        return max(.zero, readyAt - now)
    }
}

enum QueueSelection {
    struct Entry<Item>: Identifiable {
        let id: UUID
        let offset: Int
        let item: Item
    }

    static func entries<Item>(ids: [UUID], items: [Item]) -> [Entry<Item>] {
        zip(ids, items).enumerated().map {
            Entry(id: $0.element.0, offset: $0.offset, item: $0.element.1)
        }
    }

    static func offsets(ids: [UUID], selection: Set<UUID>) -> IndexSet {
        IndexSet(ids.indices.filter { selection.contains(ids[$0]) })
    }

    static func nextIndex(after index: Int, count: Int, isAvailable: (Int) -> Bool) -> Int? {
        (0..<count).dropFirst(index + 1).first(where: isAvailable)
    }

    static func previousIndex(before index: Int, count: Int, wraps: Bool, isAvailable: (Int) -> Bool) -> Int? {
        let indices = 0..<count
        return indices.prefix(upTo: index).reversed().first(where: isAvailable)
            ?? (wraps ? indices.suffix(from: index).reversed().first(where: isAvailable) : (isAvailable(index) ? index : nil))
    }
}
