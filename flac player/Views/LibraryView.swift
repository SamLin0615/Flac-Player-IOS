import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var library: MusicLibrary
    @EnvironmentObject private var player: FLACPlayer
    @AppStorage("LibrarySongSort") private var sortOrder = "Title"
    @State private var filter: LibraryFilter = .albums
    @State private var importing = false
    @State private var showingFolders = false
    @State private var importError: String?
    @State private var showingImportError = false

    private enum LibraryFilter: String, CaseIterable {
        case songs = "Songs", albums = "Albums", artists = "Artists"
    }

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
        if sortOrder == "Title" || sortOrder == "Album" {
            return albums.sorted {
                MusicLibrary.localizedLess($0.songs.first?.albumSort ?? $0.title, $1.songs.first?.albumSort ?? $1.title,
                                          tie: ($0.artist, $1.artist))
            }
        }
        let rank = Dictionary(uniqueKeysWithValues: sortedSongs.enumerated().map { ($0.element.id, $0.offset) })
        func order(_ album: Album) -> Int { album.songs.compactMap { rank[$0.id] }.min() ?? Int.max }
        return albums.map { (order($0), $0) }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private var sortedArtists: [String] {
        guard sortOrder == "Date Added" || sortOrder == "Album" else { return library.artists }
        var seen = Set<String>()
        return sortedAlbums.map(\.artist).filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Library", selection: $filter) {
                ForEach(LibraryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).padding()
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
                switch filter {
                case .songs: songsList
                case .albums:
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 16)], spacing: 24) {
                            ForEach(sortedAlbums) { album in
                                NavigationLink { AlbumDetailView(album: album) } label: { AlbumCard(album: album) }
                                    .buttonStyle(.plain).collectionActions(album.songs)
                            }
                        }.padding()
                    }
                case .artists:
                    List(sortedArtists, id: \.self) { artist in
                        NavigationLink { ArtistDetailView(artist: artist) } label: {
                            Label(artist, systemImage: "person.crop.circle").frame(minHeight: 44)
                        }
                    }.listStyle(.plain)
                }
            }
        }
        .navigationTitle("Library")
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                Button("Import", systemImage: "square.and.arrow.down") { importing = true }
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                Button("Music Folders", systemImage: "folder") { showingFolders = true }
            }
            ToolbarItem(placement: .automatic) {
                Menu {
                    Picker("Sort", selection: $sortOrder) {
                        ForEach(["Title", "Artist", "Album", "Date Added"], id: \.self) { Text($0).tag($0) }
                    }
                } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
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

    private var songsList: some View {
        let songs = sortedSongs
        return List {
            HStack {
                Button { player.play(songs: songs, shuffle: true) } label: { Label("Shuffle All", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 44) }
                Button { player.play(songs: songs) } label: { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44) }
            }.buttonStyle(.bordered).listRowSeparator(.hidden)
            ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                Button { player.play(songs: songs, startAt: index) } label: { SongRow(song: song) }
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
