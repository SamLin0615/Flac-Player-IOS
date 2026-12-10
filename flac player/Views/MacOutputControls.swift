#if os(macOS)
import SwiftUI
import AppKit

struct MacOutputControls: View {
    @EnvironmentObject private var player: FLACPlayer
    @State private var draggingVolume = false
    @State private var hoveringVolume = false
    @State private var hoveringPicker = false
    @State private var hoveringSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let path = player.signalPath {
                    SignalPathBadge(path: path, minimumHeight: 28)
                }
                Spacer(minLength: 0)
                Menu {
                    Toggle("Exclusive Mode", isOn: Binding(get: { player.exclusiveOutputEnabled }, set: { player.setExclusiveOutputEnabled($0) }))
                    Toggle("Release device when paused", isOn: Binding(get: { player.releasePausedOutput }, set: { player.setReleasePausedOutput($0) }))
                    Toggle("Mute other outputs while exclusive", isOn: Binding(get: { player.muteOtherOutputs }, set: { player.setMuteOtherOutputs($0) }))
                    Button("Restore All Outputs") { player.restoreAllOutputs() }
                } label: {
                    Image(systemName: "gearshape").frame(minWidth: 28, minHeight: 28)
                }
                .fixedSize()
                .background(Color.white.opacity(hoveringSettings ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 4))
                .onHover { hoveringSettings = $0 }
                .accessibilityLabel("Output Settings")
                .help("Output Settings")
            }
            HStack(spacing: 6) {
                Text("Output").font(.caption).foregroundStyle(.secondary)
                Picker("Output", selection: Binding(get: { player.manualOutputUID }, set: { player.selectOutput($0) })) {
                    Text("Automatic").tag(nil as String?)
                    if let saved = player.manualOutputUID, !player.outputDevices.contains(where: { $0.uid == saved }) {
                        Text("Saved Output (Unavailable)").tag(Optional(saved))
                    }
                    ForEach(player.outputDevices) { device in
                        Text(device.name).tag(Optional(device.uid))
                    }
                }
                .labelsHidden()
                .lineLimit(1)
                .frame(minHeight: 28)
                .background(Color.white.opacity(hoveringPicker ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 4))
                .onHover { hoveringPicker = $0 }
            }
            if let name = player.selectedOutputName {
                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(name)
            }
            if let statusText {
                Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(statusText)
            }
            volumeControls
        }
        .controlSize(.large)
    }

    private var statusText: String? {
        if let name = player.retryingOutputName { return "Retrying \(name)…" }
        if player.isSwitchingOutput { return "Switching output…" }
        return player.outputNotice
    }

    private var volumeControls: some View {
        HStack(spacing: 6) {
            if let muted = player.hardwareMute {
                Button { player.handleVolumeKey(.mute) } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(MacPlayBarButtonStyle())
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            }
            if let volume = player.hardwareVolume {
                HardwareVolumeSlider(value: volume, update: { player.setHardwareVolume($0) }, tracking: { draggingVolume = $0 })
                    .frame(minWidth: 85, maxWidth: 145).frame(height: 28)
                    .background(Color.white.opacity(draggingVolume ? 0.14 : hoveringVolume ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 4))
                    .onHover { hoveringVolume = $0 }
                    .overlay(alignment: .trailing) {
                        if draggingVolume {
                            Text("\(Int((volume * 100).rounded()))%")
                                .monospacedDigit()
                                .padding(5)
                                .background(Color.black, in: Capsule())
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
    }
}

private struct HardwareVolumeSlider: NSViewRepresentable {
    let value: Double
    let update: (Double) -> Void
    let tracking: (Bool) -> Void

    func makeNSView(context: Context) -> SliderView {
        let slider = SliderView(frame: .zero)
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .large
        slider.target = slider
        slider.action = #selector(SliderView.changed)
        slider.setAccessibilityLabel("Hardware volume")
        return slider
    }

    func updateNSView(_ slider: SliderView, context: Context) {
        slider.doubleValue = value
        slider.update = update
        slider.tracking = tracking
    }

    final class SliderView: NSSlider {
        var update: ((Double) -> Void)?
        var tracking: ((Bool) -> Void)?

        @objc func changed() { update?(doubleValue) }

        override func mouseDown(with event: NSEvent) {
            tracking?(true)
            defer { tracking?(false) }
            super.mouseDown(with: event)
        }

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY == 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            guard delta != 0, event.momentumPhase.isEmpty else { return }
            doubleValue = OutputPolicy.boundedHardwareVolume(doubleValue + Double(delta) / (event.hasPreciseScrollingDeltas ? 200 : 16))
            changed()
        }
    }
}
#endif
