import Foundation

enum SongIdentity {
    static let documents = "documents"

    struct ResolvedFiles {
        private var owners: [String: String] = [:]
        private(set) var aliases: [String: String] = [:]

        mutating func record(_ url: URL, id: String) {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            if let owner = owners[path], owner != id {
                aliases[id] = owner
            } else {
                owners[path] = id
            }
        }
    }

    static func relativePath(of file: URL, in root: URL) -> String? {
        let prefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    static func id(source: String, relativePath: String) -> String {
        "\(source)/\(relativePath)"
    }

    static func legacyUUID(folderName: String?, relativePath: String) -> String {
        let prefix = folderName.map { "folder:\($0)" } ?? "docs"
        return UUID(stableKey: "\(prefix)/\(relativePath)").uuidString
    }

    static func migrate(_ id: String, aliases: [String: String]) -> String {
        if let uuid = UUID(uuidString: id) { return aliases[uuid.uuidString] ?? id }
        return aliases[id] ?? id
    }
}
