import Foundation

struct HeadphoneEQ: Sendable {
    static let bundleID = "com.onlyeq.app"
    static let aggregateUIDPrefix = "OnlyEQ-Aggregate-"
    static let tapExclusionsChanged = Notification.Name("com.onlyeq.app.tapExclusionsChanged")

    struct TapExclusions: Decodable {
        private let onlyEQPID: Int32
        private let configuredBundleIDs: Set<String>
        private let excludedPIDs: Set<Int32>

        func contains(bundleID: String, pid: Int32, runningOnlyEQPIDs: Set<Int32>) -> Bool {
            runningOnlyEQPIDs.contains(onlyEQPID) && configuredBundleIDs.contains(bundleID) && excludedPIDs.contains(pid)
        }
    }

    struct Band: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable {
            case peak, lowShelf, highShelf, lowPass, highPass, notch, bandPass

            var filter: EQFilterType {
                switch self {
                case .peak: .peaking
                case .lowShelf: .lowShelf
                case .highShelf: .highShelf
                case .lowPass: .lowPass
                case .highPass: .highPass
                case .notch: .notch
                case .bandPass: .bandPass
                }
            }
        }

        let type: Kind?
        let frequency: Double
        var gain: Double? = nil
        var q: Double? = nil
        var isEnabled: Bool? = nil

