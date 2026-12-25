#if os(macOS)
import SwiftUI
import AppKit

struct MacOutputControls: View {
    @Environment(FLACPlayer.self) private var player
    @State private var showingEQ = false
    let toggleQueue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                outputPicker
                Button(action: toggleQueue) { Image(systemName: "list.bullet") }
                    .buttonStyle(MacPlayBarButtonStyle()).accessibilityLabel("Toggle Queue")
                Button { showingEQ = true } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(MacPlayBarButtonStyle())
                .accessibilityLabel("Equalizer")
                .accessibilityValue(player.headphoneEQSelection?.label ?? "")
                .popover(isPresented: $showingEQ) { EQPresetBrowser() }
                if player.showsHeadphoneQuickPicker {
                    HeadphoneQuickPicker()
                }
            }
            HStack(spacing: 4) {
                if let statusText {
                    Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let path = player.signalPath {
                    SignalPathBadge(path: path, minimumHeight: 28, plain: true)
                }
                Spacer(minLength: 0)
                volumeControls
            }
        }
        .controlSize(.small)
    }

    private var outputPicker: some View {
        let selected = player.outputDevices.first { $0.uid == player.manualOutputUID }
        let title = selected?.name ?? (player.selectedOutputName.map { "Automatic — \($0)" } ?? "Automatic")
        return Menu {
            Button("Automatic") { player.selectOutput(nil) }
            if let saved = player.manualOutputUID, selected == nil {
                Text("\(player.savedOutputName ?? saved) (Unavailable)")
            }
            ForEach(player.outputDevices) { device in
                Button { player.selectOutput(device.uid) } label: {
                    if selected?.uid == device.uid { Label(device.name, systemImage: "checkmark") }
                    else { Text(device.name) }
                }
            }
            Divider()
            Toggle("Exclusive Mode", isOn: Binding(get: { player.exclusiveOutputEnabled }, set: { player.setExclusiveOutputEnabled($0) }))
            Toggle("Release device when paused", isOn: Binding(get: { player.releasePausedOutput }, set: { player.setReleasePausedOutput($0) }))
            Toggle("Mute other outputs while exclusive", isOn: Binding(get: { player.muteOtherOutputs }, set: { player.setMuteOtherOutputs($0) }))
            Button("Restore All Outputs") { player.restoreAllOutputs() }
        } label: {
            Label(title, systemImage: "hifispeaker")
                .lineLimit(1).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Output: \(title)")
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
                HardwareVolumeSlider(value: volume, update: { player.setHardwareVolume($0) })
                    .frame(width: 64, height: 28)
            }
        }
    }
}

struct HeadphoneQuickPicker: View {
    @Environment(FLACPlayer.self) private var player

    var body: some View {
        Menu {
            if player.headphoneEQGroups.isEmpty {
                Text("No headphone models in this folder")
                Button("Choose Preset Library Folder…") { player.choosePresetLibraryFolder() }
            }
            ForEach(player.headphoneEQGroups) { group in
                Button { player.selectHeadphoneEQGroup(group.id) } label: {
                    if player.headphoneEQGroupID == group.id {
                        Label(group.name, systemImage: "checkmark")
                    } else {
                        Text(group.name)
                    }
                }
            }
            Divider()
            Button("Follow headphone-eq") { player.followHeadphoneEQForOutput() }
        } label: {
            Label("Headphones", systemImage: "headphones")
                .labelStyle(.iconOnly)
                .frame(minWidth: 28, minHeight: 28)
        }
        .fixedSize()
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("Choose Headphones")
    }
}

private struct HardwareVolumeSlider: NSViewRepresentable {
    let value: Double
    let update: (Double) -> Void

    func makeNSView(context: Context) -> SliderView {
        let slider = SliderView(frame: .zero)
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.controlSize = .small
        slider.trackFillColor = .secondaryLabelColor
        slider.target = slider
        slider.action = #selector(SliderView.changed)
        slider.setAccessibilityLabel("Hardware volume")
        return slider
    }

    func updateNSView(_ slider: SliderView, context: Context) {
        slider.doubleValue = value
        slider.update = update
    }

    final class SliderView: NSSlider {
        var update: ((Double) -> Void)?

        @objc func changed() { update?(doubleValue) }

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY == 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            guard delta != 0, event.momentumPhase.isEmpty else { return }
            doubleValue = OutputPolicy.boundedHardwareVolume(doubleValue + Double(delta) / (event.hasPreciseScrollingDeltas ? 200 : 16))
            changed()
        }
    }
}
#endif
