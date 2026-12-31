import Foundation
import Observation

@Observable
class MusicLibrary {
    var songs: [Song] {
        get { _ = songsRevision; return indexedSongs }
        set { indexedSongs = newValue; rebuildGroups(); songsRevision &+= 1 }
    }
    @ObservationIgnored private var indexedSongs: [Song] = []
    private(set) var songsRevision = 0
    var playlists: [Playlist] = []
    var newTracksAdded = 0
    private(set) var playStats: [String: PlayStats] = [:] {
        didSet { rebuildPlayRankings() }
    }
    private(set) var folders: [MusicFolder] = []
    private(set) var folderSongCounts: [UUID: Int] = [:]
    private(set) var isScanning = false
    var onScanFinished: (() -> Void)?
    private let folderStore: MusicFolderStore
    private let scanQueue = DispatchQueue(label: "library.scan", qos: .userInitiated)
    private var scanGeneration = 0
    private var pendingRescan = false
    private final class ScanCancellation {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }
    private var activeScan: ScanCancellation?
    private var unavailableRoots: Set<UUID> = []
    private var legacyAliases: [String: String] = [:]
    private var detachedSongs: [Song] = []
    private var detachedNames: [String: String] = [:]
    private(set) var albums: [Album] = []
    private(set) var artists: [String] = []
    private var songsByID: [String: Song] = [:]
    private let playlistsURL: URL
    private let cacheURL: URL
    private let statsURL: URL
    private let indexURL: URL
    private var legacyCache: [String: [Float]] = [:]
    private var amplitudeCache: [String: [Float]] = [:]
    private var completedAmplitudes: [String: [Float]] = [:]
    private var cacheSave: DispatchWorkItem?
    private var completedSinceSave = 0

