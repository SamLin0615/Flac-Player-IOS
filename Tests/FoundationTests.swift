import Foundation
import XCTest

final class FoundationTests: XCTestCase {
    func testSourceIdentityKeepsRelativePathAndSeparatesRoots() {
        let root = URL(fileURLWithPath: "/music", isDirectory: true)
        let file = root.appendingPathComponent("日本語/Track 02.flac")
        let relative = SongIdentity.relativePath(of: file, in: root)
        XCTAssertEqual(relative, "日本語/Track 02.flac")
        XCTAssertNil(SongIdentity.relativePath(of: URL(fileURLWithPath: "/music2/track.flac"), in: root))
        XCTAssertNotEqual(SongIdentity.id(source: "documents", relativePath: relative!),
                          SongIdentity.id(source: UUID().uuidString, relativePath: relative!))
    }

    func testMigrationKeepsLegacyReferenceUntilFolderIsScanned() {
        let path = "Disc 1/test.flac"
        let legacy = UUID(stableKey: "folder:SSD/Disc 1/test.flac").uuidString
        XCTAssertEqual(SongIdentity.legacyUUID(folderName: "SSD", relativePath: path), legacy)
        XCTAssertEqual(SongIdentity.legacyUUID(folderName: nil, relativePath: path),
                       UUID(stableKey: "docs/Disc 1/test.flac").uuidString)
        XCTAssertEqual(SongIdentity.migrate(legacy, aliases: [:]), legacy)
        let id = "F999F3B1-6D16-4E58-AC3F-C24BE4AA4CF4/" + path
        let aliases = [legacy: id, path: "documents/" + path]
        XCTAssertEqual(SongIdentity.migrate(legacy.lowercased(), aliases: aliases), id)
        XCTAssertEqual(SongIdentity.migrate(path, aliases: aliases), "documents/" + path)
        XCTAssertEqual(SongIdentity.migrate(id, aliases: aliases), id)
    }

    func testReadsFLACStreamInfoAndVorbisTags() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try flacMetadata().write(to: url)
        let metadata = try XCTUnwrap(FLACMetadataReader.read(url: url))
        XCTAssertEqual(metadata.sampleRate, 48_000)
        XCTAssertEqual(metadata.channels, 2)
        XCTAssertEqual(metadata.bitDepth, 24)
        XCTAssertEqual(metadata.duration, 2)
        XCTAssertEqual(metadata.comments["ALBUMARTISTSORT"], "サンプル")
        XCTAssertEqual(metadata.comments["COMPILATION"], "1")

        try Data(flacMetadata().dropLast()).write(to: url)
        XCTAssertNil(FLACMetadataReader.read(url: url))
    }

    func testRingBufferPreservesSampleOrderAcrossWrapAndReset() {
        let ring = RingBuffer(capacityInFrames: 4)
        func write(_ values: [Float]) -> Int {
            values.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) }
        }
        func read(_ count: Int) -> [Float] {
            var values = [Float](repeating: 0, count: count)
            let length = values.withUnsafeMutableBufferPointer { ring.read($0.baseAddress!, count: count) }
            return Array(values.prefix(length))
        }
        XCTAssertEqual(write([1, 2, 3]), 3)
        XCTAssertEqual(read(2), [1, 2])
        XCTAssertEqual(write([4, 5, 6, 7]), 3)
        XCTAssertEqual(read(4), [3, 4, 5, 6])
        XCTAssertEqual(write([8, 9]), 2)
        ring.reset()
        XCTAssertEqual(read(2), [])
        XCTAssertEqual(ring.availableSpace, 4)
    }

    func testQueueSelectionSkipsUnavailableTracksAndWrapsOnlyWhenRequested() {
        let available = Set([1, 4])
        XCTAssertEqual(QueueSelection.nextIndex(after: 1, count: 5, isAvailable: available.contains), 4)
        XCTAssertNil(QueueSelection.nextIndex(after: 4, count: 5, isAvailable: available.contains))
        XCTAssertEqual(QueueSelection.previousIndex(before: 4, count: 5, wraps: false, isAvailable: available.contains), 1)
        XCTAssertEqual(QueueSelection.previousIndex(before: 1, count: 5, wraps: true, isAvailable: available.contains), 4)
        XCTAssertEqual(QueueSelection.previousIndex(before: 1, count: 5, wraps: false, isAvailable: available.contains), 1)
    }

    private func flacMetadata() -> Data {
        let packed = (UInt64(48_000) << 44) | (UInt64(1) << 41) | (UInt64(23) << 36) | UInt64(96_000)
        let stream = [UInt8](repeating: 0, count: 10) +
            (0..<8).reversed().map { UInt8(truncatingIfNeeded: packed >> ($0 * 8)) } +
            [UInt8](repeating: 0, count: 16)
        let values = ["albumartistsort=サンプル", "compilation=1"]
        var comments: [UInt8] = [0, 0, 0, 0, UInt8(values.count), 0, 0, 0]
        for value in values {
            comments += [UInt8(value.utf8.count), 0, 0, 0] + Array(value.utf8)
        }
        return Data(Array("fLaC".utf8) + [0, 0, 0, 34] + stream + [0x84, 0, 0, UInt8(comments.count)] + comments)
    }
}
