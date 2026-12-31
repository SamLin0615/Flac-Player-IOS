import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Link folders to play from in place (e.g. On My iPhone › VOX), so music
/// isn't copied into this app a second time.
struct MusicFoldersView: View {
    @Environment(MusicLibrary.self) var library
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var errorMessage: String?
    @State private var replacement: (url: URL, folders: [MusicFolder])?
    @State private var selection: UUID?
    @State private var pendingRemoval: MusicFolder?

    var body: some View {
        NavigationStack {
            configuredList(folderList)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private var folderList: some View {
        #if os(macOS)
        List(selection: $selection) { sections }
            .onDeleteCommand { requestSelectedRemoval() }
        #else
        List { sections }
        #endif
    }

    private var sections: some View {
        Group {
            Section {
                ForEach(library.folders) { folder in
                    row(for: folder)
                    #if os(macOS)
                        .tag(folder.id)
                        .contextMenu {
                            Button("Remove Folder", role: .destructive) { pendingRemoval = folder }
                        }
                    #endif
                }
                #if os(iOS)
                .onDelete { offsets in
                    let folders = offsets.map { library.folders[$0] }
                    for folder in folders { library.removeFolder(folder) }
                }
                #endif
                Button {
                    chooseFolder()
                } label: {
                    Label("Add Folder…", systemImage: "folder.badge.plus")
                }
                #if os(macOS)
                Button(action: requestSelectedRemoval) {
                    Text("–").accessibilityLabel("Remove selected folder")
                }
                .disabled(selection == nil)
                #endif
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
    }

    private func configuredList(_ list: some View) -> some View {
        list
            .navigationTitle("Music Folders")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            #if os(iOS)
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.folder]) { linkFolder($0) }
            #endif
            .alert("Couldn’t link that folder",
                   isPresented: Binding(get: { errorMessage != nil },
                                        set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .alert(replacementTitle, isPresented: Binding(get: { replacement != nil },
                set: { if !$0 { replacement = nil } }), presenting: replacement) { request in
                Button("Replace", role: .destructive) {
                    linkFolder(.success(request.url), replacing: Set(request.folders.map(\.id)))
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Files on disk are not deleted.")
            }
            .confirmFolderRemoval($pendingRemoval) { folder in
                if selection == folder.id { selection = nil }
                library.removeFolder(folder)
            }
    }

    private var replacementTitle: String {
        guard let replacement else { return "" }
        let names = replacement.folders.map { "“\($0.name)”" }.joined(separator: ", ")
        return "Replace \(names) with “\(replacement.url.lastPathComponent)”?"
    }

    private func requestSelectedRemoval() {
        pendingRemoval = library.folders.first { $0.id == selection }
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

    private func linkFolder(_ result: Result<URL, Error>, replacing: Set<UUID> = []) {
        do {
            let url = try result.get()
            do { try library.addFolder(pickedURL: url, replacing: replacing) }
            catch MusicFolderStore.FolderError.overlapping(let folders) { replacement = (url, folders) }
        } catch { errorMessage = error.localizedDescription }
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

extension View {
    func confirmFolderRemoval(_ pending: Binding<MusicFolder?>, remove: @escaping (MusicFolder) -> Void) -> some View {
        alert("Remove “\(pending.wrappedValue?.name ?? "")” from Library?",
              isPresented: Binding(get: { pending.wrappedValue != nil },
                                   set: { if !$0 { pending.wrappedValue = nil } }),
              presenting: pending.wrappedValue) { folder in
            Button("Remove Folder", role: .destructive) { remove(folder) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Files on disk are not deleted.")
        }
    }
}
