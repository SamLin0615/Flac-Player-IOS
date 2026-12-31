#if os(iOS)
import SwiftUI
import AVKit

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        AudioLog.activity("AirPlayButton.makeUIView")
        let view = AudioLog.api("AVRoutePickerView.init") { AVRoutePickerView() }
        view.activeTintColor = .systemOrange
        view.tintColor = .gray
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        AudioLog.activity("AirPlayButton.updateUIView")
    }
}
#endif