        func rendered(strength: Double) -> EQRenderBand? {
            let gain = (self.gain ?? 0) * strength
            let q = self.q ?? 1.41
            guard isEnabled != false, frequency.isFinite, frequency > 0, gain.isFinite, abs(gain) <= 120,
                  q.isFinite, q > 0 else { return nil }
            return .init(type: (type ?? .peak).filter, frequency: frequency, gain: gain, q: q)
        }
    }

    struct Preset: Decodable, Identifiable, Sendable {
        struct Adjustment: Decodable, Sendable {
            let bassDB: Double?
            let trebleDB: Double?
            let tiltDB: Double?
            let strength: Double?
        }

        let id: UUID
        let name: String
        var preampDB: Double? = nil
        var bands: [Band]? = nil
        var adjustment: Adjustment? = nil

        var renderedBands: [EQRenderBand] {
            let strength = adjustment?.strength ?? 1
            var result = (bands ?? []).compactMap { $0.rendered(strength: strength) }
            func shelf(_ type: EQFilterType, _ frequency: Double, _ gain: Double?, _ q: Double) {
                guard let gain, gain.isFinite, gain != 0, abs(gain) <= 120 else { return }
                result.append(.init(type: type, frequency: frequency, gain: gain, q: q))
            }
            shelf(.lowShelf, 105, adjustment?.bassDB, 0.71)
            shelf(.highShelf, 2500, adjustment?.trebleDB, 0.71)
            shelf(.lowShelf, 1000, adjustment?.tiltDB.map { -$0 }, 0.5)
            shelf(.highShelf, 1000, adjustment?.tiltDB, 0.5)
            return Array(result.prefix(EQEngine.maxRenderBands))
        }
    }

    struct Model: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let sensitivity: Double?
        let sensitivityUnit: String?
        let impedanceOhms: Double?
        let trimDB: Double?
        let presetIDs: [UUID]?
        let activePresetID: UUID?

        var sensitivityDBPerVolt: Double? {
            guard let sensitivity, sensitivity.isFinite else { return nil }
            if sensitivityUnit == "dBPerVolt" { return sensitivity }
            guard let impedanceOhms, impedanceOhms.isFinite, impedanceOhms > 0 else { return nil }
            return sensitivity + 10 * log10(1000 / impedanceOhms)
        }
    }

    struct DeviceLibrary: Decodable, Sendable {
        let deviceName: String?
        let models: [Model]?
        let activeModelID: UUID?
        let levelMatchEnabled: Bool?
        let presetMatchEnabled: Bool?
    }

    struct Profile: Decodable, Sendable {
        let deviceName: String?
        let presetID: UUID?
        let presetName: String?
        let autoApply: Bool?
    }

    struct Choice: Codable {
        var modelID: UUID?
        var presetByModel: [String: UUID] = [:]
        var usePlayerEQ = false
        var groupID: String?
        var catalogPresets: [String: String]?
    }

    enum Source: String, Sendable { case onlyEQ = "OnlyEQ", library = "Library" }

    struct CatalogPreset: Identifiable, Sendable {
        let id: String
        let preset: Preset
        let source: Source
        let model: Model?
        let deviceKey: String?
    }

    struct Group: Identifiable, Sendable {
        let id: String
        let name: String
        var presets: [CatalogPreset] = []
    }

    static func renderSettingsChanged(from old: Selection?, to new: Selection?) -> Bool {
        old?.bands != new?.bands || (old?.preampDB ?? 0) != (new?.preampDB ?? 0)
    }

    struct Selection: Equatable {
        let headphoneName: String?
        let modelID: UUID?
        let presetName: String
        let presetID: UUID
        let bands: [EQRenderBand]
        let basePreampDB: Double
        let trimDB: Double

        var preampDB: Double { basePreampDB + trimDB }
        var label: String { headphoneName.map { "\($0) – \(presetName)" } ?? presetName }
        var altersSignal: Bool {
            preampDB != 0 || bands.contains { band in
                switch band.type {
                case .peaking, .lowShelf, .highShelf: band.gain != 0
                case .lowPass, .highPass, .notch, .bandPass: true
                }
            }
        }
    }

    let presets: [Preset]
    let libraries: [String: DeviceLibrary]
    let profiles: [String: Profile]
    let working: [String: Preset]
    let textGroups: [Group]

    init(directory: URL? = nil, textGroups: [Group] = []) throws {
        func read<T: Decodable>(_ name: String, fallback: T) throws -> T {
            guard let directory else { return fallback }
            let url = directory.appendingPathComponent(name)
            do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: url)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return fallback }
        }
        presets = Self.builtIns + (try read("presets.json", fallback: [Preset]()))
        libraries = try read("headphones.json", fallback: [String: DeviceLibrary]())
        profiles = try read("profiles.json", fallback: [String: Profile]())
        working = try read("working-presets.json", fallback: [String: Preset]())
        self.textGroups = textGroups
    }

    static func readTextGroups(at root: URL) throws -> [Group] {
        let fm = FileManager.default
        var groups: [String: Group] = [:]
        func children(_ url: URL) throws -> [URL] {
            try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                                       options: .skipsHiddenFiles).sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        // The iPhone Documents folder also accepts a copied "presets" container.
        for folder in try children(root) where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let folders = folder.lastPathComponent.caseInsensitiveCompare("presets") == .orderedSame ? try children(folder) : [folder]
            for headphone in folders where (try? headphone.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let name = headphoneName(headphone.lastPathComponent)
                let id = nameKey(name)
                for file in try children(headphone) where file.pathExtension.lowercased() == "txt" {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                          let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                    let name = file.deletingPathExtension().lastPathComponent
                    let key = presetKey(name)
                    guard let preset = parseEqualizerAPO(text, name: name, id: UUID(stableKey: "EQ Library/\(id)/\(key)")) else { continue }
                    if groups[id]?.presets.contains(where: { $0.id == key }) != true {
                        groups[id, default: Group(id: id, name: headphoneName(headphone.lastPathComponent))]
                            .presets.append(.init(id: key, preset: preset, source: .library, model: nil, deviceKey: nil))
                    }
                }
            }
        }
        return Array(groups.values)
    }

    private static func headphoneName(_ name: String) -> String {
        (name.components(separatedBy: " · ").first ?? name).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func presetKey(_ name: String) -> String {
        let parts = name.components(separatedBy: " · ")
        return nameKey(parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : name)
    }

    struct TextImport {
        let documents: URL
        var root: URL { documents.appendingPathComponent("EQ Presets", isDirectory: true) }

        init(documents: URL) {
            self.documents = documents.resolvingSymlinksInPath()
        }

        struct Issue: Identifiable, Sendable {
            let file: URL
            let reason: String?
            var id: URL { file }
        }

        struct Summary: Sendable {
            var imported: [URL] = []
            var unassigned: [URL] = []
            var skipped: [Issue] = []
        }

        struct Scan: Sendable {
            var groups: [Group] = []
            var issues: [Issue] = []
        }

        enum Failure: LocalizedError {
            case encoding, filters, duplicate, name
            var errorDescription: String? {
                switch self {
                case .encoding: "Unsupported text encoding"
                case .filters: "No valid Equalizer APO filters"
                case .duplicate: "Duplicate preset name"
                case .name: "Invalid headphone or preset name"
                }
            }
        }

        private let fm = FileManager.default
        private static let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]

        static func parse(_ data: Data, name: String, id: UUID = UUID()) throws -> Preset {
            let encodings: [String.Encoding]
            let payload: Data
            if data.starts(with: [0xFF, 0xFE]) {
                encodings = [.utf16LittleEndian]; payload = data.dropFirst(2)
            } else if data.starts(with: [0xFE, 0xFF]) {
                encodings = [.utf16BigEndian]; payload = data.dropFirst(2)
            } else if data.starts(with: [0xEF, 0xBB, 0xBF]) {
                encodings = [.utf8]; payload = data.dropFirst(3)
            } else {
                encodings = data.contains(0) ? [.utf16LittleEndian, .utf16BigEndian] : [.utf8]
                payload = data
            }
            var decoded = false
            for encoding in encodings {
                guard let text = String(data: payload, encoding: encoding) else { continue }
                decoded = true
                if let preset = parseEqualizerAPO(text, name: name, id: id),
                   preset.bands?.contains(where: { band in
                       var enabled = band
                       enabled.isEnabled = true
                       return enabled.rendered(strength: 1) != nil
                   }) == true { return preset }
            }
            throw decoded ? Failure.filters : Failure.encoding
        }

        func scan() throws -> Scan {
            try prepareRoot()
            var result = Scan()
            for parent in [documents, root] {
                for file in try children(parent) where isText(file) {
                    let names = Self.names(file)
                    do {
                        _ = try Self.parse(Data(contentsOf: file), name: names.preset)
                        if let headphone = names.headphone {
                            _ = try store(file, headphone: headphone, preset: names.preset, move: true)
                        } else {
                            result.issues.append(Issue(file: file, reason: nil))
                        }
                    } catch {
                        result.issues.append(Issue(file: file, reason: error.localizedDescription))
                    }
                }
            }
            var groups: [String: Group] = [:]
            for folder in try children(root) where isDirectory(folder) {
                let folders = nameKey(folder.lastPathComponent) == "presets"
                    ? [folder] + (try children(folder)).filter(isDirectory) : [folder]
                for headphone in folders {
                    let name = headphoneName(headphone.lastPathComponent)
                    let id = nameKey(name)
                    for file in try children(headphone) where isText(file) {
                        let filename = file.deletingPathExtension().lastPathComponent
                        let key = presetKey(filename)
                        do {
                            let preset = try Self.parse(Data(contentsOf: file), name: filename,
                                                        id: UUID(stableKey: "EQ Library/\(id)/\(key)"))
                            guard groups[id]?.presets.contains(where: { $0.id == key }) != true else { throw Failure.duplicate }
                            groups[id, default: Group(id: id, name: name)].presets.append(
                                .init(id: key, preset: preset, source: .library, model: nil, deviceKey: nil))
                        } catch {
                            result.issues.append(Issue(file: file, reason: error.localizedDescription))
                        }
                    }
                }
            }
            result.groups = Array(groups.values)
            return result
        }

        func importFiles(_ urls: [URL], preserveInvalid: Bool = false) -> Summary {
            var summary = Summary()
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try prepareRoot()
                    let folder = isDirectory(url)
                    let entries = folder ? try importEntries(url) : [(url, nil)]
                    if entries.isEmpty {
                        summary.skipped.append(.init(file: url, reason: "No text presets found"))
                    }
                    for (file, containingFolder) in entries {
                        do {
                            guard isText(file) else { throw Failure.encoding }
                            let names = Self.names(file)
                            do { _ = try Self.parse(Data(contentsOf: file), name: names.preset) }
                            catch {
                                if preserveInvalid { _ = try stage(file) }
                                throw error
                            }
                            if let headphone = names.headphone ?? containingFolder {
                                summary.imported.append(try store(file, headphone: headphone, preset: names.preset, move: false))
                            } else {
                                summary.unassigned.append(try stage(file))
                            }
                        } catch {
                            summary.skipped.append(.init(file: file, reason: error.localizedDescription))
                        }
                    }
                } catch {
                    summary.skipped.append(.init(file: url, reason: error.localizedDescription))
                }
            }
            return summary
        }

        func assign(_ file: URL, to headphone: String) throws -> URL {
            try prepareRoot()
            let parent = file.deletingLastPathComponent().standardizedFileURL
            guard parent.path == documents.standardizedFileURL.path || parent.path == root.standardizedFileURL.path,
                  isText(file) else { throw Failure.name }
            let preset = Self.names(file).preset
            _ = try Self.parse(Data(contentsOf: file), name: preset)
            return try store(file, headphone: headphone, preset: preset, move: true)
        }

        private func importEntries(_ folder: URL) throws -> [(URL, String?)] {
            try children(folder).flatMap { file -> [(URL, String?)] in
                if isDirectory(file) { return try importEntries(file) }
                return isText(file) ? [(file, headphoneName(folder.lastPathComponent))] : []
            }
        }

        private static func names(_ file: URL) -> (headphone: String?, preset: String) {
            let name = file.deletingPathExtension().lastPathComponent
            guard let separator = name.range(of: " · ") else { return (nil, name) }
            let headphone = String(name[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let preset = String(name[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return headphone.isEmpty || preset.isEmpty ? (nil, name) : (headphone, preset)
        }

        private func stage(_ file: URL) throws -> URL {
            if file.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path { return file }
            let destination = root.appendingPathComponent(file.lastPathComponent)
            let key = nameKey(file.lastPathComponent)
            guard !(try children(root)).contains(where: { nameKey($0.lastPathComponent) == key }) else { throw Failure.duplicate }
            try fm.copyItem(at: file, to: destination)
            return destination
        }

        private func store(_ file: URL, headphone: String, preset: String, move: Bool) throws -> URL {
            let headphone = headphone.trimmingCharacters(in: .whitespacesAndNewlines)
            let preset = preset.trimmingCharacters(in: .whitespacesAndNewlines)
            guard [headphone, preset].allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") && !$0.contains("\0") }) else {
                throw Failure.name
            }
            let existing = try children(root).first { nameKey($0.lastPathComponent) == nameKey(headphone) }
            if let existing, !isDirectory(existing) { throw Failure.name }
            let folder = existing ?? root.appendingPathComponent(headphone, isDirectory: true)
            if existing == nil { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
            let destination = folder.appendingPathComponent(preset).appendingPathExtension("txt")
            if destination.standardizedFileURL.path == file.standardizedFileURL.path { throw Failure.duplicate }
            guard !(try children(folder)).contains(where: {
                isText($0) && (nameKey($0.deletingPathExtension().lastPathComponent) == nameKey(preset) ||
                               presetKey($0.deletingPathExtension().lastPathComponent) == nameKey(preset))
            }) else { throw Failure.duplicate }
            if move { try fm.moveItem(at: file, to: destination) }
            else { try fm.copyItem(at: file, to: destination) }
            return destination
        }

        private func prepareRoot() throws {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            guard isDirectory(root) else { throw Failure.name }
        }

        private func children(_ url: URL) throws -> [URL] {
            try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(Self.keys), options: .skipsHiddenFiles)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        private func isDirectory(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: Self.keys) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }

        private func isText(_ url: URL) -> Bool {
            guard url.pathExtension.lowercased() == "txt",
                  let values = try? url.resourceValues(forKeys: Self.keys) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
    }

    func catalog(for key: String) -> [Group] {
        var groups: [String: Group] = [:]
        var assigned = Set<UUID>()
        for device in [key] + libraries.keys.filter({ $0 != key }).sorted() {
            for model in libraries[device]?.models ?? [] {
                let name = Self.headphoneName(model.name)
                let id = Self.nameKey(name)
                let stored = storedPreset(for: model, key: device)
                let ids = (model.presetIDs ?? []) + [model.activePresetID].compactMap { $0 }
                assigned.formUnion(ids)
                let presets = (stored.id == Self.flat.id ? [] : [stored]) + ids.compactMap { self.preset(id: $0) }
                for preset in presets {
                    let presetKey = Self.presetKey(preset.name)
                    if groups[id]?.presets.contains(where: { $0.id == presetKey }) != true {
                        groups[id, default: Group(id: id, name: name)].presets.append(
                            .init(id: presetKey, preset: preset, source: .onlyEQ, model: model, deviceKey: device))
                    }
                }
            }
        }
        let builtInIDs = Set(Self.builtIns.map(\.id))
        let unassigned = presets.filter { !assigned.contains($0.id) && !builtInIDs.contains($0.id) }
        for group in textGroups {
            for preset in group.presets where groups[group.id]?.presets.contains(where: { $0.id == preset.id }) != true {
                let match = unassigned.first {
                    Self.nameKey($0.name) == Self.nameKey(preset.preset.name) ||
                    (Self.nameKey(Self.headphoneName($0.name)) == group.id && Self.presetKey($0.name) == preset.id)
                }
                if let match {
                    assigned.insert(match.id)
                    groups[group.id, default: Group(id: group.id, name: group.name)].presets.append(
                        .init(id: preset.id, preset: match, source: .onlyEQ, model: nil, deviceKey: nil))
                } else {
                    groups[group.id, default: Group(id: group.id, name: group.name)].presets.append(preset)
                }
            }
        }
        let remaining = unassigned.filter { !assigned.contains($0.id) }
        if !remaining.isEmpty {
            let id = "onlyeq:unassigned"
            groups[id] = Group(id: id, name: "OnlyEQ (Unassigned)", presets: remaining.map {
                .init(id: $0.id.uuidString, preset: $0, source: .onlyEQ, model: nil, deviceKey: nil)
            })
        }
        return groups.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { group in
            var group = group
            group.presets.sort { $0.preset.name.localizedStandardCompare($1.preset.name) == .orderedAscending }
            return group
        }
    }

    func deviceKey(uid: String, name: String) -> String {
        if libraries[uid] != nil || profiles[uid] != nil || working[uid] != nil { return uid }
        let matches = Set(libraries.filter { $0.value.deviceName == name }.keys)
            .union(profiles.filter { $0.value.deviceName == name }.keys)
        return matches.count == 1 ? (matches.first ?? uid) : uid
    }

    func models(for key: String) -> [Model] {
        if let models = libraries[key]?.models, !models.isEmpty { return models }
        var seen = Set<UUID>()
        return libraries.keys.sorted().flatMap { libraries[$0]?.models ?? [] }
            .filter { seen.insert($0.id).inserted }
    }

    func availablePresets(for modelID: UUID?, key: String) -> [Preset] {
        guard let modelID, let entry = entry(for: modelID, preferredKey: key) else { return presets }
        let ids = Set(entry.model.presetIDs ?? []).union(Self.builtIns.map(\.id))
        return presets.filter { ids.contains($0.id) || entry.model.activePresetID == $0.id }
    }

    func selection(uid: String, name: String, choice: Choice?, autoPreamp: Bool, groups: [Group]? = nil) -> Selection? {
        guard choice?.usePlayerEQ != true else { return nil }
        let key = deviceKey(uid: uid, name: name)
        let deviceLibrary = libraries[key]
        if let groupID = choice?.groupID {
            guard let group = (groups ?? catalog(for: key)).first(where: { $0.id == groupID }) else { return nil }
            let picked: CatalogPreset?
            if let presetID = choice?.catalogPresets?[groupID] {
                picked = group.presets.first { $0.id == presetID }
            } else {
                picked = group.presets.first { row in
                    guard let model = row.model, let device = row.deviceKey else { return false }
                    return row.preset.id == storedPreset(for: model, key: device).id
                } ?? group.presets.first
            }
            guard let picked else { return nil }
            if let model = picked.model, let device = picked.deviceKey {
                return modelSelection(picked.preset, model: model, device: device, preferredKey: key, autoPreamp: autoPreamp)
            }
            return Self.selection(picked.preset, model: nil, trim: 0, autoPreamp: picked.source == .onlyEQ && autoPreamp,
                                  headphoneName: groupID == "onlyeq:unassigned" ? nil : group.name)
        }
        let modelID = choice?.modelID ?? deviceLibrary?.activeModelID
        if let modelID, let entry = entry(for: modelID, preferredKey: key) {
            let pickedID = choice?.presetByModel[modelID.uuidString]
            let picked = availablePresets(for: modelID, key: key).first { $0.id == pickedID }
            let preset = picked ?? storedPreset(for: entry.model, key: entry.key)
            return modelSelection(preset, model: entry.model, device: entry.key, preferredKey: key, autoPreamp: autoPreamp)
        }
        let profile = profiles[key]
        let configured = profile?.autoApply == false ? nil : preset(id: profile?.presetID) ?? presets.first { $0.name == profile?.presetName }
        let picked = preset(id: choice?.presetByModel["device"])
        guard let preset = picked ?? working[key] ?? configured ?? (deviceLibrary == nil ? nil : Self.flat) else { return nil }
        return Self.selection(preset, model: nil, trim: 0, autoPreamp: autoPreamp)
    }

    private func modelSelection(_ preset: Preset, model: Model, device: String, preferredKey: String, autoPreamp: Bool) -> Selection {
        let library = libraries[preferredKey] ?? libraries[device]
        let activeID = model.id
        let models = (library?.models ?? []).filter { $0.id != model.id } + [model]
        let trim = Self.trim(for: model, preset: preset, models: models, autoPreamp: autoPreamp,
                             matchModels: library?.levelMatchEnabled ?? true,
                             matchPresets: library?.presetMatchEnabled ?? true,
                             folder: { model in (model.presetIDs ?? []).compactMap { self.preset(id: $0) } },
                             stored: { model in storedPreset(for: model, key: model.id == activeID ? device : preferredKey) })
        return Self.selection(preset, model: model, trim: trim, autoPreamp: autoPreamp)
    }

    private func entry(for id: UUID, preferredKey: String) -> (model: Model, key: String)? {
        for key in [preferredKey] + libraries.keys.sorted() {
            if let model = libraries[key]?.models?.first(where: { $0.id == id }) { return (model, key) }
        }
        return nil
    }

    private func preset(id: UUID?) -> Preset? { presets.first { $0.id == id } }

    private func storedPreset(for model: Model, key: String) -> Preset {
        working["\(key)#\(model.id.uuidString)"] ?? preset(id: model.activePresetID) ?? Self.flat
    }

    private static func selection(_ preset: Preset, model: Model?, trim: Double, autoPreamp: Bool, headphoneName: String? = nil) -> Selection {
        .init(headphoneName: model?.name ?? headphoneName, modelID: model?.id, presetName: preset.name, presetID: preset.id,
              bands: preset.renderedBands, basePreampDB: preamp(for: preset, auto: autoPreamp), trimDB: trim)
    }

    private static let rate = 48_000.0
    private static func grid(_ count: Int) -> [Double] {
        (0..<count).map { 20 * pow(1000, Double($0) / Double(count - 1)) }
    }

    private static func preamp(for preset: Preset, auto: Bool) -> Double {
        guard auto else { return min(120, max(-120, preset.preampDB ?? 0)) }
        let coefficients = preset.renderedBands.map { $0.coefficients(at: rate) }
        let peak = grid(512).map { EQEngine.magnitudeResponseDB(at: $0, sampleRate: rate, coefficients: coefficients) }.max() ?? 0
        return -(max(0, peak) * 100).rounded(.up) / 100
    }

    private static func level(_ preset: Preset, autoPreamp: Bool) -> Double {
        let preamp = preamp(for: preset, auto: autoPreamp)
        let coefficients = preset.renderedBands.map { $0.coefficients(at: rate) }
        let weighting: [EQRenderBand] = [
            .init(type: .highPass, frequency: 38.135, gain: 0, q: 0.5003),
            .init(type: .highShelf, frequency: 1681.97, gain: 3.9998, q: 0.7071752)
        ]
        let k = weighting.map { $0.coefficients(at: rate) }
        var weighted = 0.0, total = 0.0
        for frequency in grid(256) {
            let w = pow(10, EQEngine.magnitudeResponseDB(at: frequency, sampleRate: rate, coefficients: k) / 10)
            let response = preamp + EQEngine.magnitudeResponseDB(at: frequency, sampleRate: rate, coefficients: coefficients)
            weighted += w * pow(10, response / 10)
            total += w
        }
        return weighted > 0 && total > 0 ? 10 * log10(weighted / total) : preamp
    }

    private static func trim(for active: Model, preset: Preset, models: [Model], autoPreamp: Bool,
                             matchModels: Bool, matchPresets: Bool, folder: (Model) -> [Preset], stored: (Model) -> Preset) -> Double {
        var levels: [UUID: Double] = [:]
        func cachedLevel(_ preset: Preset) -> Double {
            if let hit = levels[preset.id] { return hit }
            let value = level(preset, autoPreamp: autoPreamp)
            levels[preset.id] = value
            return value
        }
        func reference(_ model: Model, current: Double) -> Double {
            guard matchPresets else { return current }
            return (folder(model).map(cachedLevel) + [current]).min() ?? current
        }
        let live = level(preset, autoPreamp: autoPreamp)
        let matched = reference(active, current: live)
        let presetTrim = min(0, matched - live)
        guard matchModels, let sensitivity = active.sensitivityDBPerVolt else { return presetTrim }
        let activeLevel = sensitivity + matched + (active.trimDB ?? 0)
        let quietest = models.filter { $0.id != active.id }.compactMap { model -> Double? in
            guard let sensitivity = model.sensitivityDBPerVolt else { return nil }
            let modelLevel = level(stored(model), autoPreamp: autoPreamp)
            return sensitivity + reference(model, current: modelLevel) + (model.trimDB ?? 0)
        }.min() ?? activeLevel
        let trim = presetTrim + min(0, quietest - activeLevel)
        return trim.isFinite ? trim : 0
    }

    static func parseEqualizerAPO(_ text: String, name: String, id: UUID = UUID()) -> Preset? {
        let kinds: [String: Band.Kind] = [
            "PK": .peak, "PEQ": .peak, "LS": .lowShelf, "LSC": .lowShelf, "LSQ": .lowShelf, "LS6DB": .lowShelf,
            "LS12DB": .lowShelf, "HS": .highShelf, "HSC": .highShelf, "HSQ": .highShelf, "HS6DB": .highShelf,
            "HS12DB": .highShelf, "LP": .lowPass, "LPQ": .lowPass, "HP": .highPass, "HPQ": .highPass,
            "NO": .notch, "NOTCH": .notch, "BP": .bandPass
        ]
        var preset = Preset(id: id, name: name, bands: [])
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let field = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let parts = line[line.index(after: colon)...].split(whereSeparator: \.isWhitespace)
            if field == "preamp" {
                preset.preampDB = parts.first.flatMap { Double($0) }
                continue
            }
            guard field.hasPrefix("filter"), parts.count > 1, let type = kinds[parts[1].uppercased()] else { continue }
            func value(_ key: String) -> Double? {
                guard let index = parts.firstIndex(where: { $0.caseInsensitiveCompare(key) == .orderedSame }),
                      index + 1 < parts.count else { return nil }
                return Double(parts[index + 1])
            }
            if let frequency = value("Fc") {
                preset.bands?.append(.init(type: type, frequency: frequency, gain: value("Gain"), q: value("Q"),
                                           isEnabled: parts[0].uppercased() == "ON"))
            }
        }
        return preset.bands?.isEmpty == false || preset.preampDB != nil ? preset : nil
    }

    private static let flat = Preset(id: UUID(uuidString: "6F6C7945-5100-4000-8000-000000000001")!, name: "Flat")
    private static let builtIns = [
        flat,
        Preset(id: UUID(uuidString: "6F6C7945-5100-4000-8000-000000000002")!, name: "Harman Target", preampDB: -4, bands: [
            .init(type: .lowShelf, frequency: 105, gain: 4, q: 0.71), .init(type: .peak, frequency: 200, gain: -1, q: 1),
            .init(type: .peak, frequency: 3000, gain: 2, q: 1.2), .init(type: .highShelf, frequency: 10000, gain: 1.5, q: 0.71)
        ]),
        Preset(id: UUID(uuidString: "6F6C7945-5100-4000-8000-000000000003")!, name: "Late Night", preampDB: -2, bands: [
            .init(type: .lowShelf, frequency: 120, gain: -4, q: 0.71), .init(type: .peak, frequency: 2500, gain: 2, q: 1),
            .init(type: .highShelf, frequency: 9000, gain: -2, q: 0.71)
        ])
    ]
}
