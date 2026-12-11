enum QueueSelection {
    static func nextIndex(after index: Int, count: Int, isAvailable: (Int) -> Bool) -> Int? {
        (0..<count).dropFirst(index + 1).first(where: isAvailable)
    }

    static func previousIndex(before index: Int, count: Int, wraps: Bool, isAvailable: (Int) -> Bool) -> Int? {
        let indices = 0..<count
        return indices.prefix(upTo: index).reversed().first(where: isAvailable)
            ?? (wraps ? indices.suffix(from: index).reversed().first(where: isAvailable) : (isAvailable(index) ? index : nil))
    }
}
