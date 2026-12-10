import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Link folders to play from in place (e.g. On My iPhone › VOX), so music
/// isn't copied into this app a second time.
struct MusicFoldersView: View {
    @EnvironmentObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.folders) { folder in
                        row(for: folder)
                    }
                    .onDelete { offsets in
                        for index in offsets.reversed() { library.removeFolder(library.folders[index]) }
                    }
                    Button {
                        chooseFolder()
                    } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                    }
                } footer: {
                    Text("Songs play straight from these folders and nothing is copied. Removing a folder here never deletes its files.")
                }

                Section {
                    HStack {
                        Text("Songs in library")
                        Spacer()
                        if library.isScanning { ProgressView() }
                        Text("\(library.songs.count)").foregroundColor(.secondary)
                    }
                    Button("Rescan Now") { library.refresh() }
                        .disabled(library.isScanning)
                }
            }
            .navigationTitle("Music Folders")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #if os(iOS)
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder], onCompletion: linkFolder)
            #endif
            .alert("Couldn’t link that folder",
                   isPresented: Binding(get: { errorMessage != nil },
                                        set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private func chooseFolder() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url { linkFolder(.success(url)) }
        #else
        showPicker = true
        #endif
    }

    private func linkFolder(_ result: Result<URL, Error>) {
        do { try library.addFolder(pickedURL: try result.get()) }
        catch { errorMessage = error.localizedDescription }
    }

    @ViewBuilder
    private func row(for folder: MusicFolder) -> some View {
        let reachable = library.isReachable(folder)
        HStack(spacing: 12) {
            Image(systemName: reachable ? "folder.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(reachable ? .accentColor : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.name)
                Text(reachable
                     ? "\(library.folderSongCounts[folder.id] ?? 0) songs"
                     : "Source unavailable. Reconnect its volume.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
