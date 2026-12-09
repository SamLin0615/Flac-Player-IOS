import SwiftUI
import MediaPlayer

#if targetEnvironment(macCatalyst)
/// The Mac controls volume from the menu bar and keyboard.
struct VolumeSlider: View {
    var body: some View { EmptyView() }
}
#else
struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsVolumeSlider = true
        view.tintColor = .systemGray
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) { }
}
#endif
