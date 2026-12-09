import Foundation
import UIKit
import AudioToolbox

private final class DateCache {
    var date: Date?
}

struct Song: Identifiable, Equatable {
    /// Formats the decoder (ExtAudioFile) can open, besides FLAC.
    static let supportedExtensions: Set<String> = ["flac", "wav", "aif", "aiff", "m4a", "alac", "mp3", "caf"]

    /// One decoded cover per album, shared by every track on it, so a large
    /// linked library doesn't hold a copy of the same artwork per song.
    private static let artworkCache = NSCache<NSString, UIImage>()

    /// Stable across launches: derived from where the file lives, not random.
    let id: UUID
    let url: URL
    /// File modification date at scan time; an unchanged file isn't re-parsed.
    let modified: Date?
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let genre: String
    let trackNumber: Int?
    let discNumber: Int?
    let year: Int?
    let duration: TimeInterval
    let sampleRate: Double
    let bitDepth: Int
    let channels: Int
    let artwork: UIImage?
    let lyrics: String?
    var amplitudeData: [Float] = []

    private let _dateCache = DateCache()
    var dateAdded: Date {
        if let d = _dateCache.date { return d }
        let d = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        _dateCache.date = d
        return d
    }

    var durationFormatted: String {
        let mins = Int(duration) / 60
        let secs = Int(duration) % 60
        return String(format: "%d:%02d", mins, secs)
    }

    /// - Parameters:
    ///   - idKey: where the file lives, e.g. "docs/Album/01.flac" or
    ///     "folder:VOX/Album/01.flac"; the song's id is derived from it.
    ///   - modified: the file's modification date, kept to skip re-parsing.
    init?(url: URL, idKey: String, modified: Date?) {
        guard let (meta, props) = Self.parse(url: url) else { return nil }
        self.id = UUID(stableKey: idKey)
        self.url = url
        self.modified = modified
        self.title = meta["title"] as? String ?? url.deletingPathExtension().lastPathComponent
        self.artist = meta["artist"] as? String ?? "Unknown Artist"
        self.album = meta["album"] as? String ?? "Unknown Album"
        self.albumArtist = meta["albumartist"] as? String ?? self.artist
        self.genre = meta["genre"] as? String ?? ""
        self.trackNumber = meta["track"] as? Int
        self.discNumber = meta["discnumber"] as? Int
        self.year = meta["year"] as? Int
        self.duration = props.duration
        self.sampleRate = props.sampleRate
        self.bitDepth = props.bitDepth
        self.channels = props.channels
        let albumKey = "\(self.albumArtist)\u{1F}\(self.album)" as NSString
        let hasRealAlbum = self.album != "Unknown Album"
        if hasRealAlbum, let cached = Self.artworkCache.object(forKey: albumKey) {
            self.artwork = cached
        } else if let data = meta["artworkData"] as? Data, let image = UIImage(data: data) {
            if hasRealAlbum { Self.artworkCache.setObject(image, forKey: albumKey) }
            self.artwork = image
        } else {
            self.artwork = nil
        }
        self.lyrics = meta["lyrics"] as? String
    }

    static func == (lhs: Song, rhs: Song) -> Bool {
        lhs.id == rhs.id
    }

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
        
        var imageData: CFData?
        var imageSize = UInt32(MemoryLayout<CFData?>.size)
        let imgErr = withUnsafeMutablePointer(to: &imageData) { ptr in
            AudioFileGetProperty(fileID, kAudioFilePropertyAlbumArtwork, &imageSize, UnsafeMutableRawPointer(ptr))
        }
        if imgErr == noErr, let validData = imageData as Data? {
            meta["artworkData"] = validData
        }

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
}
