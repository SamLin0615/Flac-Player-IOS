import UIKit

/// Haptic taps on iPhone; nothing on a Mac.
enum Haptics {
    enum Strength { case light, medium }

    static func tap(_ strength: Strength) {
        #if !targetEnvironment(macCatalyst)
        let style: UIImpactFeedbackGenerator.FeedbackStyle = strength == .light ? .light : .medium
        UIImpactFeedbackGenerator(style: style).impactOccurred()
        #endif
    }
}
