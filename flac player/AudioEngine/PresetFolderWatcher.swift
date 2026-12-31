import Darwin
import Foundation

@MainActor
final class PresetFolderWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: Task<Void, Never>?
    private var generation = 0

    func watch(_ roots: [URL], shallow: [URL] = [], changed: @escaping @MainActor () -> Void) {
        generation += 1
        let generation = generation
        var paths = Set<URL>()
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        for root in shallow {
            paths.insert(root)
            let files = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: keys,
                                                         options: .skipsHiddenFiles)) ?? []
            for file in files where file.pathExtension.lowercased() == "txt" {
                if let values = try? file.resourceValues(forKeys: Set(keys)),
                   values.isDirectory == false, values.isSymbolicLink != true { paths.insert(file) }
            }
        }
        for root in roots {
            var ancestor = root.deletingLastPathComponent()
            while !manager.fileExists(atPath: ancestor.path), ancestor.path != "/" {
                ancestor.deleteLastPathComponent()
            }
            paths.insert(ancestor)
            paths.insert(root)
            if let children = manager.enumerator(at: root, includingPropertiesForKeys: keys, options: .skipsHiddenFiles) {
                for case let child as URL in children {
                    guard let properties = try? child.resourceValues(forKeys: Set(keys)) else { continue }
                    if properties.isSymbolicLink == true { children.skipDescendants(); continue }
                    if properties.isDirectory == true || ["txt", "json"].contains(child.pathExtension.lowercased()) {
                        paths.insert(child)
                    }
                }
            }
        }
        let fresh: [DispatchSourceFileSystemObject] = paths.compactMap { path in
            let descriptor = open(path.path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .extend, .attrib, .link, .rename, .delete, .revoke], queue: .main)
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.schedule(roots, shallow: shallow, changed: changed)
                }
            }
            source.resume()
            return source
        }
        sources.forEach { $0.cancel() }
        sources = fresh
    }

    private func schedule(_ roots: [URL], shallow: [URL], changed: @escaping @MainActor () -> Void) {
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.watch(roots, shallow: shallow, changed: changed)
            changed()
        }
    }

    func stop() {
        generation += 1
        pending?.cancel()
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }
}
