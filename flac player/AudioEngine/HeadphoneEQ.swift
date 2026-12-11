import Foundation

struct HeadphoneEQ {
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

    struct Band: Decodable {
        enum Kind: String, Decodable {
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

    struct Preset: Decodable, Identifiable {
        struct Adjustment: Decodable {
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

    struct Model: Decodable, Identifiable {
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

    struct DeviceLibrary: Decodable {
        let deviceName: String?
        let models: [Model]?
        let activeModelID: UUID?
        let levelMatchEnabled: Bool?
        let presetMatchEnabled: Bool?
    }

    struct Profile: Decodable {
        let deviceName: String?
        let presetID: UUID?
        let presetName: String?
        let autoApply: Bool?
    }

    struct Choice: Codable {
        var modelID: UUID?
        var presetByModel: [String: UUID] = [:]
        var usePlayerEQ = false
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

    init(directory: URL) throws {
        func read<T: Decodable>(_ name: String, fallback: T) throws -> T {
            let url = directory.appendingPathComponent(name)
            do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: url)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return fallback }
        }
        presets = Self.builtIns + (try read("presets.json", fallback: [Preset]()))
        libraries = try read("headphones.json", fallback: [String: DeviceLibrary]())
        profiles = try read("profiles.json", fallback: [String: Profile]())
        working = try read("working-presets.json", fallback: [String: Preset]())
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

    func selection(uid: String, name: String, choice: Choice?, autoPreamp: Bool) -> Selection? {
        guard choice?.usePlayerEQ != true else { return nil }
        let key = deviceKey(uid: uid, name: name)
        let deviceLibrary = libraries[key]
        let modelID = choice?.modelID ?? deviceLibrary?.activeModelID
        if let modelID, let entry = entry(for: modelID, preferredKey: key) {
            let pickedID = choice?.presetByModel[modelID.uuidString]
            let picked = availablePresets(for: modelID, key: key).first { $0.id == pickedID }
            let preset = picked ?? storedPreset(for: entry.model, key: entry.key)
            let library = deviceLibrary ?? libraries[entry.key]
            let models = (library?.models ?? []).filter { $0.id != modelID } + [entry.model]
            let trim = Self.trim(for: entry.model, preset: preset, models: models, autoPreamp: autoPreamp,
                                 matchModels: library?.levelMatchEnabled ?? true,
                                 matchPresets: library?.presetMatchEnabled ?? true,
                                 folder: { model in (model.presetIDs ?? []).compactMap { self.preset(id: $0) } },
                                 stored: { model in storedPreset(for: model, key: model.id == modelID ? entry.key : key) })
            return Self.selection(preset, model: entry.model, trim: trim, autoPreamp: autoPreamp)
        }
        let profile = profiles[key]
        let configured = profile?.autoApply == false ? nil : preset(id: profile?.presetID) ?? presets.first { $0.name == profile?.presetName }
        let picked = preset(id: choice?.presetByModel["device"])
        guard let preset = picked ?? working[key] ?? configured ?? (deviceLibrary == nil ? nil : Self.flat) else { return nil }
        return Self.selection(preset, model: nil, trim: 0, autoPreamp: autoPreamp)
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

    private static func selection(_ preset: Preset, model: Model?, trim: Double, autoPreamp: Bool) -> Selection {
        .init(headphoneName: model?.name, modelID: model?.id, presetName: preset.name, presetID: preset.id,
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

    static func parseEqualizerAPO(_ text: String, name: String) -> Preset? {
        let kinds: [String: Band.Kind] = [
            "PK": .peak, "PEQ": .peak, "LS": .lowShelf, "LSC": .lowShelf, "LSQ": .lowShelf, "LS6DB": .lowShelf,
            "LS12DB": .lowShelf, "HS": .highShelf, "HSC": .highShelf, "HSQ": .highShelf, "HS6DB": .highShelf,
            "HS12DB": .highShelf, "LP": .lowPass, "LPQ": .lowPass, "HP": .highPass, "HPQ": .highPass,
            "NO": .notch, "NOTCH": .notch, "BP": .bandPass
        ]
        var preset = Preset(id: UUID(), name: name, bands: [])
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
