struct PlayerDragPolicy {
    enum Axis: Equatable { case horizontal, vertical }
    enum Action: Equatable { case next, previous, dismiss, open }
    enum Surface: Equatable { case upperPlayer, grabber, miniPlayer }

    static let lockDistance = 10.0
    static let skipDistance = 50.0
    static let dismissDistance = 60.0
    static let flickVelocity = 650.0

    private(set) var axis: Axis?

    mutating func update(x: Double, y: Double) {
        guard axis == nil else { return }
        if abs(x) >= Self.lockDistance, abs(x) >= 2 * abs(y) { axis = .horizontal }
        else if abs(y) >= Self.lockDistance, abs(y) >= 2 * abs(x) { axis = .vertical }
    }

    func action(surface: Surface, x: Double, y: Double, verticalVelocity: Double) -> Action? {
        switch axis {
        case .horizontal where surface != .grabber && abs(x) >= Self.skipDistance:
            return x < 0 ? .next : .previous
        case .vertical where surface == .miniPlayer:
            return y <= -Self.dismissDistance || (y < 0 && verticalVelocity <= -Self.flickVelocity) ? .open : nil
        case .vertical:
            return y >= Self.dismissDistance || (y > 0 && verticalVelocity >= Self.flickVelocity) ? .dismiss : nil
        default:
            return nil
        }
    }
}
