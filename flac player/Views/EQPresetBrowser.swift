import SwiftUI
#if os(iOS)
import UniformTypeIdentifiers
#endif

struct EQPresetBrowser: View {
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var showingAdvanced = false
    @State private var browsingAllHeadphones = false
    #if os(iOS)
    @State private var showingImporter = false
    @State private var importing = false
    @State private var summary: HeadphoneEQ.TextImport.Summary?
    @State private var importError: String?
    @State private var assignment: HeadphoneEQ.TextImport.Issue?
    @State private var headphoneName = ""
    var openedImport: HeadphoneEQ.TextImport.Summary?
    #endif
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
            if filteredGroups.isEmpty && !hasImportDetails {
                ContentUnavailableView("No Presets", systemImage: "slider.horizontal.3",
                    description: Text(query.isEmpty ? emptyMessage : "Try a different headphone or preset name."))
            } else {
                List {
                    #if os(iOS)
                    importDetails
                    #endif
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
                #else
                Button("Import Presets…") { showingImporter = true }.disabled(importing)
                #endif
                Spacer()
                if !utilityWindow { Button("Advanced EQ…") { showingAdvanced = true } }
            }
        }
        .padding()
        #if os(iOS)
        .fullScreenCover(isPresented: $showingAdvanced) { EQView() }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.plainText, .folder],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                importing = true
                importError = nil
                Task {
                    summary = await player.importTextPresets(urls)
                    importing = false
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .sheet(item: $assignment) { issue in
            NavigationStack {
                Form {
                    Section("Existing Headphones") {
                        ForEach(player.headphoneEQGroups) { group in
                            Button(group.name) { assign(issue, to: group.name) }
                        }
                    }
                    Section("New Headphone") {
                        TextField("Headphone name", text: $headphoneName)
                        Button("Assign Preset") { assign(issue, to: headphoneName) }
                            .disabled(headphoneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .navigationTitle(issue.file.deletingPathExtension().lastPathComponent)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { assignment = nil } } }
                .disabled(importing)
            }
            .playerSheetIndicator()
        }
        #else
        .sheet(isPresented: $showingAdvanced) { EQView() }
        #endif
    }

    private var hasImportDetails: Bool {
        #if os(iOS)
        return !player.presetImportIssues.isEmpty || summary != nil || openedImport != nil || importError != nil || importing
        #else
        return false
        #endif
    }

    #if os(iOS)
    @ViewBuilder private var importDetails: some View {
        if let report = summary ?? openedImport {
            Section("Import Summary") {
                Text("\(report.imported.count) imported, \(report.skipped.count) skipped")
                if !report.unassigned.isEmpty { Text("\(report.unassigned.count) awaiting assignment") }
                ForEach(report.imported, id: \.self) { file in
                    Text("\(file.deletingLastPathComponent().lastPathComponent) · \(file.deletingPathExtension().lastPathComponent)")
                }
                ForEach(Array(report.skipped.enumerated()), id: \.offset) { _, issue in
                    issueLabel(issue)
                }
            }
        }
        if importing { ProgressView("Importing Presets…") }
        if let importError { Text(importError).foregroundStyle(.secondary) }
        let unassigned = player.presetImportIssues.filter { $0.reason == nil }
        if !unassigned.isEmpty {
            Section("Unassigned") {
                Text("Choose a headphone for each preset.").foregroundStyle(.secondary)
                ForEach(unassigned) { issue in
                    Button {
                        headphoneName = ""
                        assignment = issue
                    } label: {
                        Label(issue.file.lastPathComponent, systemImage: "headphones")
                    }
                }
            }
        }
        let problems = player.presetImportIssues.filter { $0.reason != nil }
        if !problems.isEmpty {
            Section("Preset File Issues") {
                ForEach(problems) { issue in issueLabel(issue) }
            }
        }
    }

    private func issueLabel(_ issue: HeadphoneEQ.TextImport.Issue) -> some View {
        VStack(alignment: .leading) {
            Text(issue.file.lastPathComponent)
            if let reason = issue.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func assign(_ issue: HeadphoneEQ.TextImport.Issue, to name: String) {
        importing = true
        importError = nil
        Task {
            do {
                let destination = try await player.assignTextPreset(issue.file, to: name)
                if var report = summary ?? openedImport, report.unassigned.contains(issue.file) {
                    report.unassigned.removeAll { $0 == issue.file }
                    report.imported.append(destination)
                    summary = report
                }
            }
            catch { importError = error.localizedDescription }
            assignment = nil
            importing = false
        }
    }
    #endif

    private var emptyMessage: String {
        #if os(macOS)
        "Choose a Preset Library Folder containing headphone folders and Equalizer APO text files."
        #else
        "Copy your preset folders into EQ Presets in the app’s Documents using Files or Finder."
        #endif
    }
}
