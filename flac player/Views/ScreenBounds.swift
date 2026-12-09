import SwiftUI

struct ScreenBounds {
    static var current: CGRect {
        // Find the active window scene safely
        let scenes = UIApplication.shared.connectedScenes
        let windowScene = scenes.first { $0 is UIWindowScene } as? UIWindowScene
        
        // The window, not the screen: identical on iPhone, but on a Mac
        // (or iPad split view) the app's window is smaller than the display.
        if let window = windowScene?.keyWindow ?? windowScene?.windows.first,
           window.bounds.height > 0 {
            return window.bounds
        }
        if let bounds = windowScene?.screen.bounds, bounds.height > 0 {
            return bounds
        }
        
        // Warning-free fallback for the split second before the window initializes
        // (Prevents the 0-height freeze trap)
        return CGRect(x: 0, y: 0, width: 400, height: 900)
    }
}
