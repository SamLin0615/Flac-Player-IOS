import Foundation
import CoreFoundation
import CoreGraphics
import CoreImage
import ImageIO
import AudioToolbox

struct Song: Identifiable, Hashable, Codable {
    static let supportedExtensions: Set<String> = ["flac", "wav", "aif", "aiff", "m4a", "alac", "mp3", "caf"]

    let id: String
    var url: URL
    let sourceID: String
    let relativePath: String
    let fileSize: Int?
    let modified: Date?
    var isAvailable = false
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let titleSort: String
    let artistSort: String
    let albumArtistSort: String
    let albumSort: String
    let isCompilation: Bool
    let genre: String
    let trackNumber: Int?
    let discNumber: Int?
    let year: Int?
    let trackTotal: Int?
    let discTotal: Int?
    let replayGainTrackDB: Double?
    let replayGainAlbumDB: Double?
    let replayGainTrackPeak: Double?
    let replayGainAlbumPeak: Double?
    let duration: TimeInterval
    let sampleRate: Double
    let bitDepth: Int
    let channels: Int
    var formatName: String { url.pathExtension.uppercased() }
    private let artworkData: Data?
    var hasArtwork: Bool { artworkData != nil }
    private static let artworkCache: NSCache<NSArray, CGImage> = {
        let cache = NSCache<NSArray, CGImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    func cachedArtwork(maxPixels: Int? = nil) -> CGImage? {
        artworkData.flatMap { Self.artworkCache.object(forKey: [$0, maxPixels ?? 0] as NSArray) }
    }

    func loadArtwork(maxPixels: Int? = nil) -> CGImage? {
        guard let artworkData else { return nil }
        let key = [artworkData, maxPixels ?? 0] as NSArray
        if let image = Self.artworkCache.object(forKey: key) { return image }
        #if os(iOS)
        AudioLog.activity("artwork decode start")
        defer { AudioLog.activity("artwork decode end") }
        #endif
        guard let source = CGImageSourceCreateWithData(artworkData as CFData, nil) else { return nil }
        let image: CGImage?
        if let maxPixels {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        guard let image else { return nil }
        Self.artworkCache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    #if os(macOS)
    private static let backdrops = CIContext()

    func loadArtworkBackdrop() -> CGImage? {
        guard let thumbnail = loadArtwork(maxPixels: 64) else { return nil }
        let image = CIImage(cgImage: thumbnail)
        return Self.backdrops.createCGImage(image.clampedToExtent().applyingGaussianBlur(sigma: 5), from: image.extent)
    }
    #endif
    let lyrics: String?
    var amplitudeData: [Float] = []

    let dateAdded: Date

    var durationFormatted: String {
        let mins = Int(duration) / 60
        let secs = Int(duration) % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, sourceID, relativePath, fileSize, modified, title, artist, album, albumArtist
        case titleSort, artistSort, albumArtistSort, albumSort, isCompilation, genre, trackNumber, discNumber
        case year, trackTotal, discTotal, replayGainTrackDB, replayGainAlbumDB, replayGainTrackPeak, replayGainAlbumPeak
        case duration, sampleRate, bitDepth, channels, artworkData, lyrics, dateAdded
    }

    init(unavailableID id: String) {
        self.id = id
        url = URL(fileURLWithPath: "/")
        sourceID = ""
        relativePath = ""
        fileSize = nil
        modified = nil
        title = "Unavailable track"
        artist = ""
        album = ""
        albumArtist = ""
        titleSort = title
        artistSort = ""
        albumArtistSort = ""
        albumSort = ""
        isCompilation = false
        genre = ""
        trackNumber = nil
        discNumber = nil
        year = nil
        trackTotal = nil
        discTotal = nil
        replayGainTrackDB = nil
        replayGainAlbumDB = nil
        replayGainTrackPeak = nil
        replayGainAlbumPeak = nil
        duration = 0
        sampleRate = 0
        bitDepth = 0
        channels = 0
        artworkData = nil
        lyrics = nil
        dateAdded = .distantPast
    }

    init?(url: URL, sourceID: String, relativePath: String, fileSize: Int?, modified: Date?) {
        let native = url.pathExtension.lowercased() == "flac" ? FLACMetadataReader.read(url: url) : nil
        let parsed: (metadata: [String: Any], properties: (duration: TimeInterval, sampleRate: Double, bitDepth: Int, channels: Int))
        if let native = native {
            parsed = (native.comments as [String: Any], (native.duration, native.sampleRate, native.bitDepth, native.channels))
        } else if let fallback = Self.parse(url: url) {
            parsed = fallback
        } else { return nil }
        let meta = Dictionary(parsed.metadata.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let props = parsed.properties
        func text(_ keys: String...) -> String? {
            for key in keys {
                if let value = meta[key] as? String { return value }
                if let value = meta[key] as? NSNumber { return value.stringValue }
            }
            return nil
        }
        func number(_ value: String?) -> Int? {
            value.flatMap { Int($0.split(separator: "/").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") }
        }
        func total(_ value: String?) -> Int? {
            guard let parts = value?.split(separator: "/"), parts.count > 1 else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
        }
        func gain(_ key: String) -> Double? {
            text(key)?.split(whereSeparator: { $0.isWhitespace }).first.flatMap { Double($0) }
        }
        self.id = SongIdentity.id(source: sourceID, relativePath: relativePath)
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.modified = modified
        self.isAvailable = true
        self.url = url
        let title = text("TITLE") ?? url.deletingPathExtension().lastPathComponent
        let artist = text("ARTIST") ?? "Unknown Artist"
        let album = text("ALBUM") ?? "Unknown Album"
        let albumArtist = text("ALBUMARTIST", "ALBUM ARTIST") ?? artist
        self.title = title
        self.artist = artist
        self.album = album
        self.albumArtist = albumArtist
        self.titleSort = text("TITLESORT", "TITLE SORT") ?? title
        self.artistSort = text("ARTISTSORT", "ARTIST SORT") ?? artist
        self.albumArtistSort = text("ALBUMARTISTSORT", "ALBUM ARTIST SORT", "TSO2") ?? albumArtist
        self.albumSort = text("ALBUMSORT", "ALBUM SORT") ?? album
        self.isCompilation = ["1", "true", "yes"].contains(text("COMPILATION", "TCMP")?.lowercased() ?? "")
        self.genre = text("GENRE") ?? ""
        self.trackNumber = number(text("TRACKNUMBER", "TRACK NUMBER", "TRACK"))
        self.discNumber = number(text("DISCNUMBER", "DISC NUMBER"))
        self.trackTotal = number(text("TOTALTRACKS", "TRACKTOTAL")) ?? total(text("TRACKNUMBER", "TRACK NUMBER"))
        self.discTotal = number(text("TOTALDISCS", "DISCTOTAL")) ?? total(text("DISCNUMBER", "DISC NUMBER"))
        let yearPrefix = text("DATE", "YEAR")?.prefix(4)
        self.year = yearPrefix.flatMap { $0.count == 4 && $0.allSatisfy({ $0.isNumber }) ? Int($0) : nil }
        self.replayGainTrackDB = gain("REPLAYGAIN_TRACK_GAIN")
        self.replayGainAlbumDB = gain("REPLAYGAIN_ALBUM_GAIN")
        self.replayGainTrackPeak = gain("REPLAYGAIN_TRACK_PEAK")
        self.replayGainAlbumPeak = gain("REPLAYGAIN_ALBUM_PEAK")
        self.duration = props.duration
        self.sampleRate = props.sampleRate
        self.bitDepth = props.bitDepth
        self.channels = props.channels
        let embedded: CGImage? = meta["ARTWORK"].flatMap { value in
            CFGetTypeID(value as CFTypeRef) == CGImage.typeID ? (value as! CGImage) : nil
        }
        let artwork = native?.artwork ?? embedded ?? (native != nil ? Self.audioFileArtwork(for: url) : nil)
            ?? FLACMetadataReader.folderArtwork(for: url)
        self.artworkData = artwork.flatMap(FLACMetadataReader.encodedThumbnail)
        self.lyrics = text("LYRICS", "UNSYNCEDLYRICS")
        self.dateAdded = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    static func == (lhs: Song, rhs: Song) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    private static func parse(url: URL) -> (metadata: [String: Any], properties: (duration: TimeInterval, sampleRate: Double, bitDepth: Int, channels: Int))? {
        var audioFile: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile) == noErr,
              let fileID = audioFile else { return nil }
        defer { AudioFileClose(fileID) }

        var meta: [String: Any] = [:]

        var dict: CFDictionary?
        var dictSize = UInt32(MemoryLayout<CFDictionary?>.size)
        let dictErr = withUnsafeMutablePointer(to: &dict) { ptr in
            AudioFileGetProperty(fileID, kAudioFilePropertyInfoDictionary, &dictSize, UnsafeMutableRawPointer(ptr))
        }
        if dictErr == noErr, let validDict = dict as? [String: Any] {
            meta = validDict
        }
        
        if let image = audioFileArtwork(fileID) { meta["artwork"] = image }

        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout.size(ofValue: asbd))
        guard AudioFileGetProperty(fileID, kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr else { return nil }

        var bits: UInt32 = 0
        var bitsSize = UInt32(MemoryLayout.size(ofValue: bits))
        AudioFileGetProperty(fileID, kAudioFilePropertySourceBitDepth, &bitsSize, &bits)
        let bitDepth = (bits > 0) ? Int(bits) : Int(asbd.mBitsPerChannel)

        var duration: Float64 = 0
        var durSize = UInt32(MemoryLayout.size(ofValue: duration))
        AudioFileGetProperty(fileID, kAudioFilePropertyEstimatedDuration, &durSize, &duration)

        let sampleRate = asbd.mSampleRate
        let channels = Int(asbd.mChannelsPerFrame)

        return (meta, (duration: TimeInterval(duration), sampleRate: sampleRate, bitDepth: bitDepth, channels: channels))
    }

    private static func audioFileArtwork(for url: URL) -> CGImage? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        return audioFileArtwork(file)
    }

    private static func audioFileArtwork(_ file: AudioFileID) -> CGImage? {
        var data: Unmanaged<CFData>?
        var size = UInt32(MemoryLayout.size(ofValue: data))
        let status = withUnsafeMutablePointer(to: &data) {
            AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, UnsafeMutableRawPointer($0))
        }
        guard status == noErr, let data else { return nil }
        return FLACMetadataReader.thumbnail(from: data.takeRetainedValue() as Data)
    }
}
