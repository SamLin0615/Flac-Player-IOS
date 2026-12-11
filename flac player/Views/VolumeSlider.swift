#if os(iOS)
import SwiftUI
import MediaPlayer

struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        #if DEBUG
        print("Now Playing mounting MPVolumeView")
        #endif
        let view = MPVolumeView(frame: .zero)
        view.showsVolumeSlider = true
        view.tintColor = .systemGray
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) { }
}
#endif
