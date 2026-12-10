#if os(macOS)
import SwiftUI

struct MacOutputControls: View {
    @EnvironmentObject private var player: FLACPlayer

    var body: some View {
        HStack {
            Picker("Output", selection: Binding(get: { player.manualOutputUID }, set: { player.selectOutput($0) })) {
                Text("System Default").tag(nil as String?)
                ForEach(player.outputDevices) { device in
                    Text(device.name).tag(Optional(device.uid))
                }
            }
            .frame(maxWidth: 280)
            if player.manualOutputUID == nil, let name = player.selectedOutputName {
                Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let volume = player.hardwareVolume {
                Slider(value: Binding(get: { player.hardwareVolume ?? volume }, set: { player.setHardwareVolume($0) }), in: 0...1)
                    .frame(width: 110)
                    .accessibilityLabel("Hardware volume")
            }
            Menu("Output Settings") {
                Toggle("Exclusive Mode", isOn: Binding(get: { player.exclusiveOutputEnabled }, set: { player.setExclusiveOutputEnabled($0) }))
                Toggle("Release device when paused", isOn: Binding(get: { player.releasePausedOutput }, set: { player.setReleasePausedOutput($0) }))
                Toggle("Mute other outputs while exclusive", isOn: Binding(get: { player.muteOtherOutputs }, set: { player.setMuteOtherOutputs($0) }))
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}
#endif
