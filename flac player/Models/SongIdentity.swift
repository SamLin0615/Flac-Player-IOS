import Foundation

enum SongIdentity {
    static let documents = "documents"

    struct ResolvedFiles {
        private var owners: [String: String] = [:]
        private(set) var aliases: [String: String] = [:]

        private func key(_ url: URL, caseSensitive: Bool?) -> String {
            let path = LinkedFolderPath(url, caseSensitive: caseSensitive)
            return path.components.map { path.caseSensitive ? $0 : $0.lowercased() }.joined(separator: "/")
        }

        mutating func record(_ url: URL, id: String, caseSensitive: Bool? = nil) {
            let path = key(url, caseSensitive: caseSensitive)
            if let owner = owners[path], owner != id {
                aliases[id] = owner
            } else {
                owners[path] = id
            }
        }

        mutating func aliasIfKnown(_ url: URL, id: String) {
            if let owner = owners[key(url, caseSensitive: nil)], owner != id { aliases[id] = owner }
        }
    }

    static func relativePath(of file: URL, in root: URL) -> String? {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        let linked = LinkedFolderPath(root)
        let file = LinkedFolderPath(file, caseSensitive: linked.caseSensitive)
        guard linked.components.count < file.components.count, linked.contains(file) else { return nil }
        return file.components.dropFirst(linked.components.count).joined(separator: "/")
    }

    static func id(source: String, relativePath: String) -> String {
        "\(source)/\(relativePath)"
    }

    static func legacyUUID(folderName: String?, relativePath: String) -> String {
        let prefix = folderName.map { "folder:\($0)" } ?? "docs"
        return UUID(stableKey: "\(prefix)/\(relativePath)").uuidString
    }

    static func migrate(_ id: String, aliases: [String: String]) -> String {
        var current = id
        var seen = Set<String>()
        while seen.insert(current).inserted, let next = aliases[UUID(uuidString: current)?.uuidString ?? current] {
            current = next
        }
        return current
    }
}
