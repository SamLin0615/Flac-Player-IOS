import Foundation
import Combine

class MusicLibrary: ObservableObject {
    @Published var songs: [Song] = []
    @Published var playlists: [Playlist] = []
    @Published var newTracksAdded: Int = 0

    private var previousCount: Int = 0
    private let playlistsURL: URL
    private let cacheURL: URL
    private var amplitudeCache: [String: [Float]] = [:]
    private let amplitudeQueue = DispatchQueue(label: "amplitude", qos: .utility)
    
    var artists: [String] {
        Array(Set(songs.map { $0.artist })).sorted()
    }

    var albums: [(key: String, songs: [Song])] {
        Dictionary(grouping: songs) { $0.album }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value.sorted {
                ($0.discNumber ?? 0, $0.trackNumber ?? 0) < ($1.discNumber ?? 0, $1.trackNumber ?? 0)
            }) }
    }

    // MARK: - Linked folders (e.g. the VOX folder), read in place
    private let folderStore = MusicFolderStore()
    @Published private(set) var folders: [MusicFolder] = []
    @Published private(set) var folderSongCounts: [UUID: Int] = [:]
    @Published private(set) var isScanning = false

    private let scanQueue = DispatchQueue(label: "library.scan", qos: .userInitiated)
    private var pendingRescan = false

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        playlistsURL = docs.appendingPathComponent("playlists.json")
        cacheURL = docs.appendingPathComponent("amplitudeCache.json")
        folders = folderStore.folders
        loadPlaylists()
        loadCache()
    }

    func isReachable(_ folder: MusicFolder) -> Bool { folderStore.isReachable(folder) }

    /// Link a folder picked in the Files browser and scan it.
    func addFolder(pickedURL url: URL) throws {
        try folderStore.add(pickedURL: url)
        folders = folderStore.folders
        refresh()
    }

    /// Unlink a folder. Its files stay where they are.
    func removeFolder(_ folder: MusicFolder) {
        folderStore.remove(folder)
        folders = folderStore.folders
        refresh()
    }

    private struct LibraryRoot {
        let url: URL
        let idPrefix: String      // keeps song ids stable per location
        let folderID: UUID?       // nil = the app's own Documents folder
    }

    // MARK: - Refresh song list
    /// Scans the app's Documents folder plus every linked folder. Files that
    /// haven't changed since the last scan are reused instead of re-parsed,
    /// so refreshing on every return to the foreground stays cheap.
    func refresh() {
        guard !isScanning else { pendingRescan = true; return }
        isScanning = true
        folderStore.reconnectAll()
        folders = folderStore.folders

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        var roots = [LibraryRoot(url: docs, idPrefix: "docs", folderID: nil)]
        roots += folderStore.reachable.map {
            LibraryRoot(url: $0.url, idPrefix: "folder:\($0.folder.name)", folderID: $0.folder.id)
        }
        let known = Dictionary(songs.map { ($0.url.path, $0) }, uniquingKeysWith: { a, _ in a })
        let cache = amplitudeCache

        scanQueue.async { [weak self] in
            var found: [Song] = []
            var counts: [UUID: Int] = [:]
            var copiedIntoApp = Set<UUID>()
            let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
            for root in roots {
                let rootPath = root.url.resolvingSymlinksInPath().path
                guard let enumerator = FileManager.default.enumerator(
                    at: root.url, includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let fileURL as URL in enumerator {
                    guard Song.supportedExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
                    let values = try? fileURL.resourceValues(forKeys: Set(keys))
                    guard values?.isRegularFile ?? true else { continue }
                    let modified = values?.contentModificationDate

                    var song: Song
                    if let old = known[fileURL.path], old.modified == modified, modified != nil {
                        song = old
                    } else {
                        let fullPath = fileURL.resolvingSymlinksInPath().path
                        let relative = fullPath.hasPrefix(rootPath)
                            ? String(fullPath.dropFirst(rootPath.count))
                            : "/" + fileURL.lastPathComponent
                        guard let parsed = Song(url: fileURL, idKey: root.idPrefix + relative,
                                                modified: modified) else { continue }
                        song = parsed
                    }
                    if song.amplitudeData.isEmpty, let cached = cache[fileURL.path] {
                        song.amplitudeData = cached
                    }
                    found.append(song)
                    if let id = root.folderID { counts[id, default: 0] += 1 } else { copiedIntoApp.insert(song.id) }
                }
            }
            let sorted = found.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.objectWillChange.send()
                self.songs = sorted
                self.folderSongCounts = counts
                self.isScanning = false
                // Pre-compute waveforms only for files copied into the app.
                // Linked folders can hold a whole library; the player draws
                // their waveform when a song is played instead.
                for song in sorted where copiedIntoApp.contains(song.id)
                    && self.amplitudeCache[song.url.path] == nil {
                    self.computeAndCacheAmplitude(for: song)
                }
                if self.pendingRescan {
                    self.pendingRescan = false
                    self.refresh()
                }
            }
        }
    }

    private func loadCache() {
        if let data = try? Data(contentsOf: cacheURL),
           let dict = try? JSONDecoder().decode([String: [Float]].self, from: data) {
            amplitudeCache = dict
        }
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(amplitudeCache) {
            try? data.write(to: cacheURL)
        }
    }

    private func computeAndCacheAmplitude(for song: Song) {
        let key = song.url.path
        guard amplitudeCache[key] == nil else { return }
        amplitudeQueue.async { [weak self] in
            guard let self = self else { return }
            let data = AmplitudeEngine.compute(for: song.url)
            DispatchQueue.main.async {
                self.amplitudeCache[key] = data
                self.saveCache()
                // update the song in the published array
                if let idx = self.songs.firstIndex(where: { $0.url.path == key }) {
                    var updated = self.songs[idx]
                    updated.amplitudeData = data
                    self.songs[idx] = updated
                }
            }
        }
    }

    // MARK: - Playlists
    func loadPlaylists() {
        if let data = try? Data(contentsOf: playlistsURL),
           let decoded = try? JSONDecoder().decode([Playlist].self, from: data) {
            playlists = decoded
        }
    }

    func savePlaylists() {
        if let data = try? JSONEncoder().encode(playlists) {
            try? data.write(to: playlistsURL)
        }
    }

    func createPlaylist(name: String) {
        let new = Playlist(name: name)
        playlists.append(new)
        savePlaylists()
    }

    func deletePlaylist(_ playlist: Playlist) {
        playlists.removeAll { $0.id == playlist.id }
        savePlaylists()
    }

    func addSong(_ song: Song, to playlist: Playlist) {
        if let idx = playlists.firstIndex(where: { $0.id == playlist.id }) {
            if !playlists[idx].songIDs.contains(song.id) {
                playlists[idx].songIDs.append(song.id)
                savePlaylists()
            }
        }
    }

    func removeSong(_ song: Song, from playlist: Playlist) {
        if let idx = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[idx].songIDs.removeAll { $0 == song.id }
            savePlaylists()
        }
    }

    func songsForPlaylist(_ playlist: Playlist) -> [Song] {
        playlist.songIDs.compactMap { id in songs.first { $0.id == id } }
    }
}
