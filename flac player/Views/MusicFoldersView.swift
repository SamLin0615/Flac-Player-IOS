import SwiftUI
import UniformTypeIdentifiers

/// Link folders to play from in place (e.g. On My iPhone › VOX), so music
/// isn't copied into this app a second time.
struct MusicFoldersView: View {
    @EnvironmentObject var library: MusicLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(library.folders) { folder in
                        row(for: folder)
                    }
                    .onDelete { offsets in
                        for index in offsets { library.removeFolder(library.folders[index]) }
                    }
                    Button {
                        showPicker = true
                    } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                    }
                } footer: {
                    Text("Songs play straight from these folders and nothing is copied. "
                         + "On iPhone, tap Add Folder, then Browse › On My iPhone › VOX "
                         + "(if VOX shows a folder there) and tap Open. "
                         + "Removing a folder here never deletes its files.")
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
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder]) { result in
                do {
                    try library.addFolder(pickedURL: try result.get())
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .alert("Couldn’t link that folder",
                   isPresented: Binding(get: { errorMessage != nil },
                                        set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .navigationViewStyle(.stack)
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
                     : "Not reachable. Remove it and add it again.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
