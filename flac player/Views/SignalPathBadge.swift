import SwiftUI

struct SignalPathBadge: View {
    let path: SignalPath
    var minimumHeight: CGFloat? = nil
    var plain = false
    var statusOnly = false
    var label: String? = nil
    @State private var showingDetails = false

    var body: some View {
        badge
        .popover(isPresented: $showingDetails) {
            details
        }
    }

    @ViewBuilder private var badge: some View {
        if plain { button.buttonStyle(.plain) }
        else { button.buttonStyle(.bordered) }
    }

    private var button: some View {
        Button { showingDetails.toggle() } label: {
            Text(label ?? (statusOnly ? (path.bitPerfect ? "Bit-perfect" : "Altered") : path.badge))
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: statusOnly, vertical: false)
                .frame(minHeight: minimumHeight)
        }
        .accessibilityHint("Show signal path")
    }

    private var details: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("Signal Path").font(.headline)
                Text("Source: \(path.codec), \(path.bitDepth)-bit, \(SignalPath.rateLabel(path.sourceRate)) kHz, \(path.channels) ch")
                Text("Output: \(path.outputName)")
                if !path.outputRoute.isEmpty { Text(path.outputRoute) }
                if let rate = path.outputRate { Text("Output rate: \(SignalPath.rateLabel(rate)) kHz") }
                Text("Exclusive: \(path.exclusive ? "Yes" : "No")")
                Text(path.bitPerfect ? "No alterations detected" : "Altered: \(path.alterations.joined(separator: ", "))")
                    .fixedSize(horizontal: false, vertical: statusOnly)
                if let trim = path.headphoneTrimDB { Text("Headphone loudness trim: \(trim, specifier: "%+.1f") dB") }
                if path.alterations.contains("Virtual or aggregate output") {
                    Text("Bit-perfect and exclusive playback require a physical output device.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            #endif
            #if os(macOS)
            .frame(minWidth: 320, maxWidth: 460)
            #endif
    }
}
