import Foundation
import CryptoKit

/// A folder the user linked from the Files picker (e.g. On My iPhone › VOX,
/// iCloud Drive, or any folder on the Mac). Songs are read in place from it,
/// nothing is copied, so there are no duplicates.
struct MusicFolder: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var bookmark: Data
}

/// Keeps linked folders reachable across launches.
///
/// iOS: the picker hands back a URL the app may use; a plain bookmark of it
/// keeps that access across launches (iOS has no "security-scoped" bookmark
/// option). The unsandboxed Mac app uses bookmarks to locate linked folders.
final class MusicFolderStore {
    private(set) var folders: [MusicFolder] = []
    /// Resolved URLs that are currently reachable, by folder id.
    private var openURLs: [UUID: URL] = [:]
    private let fileURL: URL

    init() {
        let support = Self.supportDirectory
        fileURL = support.appendingPathComponent("musicFolders.json")
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([MusicFolder].self, from: data) {
            folders = saved
        }
        reconnectAll()
    }

    static let supportDirectory: URL = {
        let files = FileManager.default
        let userSupport = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        let bundleID = Bundle.main.bundleIdentifier ?? "sam.flac-player.mac"
        let support = userSupport.appendingPathComponent(bundleID, isDirectory: true)
        try? files.createDirectory(at: support, withIntermediateDirectories: true)
        let oldSupport = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/\(bundleID)/Data/Library/Application Support", isDirectory: true)
        for name in ["musicFolders.json", "playlists.json", "amplitudeCache.v2.json", "amplitudeCache.json", "playStats.json", "library-index.v1.json"] {
            let destination = support.appendingPathComponent(name)
            if !files.fileExists(atPath: destination.path) {
                try? files.copyItem(at: oldSupport.appendingPathComponent(name), to: destination)
            }
        }
        return support
        #else
        try? files.createDirectory(at: userSupport, withIntermediateDirectories: true)
        return userSupport
        #endif
    }()

    /// Folders that resolved and are readable right now, with their URLs.
    var reachable: [(folder: MusicFolder, url: URL)] {
        folders.compactMap { f in openURLs[f.id].map { (f, $0) } }
    }

    func isReachable(_ folder: MusicFolder) -> Bool { openURLs[folder.id] != nil }

    // MARK: - Add / remove

    enum FolderError: LocalizedError {
        case noAccess, alreadyLinked(String)
        var errorDescription: String? {
            switch self {
            case .noAccess: "The system did not grant access to that folder. Pick it again."
            case .alreadyLinked(let name): "“\(name)” is already linked."
            }
        }
    }

    @discardableResult
    func add(pickedURL url: URL) throws -> MusicFolder {
        #if os(iOS)
        let started = url.startAccessingSecurityScopedResource()
        guard started else { throw FolderError.noAccess }
        #else
        guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else { throw FolderError.noAccess }
        #endif
        let standardized = url.standardizedFileURL.path
        if let existing = reachable.first(where: { $0.url.standardizedFileURL.path == standardized }) {
            Self.closeScope(url)
            throw FolderError.alreadyLinked(existing.folder.name)
        }
        let data: Data
        do { data = try Self.makeBookmark(for: url) }
        catch { Self.closeScope(url); throw error }
        let folder = MusicFolder(id: UUID(), name: url.lastPathComponent, bookmark: data)
        folders.append(folder)
        openURLs[folder.id] = url
        save()
        return folder
    }

    func remove(_ folder: MusicFolder) {
        disconnect(folder.id)
        folders.removeAll { $0.id == folder.id }
        save()
    }

    func disconnect(_ id: UUID) {
        if let url = openURLs.removeValue(forKey: id) { Self.closeScope(url) }
    }

    /// Resolve every bookmark and open any required scope. Safe to call repeatedly.
    func reconnectAll(excluding: Set<UUID> = []) {
        var changed = false
        for index in folders.indices {
            let folder = folders[index]
            if excluding.contains(folder.id) { continue }
            if openURLs[folder.id] != nil { continue }
            guard let (url, isStale) = Self.resolve(folder.bookmark) else { continue }
            #if os(iOS)
            guard url.startAccessingSecurityScopedResource() else { continue }
            #endif
            // Check we can actually list it (the owning app may have been deleted).
            guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else {
                Self.closeScope(url)
                continue
            }
            openURLs[folder.id] = url
            if isStale, let fresh = try? Self.makeBookmark(for: url) {
                folders[index].bookmark = fresh
                changed = true
            }
        }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(folders) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Bookmarks

    private static func makeBookmark(for url: URL) throws -> Data {
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private static func resolve(_ data: Data) -> (URL, Bool)? {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withoutMounting, .withoutUI]
        if let url = try? URL(resolvingBookmarkData: data, options: options.union(.withSecurityScope),
                              relativeTo: nil, bookmarkDataIsStale: &stale) { return (url, true) }
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: data, options: options,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    private static func closeScope(_ url: URL) {
        #if os(iOS)
        url.stopAccessingSecurityScopedResource()
        #endif
    }
}

extension UUID {
    /// A UUID that is always the same for the same key, so a song keeps its
    /// identity (and its place in playlists) across launches and rescans.
    init(stableKey: String) {
        let d = Array(Insecure.MD5.hash(data: Data(stableKey.utf8)))
        self.init(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
                         d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
    }
}
