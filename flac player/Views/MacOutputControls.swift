#if os(macOS)
import SwiftUI
import AppKit

struct MacOutputControls: View {
    @EnvironmentObject private var player: FLACPlayer
    @State private var draggingVolume = false

    var body: some View {
        HStack {
            Picker("Output", selection: Binding(get: { player.manualOutputUID }, set: { player.selectOutput($0) })) {
                Text("Automatic").tag(nil as String?)
                if let saved = player.manualOutputUID, !player.outputDevices.contains(where: { $0.uid == saved }) {
                    Text("Saved Output (Unavailable)").tag(Optional(saved))
                }
                ForEach(player.outputDevices) { device in
                    Text(device.name).tag(Optional(device.uid))
                }
            }
            .frame(maxWidth: 280)
            if let name = player.selectedOutputName {
                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let name = player.retryingOutputName {
                Text("Retrying \(name)…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if player.isSwitchingOutput {
                Text("Switching output…").font(.caption).foregroundStyle(.secondary)
            } else if let notice = player.outputNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(notice)
            }
            if let muted = player.hardwareMute {
                Button { player.handleVolumeKey(.mute) } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            }
            if let volume = player.hardwareVolume {
                HardwareVolumeSlider(value: volume, update: { player.setHardwareVolume($0) }, tracking: { draggingVolume = $0 })
                    .frame(width: 160, height: 22)
                    .overlay(alignment: .top) {
                        if draggingVolume {
                            Text("\(Int((volume * 100).rounded()))%")
                                .monospacedDigit()
                                .padding(5)
                                .background(.regularMaterial, in: Capsule())
                                .offset(y: -23)
                                .allowsHitTesting(false)
                        }
                    }
            }
            Menu("Output Settings") {
                Toggle("Exclusive Mode", isOn: Binding(get: { player.exclusiveOutputEnabled }, set: { player.setExclusiveOutputEnabled($0) }))
                Toggle("Release device when paused", isOn: Binding(get: { player.releasePausedOutput }, set: { player.setReleasePausedOutput($0) }))
                Toggle("Mute other outputs while exclusive", isOn: Binding(get: { player.muteOtherOutputs }, set: { player.setMuteOtherOutputs($0) }))
                Button("Restore All Outputs") { player.restoreAllOutputs() }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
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
