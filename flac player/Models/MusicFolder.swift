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
/// option). Mac Catalyst follows Mac rules, so there we ask for a
/// security-scoped bookmark and fall back to a plain one if the app is not
/// sandboxed.
final class MusicFolderStore {
    private(set) var folders: [MusicFolder] = []
    /// Resolved URLs whose security scope is currently open, by folder id.
    private var openURLs: [UUID: URL] = [:]
    private let fileURL: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("musicFolders.json")
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([MusicFolder].self, from: data) {
            folders = saved
        }
        reconnectAll()
    }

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
            case .noAccess: "iOS did not grant access to that folder. Pick it again from the Files browser."
            case .alreadyLinked(let name): "“\(name)” is already linked."
            }
        }
    }

    @discardableResult
    func add(pickedURL url: URL) throws -> MusicFolder {
        let started = url.startAccessingSecurityScopedResource()
        // On iOS a picked folder needs the scope; without it we cannot read or bookmark it.
        #if !targetEnvironment(macCatalyst)
        guard started else { throw FolderError.noAccess }
        #endif
        let standardized = url.standardizedFileURL.path
        if let existing = reachable.first(where: { $0.url.standardizedFileURL.path == standardized }) {
            if started { url.stopAccessingSecurityScopedResource() }
            throw FolderError.alreadyLinked(existing.folder.name)
        }
        let data = try Self.makeBookmark(for: url)
        let folder = MusicFolder(id: UUID(), name: url.lastPathComponent, bookmark: data)
        folders.append(folder)
        openURLs[folder.id] = url   // keep the scope open while the app runs
        save()
        return folder
    }

    func remove(_ folder: MusicFolder) {
        if let url = openURLs.removeValue(forKey: folder.id) {
            url.stopAccessingSecurityScopedResource()
        }
        folders.removeAll { $0.id == folder.id }
        save()
    }

    /// Resolve every bookmark and open its scope. Safe to call repeatedly.
    func reconnectAll() {
        var changed = false
        for index in folders.indices {
            let folder = folders[index]
            if openURLs[folder.id] != nil { continue }
            guard let (url, isStale) = Self.resolve(folder.bookmark) else { continue }
            let started = url.startAccessingSecurityScopedResource()
            #if !targetEnvironment(macCatalyst)
            guard started else { continue }
            #endif
            // Check we can actually list it (the owning app may have been deleted).
            guard (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil else {
                if started { url.stopAccessingSecurityScopedResource() }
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
        #if targetEnvironment(macCatalyst)
        if let scoped = try? url.bookmarkData(options: [.withSecurityScope],
                                              includingResourceValuesForKeys: nil, relativeTo: nil) {
            return scoped
        }
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    private static func resolve(_ data: Data) -> (URL, Bool)? {
        var stale = false
        #if targetEnvironment(macCatalyst)
        if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope],
                              relativeTo: nil, bookmarkDataIsStale: &stale) {
            return (url, stale)
        }
        #endif
        guard let url = try? URL(resolvingBookmarkData: data, options: [],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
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
