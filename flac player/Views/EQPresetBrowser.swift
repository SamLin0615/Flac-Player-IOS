import SwiftUI

struct EQPresetBrowser: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var showingAdvanced = false
    @State private var browsingAllHeadphones = false
    var utilityWindow = false

    private var activeGroup: HeadphoneEQ.Group? {
        player.headphoneEQGroups.first { $0.id == player.headphoneEQGroupID }
    }

    private var filteredGroups: [HeadphoneEQ.Group] {
        let groups = utilityWindow && !browsingAllHeadphones ? activeGroup.map { [$0] } ?? player.headphoneEQGroups : player.headphoneEQGroups
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return groups }
        return groups.compactMap { group in
            if group.name.localizedCaseInsensitiveContains(search) { return group }
            var result = group
            result.presets = group.presets.filter {
                $0.preset.name.localizedCaseInsensitiveContains(search)
            }
            return result.presets.isEmpty ? nil : result
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Menu {
                    if utilityWindow {
                        Button("All Headphones") { browsingAllHeadphones = true }
                        Divider()
                    }
                    ForEach(player.headphoneEQGroups) { group in
                        Button {
                            player.selectHeadphoneEQGroup(group.id)
                            browsingAllHeadphones = false
                        } label: {
                            if !browsingAllHeadphones && player.headphoneEQGroupID == group.id { Label(group.name, systemImage: "checkmark") }
                            else { Text(group.name) }
                        }
                    }
                    #if os(macOS)
                    Divider()
                    Button("Follow OnlyEQ for This Output") { player.followHeadphoneEQForOutput() }
                    #endif
                } label: {
                    Label(browsingAllHeadphones ? "All Headphones" : activeGroup?.name ?? "Choose Headphones",
                          systemImage: "headphones").lineLimit(1)
                }
                Spacer()
                if !utilityWindow { Button("Done") { dismiss() } }
            }
            TextField("Search Presets", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search presets")
            HStack {
                Toggle("EQ On (A/B)", isOn: Binding(get: { !player.isEQBypassed }, set: { player.setEQBypass(!$0) }))
                Spacer()
                if let selection = player.headphoneEQSelection {
                    Text(String(format: "Preamp %+.1f dB · Trim %+.1f dB", selection.basePreampDB, selection.trimDB))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let selection = player.headphoneEQSelection {
                Text(selection.label).font(.subheadline.weight(.semibold))
            }
            #if os(macOS)
            if let warning = player.headphoneEQWarning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            #endif
            if let error = player.headphoneEQError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if filteredGroups.isEmpty {
                ContentUnavailableView("No Presets", systemImage: "slider.horizontal.3",
                    description: Text(query.isEmpty ? emptyMessage : "Try a different headphone or preset name."))
            } else {
                List {
                    ForEach(filteredGroups) { group in
                        Section(group.name) {
                            ForEach(group.presets) { item in
                                Button { player.selectHeadphoneEQPreset(item.id, in: group.id) } label: {
                                    HStack {
                                        Text(item.preset.name)
                                        Spacer()
                                        Text(item.source.rawValue).font(.caption).foregroundStyle(.secondary)
                                        if player.headphoneEQSelection?.presetID == item.preset.id {
                                            Image(systemName: "checkmark").foregroundStyle(Color.primary)
                                                .accessibilityLabel("Selected")
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }.listStyle(.plain)
            }
            HStack {
                #if os(macOS)
                Menu("Folders") {
                    Button("Choose Preset Library Folder…") { player.choosePresetLibraryFolder() }
                    Text(player.presetLibraryFolder.path)
                    Divider()
                    Button("Choose OnlyEQ Data Folder…") { player.chooseHeadphoneEQFolder() }
                    Text(player.headphoneEQFolder.path)
                }
                #endif
                Spacer()
                if !utilityWindow { Button("Advanced EQ…") { showingAdvanced = true } }
            }
        }
        .padding()
        .sheet(isPresented: $showingAdvanced) { EQView().playerSheetIndicator() }
    }

    private var emptyMessage: String {
        #if os(macOS)
        "Choose a Preset Library Folder containing headphone folders and Equalizer APO text files."
        #else
        "Copy your preset folders into EQ Presets in the app’s Documents using Files or Finder."
        #endif
    }
}
