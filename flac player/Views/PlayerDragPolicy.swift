struct PlayerDragPolicy {
    enum Axis: Equatable { case horizontal, vertical }
    enum Action: Equatable { case next, previous, dismiss, open, openQueue, closeQueue }
    enum Surface: Equatable { case upperPlayer, grabber, miniPlayer, queuePreview, queue, waveform }

    static let lockDistance = 10.0
    static let skipDistance = 50.0
    static let dismissDistance = 60.0
    static let flickVelocity = 650.0

    private(set) var axis: Axis?
    private(set) var maximumMovement = 0.0

    mutating func update(x: Double, y: Double, lockDistance: Double = Self.lockDistance) {
        maximumMovement = max(maximumMovement, (x * x + y * y).squareRoot())
        guard axis == nil else { return }
        if abs(x) >= lockDistance, abs(x) >= 2 * abs(y) { axis = .horizontal }
        else if abs(y) >= lockDistance, abs(y) >= 2 * abs(x) { axis = .vertical }
    }

    func isArtworkTap(surface: Surface, duration: Double) -> Bool {
        surface == .upperPlayer && axis == nil && maximumMovement < Self.lockDistance
            && duration >= 0 && duration < 0.3
    }

    var isWaveformSeek: Bool {
        axis == .horizontal || (axis == nil && maximumMovement < 4)
    }

    func action(surface: Surface, x: Double, y: Double, verticalVelocity: Double) -> Action? {
        switch axis {
        case .horizontal where (surface == .upperPlayer || surface == .miniPlayer) && abs(x) >= Self.skipDistance:
            return x < 0 ? .next : .previous
        case .vertical where surface == .miniPlayer:
            return y <= -Self.dismissDistance || (y < 0 && verticalVelocity <= -Self.flickVelocity) ? .open : nil
        case .vertical where surface == .queue:
            return y >= Self.dismissDistance || (y > 0 && verticalVelocity >= Self.flickVelocity) ? .closeQueue : nil
        case .vertical where surface == .waveform:
            return y >= Self.dismissDistance || (y > 0 && verticalVelocity >= Self.flickVelocity) ? .dismiss : nil
        case .vertical:
            if surface != .grabber && (y <= -Self.dismissDistance || (y < 0 && verticalVelocity <= -Self.flickVelocity)) {
                return .openQueue
            }
            guard surface != .queuePreview else { return nil }
            return y >= Self.dismissDistance || (y > 0 && verticalVelocity >= Self.flickVelocity) ? .dismiss : nil
        default:
            return nil
        }
    }
}
