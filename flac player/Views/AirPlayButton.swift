#if os(iOS)
import SwiftUI
import AVKit

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        #if DEBUG
        print("Now Playing mounting AVRoutePickerView")
        #endif
        let view = AVRoutePickerView()
        view.activeTintColor = .systemOrange
        view.tintColor = .gray
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) { }
}
#endif
