#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(FLACPlayer.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("LibrarySongSort") private var sortOrder = "Title"
    @AppStorage("LibraryAlbumSort") private var albumOrder = "Title"
    @State private var importing = false
    @State private var showingFolders = false
    @State private var importError: String?
    @State private var showingImportError = false


    private var sortedSongs: [Song] {
        library.songs.sorted { left, right in
            switch sortOrder {
            case "Artist":
                if left.artistSort.localizedStandardCompare(right.artistSort) != .orderedSame {
                    return MusicLibrary.localizedLess(left.artistSort, right.artistSort)
                }
                return MusicLibrary.localizedLess(left.titleSort, right.titleSort, tie: (left.id, right.id))
            case "Album":
                if left.albumSort.localizedStandardCompare(right.albumSort) != .orderedSame {
                    return MusicLibrary.localizedLess(left.albumSort, right.albumSort)
                }
                if left.albumArtistSort.localizedStandardCompare(right.albumArtistSort) != .orderedSame {
                    return MusicLibrary.localizedLess(left.albumArtistSort, right.albumArtistSort)
                }
                let a = (left.discNumber ?? 0, left.trackNumber ?? 0)
                let b = (right.discNumber ?? 0, right.trackNumber ?? 0)
                return a == b ? MusicLibrary.localizedLess(left.titleSort, right.titleSort, tie: (left.id, right.id)) : a < b
            case "Date Added": return left.dateAdded == right.dateAdded ? left.id < right.id : left.dateAdded > right.dateAdded
            default: return MusicLibrary.localizedLess(left.titleSort, right.titleSort, tie: (left.id, right.id))
            }
        }
    }

    private var sortedAlbums: [Album] {
        let albums = library.albums
        if albumOrder == "Title" {
            return albums.sorted {
                MusicLibrary.localizedLess($0.songs.first?.albumSort ?? $0.title, $1.songs.first?.albumSort ?? $1.title,
                                          tie: ($0.artist, $1.artist))
            }
        }
        if albumOrder == "Artist" { return albums }
        return albums.map { ($0.songs.map(\.dateAdded).max() ?? .distantPast, $0) }
            .sorted { $0.0 > $1.0 }.map(\.1)
    }

    var body: some View {
        List {
            Section {
                NavigationLink { PlaylistsListView() } label: { category("Playlists", icon: "music.note.list") }
                NavigationLink { artistsPage } label: { category("Artists", icon: "music.mic") }
                NavigationLink { albumsPage } label: { category("Albums", icon: "square.stack") }
                NavigationLink {
                    songsList.navigationTitle("Songs").toolbar { sortMenu(["Title", "Artist", "Album", "Date Added"], selection: $sortOrder) }
                } label: { category("Songs", icon: "music.note") }
                NavigationLink { MusicFoldersView() } label: { category("Folders", icon: "folder") }
            }
            if library.songs.isEmpty {
                ContentUnavailableView {
                    Label("Your Music, Lossless", systemImage: "music.note")
                } description: {
                    #if os(iOS)
                    Text("Import music here, copy it into this app’s folder in Files, or use Finder file sharing from your Mac.")
                    #else
                    Text("Link a folder to play its music in place.")
                    #endif
                } actions: {
                    #if os(iOS)
                    Button("Import Music", systemImage: "square.and.arrow.down") { importing = true }
                        .buttonStyle(.borderedProminent)
                    #else
                    Button("Link Music Folder", systemImage: "folder") { showingFolders = true }
                        .buttonStyle(.borderedProminent)
                    #endif
                }
            } else {
                Section("Recently Added") {
                    albumGrid(library.albums(containing: library.recentlyAdded)).listRowSeparator(.hidden)
                }
            }
        }
        .navigationTitle("Library")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Import Music", systemImage: "square.and.arrow.down") { importing = true }
                    Button("Music Folders", systemImage: "folder") { showingFolders = true }
                } label: { Label("Library Options", systemImage: "ellipsis.circle") }
            }
        }
        #if os(iOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: Song.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }, allowsMultipleSelection: true) { result in
            importFiles(result)
        }
        .alert("Import Failed", isPresented: $showingImportError) {
            Button("OK", role: .cancel) {}
        } message: { Text(importError ?? "The selected files could not be imported.") }
        #endif
        .sheet(isPresented: $showingFolders) { MusicFoldersView() }
    }

    private func category(_ title: String, icon: String) -> some View {
        Group {
            if typeSize.isAccessibilitySize { Text(title) }
            else { Label(title, systemImage: icon) }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(minHeight: 44, alignment: .leading)
    }

    private var artistsPage: some View {
        List(library.artists, id: \.self) { artist in
            NavigationLink { ArtistDetailView(artist: artist) } label: { Text(artist).frame(minHeight: 44) }
        }.listStyle(.plain).navigationTitle("Artists")
    }

    private var albumsPage: some View {
        ScrollView { albumGrid(sortedAlbums).padding() }
            .navigationTitle("Albums")
            .toolbar { sortMenu(["Title", "Artist", "Recently Added"], selection: $albumOrder) }
    }

    private func albumGrid(_ albums: [Album]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 16)], spacing: 24) {
            ForEach(albums) { album in
                NavigationLink { AlbumDetailView(album: album) } label: { AlbumCard(album: album) }
                    .buttonStyle(.plain).collectionActions(album.songs)
            }
        }
    }

    private func sortMenu(_ options: [String], selection: Binding<String>) -> some View {
        Menu {
            Picker("Sort", selection: selection) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
        } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
    }

    private var songsList: some View {
        let songs = sortedSongs
        return List {
            CollectionPlaybackHeader(songs: songs).listRowSeparator(.hidden)
            ForEach(songs) { song in
                Button { player.play(songs: songs, startAt: songs.firstIndex(of: song)) } label: { SongRow(song: song) }
                    .buttonStyle(.plain).disabled(!song.isAvailable).songActions(song)
            }
        }.listStyle(.plain)
    }

    private func importFiles(_ result: Result<[URL], Error>) {
        DispatchQueue.global(qos: .userInitiated).async {
            var errors: [String] = []
            do {
                let sources = try result.get()
                let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                for source in sources {
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    do {
                        var destination = documents.appendingPathComponent(source.lastPathComponent)
                        var suffix = 1
                        while FileManager.default.fileExists(atPath: destination.path) {
                            destination = documents.appendingPathComponent("\(suffix)_\(source.lastPathComponent)")
                            suffix += 1
                        }
                        try FileManager.default.copyItem(at: source, to: destination)
                    } catch { errors.append("\(source.lastPathComponent): \(error.localizedDescription)") }
                }
            } catch { errors.append(error.localizedDescription) }
            DispatchQueue.main.async {
                library.refresh()
                if !errors.isEmpty { importError = errors.joined(separator: "\n"); showingImportError = true }
            }
        }
    }
}
#endif