    var recentlyAdded: [Song] { Array(songs.sorted { $0.dateAdded > $1.dateAdded }.prefix(50)) }
    func albums(containing rankedSongs: [Song]) -> [Album] {
        let byID = Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0) })
        var seen = Set<Album.ID>()
        return rankedSongs.compactMap { song in
            let id = Album.ID(artist: song.albumArtist, title: song.album, compilation: song.isCompilation)
            return seen.insert(id).inserted ? byID[id] : nil
        }
    }
    private(set) var recentlyPlayed: [Song] = []
    private(set) var mostPlayed: [Song] = []

    private func rebuildPlayRankings() {
        let played = indexedSongs.compactMap { song in playStats[song.id].map { (song, $0) } }
        recentlyPlayed = played.compactMap { song, stats in stats.lastPlayed.map { (song, $0) } }
            .sorted { $0.1 > $1.1 }.prefix(50).map(\.0)
        mostPlayed = played.filter { $0.1.playCount > 0 }.sorted {
            $0.1.playCount == $1.1.playCount ? $0.0.title < $1.0.title : $0.1.playCount > $1.1.playCount
        }.prefix(50).map(\.0)
    }

    init(support: URL = MusicFolderStore.supportDirectory) {
        folderStore = MusicFolderStore(support: support)
        #if os(iOS)
        let storage = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let storage = support
        #endif
        playlistsURL = storage.appendingPathComponent("playlists.json")
        #if os(iOS)
        cacheURL = storage.appendingPathComponent("amplitudeCache.rms.v1.json")
        #else
        cacheURL = storage.appendingPathComponent("amplitudeCache.v2.json")
        #endif
        statsURL = storage.appendingPathComponent("playStats.json")
        indexURL = support.appendingPathComponent("library-index.v1.json")
        folders = folderStore.folders
        loadPlaylists()
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: data) { amplitudeCache = decoded }
        if let data = try? Data(contentsOf: statsURL),
           let decoded = try? JSONDecoder().decode([String: PlayStats].self, from: data) { playStats = decoded }
        #if os(macOS)
        if let data = try? Data(contentsOf: storage.appendingPathComponent("amplitudeCache.json")),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: data) { legacyCache = decoded }
        #endif
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([Song].self, from: data) {
            let roots = rootsByID()
            let cached = decoded.map { entry in
                var song = entry
                if let root = roots[song.sourceID] {
                    song.url = root.appendingPathComponent(song.relativePath)
                }
                song.isAvailable = roots[song.sourceID] != nil
                song.amplitudeData = amplitudeCache[song.id] ?? []
                return song
            }
            let names = folderNames
            let linked = cached.filter { !isUnlinkedSongID($0.id) }
            detachedSongs = cached.filter { isUnlinkedSongID($0.id) }
            let unique = Self.deduplicateFiles(linked, roots: roots, detached: detachedSongs)
            registerAliases(unique.aliases, entries: Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), names: names)
            migrate(using: unique.songs, folderNames: names, pruneUnlinked: false)
            songs = unique.songs.map { song in
                var updated = song
                updated.amplitudeData = amplitudeCache[song.id] ?? []
                return updated
            }
        }
    }

    func isReachable(_ folder: MusicFolder) -> Bool { folderStore.isReachable(folder) }

    func addFolder(pickedURL: URL, replacing: Set<UUID> = []) throws {
        if !replacing.isEmpty { invalidateScan() }
        do { try folderStore.add(pickedURL: pickedURL, replacing: replacing) }
        catch {
            if !replacing.isEmpty { refresh() }
            throw error
        }
        updateLinkedFolders()
        refresh()
    }

    func removeFolder(_ folder: MusicFolder) {
        invalidateScan()
        folderStore.remove(folder)
        updateLinkedFolders()
        refresh()
    }

    private var folderNames: [String: String] {
        Dictionary(uniqueKeysWithValues: folders.map { ($0.id.uuidString, $0.name) })
    }

    private func updateLinkedFolders() {
        let previousNames = folderNames
        folders = folderStore.folders
        let removed = previousNames.filter { folderNames[$0.key] == nil }
        guard !removed.isEmpty else { return }
        detachedNames.merge(removed) { _, current in current }
        detachedSongs += songs.filter { removed[$0.sourceID] != nil }
        songs.removeAll { removed[$0.sourceID] != nil }
        for id in removed.keys.compactMap(UUID.init(uuidString:)) { folderSongCounts.removeValue(forKey: id) }
    }

    func isUnlinkedSongID(_ id: String) -> Bool {
        guard let slash = id.firstIndex(of: "/"), let source = UUID(uuidString: String(id[..<slash])) else { return false }
        return !folders.contains { $0.id == source }
    }

    func disconnectVolume(_ volume: URL, stopPlayback: (Set<String>) -> Void) {
        let root = volume.standardizedFileURL.path
        let disconnected = folderStore.reachable.filter {
            let path = $0.url.standardizedFileURL.path
            return path == root || path.hasPrefix(root + "/")
        }.map { $0.folder.id }
        guard !disconnected.isEmpty else { return }
        unavailableRoots.formUnion(disconnected)
        stopPlayback(Set(disconnected.map(\.uuidString)))
        invalidateScan()
        for id in disconnected { folderStore.disconnect(id) }
        songs = songs.map { entry in
            var song = entry
            if let id = UUID(uuidString: song.sourceID), unavailableRoots.contains(id) {
                song.isAvailable = false
            }
            return song
        }
    }

    func volumeMounted() {
        unavailableRoots.removeAll()
        refresh()
    }

    private func invalidateScan() {
        scanGeneration += 1
        activeScan?.cancel()
        scanQueue.sync {}
        activeScan = nil
        isScanning = false
        pendingRescan = false
    }

    private func rootsByID() -> [String: URL] {
        var roots = Dictionary(uniqueKeysWithValues: folderStore.reachable.compactMap { entry -> (String, URL)? in
            unavailableRoots.contains(entry.folder.id) ? nil : (entry.folder.id.uuidString, entry.url)
        })
        #if os(iOS)
        roots[SongIdentity.documents] = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
        return roots
    }

    func song(withID id: String) -> Song? { songsByID[id] }

    func migratedSongID(_ id: String) -> String {
        songsByID[id] != nil ? id : SongIdentity.migrate(id, aliases: legacyAliases)
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(songs) { try? data.write(to: indexURL, options: .atomic) }
    }

    private func rebuildGroups() {
        rebuildPlayRankings()
        songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let artistKeys = Dictionary(songs.map { ($0.albumArtist, $0.albumArtistSort) }, uniquingKeysWith: { first, _ in first })
        artists = artistKeys.keys.sorted {
            Self.localizedLess(artistKeys[$0] ?? $0, artistKeys[$1] ?? $1, tie: ($0, $1))
        }
        albums = Dictionary(grouping: songs) { Album.ID(artist: $0.albumArtist, title: $0.album, compilation: $0.isCompilation) }
            .map { key, tracks in
                let sorted = tracks.sorted {
                    let left = ($0.discNumber ?? 0, $0.trackNumber ?? 0)
                    let right = ($1.discNumber ?? 0, $1.trackNumber ?? 0)
                    return left == right ? Self.localizedLess($0.titleSort, $1.titleSort, tie: ($0.id, $1.id)) : left < right
                }
                return Album(id: key, title: key.title, artist: key.artist,
                             year: sorted.compactMap { $0.year }.first,
                             artworkSong: sorted.first { $0.hasArtwork }, songs: sorted)
            }.sorted {
                let left = $0.songs.first, right = $1.songs.first
                let a = left?.albumArtistSort ?? $0.artist, b = right?.albumArtistSort ?? $1.artist
                if a.localizedStandardCompare(b) != .orderedSame { return Self.localizedLess(a, b) }
                return Self.localizedLess(left?.albumSort ?? $0.title, right?.albumSort ?? $1.title,
                                          tie: ($0.songs.first?.id ?? "", $1.songs.first?.id ?? ""))
            }
    }

    static func localizedLess(_ a: String, _ b: String, tie: (String, String) = ("", "")) -> Bool {
        let comparison = a.localizedStandardCompare(b)
        return comparison == .orderedSame ? tie.0 < tie.1 : comparison == .orderedAscending
    }

    struct SongsSection: Identifiable {
        let id: String
        let songs: [Song]
    }

    static func songsSections(albums: [Album]) -> [SongsSection] {
        let artists = Dictionary(grouping: albums, by: \.artist)
        let ordered = artists.map { artist, albums in
            let tags = albums.lazy.flatMap(\.songs).map {
                $0.albumArtistSort.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty && $0 != artist }
            return (artist: artist, key: tags.min(by: { localizedLess($0, $1, tie: ($0, $1)) }) ?? artist, albums: albums)
        }.sorted { localizedLess($0.key, $1.key, tie: ($0.artist, $1.artist)) }
        var sections: [String: [Song]] = [:]
        for artist in ordered {
            let letter = artist.key.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.first
            let label = letter.map { scalar -> String in
                switch scalar.value {
                case 65...90, 97...122: String(scalar).uppercased()
                default: "#"
                }
            } ?? "#"
            for album in artist.albums.sorted(by: { left, right in
                let a = left.year ?? Int.max, b = right.year ?? Int.max
                if a != b { return a < b }
                return localizedLess(left.title, right.title, tie: (left.songs.first?.id ?? "", right.songs.first?.id ?? ""))
            }) {
                sections[label, default: []].append(contentsOf: album.songs)
            }
        }
        return sections.keys.sorted { $1 == "#" ? $0 != "#" : ($0 != "#" && $0 < $1) }
            .map { SongsSection(id: $0, songs: sections[$0, default: []]) }
    }

    private static func deduplicateFiles(_ songs: [Song], roots: [String: URL], detached: [Song] = [])
        -> (songs: [Song], aliases: [String: String]) {
        let paths = roots.mapValues { LinkedFolderPath($0) }
        let preferred = songs.sorted { a, b in
            if a.isAvailable != b.isAvailable { return a.isAvailable }
            #if os(iOS)
            if (a.sourceID == SongIdentity.documents) != (b.sourceID == SongIdentity.documents) {
                return a.sourceID == SongIdentity.documents
            }
            #endif
            let aDepth = paths[a.sourceID]?.components.count ?? 0
            let bDepth = paths[b.sourceID]?.components.count ?? 0
            if aDepth != bDepth { return aDepth > bDepth }
            return a.id < b.id
        }
        var files = SongIdentity.ResolvedFiles()
        for song in preferred {
            files.record(song.url, id: song.id, caseSensitive: paths[song.sourceID]?.caseSensitive)
        }
        for song in detached {
            files.aliasIfKnown(song.url, id: song.id)
        }
        return (songs.filter { files.aliases[$0.id] == nil }, files.aliases)
    }

    private func registerAliases(_ aliases: [String: String], entries: [String: Song], names: [String: String]) {
        legacyAliases.merge(aliases) { _, current in current }
        for (id, owner) in aliases {
            guard let duplicate = entries[id] else { continue }
            if duplicate.sourceID == SongIdentity.documents || names[duplicate.sourceID] != nil {
                legacyAliases[SongIdentity.legacyUUID(folderName: names[duplicate.sourceID],
                                                      relativePath: duplicate.relativePath)] = owner
            }
        }
    }

    func refresh() {
        guard !isScanning else { pendingRescan = true; return }
        isScanning = true
        let generation = scanGeneration
        folderStore.reconnectAll(excluding: unavailableRoots)
        folders = folderStore.folders
        let roots = rootsByID()
        let old = songsByID
        let names = folderNames
        let detached = detachedSongs
        let detachedNames = detachedNames
        let scan = ScanCancellation()
        activeScan = scan
        scanQueue.async { [weak self] in
            var found: [String: Song] = [:]
            var scanned = Set<String>()
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            for (source, root) in roots {
                if scan.isCancelled { return }
                var complete = true
                guard let enumerator = FileManager.default.enumerator(at: root,
                    includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in complete = false; return true }) else { continue }
                for case let url as URL in enumerator {
                    if scan.isCancelled { return }
                    guard !url.lastPathComponent.hasPrefix("._"),
                          Song.supportedExtensions.contains(url.pathExtension.lowercased()),
                          let relative = SongIdentity.relativePath(of: url, in: root) else { continue }
                    guard let values = try? url.resourceValues(forKeys: keys) else { complete = false; continue }
                    guard values.isRegularFile == true else { continue }
                    let id = SongIdentity.id(source: source, relativePath: relative)
                    if var cached = old[id], let size = values.fileSize, let modified = values.contentModificationDate,
                       cached.fileSize == size, cached.modified == modified, cached.hasArtwork {
                        cached.url = url
                        cached.isAvailable = true
                        found[id] = cached
                    } else if let song = Song(url: url, sourceID: source, relativePath: relative, fileSize: values.fileSize,
                                              modified: values.contentModificationDate) {
                        found[id] = song
                    }
                }
                if complete { scanned.insert(source) }
            }
            for (id, entry) in old where !scanned.contains(entry.sourceID) && found[id] == nil {
                var offline = entry
                offline.isAvailable = false
                found[id] = offline
            }
            let sourceEntries = found
            let deduplicated = Self.deduplicateFiles(Array(sourceEntries.values), roots: roots, detached: detached)
            let unique = deduplicated.songs
            let sorted = unique.sorted { Self.localizedLess($0.titleSort, $1.titleSort, tie: ($0.id, $1.id)) }
            DispatchQueue.main.async {
                guard let self, self.scanGeneration == generation else { return }
                let previousCache = self.amplitudeCache
                for song in sorted {
                    if let before = old[song.id], (before.fileSize != song.fileSize || before.modified != song.modified) {
                        self.amplitudeCache.removeValue(forKey: song.id)
                        self.completedAmplitudes.removeValue(forKey: song.id)
                        self.legacyCache.removeValue(forKey: song.url.path)
                    }
                }
                for song in sorted { self.legacyAliases.removeValue(forKey: song.id) }
                let entries = sourceEntries.merging(Dictionary(detached.map { ($0.id, $0) },
                                                               uniquingKeysWith: { first, _ in first })) { first, _ in first }
                self.registerAliases(deduplicated.aliases, entries: entries, names: names.merging(detachedNames) { first, _ in first })
                self.migrate(using: sorted, folderNames: names)
                if self.amplitudeCache != previousCache, let data = try? JSONEncoder().encode(self.amplitudeCache) {
                    try? data.write(to: self.cacheURL, options: .atomic)
                }
                self.newTracksAdded = sorted.filter { old[$0.id] == nil }.count
                self.songs = sorted.map { song in
                    var updated = song
                    updated.amplitudeData = self.amplitudeCache[song.id] ?? []
                    return updated
                }
                self.folderSongCounts = sorted.reduce(into: [:]) { counts, song in
                    if let id = UUID(uuidString: song.sourceID) { counts[id, default: 0] += 1 }
                }
                self.detachedSongs.removeAll()
                self.detachedNames.removeAll()
                self.activeScan = nil
                self.isScanning = false
                self.onScanFinished?()
                self.saveIndex()
                if self.pendingRescan { self.pendingRescan = false; self.refresh() }
            }
        }
    }

    private func migrate(using scanned: [Song], folderNames: [String: String], pruneUnlinked: Bool = true) {
        for song in scanned {
            if song.sourceID == SongIdentity.documents { legacyAliases[song.relativePath] = song.id }
            legacyAliases[SongIdentity.legacyUUID(folderName: folderNames[song.sourceID], relativePath: song.relativePath)] = song.id
        }
        let ids = Set(scanned.map(\.id))
        func mapped(_ id: String) -> String {
            ids.contains(id) ? id : SongIdentity.migrate(id, aliases: legacyAliases)
        }
        var updated = playlists
        for index in updated.indices {
            var seen = Set<String>()
            updated[index].songIDs = updated[index].songIDs.map(mapped).filter {
                (!pruneUnlinked || !isUnlinkedSongID($0)) && seen.insert($0).inserted
            }
        }
        if updated != playlists { playlists = updated; savePlaylists() }
        for key in Array(amplitudeCache.keys) where mapped(key) != key {
            let value = amplitudeCache.removeValue(forKey: key)
            if amplitudeCache[mapped(key)] == nil { amplitudeCache[mapped(key)] = value }
        }
        for song in scanned where amplitudeCache[song.id] == nil {
            if let waveform = legacyCache[song.url.path] { amplitudeCache[song.id] = waveform }
        }
        var stats = playStats
        for key in Array(stats.keys) where mapped(key) != key {
            if let previous = stats.removeValue(forKey: key) {
                let target = mapped(key)
                var combined = stats[target] ?? PlayStats()
                combined.playCount += previous.playCount
                combined.lastPlayed = [combined.lastPlayed, previous.lastPlayed].compactMap { $0 }.max()
                stats[target] = combined
            }
        }
        if stats != playStats {
            playStats = stats
            if let data = try? JSONEncoder().encode(stats) { try? data.write(to: statsURL, options: .atomic) }
        }
    }

    private func saveCache() {
        cacheSave?.cancel()
        completedSinceSave = 0
        let results = completedAmplitudes
        completedAmplitudes.removeAll()
        if !results.isEmpty {
            songs = songs.map { song in
                guard let amplitude = results[song.id] else { return song }
                var updated = song
                updated.amplitudeData = amplitude
                return updated
            }
        }
        if let data = try? JSONEncoder().encode(amplitudeCache) { try? data.write(to: cacheURL, options: .atomic) }
    }

    func cacheAmplitude(_ data: [Float], for song: Song) {
        guard !data.isEmpty, let current = songsByID[song.id], current.modified == song.modified,
              current.fileSize == song.fileSize, amplitudeCache[song.id] == nil else { return }
        amplitudeCache[song.id] = data
        songsByID[song.id]?.amplitudeData = data
        completedAmplitudes[song.id] = data
        completedSinceSave += 1
        cacheSave?.cancel()
        if completedSinceSave >= 20 { saveCache() }
        else {
            let work = DispatchWorkItem { [weak self] in self?.saveCache() }
            cacheSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
        }
    }

    func loadPlaylists() {
        if let data = try? Data(contentsOf: playlistsURL),
           let decoded = try? JSONDecoder().decode([Playlist].self, from: data) { playlists = decoded }
    }

    func savePlaylists() {
        if let data = try? JSONEncoder().encode(playlists) { try? data.write(to: playlistsURL, options: .atomic) }
    }

    @discardableResult
    func createPlaylist(name: String) -> Playlist {
        let playlist = Playlist(name: name)
        playlists.append(playlist)
        savePlaylists()
        return playlist
    }

    func renamePlaylist(_ playlist: Playlist, name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[index].name = name
        savePlaylists()
    }

    func deletePlaylist(_ playlist: Playlist) {
        playlists.removeAll { $0.id == playlist.id }
        savePlaylists()
    }

    func addSongs(_ songs: [Song], to playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        var existing = Set(playlists[index].songIDs)
        for song in songs where existing.insert(song.id).inserted { playlists[index].songIDs.append(song.id) }
        savePlaylists()
    }

    func removeSongs(at offsets: IndexSet, from playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        for offset in offsets.sorted(by: >) where playlists[index].songIDs.indices.contains(offset) {
            playlists[index].songIDs.remove(at: offset)
        }
        savePlaylists()
    }

    func moveSongs(from offsets: IndexSet, to destination: Int, in playlist: Playlist) {
        guard let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        var ids = playlists[index].songIDs
        let valid = offsets.filter { ids.indices.contains($0) }
        let moving = valid.map { ids[$0] }
        let target = min(max(destination, 0), ids.count)
        for offset in valid.reversed() { ids.remove(at: offset) }
        ids.insert(contentsOf: moving, at: target - valid.filter { $0 < target }.count)
        playlists[index].songIDs = ids
        savePlaylists()
    }

    func songsForPlaylist(_ playlist: Playlist) -> [Song] {
        let current = playlists.first { $0.id == playlist.id } ?? playlist
        return current.songIDs.compactMap { songsByID[$0] }
    }

    func recordPlay(_ song: Song) {
        let id = migratedSongID(song.id)
        guard !isUnlinkedSongID(id) else { return }
        var stats = playStats[id] ?? PlayStats()
        stats.playCount += 1
        stats.lastPlayed = Date()
        playStats[id] = stats
        if let data = try? JSONEncoder().encode(playStats) { try? data.write(to: statsURL, options: .atomic) }
    }
}
