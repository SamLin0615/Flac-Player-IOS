import AudioToolbox
import Foundation
import CoreGraphics
import ImageIO
import Synchronization
import XCTest
import AVFAudio

@MainActor
private final class RecordingEQHapticsSink: EQHapticsSink {
    private(set) var events: [EQHapticEvent] = []

    func emit(_ event: EQHapticEvent) { events.append(event) }
}

final class EQEditorModelTests: XCTestCase {
    private let graph = CGSize(width: 480, height: 240)

    @MainActor
    func testOnlyEditedFieldsAreQuantizedAndLoadedValuesSurviveHistory() {
        let loaded = [
            EQEditorBand(kind: .lowShelf, frequency: 105, gainDB: -3.37, q: 0.707),
            EQEditorBand(frequency: 2500, gainDB: 0, q: 1.8),
        ]
        let editor = EQEditorModel(bands: loaded, preampDB: -1.37)
        editor.editBand(0, frequency: 105, gainDB: -3.37, q: 0.707)
        XCTAssertFalse(editor.canUndo)
        editor.editBand(1, frequency: 40.55, gainDB: 1.26, q: 1.987, kind: .highShelf, isEnabled: false)
        XCTAssertEqual(editor.bands[0], loaded[0])
        XCTAssertEqual(editor.bands[1].frequency, 40 * pow(2.0, 1.0 / 48), accuracy: 1e-10)
        XCTAssertEqual(editor.bands[1].gainDB, 1.3)
        XCTAssertEqual(editor.bands[1].q, 1.99)
        XCTAssertEqual(editor.bands[1].kind, .highShelf)
        XCTAssertFalse(editor.bands[1].isEnabled)
        let edited = editor.bands
        editor.setBypass(true)
        XCTAssertEqual(editor.bands, edited)
        XCTAssertEqual(editor.preampDB, -1.37)
        editor.undo()
        XCTAssertEqual(editor.bands, loaded)
        XCTAssertTrue(editor.isBypassed)
        editor.redo()
        XCTAssertEqual(editor.bands, edited)
        editor.editBand(0, frequency: 30_000, gainDB: -25, q: 2.073)
        XCTAssertEqual(editor.bands[0], EQEditorBand(kind: .lowShelf, frequency: 20_000, gainDB: -12, q: 2.05))
        editor.undo()
        XCTAssertEqual(editor.bands[0], loaded[0])
        editor.setPreamp(12.4)
        XCTAssertEqual(editor.preampDB, 6)
        XCTAssertFalse(editor.canRedo)
        editor.undo()
        XCTAssertEqual(editor.preampDB, -1.37)
        editor.loadPreset(bands: loaded, preampDB: -2.721)
        XCTAssertEqual(editor.bands, loaded)
        XCTAssertEqual(editor.preampDB, -2.721)
    }

    @MainActor
    func testAutoPreampUsesTheCombinedCurveAndSkipsDisabledBands() {
        let peak = EQEditorBand(frequency: 2483, gainDB: 3.37, q: 9.707)
        let disabled = EQEditorBand(kind: .highShelf, frequency: 2483, gainDB: 12, q: 0.707, isEnabled: false)
        let editor = EQEditorModel(bands: [peak, peak, disabled], preampDB: 2.41)
        XCTAssertEqual(editor.autoPreamp(), -6.74, accuracy: 1e-6)
        editor.setBypass(true)
        XCTAssertEqual(editor.autoPreamp(), -6.74, accuracy: 1e-6)
        XCTAssertEqual(editor.preampDB, 2.41)
        editor.editBand(1, gainDB: 12)
        XCTAssertEqual(editor.autoPreamp(), -12)
        let cut = EQEditorBand(frequency: 2483, gainDB: -3.37, q: 9.707)
        editor.loadPreset(bands: [peak, cut, disabled], preampDB: 0)
        XCTAssertEqual(editor.autoPreamp(), 0)
        editor.loadPreset(bands: [cut, disabled], preampDB: 0)
        XCTAssertEqual(editor.autoPreamp(), 0)
        XCTAssertEqual(editor.autoPreamp(sampleRate: .infinity), 0)
    }

    @MainActor
    func testRelativeDragSelectsWithin30PointsLocksBandAndWaitsForEightPoints() throws {
        let bands = [50.0, 100, 200, 1000, 1100].map { EQEditorBand(frequency: $0, gainDB: -3.37, q: 0.707) }
        let editor = EQEditorModel(bands: bands)
        let fourth = try XCTUnwrap(editor.nodePosition(for: 3, in: graph))
        let fifth = try XCTUnwrap(editor.nodePosition(for: 4, in: graph))
        XCTAssertNil(editor.hitTest(at: CGPoint(x: fourth.x, y: fourth.y + 30.01), in: graph))
        let edge = CGPoint(x: fourth.x, y: fourth.y + 30)
        XCTAssertEqual(editor.hitTest(at: edge, in: graph), 3)
        XCTAssertEqual(editor.hitTest(at: fifth, in: graph), 4)
        editor.selectBand(3)
        XCTAssertEqual(editor.hitTest(at: fifth, in: graph), 3)
        XCTAssertTrue(editor.beginDrag(at: fifth, in: graph, time: 0))
        XCTAssertEqual(editor.bands, bands)
        editor.updateDrag(to: CGPoint(x: fifth.x, y: fifth.y - 7.9), time: 0.1)
        XCTAssertNil(editor.dragAxis)
        XCTAssertEqual(editor.bands, bands)
        editor.updateDrag(to: CGPoint(x: fifth.x, y: fifth.y - 8.01), time: 0.2)
        XCTAssertEqual(editor.dragAxis, .vertical)
        editor.selectBand(4)
        editor.updateDrag(to: CGPoint(x: fifth.x + 70, y: fifth.y - 20), time: 0.3)
        XCTAssertEqual(editor.draggedBand, 3)
        XCTAssertEqual(editor.selectedBand, 3)
        XCTAssertEqual(editor.bands[3], EQEditorBand(frequency: 1000, gainDB: -1.4, q: 0.707))
        XCTAssertEqual(editor.bands[4], bands[4])
        editor.endDrag()
        editor.undo()
        XCTAssertEqual(editor.bands, bands)
        editor.redo()
        XCTAssertEqual(editor.bands[3].gainDB, -1.4)
    }

    @MainActor
    func testFineModeStartsAfterHoldingAndKeepsTheAnchorAtQuarterSpeed() throws {
        let sink = RecordingEQHapticsSink()
        let editor = EQEditorModel(bands: [EQEditorBand(frequency: 1000, gainDB: 2, q: 1)], haptics: sink)
        let node = try XCTUnwrap(editor.nodePosition(for: 0, in: graph))
        XCTAssertTrue(editor.beginDrag(at: node, in: graph, time: 1))
        editor.advanceDragTime(to: 2)
        XCTAssertFalse(editor.isInFineMode)
        editor.updateDrag(to: CGPoint(x: node.x, y: node.y - 20), time: 2.1)
        editor.advanceDragTime(to: 2.499)
        XCTAssertFalse(editor.isInFineMode)
        XCTAssertEqual(editor.bands[0].gainDB, 4)
        editor.advanceDragTime(to: 2.5)
        XCTAssertTrue(editor.isInFineMode)
        XCTAssertEqual(editor.bands[0].gainDB, 4)
        editor.updateDrag(to: CGPoint(x: node.x, y: node.y - 40), time: 2.6)
        XCTAssertEqual(editor.bands[0].gainDB, 4.5)
        XCTAssertEqual(sink.events, [.grab, .bandSelection, .gainTick, .gainTick, .fineMode])
        editor.cancelDrag()
        XCTAssertEqual(editor.bands[0].gainDB, 2)
        XCTAssertFalse(editor.canUndo)
    }

    @MainActor
    func testScriptedGainDetentsAndLimits() throws {
        let sink = RecordingEQHapticsSink()
        let editor = EQEditorModel(bands: [EQEditorBand(frequency: 105, gainDB: -2, q: 0.707)], haptics: sink)
        let node = try XCTUnwrap(editor.nodePosition(for: 0, in: graph))
        editor.selectBand(0)
        XCTAssertTrue(editor.beginDrag(at: node, in: graph, time: 0))
        func drag(by y: CGFloat, at time: TimeInterval) {
            editor.updateDrag(to: CGPoint(x: node.x, y: node.y - y), time: time)
        }
        drag(by: 17, at: 0.1)
        XCTAssertEqual(editor.bands[0].gainDB, 0)
        drag(by: 23, at: 0.2)
        XCTAssertEqual(editor.bands[0].gainDB, 0)
        drag(by: 24, at: 0.3)
        XCTAssertEqual(editor.bands[0].gainDB, 0.4)
        drag(by: 141, at: 0.4)
        XCTAssertEqual(editor.bands[0].gainDB, 12)
        drag(by: 160, at: 0.5)
        drag(by: -101, at: 0.6)
        XCTAssertEqual(editor.bands[0].gainDB, -12)
        drag(by: -115, at: 0.7)
        let ticks = Array(repeating: EQHapticEvent.gainTick, count: 12)
        XCTAssertEqual(sink.events,
                       [.bandSelection, .grab, .gainTick, .zeroDetent] + ticks + [.limit]
                       + Array(ticks.dropLast()) + [.zeroDetent] + ticks + [.limit])
    }

    @MainActor
    func testHorizontalCrossingsAndInvalidInputs() throws {
        let sink = RecordingEQHapticsSink()
        let editor = EQEditorModel(bands: [], haptics: sink)
        XCTAssertEqual(editor.autoPreamp(), 0)
        XCTAssertNil(editor.voiceOverLabel(for: 0))
        XCTAssertFalse(editor.beginDrag(at: .zero, in: graph, time: 0))
        XCTAssertTrue(sink.events.isEmpty)
        let band = EQEditorBand(frequency: 90, gainDB: -3.37, q: 0.707)
        editor.loadPreset(bands: [band], preampDB: 0)
        editor.editBand(0, frequency: .nan, gainDB: .infinity, q: -.infinity)
        editor.editBand(-1, gainDB: 6)
        XCTAssertEqual(editor.bands, [band])
        XCTAssertNil(editor.nodePosition(for: 0, in: .zero))
        let node = try XCTUnwrap(editor.nodePosition(for: 0, in: graph))
        XCTAssertTrue(editor.beginDrag(at: node, in: graph, time: 0))
        editor.updateDrag(to: CGPoint(x: node.x + 32, y: node.y + 12), time: 0.1)
        XCTAssertEqual(editor.dragAxis, .horizontal)
        XCTAssertGreaterThan(editor.bands[0].frequency, 125)
        XCTAssertLessThan(editor.bands[0].frequency, 160)
        XCTAssertEqual(editor.bands[0].gainDB, -3.37)
        XCTAssertEqual(sink.events, [.grab, .bandSelection, .frequencyTick, .frequencyTick])
    }

    @MainActor
    func testVoiceOverFormatting() {
        let editor = EQEditorModel(bands: Array(repeating: EQEditorBand(frequency: 2500, gainDB: -3.37, q: 1.8), count: 3))
        XCTAssertEqual(editor.voiceOverLabel(for: 2), "Band 3, Peak, 2.50 kHz, −3.4 dB, Q 1.80")
        editor.editBand(2, kind: .lowShelf, isEnabled: false)
        XCTAssertEqual(editor.voiceOverLabel(for: 2), "Band 3, Low Shelf, 2.50 kHz, −3.4 dB, Q 1.80, Disabled")
        XCTAssertEqual(EQEditorModel.frequencyLabel(105), "105 Hz")
        XCTAssertEqual(EQEditorModel.frequencyLabel(1000), "1.00 kHz")
    }

    @MainActor
    func testTypedValuesStayExactAndContinuousAdjustmentIsOneUndoStep() {
        let original = EQEditorBand(frequency: 1000, gainDB: 0, q: 0.707)
        let model = EQEditorModel(bands: [original], automaticHeadroom: true)
        model.editBand(0, frequency: 105.123, gainDB: -3.37, q: 1.803, exact: true)
        let typed = EQEditorBand(frequency: 105.123, gainDB: -3.37, q: 1.803)
        XCTAssertEqual(model.bands, [typed])
        model.editBand(0, frequency: .nan, gainDB: -.infinity, q: .infinity, exact: true)
        XCTAssertEqual(model.bands, [typed])
        model.beginAdjustment()
        model.editBand(0, gainDB: 1.14)
        model.editBand(0, gainDB: 1.34)
        XCTAssertFalse(model.canUndo)
        model.endAdjustment()
        model.undo()
        XCTAssertEqual(model.bands, [typed])
        model.undo()
        XCTAssertEqual(model.bands, [original])
        model.setPreamp(-1.1)
        XCTAssertFalse(model.automaticHeadroom)
        model.undo()
        XCTAssertTrue(model.automaticHeadroom)
    }
}

final class FoundationTests: XCTestCase {
    func testEditorBandsPersistAndDisabledBandDoesNotRender() throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let engine = EQEngine(defaults: defaults)
        var bands = engine.editorBands
        let presetID = UUID()
        bands[2] = EQEditorBand(kind: .highShelf, frequency: 105.123, gainDB: 11.79, q: 0.707, isEnabled: false)
        engine.applyEditor(bands: bands, preamp: 0, automaticHeadroom: false, presetID: presetID)
        engine.applyEditor(bands: [], preamp: 6, automaticHeadroom: true, presetID: nil)
        let restored = EQEngine(defaults: defaults)
        XCTAssertEqual(restored.editorBands, bands)
        XCTAssertEqual(restored.preampGainDB, 0)
        XCTAssertEqual(restored.selectedPresetID, presetID)
        XCTAssertFalse(restored.autoPreamp)
        var input: [Float] = [0.25, 0, 0, -0.125]
        restored.beginRender(resetHistory: true)
        input.withUnsafeMutableBufferPointer { restored.process(channel: 0, buffer: $0.baseAddress!, frames: $0.count) }
        XCTAssertEqual(input, [0.25, 0, 0, -0.125])
    }
    func testRMSWaveformDistinguishesEqualPeakSectionsAndHandlesSilence() throws {
        let folder = try makeArtworkTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("envelope.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48))
        buffer.frameLength = 48
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<48 { samples[i] = (i == 0 || (16..<32).contains(i)) ? 1 : 0 }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        XCTAssertEqual(AmplitudeEngine.compute(for: url, bins: 3, rms: true), [0.5, 1, 0.08])
        XCTAssertEqual(AmplitudeEngine.compute(for: url, bins: 3), [1, 1, 0])
        XCTAssertTrue(AmplitudeEngine.compute(for: url, bins: 0, rms: true).isEmpty)
        XCTAssertTrue(AmplitudeEngine.compute(for: folder.appendingPathComponent("missing.caf"), rms: true).isEmpty)
    }

    func testWaveformScrubAndDismissDoNotTogglePlayback() {
        var tap = PlayerDragPolicy()
        tap.update(x: 1, y: 1, lockDistance: 4)
        XCTAssertTrue(tap.isWaveformSeek)
        XCTAssertFalse(tap.isArtworkTap(surface: .waveform, duration: 0.1))

        var scrub = PlayerDragPolicy()
        scrub.update(x: 4, y: 0, lockDistance: 4)
        scrub.update(x: 25, y: 75, lockDistance: 4)
        XCTAssertTrue(scrub.isWaveformSeek)
        XCTAssertFalse(scrub.isArtworkTap(surface: .waveform, duration: 0.1))
        XCTAssertNil(scrub.action(surface: .waveform, x: 25, y: 75, verticalVelocity: 1000))

        var dismiss = PlayerDragPolicy()
        dismiss.update(x: 0, y: 75, lockDistance: 4)
        XCTAssertFalse(dismiss.isWaveformSeek)
        XCTAssertFalse(dismiss.isArtworkTap(surface: .waveform, duration: 0.1))
        XCTAssertEqual(dismiss.action(surface: .waveform, x: 0, y: 75, verticalVelocity: 0), .dismiss)
    }

    func testSongsSectionsFollowAlbumArtistYearTitleDiscAndTrack() throws {
        let base = try makeArtworkTestFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        func track(_ title: String, artist: String, sort: String? = nil, album: String = "Record",
                   year: Int = 2000, disc: Int = 1, number: Int = 1) throws {
            let url = base.appendingPathComponent(title + ".flac")
            var tags = ["TITLE=\(title)", "ARTIST=Guest", "ALBUMARTIST=\(artist)", "ALBUM=\(album)",
                        "DATE=\(year)", "DISCNUMBER=\(disc)", "TRACKNUMBER=\(number)"]
            if let sort { tags.append(sort) }
            try flacMetadata(values: tags).write(to: url)
        }
        try track("disc 2", artist: "Alpha", album: "Z", disc: 2)
        try track("track 2", artist: "Alpha", album: "Z", number: 2)
        try track("track 1", artist: "Alpha", album: "Z")
        try track("same year", artist: "Alpha", album: "A")
        try track("newer", artist: "Alpha", album: "A2", year: 2001)
        try track("Japanese with Latin tag", artist: "日本", sort: "ALBUMARTISTSORT=Azure", year: 1990)
        try track("Chinese with TSO2", artist: "中文", sort: "TSO2=Zulu")
        try track("B artist", artist: "beta")
        try track("Japanese", artist: "日本語")
        try track("Digit", artist: "9Lana")
        try track("Symbol", artist: "! Artist")
        let files = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        let songs = try files.map {
            try XCTUnwrap(Song(url: $0, sourceID: "test", relativePath: $0.lastPathComponent, fileSize: nil, modified: nil))
        }
        let library = MusicLibrary(support: base)
        library.songs = songs
        let sections = MusicLibrary.songsSections(albums: library.albums)
        XCTAssertEqual(sections.map(\.id), ["A", "B", "Z", "#"])
        XCTAssertEqual(sections[0].songs.map(\.title), ["same year", "track 1", "track 2", "disc 2", "newer", "Japanese with Latin tag"])
        XCTAssertEqual(sections[1].songs.map(\.title), ["B artist"])
        XCTAssertEqual(sections[2].songs.map(\.title), ["Chinese with TSO2"])
        XCTAssertEqual(Set(sections[3].songs.map(\.title)), ["Japanese", "Digit", "Symbol"])
        XCTAssertTrue(MusicLibrary.songsSections(albums: []).isEmpty)
    }

    func testSkipGateWaitsForLastInputAndRejectsStalePreparations() {
        var gate = PlaybackPrepareGate()
        gate.replace(now: .seconds(1), debounce: true)
        let first = gate.generation
        XCTAssertEqual(gate.remaining(for: first, now: .seconds(1)), .milliseconds(200))
        gate.replace(now: .milliseconds(1_090), debounce: true)
        let second = gate.generation
        XCTAssertNil(gate.remaining(for: first, now: .milliseconds(1_200)))
        XCTAssertEqual(gate.remaining(for: second, now: .milliseconds(1_200)), .milliseconds(90))
        XCTAssertEqual(gate.remaining(for: second, now: .milliseconds(1_300)), .zero)
        gate.replace()
        XCTAssertNil(gate.remaining(for: second, now: .milliseconds(1_300)))
        XCTAssertEqual(gate.remaining(for: gate.generation, now: .milliseconds(1_300)), .zero)
    }

    func testPlayerDragLocksOnceWithTwoToOneDominance() {
        var drag = PlayerDragPolicy()
        drag.update(x: 9, y: 0)
        drag.update(x: 15, y: 10)
        XCTAssertNil(drag.axis)
        drag.update(x: -10, y: 5)
        XCTAssertEqual(drag.axis, .horizontal)
        drag.update(x: -48, y: 120)
        XCTAssertNil(drag.action(surface: .upperPlayer, x: -48, y: 120, verticalVelocity: 900))
        XCTAssertEqual(drag.action(surface: .upperPlayer, x: -50, y: 120, verticalVelocity: 900), .next)
        XCTAssertNil(drag.action(surface: .grabber, x: -80, y: 0, verticalVelocity: 0))
    }

    func testPlayerDragRequiresDeliberateDismissAndOpensMiniPlayerUpward() {
        var drag = PlayerDragPolicy()
        drag.update(x: 5, y: 10)
        XCTAssertNil(drag.action(surface: .upperPlayer, x: 90, y: 59, verticalVelocity: 0))
        XCTAssertEqual(drag.action(surface: .upperPlayer, x: 90, y: 60, verticalVelocity: 0), .dismiss)
        XCTAssertEqual(drag.action(surface: .grabber, x: 0, y: 11, verticalVelocity: 650), .dismiss)
        XCTAssertNil(drag.action(surface: .miniPlayer, x: 0, y: 80, verticalVelocity: 650))
        XCTAssertEqual(drag.action(surface: .miniPlayer, x: 0, y: -11, verticalVelocity: -650), .open)
    }

    func testArtworkRightSwipeKeepsPreviousActionWhenDragTurnsDownward() {
        var drag = PlayerDragPolicy()
        drag.update(x: 16, y: 3)
        drag.update(x: 69, y: 85)
        XCTAssertEqual(drag.action(surface: .upperPlayer, x: 69, y: 85, verticalVelocity: 900), .previous)
        XCTAssertNil(drag.action(surface: .upperPlayer, x: 49, y: 85, verticalVelocity: 900))
    }

    func testQueueDragUsesVerticalAxisAndDirectionForEachSurface() {
        var up = PlayerDragPolicy()
        up.update(x: 4, y: -12)
        XCTAssertEqual(up.action(surface: .upperPlayer, x: 0, y: -61, verticalVelocity: 0), .openQueue)
        XCTAssertEqual(up.action(surface: .queuePreview, x: 4, y: -12, verticalVelocity: -700), .openQueue)
        XCTAssertNil(up.action(surface: .queue, x: 0, y: -61, verticalVelocity: 0))
        XCTAssertNil(up.action(surface: .grabber, x: 0, y: -61, verticalVelocity: 0))
        var down = PlayerDragPolicy()
        down.update(x: 0, y: 12)
        XCTAssertEqual(down.action(surface: .queue, x: 0, y: 61, verticalVelocity: 0), .closeQueue)
        XCTAssertNil(down.action(surface: .queuePreview, x: 0, y: 61, verticalVelocity: 0))
        var horizontal = PlayerDragPolicy()
        horizontal.update(x: 14, y: 0)
        XCTAssertNil(horizontal.action(surface: .queuePreview, x: 90, y: -80, verticalVelocity: -900))
    }

    private func headphoneEQFixtureDirectory() throws -> URL {
        if let path = ProcessInfo.processInfo.environment["FLAC_TEST_FIXTURES"] { return URL(fileURLWithPath: path) }
        return try XCTUnwrap(Bundle(for: FoundationTests.self).resourceURL?.appendingPathComponent("Fixtures"))
    }

    func testOnlyEQExclusionRequiresCurrentProcessesAndBundle() throws {
        let data = Data(#"{"onlyEQPID":12,"configuredBundleIDs":["sam.flac-player.mac"],"excludedPIDs":[34]}"#.utf8)
        let state = try JSONDecoder().decode(HeadphoneEQ.TapExclusions.self, from: data)
        XCTAssertTrue(state.contains(bundleID: "sam.flac-player.mac", pid: 34, runningOnlyEQPIDs: [12]))
        XCTAssertFalse(state.contains(bundleID: "sam.flac-player.mac", pid: 35, runningOnlyEQPIDs: [12]))
        XCTAssertFalse(state.contains(bundleID: "sam.flac-player.mac", pid: 34, runningOnlyEQPIDs: [13]))
        XCTAssertFalse(state.contains(bundleID: "sam.flac-player", pid: 34, runningOnlyEQPIDs: [12]))
    }

    func testRealNightfallPresetAndOnlyEQFolderMapping() throws {
        let folder = try headphoneEQFixtureDirectory()
        let nightfallText = try String(contentsOf: folder.appendingPathComponent("Nightfall-Endgame-IE.txt"), encoding: .utf8)
        let authentic = try XCTUnwrap(HeadphoneEQ.parseEqualizerAPO(nightfallText, name: "Nightfall Endgame IE"))
        XCTAssertEqual(authentic.preampDB, -5.4)
        XCTAssertEqual(authentic.renderedBands.count, 10)
        XCTAssertEqual(authentic.renderedBands[3].type, .lowShelf)
        XCTAssertEqual(authentic.renderedBands[4].type, .highShelf)

        let library = try HeadphoneEQ(directory: folder)
        let jack = "BuiltInHeadphoneOutputDevice"
        let active = try XCTUnwrap(library.selection(uid: jack, name: "Changed name", choice: nil, autoPreamp: false))
        XCTAssertEqual(active.label, "CrinEar Nightfall – Nightfall synthetic match")
        XCTAssertEqual(active.trimDB, -13.96, accuracy: 0.01)
        XCTAssertEqual(active.preampDB, -16.96, accuracy: 0.01)
        var choice = HeadphoneEQ.Choice()
        choice.modelID = try XCTUnwrap(library.models(for: jack).first?.id)
        let ar3000 = try XCTUnwrap(library.selection(uid: jack, name: "External Headphones", choice: choice, autoPreamp: false))
        XCTAssertEqual(ar3000.label, "Aune AR3000 – AR3000 working snapshot")
        XCTAssertEqual(ar3000.preampDB, -6, accuracy: 0.01)
        XCTAssertEqual(library.deviceKey(uid: "changed-usb-uid", name: "Stargate II"), "test-stargate-uid")
        let dac = try XCTUnwrap(library.selection(uid: "changed-usb-uid", name: "Stargate II", choice: nil, autoPreamp: false))
        XCTAssertEqual(dac.presetName, "Stargate test preset")
        XCTAssertEqual(dac.bands.count, 15)
        XCTAssertTrue(dac.bands.contains { $0.type == .notch })
        XCTAssertTrue(dac.bands.contains { $0.type == .bandPass })
        XCTAssertNil(library.selection(uid: "Mac speakers", name: "Speakers", choice: nil, autoPreamp: false))
        choice.usePlayerEQ = true
        XCTAssertNil(library.selection(uid: jack, name: "External Headphones", choice: choice, autoPreamp: false))
    }

    func testEntireUpstreamAPOLibraryParses() throws {
        let root = try headphoneEQFixtureDirectory().appendingPathComponent("Preset Library")
        let folder = root.appendingPathComponent("CrinEar Nightfall")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "txt" }
        XCTAssertEqual(files.count, 16)
        let groups = try HeadphoneEQ.readTextGroups(at: root)
        XCTAssertEqual(groups.map(\.name), ["CrinEar Nightfall"])
        let catalog = groups.flatMap(\.presets)
        XCTAssertEqual(Set(catalog.map { $0.preset.name }), Set(files.map { $0.deletingPathExtension().lastPathComponent }))
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let preset = try XCTUnwrap(HeadphoneEQ.parseEqualizerAPO(text, name: file.lastPathComponent))
            XCTAssertEqual(preset.bands?.count, text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Filter") }.count, file.lastPathComponent)
        }
        let endgame = try XCTUnwrap(catalog.first { $0.preset.name == "Nightfall · Endgame IE" })
        XCTAssertEqual(endgame.preset.renderedBands.count, 10)
        XCTAssertTrue(endgame.preset.renderedBands.contains { $0.type == .lowShelf })
        XCTAssertTrue(endgame.preset.renderedBands.contains { $0.type == .highShelf })
        XCTAssertTrue(endgame.preset.renderedBands.contains { $0.type == .peaking })
    }

    func testTextPresetScanMovesPrefixedDropsAndAllowsAssignment() throws {
        try withPresetImport { importer in
            let rootDrop = importer.root.appendingPathComponent("HD 600 · Warm.txt")
            let documentsDrop = importer.documents.appendingPathComponent("HD 600 · Bright.TXT")
            let loose = importer.documents.appendingPathComponent("Reference.txt")
            let invalid = importer.root.appendingPathComponent("HD 600 · Invalid.txt")
            for file in [rootDrop, documentsDrop, loose] { try importAPO.write(to: file, atomically: true, encoding: .utf8) }
            try "Preamp: -8 dB".write(to: invalid, atomically: true, encoding: .utf8)
            let scan = try importer.scan()
            let names = scan.groups.flatMap(\.presets).map(\.preset.name)
            XCTAssertEqual(Set(names), ["Warm", "Bright"])
            for file in [rootDrop, documentsDrop] { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: importer.root.appending(path: "HD 600/Bright.txt").path))
            XCTAssertEqual(scan.issues.filter { $0.reason == nil }.map(\.file.lastPathComponent), [loose.lastPathComponent])
            XCTAssertEqual(scan.issues.first { $0.file.lastPathComponent == invalid.lastPathComponent }?.reason, "No valid Equalizer APO filters")
            XCTAssertTrue(FileManager.default.fileExists(atPath: invalid.path))
            let moved = try importer.assign(loose, to: "HD 600")
            XCTAssertEqual(moved.lastPathComponent, "Reference.txt")
            XCTAssertTrue(FileManager.default.fileExists(atPath: importer.root.appending(path: "HD 600/Reference.txt").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: loose.path))
            XCTAssertEqual(try importer.scan().groups.first?.presets.count, 3)
        }
    }

    func testTextPresetDecodingAndNoFilters() throws {
        let cases: [(String.Encoding, [UInt8])] = [
            (.utf8, []), (.utf8, [0xEF, 0xBB, 0xBF]),
            (.utf16LittleEndian, []), (.utf16LittleEndian, [0xFF, 0xFE]),
            (.utf16BigEndian, []), (.utf16BigEndian, [0xFE, 0xFF])
        ]
        for (encoding, bom) in cases {
            let data = Data(bom) + (try XCTUnwrap(importAPO.data(using: encoding)))
            let preset = try HeadphoneEQ.TextImport.parse(data, name: "Test")
            XCTAssertEqual(preset.renderedBands.count, 1)
            XCTAssertEqual(preset.preampDB, -8)
        }
        XCTAssertThrowsError(try HeadphoneEQ.TextImport.parse(Data(), name: "Empty"))
    }

    func testTextPresetImportSummaryDuplicatesAndFilesPreserved() throws {
        try withPresetImport { importer in
            let source = importer.documents.appendingPathComponent("Source")
            let headphone = source.appendingPathComponent("K371")
            try FileManager.default.createDirectory(at: headphone, withIntermediateDirectories: true)
            let valid = headphone.appendingPathComponent("Neutral.txt")
            let duplicate = headphone.appendingPathComponent("K371 · neutral.txt")
            let invalid = headphone.appendingPathComponent("Broken.txt")
            let loose = source.appendingPathComponent("Unsorted.txt")
            let prefixed = source.appendingPathComponent("HD 600 · Bright.txt")
            for file in [valid, duplicate, loose, prefixed] { try importAPO.write(to: file, atomically: true, encoding: .utf8) }
            try "notes".write(to: invalid, atomically: true, encoding: .utf8)
            let summary = importer.importFiles([prefixed, headphone, loose])
            XCTAssertEqual(summary.imported.count, 2)
            XCTAssertEqual(summary.unassigned.count, 1)
            XCTAssertEqual(summary.skipped.count, 2)
            XCTAssertEqual(Set(summary.skipped.compactMap(\.reason)), ["Duplicate preset name", "No valid Equalizer APO filters"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: invalid.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: valid.path))
            let scan = try importer.scan()
            XCTAssertEqual(scan.groups.first(where: { $0.name == "K371" })?.presets.count, 1)
            XCTAssertEqual(scan.issues.filter { $0.reason == nil }.map { $0.file.lastPathComponent }, ["Unsorted.txt"])
            XCTAssertTrue(importer.importFiles([]).imported.isEmpty)
        }
    }

    private var importAPO: String { "Preamp: -8 dB\r\nFilter 1: ON PK Fc 1000 Hz Gain -2 dB Q 1\r\n" }

    private func withPresetImport(_ work: (HeadphoneEQ.TextImport) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let importer = HeadphoneEQ.TextImport(documents: folder)
        try FileManager.default.createDirectory(at: importer.root, withIntermediateDirectories: true)
        try work(importer)
    }

    func testPresetLibraryGroupingMergeAndRememberedChoice() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let headphone = folder.appendingPathComponent("presets/CrinEar Nightfall · Narrow bore")
        try fm.createDirectory(at: headphone, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let apo = "Preamp: -8 dB\nFilter 1: ON PK Fc 1000 Hz Gain -2 dB Q 1"
        for name in ["Nightfall · Nightfall synthetic match", "Nightfall · Library only"] {
            try apo.write(to: headphone.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
        try "notes".write(to: headphone.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let groups = try HeadphoneEQ.readTextGroups(at: folder)
        XCTAssertEqual(groups.map(\.name), ["CrinEar Nightfall"])
        XCTAssertEqual(groups.first?.presets.count, 2)
        XCTAssertEqual(try HeadphoneEQ.readTextGroups(at: folder).first?.presets.map { $0.preset.id }, groups.first?.presets.map { $0.preset.id })
        let library = try HeadphoneEQ(directory: headphoneEQFixtureDirectory(), textGroups: groups)
        let key = "BuiltInHeadphoneOutputDevice"
        let group = try XCTUnwrap(library.catalog(for: key).first { $0.name == "CrinEar Nightfall" })
        XCTAssertEqual(group.presets.count, 2)
        let duplicate = try XCTUnwrap(group.presets.first { $0.source == .onlyEQ })
        let direct = try XCTUnwrap(group.presets.first { $0.source == .library })
        var choice = HeadphoneEQ.Choice()
        choice.groupID = group.id
        choice.catalogPresets = [group.id: duplicate.id]
        let onlyEQ = try XCTUnwrap(library.selection(uid: key, name: "Jack", choice: choice, autoPreamp: false))
        XCTAssertEqual(onlyEQ.trimDB, -13.96, accuracy: 0.01)
        choice.catalogPresets = [group.id: direct.id]
        let saved = try JSONDecoder().decode(HeadphoneEQ.Choice.self, from: JSONEncoder().encode(choice))
        let libraryOnly = try XCTUnwrap(library.selection(uid: "usb:another-route", name: "USB", choice: saved, autoPreamp: true))
        XCTAssertEqual(libraryOnly.trimDB, 0)
        XCTAssertEqual(libraryOnly.preampDB, -8)
        XCTAssertNil(library.selection(uid: "bluetooth:other-route", name: "AirPods", choice: nil, autoPreamp: true))
    }

    func testImportedEQUsesTheEleventhBandAndPreampInRender() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ImportedEQ.\(UUID().uuidString)"))
        let engine = EQEngine(defaults: defaults)
        let flat = EQRenderBand(type: .peaking, frequency: 1000, gain: 0, q: 1)
        let pass = EQRenderBand(type: .bandPass, frequency: 1000, gain: 0, q: 1)
        engine.setImportedEQ(bands: Array(repeating: flat, count: 10) + [pass], preampDB: -6)
        engine.beginRender(resetHistory: true)
        var impulse: [Float] = [1, 0, 0, 0]
        impulse.withUnsafeMutableBufferPointer { engine.process(channel: 0, buffer: $0.baseAddress!, frames: $0.count) }
        let expected = pass.coefficients(at: engine.sampleRate).b0 * pow(10.0, -6.0 / 20.0)
        XCTAssertEqual(Double(impulse[0]), expected, accuracy: 1e-7)
        XCTAssertEqual(engine.effectivePreampDB, -6)
        engine.setImportedEQ(bands: nil)
        engine.beginRender(resetHistory: false)
        var transition = [Float](repeating: 0, count: Int(engine.sampleRate * 0.015))
        transition.withUnsafeMutableBufferPointer { engine.process(channel: 0, buffer: $0.baseAddress!, frames: $0.count) }
        engine.beginRender(resetHistory: false)
        var unity: Float = 1
        engine.process(channel: 0, buffer: &unity, frames: 1)
        XCTAssertEqual(unity, 1)
    }

    func testEQCrossfadesPresetBypassAndSampleRateAcrossRenderQuanta() throws {
        let suite = "EQCrossfade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let eq = EQEngine(defaults: defaults)
        func render(_ count: Int, reset: Bool = false) -> [Float] {
            eq.beginRender(resetHistory: reset)
            var samples = [Float](repeating: 0.5, count: count)
            samples.withUnsafeMutableBufferPointer { eq.process(channel: 0, buffer: $0.baseAddress!, frames: count) }
            return samples
        }
        XCTAssertEqual(render(1, reset: true), [0.5])
        eq.setImportedEQ(bands: [], preampDB: -12)
        let attenuated = Float(0.5 * pow(10.0, -12.0 / 20))
        let down = render(128) + render(700)
        XCTAssertEqual(down.first!, 0.5)
        XCTAssertEqual(down.last!, attenuated, accuracy: 1e-6)
        XCTAssertLessThan(zip(down, down.dropFirst()).map { abs($0 - $1) }.max()!, 0.001)

        eq.setBypass(true)
        let up = render(128) + render(700)
        XCTAssertEqual(up.first!, attenuated, accuracy: 1e-6)
        XCTAssertEqual(up.last!, 0.5)
        XCTAssertLessThan(zip(up, up.dropFirst()).map { abs($0 - $1) }.max()!, 0.001)

        eq.setSampleRate(48_000)
        eq.setBypass(false)
        eq.reset()
        let changedRate = render(720, reset: true) + render(1)
        XCTAssertEqual(changedRate.first!, 0.5)
        XCTAssertGreaterThan(changedRate[719], attenuated)
        XCTAssertEqual(changedRate[720], attenuated, accuracy: 1e-6)
    }

    func testEQCrossfadePreservesSteadyStateOfAnOverlappingBassBand() throws {
        let suite = "EQHistory.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let eq = EQEngine(defaults: defaults)
        let reference = EQEngine(defaults: defaults)
        let bands = [EQRenderBand(type: .lowShelf, frequency: 55, gain: 9, q: 0.707)]
        eq.setImportedEQ(bands: bands)
        reference.setImportedEQ(bands: bands)

        func render(_ engine: EQEngine, start: Int, count: Int) -> [Float] {
            engine.beginRender(resetHistory: false)
            var samples = (start..<(start + count)).map { Float(0.2 * sin(Double($0) * 2 * .pi * 45 / 44100)) }
            samples.withUnsafeMutableBufferPointer { engine.process(channel: 0, buffer: $0.baseAddress!, frames: $0.count) }
            return samples
        }

        _ = render(eq, start: 0, count: 4096)
        _ = render(reference, start: 0, count: 4096)
        eq.setImportedEQ(bands: bands)
        let switched = render(eq, start: 4096, count: 1024)
        let steady = render(reference, start: 4096, count: 1024)
        XCTAssertLessThan(zip(switched, steady).map { abs($0 - $1) }.max()!, 1e-6)
    }

    func testAcceleratedEQMatchesScalarCascadeAcrossChannelsAndScratchChunks() throws {
        let suite = "AcceleratedEQ.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let eq = EQEngine(defaults: defaults)
        let bands = [
            EQRenderBand(type: .lowShelf, frequency: 55, gain: 9, q: 0.707),
            EQRenderBand(type: .peaking, frequency: 1700, gain: -4, q: 1.1)
        ]
        let preamp = -3.0
        eq.setImportedEQ(bands: bands, preampDB: preamp)
        let frameCount = 2307
        eq.beginRender(resetHistory: true)
        for channel in 0..<2 {
            var actual = (0..<frameCount).map { Float(sin(Double($0) * (channel == 0 ? 0.009 : 0.31)) * 0.2) }
            var expected = actual.map { Double($0) * pow(10, preamp / 20) }
            for band in bands {
                let c = band.coefficients(at: 44100)
                var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
                for index in expected.indices {
                    let input = expected[index]
                    let output = c.b0 * input + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
                    expected[index] = output
                    x2 = x1; x1 = input; y2 = y1; y1 = output
                }
            }
            actual.withUnsafeMutableBufferPointer { eq.process(channel: channel, buffer: $0.baseAddress!, frames: $0.count) }
            XCTAssertLessThan(zip(actual, expected).map { abs(Double($0) - $1) }.max()!, 1e-6)
        }
    }

    func testCallbackCostUsesActualFramesAndKeepsIndependentPeaks() {
        var cost = CallbackCost()
        let empty = cost.snapshot(rate: 1000, ioBuffer: 0.05, underruns: 0, stalls: 0)
        XCTAssertEqual(empty.avgMs, 0)
        XCTAssertEqual(empty.maxPct, 0)
        cost.record(duration: 0.003, frames: 0, rate: 1000)
        cost.record(duration: 0.002, frames: 100, rate: 1000)
        cost.record(duration: 0.001, frames: 20, rate: 1000)
        let snapshot = cost.snapshot(rate: 1000, ioBuffer: 0.05, underruns: 2, stalls: 1)
        XCTAssertEqual(cost.frames, 120)
        XCTAssertEqual(snapshot.avgMs, 1.5, accuracy: 1e-9)
        XCTAssertEqual(snapshot.avgPct, 2.5, accuracy: 1e-9)
        XCTAssertEqual(snapshot.maxMs, 2, accuracy: 1e-9)
        XCTAssertEqual(snapshot.maxPct, 5, accuracy: 1e-9)
        XCTAssertEqual(snapshot.ioBufferMs, 50)
        XCTAssertEqual(snapshot.underruns, 2)
        XCTAssertEqual(snapshot.stalls, 1)
    }

    func testRenderStallSummarizesLateEntryAndCatchUpBurst() {
        var tracker = RenderStallTracker()
        func tick(_ entry: UInt64, gap: Double = 0) -> RenderStallTracker.Stall? {
            tracker.inspect(entry: entry, frames: 20, rate: 1000, secondsPerTick: 0.001, sampleGap: gap)
        }
        XCTAssertNil(tick(100))
        XCTAssertNil(tick(120))
        XCTAssertNil(tick(420, gap: 260))
        XCTAssertNil(tick(421, gap: 20))
        XCTAssertNil(tick(422, gap: -1))
        let stall = tick(442)
        XCTAssertEqual(stall?.start, 140)
        XCTAssertEqual(stall?.wallGap ?? 0, 0.3, accuracy: 1e-9)
        XCTAssertEqual(stall?.lostFrames, 280)
        XCTAssertNil(tick(462))
    }

    func testAudioCallHistoryIgnoresCallsAfterStallStarted() {
        var history = AudioCallHistory()
        XCTAssertNil(history.last(atOrBefore: 20))
        history.append(name: "first", time: 10)
        history.append(name: "last before", time: 20)
        history.append(name: "during", time: 30)
        XCTAssertNil(history.last(atOrBefore: 9))
        XCTAssertEqual(history.last(atOrBefore: 20)?.name, "last before")
        XCTAssertEqual(history.last(atOrBefore: 25)?.time, 20)
    }

    func testSlowCallbackTimingUsesWallTimeAndStrictQuarterBufferThreshold() {
        XCTAssertEqual(slowRenderDuration(entry: 100, exit: 103, secondsPerTick: 0.001,
                                          bufferDuration: 0.008) ?? 0, 0.003, accuracy: 1e-9)
        XCTAssertNil(slowRenderDuration(entry: 100, exit: 102, secondsPerTick: 0.001, bufferDuration: 0.008))
        XCTAssertNil(slowRenderDuration(entry: 100, exit: 100, secondsPerTick: 0.001, bufferDuration: 0.008))
        XCTAssertNil(slowRenderDuration(entry: 100, exit: 99, secondsPerTick: 0.001, bufferDuration: 0.008))
        XCTAssertNil(slowRenderDuration(entry: 100, exit: 103, secondsPerTick: 0, bufferDuration: 0.008))
        XCTAssertNil(slowRenderDuration(entry: 100, exit: 103, secondsPerTick: 0.001, bufferDuration: 0))
    }

    func testRenderTimestampContinuityUsesPreviousQuantumAndIgnoresMissingFlags() {
        var timing = RenderTimestampContinuity()
        func inspect(_ sample: Double?, _ host: UInt64?, frames: UInt32 = 100) -> (Double, Double?) {
            let result = timing.inspect(sampleTime: sample, hostTime: host, frames: frames,
                                        rate: 1_000, secondsPerTick: 0.001)
            return (result.gap, result.lateInterval)
        }
        XCTAssertNil(inspect(1_000, 500).1)
        let normal = inspect(1_100, 600, frames: 200)
        XCTAssertEqual(normal.0, 0)
        XCTAssertNil(normal.1)
        let late = inspect(1_310, 900)
        XCTAssertEqual(late.0, 10)
        XCTAssertEqual(late.1 ?? 0, 0.3, accuracy: 1e-9)
        let early = inspect(1_400, 950)
        XCTAssertEqual(early.0, -10)
        XCTAssertEqual(early.1 ?? 0, 0.05, accuracy: 1e-9)
        _ = inspect(nil, nil)
        XCTAssertEqual(inspect(4_000, 3_000).0, 0)
        timing = RenderTimestampContinuity()
        XCTAssertNil(inspect(0, 0).1)
    }

    func testDetectorHeartbeatIncludesUnflaggedStepsAndResetsWindow() {
        var detector = SampleStepDetector()
        XCTAssertNil(detector.takeWindow().difference)
        XCTAssertNil(detector.inspect(input: 0, output: 0))
        XCTAssertNil(detector.inspect(input: 0.005, output: 0.010))
        let window = detector.takeWindow()
        XCTAssertEqual(window.ratio, 2.5, accuracy: 1e-6)
        XCTAssertEqual(window.difference ?? 0, 0.005, accuracy: 1e-6)
        XCTAssertEqual(detector.takeWindow().ratio, 0)
        XCTAssertNil(detector.inspect(input: 0.025, output: 0.011))
        let following = detector.takeWindow()
        XCTAssertEqual(following.ratio, 12.8, accuracy: 1e-4)
        XCTAssertEqual(following.difference ?? 0, -0.019, accuracy: 1e-6)
    }

    func testStepDetectorComparesInputAtTheFlaggedOutputSample() throws {
        var detector = SampleStepDetector()
        XCTAssertNil(detector.inspect(input: 0, output: 0))
        for _ in 0..<128 { XCTAssertNil(detector.inspect(input: 0.001, output: 0.001)) }
        let outputOnly = try XCTUnwrap(detector.inspect(input: 0.001, output: 0.2))
        XCTAssertEqual(outputOnly.input, 0)
        XCTAssertEqual(outputOnly.output, 0.199, accuracy: 1e-6)
        let inTheFile = try XCTUnwrap(detector.inspect(input: 0.601, output: 0.8))
        XCTAssertEqual(inTheFile.input, 0.6, accuracy: 1e-6)
        XCTAssertEqual(inTheFile.output, 0.6, accuracy: 1e-6)
        XCTAssertNil(detector.inspect(input: 0.601, output: 0.8))
    }

    func testArtworkTapRejectsDismissSkipAndMovementThatReturnsToOrigin() {
        var policy = PlayerDragPolicy()
        policy.update(x: 3, y: 2)
        XCTAssertTrue(policy.isArtworkTap(surface: .upperPlayer, duration: 0.1))
        XCTAssertFalse(policy.isArtworkTap(surface: .upperPlayer, duration: 0.3))
        XCTAssertFalse(policy.isArtworkTap(surface: .grabber, duration: 0.1))
        for (x, y, action) in [(0.0, 70.0, PlayerDragPolicy.Action.dismiss), (-70, 0, .next)] {
            var drag = PlayerDragPolicy()
            drag.update(x: x, y: y)
            XCTAssertEqual(drag.action(surface: .upperPlayer, x: x, y: y, verticalVelocity: 0), action)
            XCTAssertFalse(drag.isArtworkTap(surface: .upperPlayer, duration: 0.1))
        }
        policy.update(x: 8, y: 8)
        policy.update(x: 0, y: 0)
        XCTAssertFalse(policy.isArtworkTap(surface: .upperPlayer, duration: 0.1))
    }

    func testHeadphoneEQRefreshSkipsPublishForUnchangedRenderSettings() {
        let id = UUID()
        func selection(_ label: String, trim: Double) -> HeadphoneEQ.Selection {
            .init(headphoneName: label, modelID: nil, presetName: "Flat", presetID: id,
                  bands: [], basePreampDB: 0, trimDB: trim)
        }
        let preset = selection("Headphones", trim: 0)
        XCTAssertFalse(HeadphoneEQ.renderSettingsChanged(from: nil, to: nil))
        XCTAssertFalse(HeadphoneEQ.renderSettingsChanged(from: preset, to: preset))
        XCTAssertFalse(HeadphoneEQ.renderSettingsChanged(from: preset, to: selection("Renamed output", trim: 0)))
        XCTAssertTrue(HeadphoneEQ.renderSettingsChanged(from: preset, to: selection("Headphones", trim: -3)))
        XCTAssertTrue(HeadphoneEQ.renderSettingsChanged(from: preset, to: nil))
    }

    func testPlaybackFailurePreservesTheSystemErrorAndSuppliesAUserMessage() {
        XCTAssertNoThrow(try PlaybackFailure.check(0, "Could not start the audio output."))
        XCTAssertThrowsError(try PlaybackFailure.check(-50, "Could not start the audio output.")) { error in
            let failure = error as? PlaybackFailure
            XCTAssertEqual(failure?.errorDescription, "Could not start the audio output.")
            XCTAssertEqual(failure?.cause.domain, NSOSStatusErrorDomain)
            XCTAssertEqual(failure?.cause.code, -50)
        }

        let error = NSError(domain: "TestAudioSession", code: 42)
        let failure = PlaybackFailure("Could not activate the audio session.", underlying: error)
        XCTAssertEqual(failure.errorDescription, "Could not activate the audio session.")
        XCTAssertEqual(failure.cause.domain, "TestAudioSession")
        XCTAssertEqual(failure.cause.code, 42)
    }

    func testSourceIdentityKeepsRelativePathAndSeparatesRoots() {
        let root = URL(fileURLWithPath: "/music", isDirectory: true)
        let file = root.appendingPathComponent("日本語/Track 02.flac")
        let relative = SongIdentity.relativePath(of: file, in: root)
        XCTAssertEqual(relative, "日本語/Track 02.flac")
        XCTAssertNil(SongIdentity.relativePath(of: URL(fileURLWithPath: "/music2/track.flac"), in: root))
        XCTAssertNotEqual(SongIdentity.id(source: "documents", relativePath: relative!),
                          SongIdentity.id(source: UUID().uuidString, relativePath: relative!))
    }

    func testOverlappingRootsUseOneResolvedSongFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let track = folder.appendingPathComponent("track.flac")
        let alias = folder.appendingPathComponent("alias.flac")
        let other = folder.appendingPathComponent("other.flac")
        try Data().write(to: track)
        try Data().write(to: other)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: track)
        var files = SongIdentity.ResolvedFiles()
        files.record(track, id: "documents/track.flac")
        files.record(alias, id: "linked/alias.flac")
        files.record(other, id: "linked/other.flac")
        XCTAssertEqual(files.aliases, ["linked/alias.flac": "documents/track.flac"])
    }

    #if os(macOS)
    func testAddingNestedFoldersRequiresExplicitReplacementInBothDirections() throws {
        let fixture = try makeOverlapFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let store = MusicFolderStore(support: fixture.base)
        let parent = try store.add(pickedURL: fixture.parent)
        func expectOverlap(_ url: URL, ids: Set<UUID>) {
            XCTAssertThrowsError(try store.add(pickedURL: url)) { error in
                guard case MusicFolderStore.FolderError.overlapping(let folders) = error else {
                    return XCTFail("Unexpected folder error: \(error)")
                }
                XCTAssertEqual(Set(folders.map(\.id)), ids)
            }
        }
        expectOverlap(fixture.child, ids: [parent.id])
        XCTAssertEqual(store.folders, [parent])
        let child = try store.add(pickedURL: fixture.child, replacing: [parent.id])
        let siblingURL = fixture.parent.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingURL, withIntermediateDirectories: false)
        let sibling = try store.add(pickedURL: siblingURL)
        expectOverlap(fixture.parent, ids: [child.id, sibling.id])
        XCTAssertThrowsError(try store.add(pickedURL: fixture.parent, replacing: [child.id]))
        let replacement = try store.add(pickedURL: fixture.parent, replacing: [child.id, sibling.id])
        XCTAssertEqual(store.folders, [replacement])
    }
    #endif

    func testLinkedPathsRespectVolumeCaseSensitivityAndComponentBoundaries() throws {
        let root = URL(fileURLWithPath: "/Volumes/SSD/Shared")
        let nested = URL(fileURLWithPath: "/volumes/ssd/shared/Music")
        let same = URL(fileURLWithPath: "/volumes/ssd/shared")
        let sibling = URL(fileURLWithPath: "/volumes/ssd/shared2")
        let insensitive = LinkedFolderPath(root, caseSensitive: false)
        XCTAssertTrue(insensitive.matches(LinkedFolderPath(same, caseSensitive: false)))
        XCTAssertTrue(insensitive.contains(LinkedFolderPath(nested, caseSensitive: false)))
        XCTAssertFalse(insensitive.contains(LinkedFolderPath(sibling, caseSensitive: false)))
        XCTAssertFalse(LinkedFolderPath(root, caseSensitive: true).contains(LinkedFolderPath(nested, caseSensitive: true)))
        #if os(macOS)
        let base = try makeArtworkTestFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        if try base.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            let store = MusicFolderStore(support: base)
            let folder = base.appendingPathComponent("Shared", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try store.add(pickedURL: folder)
            XCTAssertThrowsError(try store.add(pickedURL: base.appendingPathComponent("shared", isDirectory: true))) {
                guard case MusicFolderStore.FolderError.alreadyLinked = $0 else { return XCTFail("Unexpected folder error: \($0)") }
            }
        }
        #endif
    }

    #if os(macOS)
    func testExistingOverlapAndParentRemovalKeepSongsStatsAndPlaylist() throws {
        let fixture = try makeOverlapFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        func linked(_ url: URL) throws -> MusicFolder {
            MusicFolder(id: UUID(), name: url.lastPathComponent,
                        bookmark: try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil))
        }
        let parent = try linked(fixture.parent), child = try linked(fixture.child)
        let parentID = parent.id.uuidString, childID = child.id.uuidString
        let oldID = SongIdentity.id(source: parentID, relativePath: "Music/One.flac")
        let survivingID = SongIdentity.id(source: childID, relativePath: "One.flac")
        let parentOnlyID = SongIdentity.id(source: parentID, relativePath: "Outside.flac")
        let playlist = Playlist(name: "Favorites", songIDs: [oldID, survivingID, parentOnlyID])
        try JSONEncoder().encode([parent, child]).write(to: fixture.base.appendingPathComponent("musicFolders.json"))
        try JSONEncoder().encode([playlist]).write(to: fixture.base.appendingPathComponent("playlists.json"))
        try JSONEncoder().encode([oldID: PlayStats(playCount: 4), survivingID: PlayStats(playCount: 2)])
            .write(to: fixture.base.appendingPathComponent("playStats.json"))
        let copies = try [(parentID, "Music/One.flac"), (childID, "One.flac")].map { source, relative in
            try XCTUnwrap(Song(url: fixture.child.appendingPathComponent("One.flac"), sourceID: source,
                                relativePath: relative, fileSize: nil, modified: nil))
        }
        try JSONEncoder().encode(copies).write(to: fixture.base.appendingPathComponent("library-index.v1.json"))
        let library = MusicLibrary(support: fixture.base)
        XCTAssertEqual(library.songs.map(\.id), [survivingID])
        XCTAssertEqual(library.migratedSongID(oldID), survivingID)
        awaitLibraryScan(library) { library.refresh() }
        XCTAssertEqual(library.songs.count, 3)
        XCTAssertEqual(library.songs.filter { $0.sourceID == childID }.count, 2)
        XCTAssertEqual(library.migratedSongID(oldID), survivingID)
        XCTAssertEqual(library.playStats[survivingID]?.playCount, 6)
        XCTAssertEqual(library.playlists.first?.songIDs, [survivingID, parentOnlyID])
        awaitLibraryScan(library) { library.removeFolder(parent) }
        XCTAssertEqual(library.songs.count, 2)
        XCTAssertTrue(library.songs.allSatisfy { $0.sourceID == childID && $0.isAvailable })
        XCTAssertEqual(library.playStats[survivingID]?.playCount, 6)
        XCTAssertEqual(library.playlists.first?.songIDs, [survivingID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.parent.appendingPathComponent("Outside.flac").path))

        awaitLibraryScan(library) { try library.addFolder(pickedURL: fixture.parent, replacing: [child.id]) }
        let newID = try XCTUnwrap(library.songs.first { $0.relativePath == "Music/One.flac" }?.id)
        XCTAssertEqual(library.migratedSongID(oldID), newID)
        XCTAssertEqual(library.playStats[newID]?.playCount, 6)
        XCTAssertEqual(library.playlists.first?.songIDs, [newID])
        let remaining = try XCTUnwrap(library.folders.first)
        awaitLibraryScan(library) { library.removeFolder(remaining) }
        XCTAssertTrue(library.songs.isEmpty)
        XCTAssertEqual(library.playlists.first?.songIDs, [])
    }

    private func makeOverlapFixture() throws -> (base: URL, parent: URL, child: URL) {
        let base = try makeArtworkTestFolder()
        let parent = base.appendingPathComponent("Shared", isDirectory: true)
        let child = parent.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        for (root, name) in [(child, "One"), (child, "Two"), (parent, "Outside")] {
            try flacMetadata().write(to: root.appendingPathComponent(name + ".flac"))
        }
        return (base, parent, child)
    }

    private func awaitLibraryScan(_ library: MusicLibrary, start: () throws -> Void) {
        let finished = expectation(description: "Library scan completed")
        library.onScanFinished = { finished.fulfill() }
        XCTAssertNoThrow(try start())
        wait(for: [finished], timeout: 5)
        library.onScanFinished = nil
    }
    #endif

    func testPlaybackSeekRangeHasFiniteAccessibleValues() {
        XCTAssertEqual(PlaybackSeekRange(duration: .nan).fraction(at: 10), 0)
        XCTAssertEqual(PlaybackSeekRange(duration: 0).fraction(at: 10), 0)
        let range = PlaybackSeekRange(duration: 60)
        XCTAssertEqual(range.fraction(at: .nan), 0)
        XCTAssertEqual(range.fraction(at: 30), 0.5)
        XCTAssertEqual(range.fraction(at: 90), 1)
        XCTAssertEqual(range.clamp(-1), 0)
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

    func testFlacRetainsTagsAndUsesNonFrontArtworkAfterMalformedPicture() throws {
        let folder = try makeArtworkTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let track = folder.appendingPathComponent("track.flac")
        let image = try artworkData()
        var metadata = flacMetadata()
        let firstCommentHeader = 4 + 4 + 34
        metadata[firstCommentHeader] = 4
        metadata.append(contentsOf: [6, 0, 0, 2, 0, 0])
        let picture: Data = [4, 0, 0, 900, 700, 32, 0, image.count].reduce(into: Data()) { bytes, value in
            for shift in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) }
        } + image
        metadata.append(contentsOf: [0x86, UInt8(picture.count >> 16), UInt8(truncatingIfNeeded: picture.count >> 8),
                                     UInt8(truncatingIfNeeded: picture.count)])
        metadata.append(picture)
        try metadata.write(to: track)
        let result = try XCTUnwrap(FLACMetadataReader.read(url: track))
        XCTAssertEqual(result.comments["ALBUMARTISTSORT"], "サンプル")
        XCTAssertEqual(try XCTUnwrap(result.artwork).width, 600)
    }

    func testFolderArtworkMatchesMixedCaseAndSkipsUnreadablePreferredCover() throws {
        let folder = try makeArtworkTestFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let track = folder.appendingPathComponent("track.flac")
        try Data("not an image".utf8).write(to: folder.appendingPathComponent("cover.jpg"))
        try artworkData().write(to: folder.appendingPathComponent("FoLdEr.PNG"))
        let artwork = try XCTUnwrap(FLACMetadataReader.folderArtwork(for: track))
        XCTAssertEqual(artwork.width, 600)
    }

    private func makeArtworkTestFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func artworkData() throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 900, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 700))
        return try XCTUnwrap(FLACMetadataReader.encodedThumbnail(try XCTUnwrap(context.makeImage())))
    }

    func testRingBufferRefillDelayTracksTimeToHalfFull() {
        let ring = RingBuffer(capacityInFrames: 192_000, channels: 1)
        XCTAssertEqual(ring.refillDelay(availableSpace: 0, sampleRate: 48_000), 2)
        XCTAssertEqual(ring.refillDelay(availableSpace: 48_000, sampleRate: 48_000), 1)
        XCTAssertEqual(ring.refillDelay(availableSpace: 96_000, sampleRate: 48_000), 0)
        XCTAssertEqual(ring.refillDelay(availableSpace: 144_000, sampleRate: 48_000), 0)
        XCTAssertEqual(ring.refillDelay(availableSpace: 0, sampleRate: 96_000), 1)
    }

    func testRingBufferPreservesSampleOrderAcrossWrapAndDiscard() {
        let ring = RingBuffer(capacityInFrames: 4, channels: 1)
        let buffer = PCMPlanes(channels: 1, frames: 4)
        func write(_ values: [Float]) -> Int {
            values.withUnsafeBufferPointer { buffer.pointers[0].update(from: $0.baseAddress!, count: $0.count) }
            return ring.write(buffer.pointers, count: values.count)
        }
        func read(_ count: Int) -> [Float] {
            let length = ring.read(buffer.pointers, count: count)
            return Array(UnsafeBufferPointer(start: buffer.pointers[0], count: length))
        }
        XCTAssertEqual(write([1, 2, 3]), 3)
        XCTAssertEqual(read(2), [1, 2])
        XCTAssertEqual(write([4, 5, 6, 7]), 3)
        XCTAssertEqual(read(4), [3, 4, 5, 6])
        XCTAssertEqual(write([8, 9]), 2)
        ring.discard(upTo: ring.producerIndex)
        XCTAssertEqual(read(2), [])
        XCTAssertEqual(ring.availableSpace, 4)
    }

    func testPCMTransportFlushesSeekWithoutCountingItAsUnderrun() throws {
        let transport = PCMTransport(capacity: 4, channels: 1)
        let buffer = PCMPlanes(channels: 1, frames: 4)
        let initial = try XCTUnwrap(transport.seek.load())
        transport.beginSeek(generation: initial.generation)
        buffer.pointers[0].update(repeating: 1, count: 4)
        XCTAssertEqual(transport.ring.write(buffer.pointers, count: 4), 4)
        transport.markReady(generation: initial.generation)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 2), 2)

        transport.seek.publish(100)
        transport.seek.publish(200)
        let seek = try XCTUnwrap(transport.seek.load())
        XCTAssertEqual(transport.position, 200)
        transport.beginSeek(generation: seek.generation)
        XCTAssertFalse(transport.hasAppliedSeek(seek.generation))
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 4), 0)
        XCTAssertTrue(transport.hasAppliedSeek(seek.generation))
        XCTAssertEqual(Array(UnsafeBufferPointer(start: buffer.pointers[0], count: 4)), [0, 0, 0, 0])
        XCTAssertEqual(transport.ring.availableSpace, 4)
        XCTAssertEqual(transport.dropouts.load(ordering: .relaxed), 0)
        buffer.pointers[0].update(repeating: 2, count: 2)
        XCTAssertEqual(transport.ring.write(buffer.pointers, count: 2), 2)
        transport.markReady(generation: seek.generation)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 4), 2)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: buffer.pointers[0], count: 4)), [2, 2, 0, 0])
        XCTAssertEqual(transport.position, 202)
        XCTAssertEqual(transport.playedFrames.load(ordering: .relaxed), 4)
        XCTAssertEqual(transport.dropouts.load(ordering: .relaxed), 1)
        transport.markEOF(generation: seek.generation)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 4), 0)
        XCTAssertTrue(transport.ended)
        XCTAssertEqual(transport.dropouts.load(ordering: .relaxed), 1)
    }

    func testEOFDrainDelayUsesCurrentSeekBufferedFramesAtRingPullRate() throws {
        let transport = PCMTransport(capacity: 8, channels: 1)
        let buffer = PCMPlanes(channels: 1, frames: 8)
        let initial = try XCTUnwrap(transport.seek.load())
        transport.beginSeek(generation: initial.generation)
        XCTAssertEqual(transport.ring.write(buffer.pointers, count: 4), 4)
        transport.markEOF(generation: initial.generation)

        transport.seek.publish(200)
        let seek = try XCTUnwrap(transport.seek.load())
        XCTAssertNil(transport.eofDrainDelay(generation: initial.generation, pullRate: 96_000))
        transport.beginSeek(generation: seek.generation)
        XCTAssertNil(transport.eofDrainDelay(generation: seek.generation, pullRate: 96_000))
        XCTAssertEqual(transport.ring.write(buffer.pointers, count: 4), 4)
        transport.markEOF(generation: seek.generation)

        XCTAssertEqual(transport.eofDrainDelay(generation: seek.generation, pullRate: 96_000), 4.0 / 96_000)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 2), 2)
        XCTAssertEqual(transport.eofDrainDelay(generation: seek.generation, pullRate: 96_000), 2.0 / 96_000)
        XCTAssertFalse(transport.ended)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 2), 2)
        XCTAssertEqual(transport.eofDrainDelay(generation: seek.generation, pullRate: 96_000), 0)
        XCTAssertTrue(transport.ended)
    }

    func testPCMTransportIsBitExactAtRealtimeCadenceWithConcurrentStatePolling() throws {
        let quantum = 512
        let quanta = 260
        let totalFrames = quantum * quanta
        let capacity = quantum * 16
        let transport = PCMTransport(capacity: capacity, channels: 2)
        let generation = try XCTUnwrap(transport.seek.load()).generation
        let input = PCMPlanes(channels: 2, frames: totalFrames)
        let actual = PCMPlanes(channels: 2, frames: totalFrames)
        for frame in 0..<totalFrames {
            input.pointers[0][frame] = Float(1 + frame % 32_767) / 32_768
            input.pointers[1][frame] = -Float(1 + (frame * 113) % 8_388_607) / 8_388_608
        }
        let primed = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let state = PCMTestState()
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async(group: group) {
            let source = PCMPlanes(channels: 2, frames: 1)
            transport.beginSeek(generation: generation)
            var offset = 0
            while offset < totalFrames && !state.stop.load(ordering: .acquiring) {
                let count = min(1024, totalFrames - offset, transport.ring.availableSpace)
                if count == 0 {
                    Thread.sleep(forTimeInterval: 0.001)
                    continue
                }
                for channel in 0..<2 { source.pointers[channel] = input.pointers[channel] + offset }
                offset += transport.ring.write(source.pointers, count: count)
                if offset == capacity {
                    transport.markReady(generation: generation)
                    primed.signal()
                }
            }
            if offset == totalFrames { transport.markEOF(generation: generation) }
        }
        queue.async(group: group) {
            defer { state.stop.store(true, ordering: .releasing) }
            guard primed.wait(timeout: .now() + .seconds(3)) == .success else {
                state.stalled.store(true, ordering: .relaxed)
                return
            }
            let destination = PCMPlanes(channels: 2, frames: 1)
            let start = DispatchTime.now().uptimeNanoseconds
            for index in 0..<quanta {
                let deadline = start + UInt64(Double(index * quantum) / 44_100 * 1_000_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                if deadline > now { Thread.sleep(forTimeInterval: Double(deadline - now) / 1_000_000_000) }
                for channel in 0..<2 { destination.pointers[channel] = actual.pointers[channel] + index * quantum }
                _ = transport.pull(destination.pointers, frames: quantum)
            }
        }
        queue.async(group: group) {
            while !state.stop.load(ordering: .acquiring) {
                _ = transport.position
                _ = transport.playedFrames.load(ordering: .relaxed)
                _ = transport.ended
                _ = transport.dropouts.load(ordering: .relaxed)
                _ = state.polls.wrappingAdd(1, ordering: .relaxed)
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        guard group.wait(timeout: .now() + .seconds(10)) == .success else {
            state.stop.store(true, ordering: .releasing)
            return XCTFail("PCM workers did not complete")
        }
        XCTAssertFalse(state.stalled.load(ordering: .relaxed))
        XCTAssertGreaterThan(state.polls.load(ordering: .relaxed), 1)
        XCTAssertEqual(transport.playedFrames.load(ordering: .relaxed), Int64(totalFrames))
        XCTAssertEqual(transport.dropouts.load(ordering: .relaxed), 0)
        for channel in 0..<2 {
            let mismatch = (0..<totalFrames).first {
                input.pointers[channel][$0].bitPattern != actual.pointers[channel][$0].bitPattern
            }
            XCTAssertNil(mismatch, "Channel \(channel) first mismatching frame: \(String(describing: mismatch))")
        }
    }

    func testGaplessBoundarySplitsBufferAndChangesGainAtFirstNextFrame() throws {
        let (transport, buffer, generation) = try gaplessTransport()
        transport.gain.store(Float(0.5).bitPattern, ordering: .relaxed)
        transport.reserveBoundary(1)
        transport.stageBoundary(1, generation: generation, gain: 0.25)
        writeGaplessSamples([8, 12, 16], into: transport, using: buffer)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 5), 5)
        XCTAssertEqual(gaplessSamples(buffer, count: 5), [1, 2, 3, 2, 3])
        XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 1)
        XCTAssertEqual(transport.previousPlayedFrames.load(ordering: .relaxed), 3)
        XCTAssertEqual(transport.playedFrames.load(ordering: .relaxed), 2)
        XCTAssertEqual(transport.position, 2)
        XCTAssertFalse(transport.cancelBoundary(1))
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 1), 1)
        XCTAssertEqual(gaplessSamples(buffer, count: 1), [4])
    }

    func testGaplessCancellationWinsBeforeMarkerPublicationOrFirstNextFrame() throws {
        for cancelDuringPrefetch in [true, false] {
            let (transport, buffer, generation) = try gaplessTransport()
            transport.reserveBoundary(1)
            if cancelDuringPrefetch { XCTAssertTrue(transport.cancelBoundary(1)) }
            transport.stageBoundary(1, generation: generation, gain: 1)
            writeGaplessSamples([8, 12], into: transport, using: buffer)
            XCTAssertEqual(transport.pull(buffer.pointers, frames: 3), 3)
            XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 0)
            if !cancelDuringPrefetch { XCTAssertTrue(transport.cancelBoundary(1)) }
            XCTAssertEqual(transport.pull(buffer.pointers, frames: 2), 0)
            XCTAssertEqual(gaplessSamples(buffer, count: 2), [0, 0])
            XCTAssertTrue(transport.ended)
            XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 0)
        }
    }

    func testGaplessBoundaryWaitsForNextPCMBeforeCrossing() throws {
        let (transport, buffer, generation) = try gaplessTransport()
        transport.reserveBoundary(1)
        transport.stageBoundary(1, generation: generation, gain: 1)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 4), 3)
        XCTAssertFalse(transport.ended)
        XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 0)
        writeGaplessSamples([8], into: transport, using: buffer)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 1), 1)
        XCTAssertEqual(transport.position, 1)
        XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 1)
    }

    func testSeekNearEOFInvalidatesStagedGaplessBoundary() throws {
        let (transport, buffer, generation) = try gaplessTransport()
        transport.reserveBoundary(1)
        transport.stageBoundary(1, generation: generation, gain: 0.5)
        writeGaplessSamples([8, 12], into: transport, using: buffer)
        transport.seek.publish(999)
        let request = try XCTUnwrap(transport.seek.load())
        transport.beginSeek(generation: request.generation)
        writeGaplessSamples([10], into: transport, using: buffer)
        transport.markEOF(generation: request.generation)
        XCTAssertEqual(transport.pull(buffer.pointers, frames: 4), 1)
        XCTAssertEqual(gaplessSamples(buffer, count: 4), [10, 0, 0, 0])
        XCTAssertTrue(transport.ended)
        XCTAssertEqual(transport.crossedToken.load(ordering: .acquiring), 0)
        XCTAssertEqual(transport.position, 1000)
    }

    func testGaplessDecodedSweepMatchesUnsplitReference() throws {
        let a = try decodeGaplessFixture("gapless-a")
        let b = try decodeGaplessFixture("gapless-b")
        let reference = try decodeGaplessFixture("gapless-reference")
        XCTAssertEqual(a.count, 4631)
        XCTAssertEqual(b.count, 4969)
        let transport = PCMTransport(capacity: 16_384, channels: 1)
        let buffer = PCMPlanes(channels: 1, frames: 16_384)
        let generation = try XCTUnwrap(transport.seek.load()).generation
        transport.beginSeek(generation: generation)
        writeGaplessSamples(a, into: transport, using: buffer)
        transport.reserveBoundary(1)
        transport.stageBoundary(1, generation: generation, gain: 1)
        writeGaplessSamples(b, into: transport, using: buffer)
        transport.markEOF(generation: generation)
        var output: [Float] = []
        while output.count < reference.count {
            let count = transport.pull(buffer.pointers, frames: 512)
            guard count > 0 else { break }
            output += gaplessSamples(buffer, count: count)
        }
        let maxError = zip(output, reference).map { abs($0 - $1) }.max()
        XCTAssertEqual(output.count, 9600)
        XCTAssertEqual(maxError, 0)
        XCTAssertEqual(output.map(\.bitPattern), reference.map(\.bitPattern))
        let boundaryStep = output[4631] - output[4630]
        XCTAssertEqual(boundaryStep, reference[4631] - reference[4630])
        XCTAssertEqual(transport.previousPlayedFrames.load(ordering: .relaxed), 4631)
        XCTAssertEqual(transport.dropouts.load(ordering: .relaxed), 0)
        print("Gapless decoded sweep: \(output.count) frames, max sample error \(maxError ?? .infinity), boundary step \(boundaryStep), 0 underruns")
    }

    private func gaplessTransport() throws -> (PCMTransport, PCMPlanes, Int64) {
        let transport = PCMTransport(capacity: 8, channels: 1)
        let buffer = PCMPlanes(channels: 1, frames: 8)
        let generation = try XCTUnwrap(transport.seek.load()).generation
        transport.beginSeek(generation: generation)
        writeGaplessSamples([2, 4, 6], into: transport, using: buffer)
        return (transport, buffer, generation)
    }

    private func writeGaplessSamples(_ samples: [Float], into transport: PCMTransport, using buffer: PCMPlanes) {
        samples.withUnsafeBufferPointer { buffer.pointers[0].update(from: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(transport.ring.write(buffer.pointers, count: samples.count), samples.count)
    }

    private func gaplessSamples(_ buffer: PCMPlanes, count: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.pointers[0], count: count))
    }

    private func decodeGaplessFixture(_ name: String) throws -> [Float] {
        let url = try headphoneEQFixtureDirectory().appendingPathComponent(name + ".flac")
        var reader: ExtAudioFileRef?
        XCTAssertEqual(ExtAudioFileOpenURL(url as CFURL, &reader), noErr)
        let file = try XCTUnwrap(reader)
        defer { ExtAudioFileDispose(file) }
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        XCTAssertEqual(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                                             UInt32(MemoryLayout.size(ofValue: format)), &format), noErr)
        var frames: UInt32 = 16_384
        let buffer = PCMPlanes(channels: 1, frames: Int(frames))
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
            mDataByteSize: frames * 4, mData: buffer.pointers[0]))
        XCTAssertEqual(ExtAudioFileRead(file, &frames, &list), noErr)
        return gaplessSamples(buffer, count: Int(frames))
    }

    func testQueueEntriesRetainIdentityForDuplicateTracksAfterReordering() {
        let first = UUID(), second = UUID(), third = UUID()
        let original = QueueSelection.entries(ids: [first, second, third], items: ["A", "B", "A"])
        let reordered = QueueSelection.entries(ids: [third, first, second], items: ["A", "A", "B"])
        XCTAssertEqual(original.map(\.id), [first, second, third])
        XCTAssertEqual(reordered.map(\.id), [third, first, second])
        XCTAssertEqual(reordered.map(\.item), ["A", "A", "B"])
        XCTAssertEqual(QueueSelection.offsets(ids: reordered.map(\.id), selection: [first, second]), IndexSet([1, 2]))
    }

    func testQueueSelectionSkipsUnavailableTracksAndWrapsOnlyWhenRequested() {
        let available = Set([1, 4])
        XCTAssertEqual(QueueSelection.nextIndex(after: 1, count: 5, isAvailable: available.contains), 4)
        XCTAssertNil(QueueSelection.nextIndex(after: 4, count: 5, isAvailable: available.contains))
        XCTAssertEqual(QueueSelection.previousIndex(before: 4, count: 5, wraps: false, isAvailable: available.contains), 1)
        XCTAssertEqual(QueueSelection.previousIndex(before: 1, count: 5, wraps: true, isAvailable: available.contains), 4)
        XCTAssertEqual(QueueSelection.previousIndex(before: 1, count: 5, wraps: false, isAvailable: available.contains), 1)
    }

    func testHardwareVolumeStepsAndBounds() {
        XCTAssertEqual(OutputPolicy.hardwareVolumeStep(), 0.0625)
        XCTAssertEqual(OutputPolicy.hardwareVolumeStep(fine: true), 0.015625)
        XCTAssertEqual(OutputPolicy.boundedHardwareVolume(0.5 + OutputPolicy.hardwareVolumeStep()), 0.5625)
        XCTAssertEqual(OutputPolicy.boundedHardwareVolume(0.99 + OutputPolicy.hardwareVolumeStep()), 1)
        XCTAssertEqual(OutputPolicy.boundedHardwareVolume(0.01 - OutputPolicy.hardwareVolumeStep()), 0)
    }

    func testOutputRatePolicyPrefersExactThenHighestMultipleThenHighestRate() {
        let rates: [ClosedRange<Double>] = [44_100...44_100, 48_000...48_000, 96_000...96_000, 176_400...176_400, 192_000...192_000]
        XCTAssertEqual(OutputPolicy.sampleRate(for: 44_100, supported: rates), 44_100)
        XCTAssertEqual(OutputPolicy.sampleRate(for: 88_200, supported: rates), 176_400)
        XCTAssertEqual(OutputPolicy.sampleRate(for: 24_000, supported: [90_000...100_000, 110_000...115_000]), 96_000)
        XCTAssertEqual(OutputPolicy.sampleRate(for: 96_000, supported: [90_000...100_000, 192_000...192_000]), 96_000)
        XCTAssertEqual(OutputPolicy.sampleRate(for: 32_000, supported: [44_100...44_100, 48_000...48_000]), 48_000)
        XCTAssertNil(OutputPolicy.sampleRate(for: 44_100, supported: []))
    }

    private typealias RouteDevice = OutputPolicy.RouteDevice
    private let speakers = RouteDevice(uid: "speakers", id: 5, kind: .builtInSpeakers)
    private let headphones = RouteDevice(uid: "headphones", id: 8, kind: .builtInHeadphones)

    func testAutomaticRoutingReplaysJackChangesAndIgnoresDefaultFlips() {
        var router = OutputPolicy.Router(manualUID: nil)
        for (index, plugged) in [true, false, true, false, true].enumerated() {
            let hardware: OutputPolicy.RouteEvent = .snapshot([speakers, headphones], jacks: ["headphones": plugged])
            XCTAssertTrue(router.receive(hardware).isEmpty)
            XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: plugged ? headphones : speakers, jackConnected: false),
                                                           dropOutput: index > 0 && !plugged)])
            // A default flip supplies no router input; unchanged hardware snapshots still do nothing.
            XCTAssertTrue(router.receive(hardware).isEmpty)
            XCTAssertTrue(router.receive(.evaluate).isEmpty)
        }
    }

    func testManualRouteFallsBackAndReturnsByUID() {
        let dac = RouteDevice(uid: "DAC", id: 12, kind: .external)
        let replugged = RouteDevice(uid: dac.uid, id: 18, kind: .external)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, dac], jacks: [:]))
        _ = router.receive(.pick(dac.uid))
        XCTAssertEqual(router.target?.device, dac)
        _ = router.receive(.snapshot([speakers], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: speakers, jackConnected: false), dropOutput: true)])
        XCTAssertEqual(router.manualUID, dac.uid)
        _ = router.receive(.snapshot([speakers, replugged], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: replugged, jackConnected: false), dropOutput: false)])
    }

    func testAirPodsTakeOverFromBuiltInJack() {
        var router = OutputPolicy.Router(manualUID: nil)
        let airPods = RouteDevice(uid: "AirPods", id: 12, kind: .external)
        _ = router.receive(.snapshot([speakers, headphones], jacks: ["headphones": false]))
        _ = router.receive(.evaluate)
        _ = router.receive(.snapshot([speakers, headphones], jacks: ["headphones": true]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, headphones)
        _ = router.receive(.snapshot([speakers, headphones, airPods], jacks: ["headphones": true]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: airPods, jackConnected: false), dropOutput: false)])
    }

    func testConnectedJackBeatsExternalPresentAtLaunch() {
        let monitor = RouteDevice(uid: "monitor", id: 50, kind: .external)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, headphones, monitor], jacks: ["headphones": true]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: headphones, jackConnected: false), dropOutput: false)])
    }

    func testJackInsertionBeatsAnEarlierExternalConnectionUntilUnplugged() {
        let dac = RouteDevice(uid: "DAC", id: 50, kind: .external)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, headphones], jacks: ["headphones": false]))
        _ = router.receive(.evaluate)
        _ = router.receive(.snapshot([speakers, headphones, dac], jacks: ["headphones": false]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, dac)
        _ = router.receive(.snapshot([speakers, headphones, dac], jacks: ["headphones": true]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: headphones, jackConnected: false), dropOutput: false)])
        _ = router.receive(.snapshot([speakers, headphones, dac], jacks: ["headphones": false]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: dac, jackConnected: false), dropOutput: true)])
    }

    func testAirPlayRequiresManualPickEvenAfterConnecting() {
        let airPlay = RouteDevice(uid: "AirPlay", id: 50, kind: .airPlay)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([airPlay, speakers], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, speakers)
        _ = router.receive(.snapshot([speakers], jacks: [:]))
        _ = router.receive(.snapshot([airPlay, speakers], jacks: [:]))
        XCTAssertTrue(router.receive(.evaluate).isEmpty)
        _ = router.receive(.pick(airPlay.uid))
        XCTAssertEqual(router.target?.device, airPlay)
    }

    func testNewPhysicalOutputsBeatLaunchDevicesAndVirtualRequiresManualPick() {
        let launch = RouteDevice(uid: "launch DAC", id: 50, kind: .external)
        let older = RouteDevice(uid: "older DAC", id: 25, kind: .external)
        let next = RouteDevice(uid: "new DAC", id: 10, kind: .external)
        let virtual = RouteDevice(uid: "loopback", id: 95, kind: .manualOnly)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, launch, older, virtual], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, launch)
        _ = router.receive(.snapshot([speakers, launch, older, virtual, next], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, next)
        _ = router.receive(.pick(virtual.uid))
        XCTAssertEqual(router.target?.device, virtual)
    }

    func testOutputBurstCoalescesToLatestRouteAndPreservesRemoval() {
        var router = OutputPolicy.Router(manualUID: nil)
        let first = RouteDevice(uid: "first", id: 20, kind: .external)
        let last = RouteDevice(uid: "last", id: 15, kind: .external)
        _ = router.receive(.snapshot([first], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertTrue(router.receive(.snapshot([speakers], jacks: [:])).isEmpty)
        XCTAssertTrue(router.receive(.snapshot([speakers, first], jacks: [:])).isEmpty)
        XCTAssertTrue(router.receive(.snapshot([speakers, first, last], jacks: [:])).isEmpty)
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: last, jackConnected: false), dropOutput: true)])
        XCTAssertTrue(router.receive(.evaluate).isEmpty)
    }

    func testDisplayIsPickerOnlyAtLaunchAndAfterHeadphoneRemoval() {
        let display = RouteDevice(uid: "27G15", id: 85, kind: .display)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([display, speakers], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, speakers)
        _ = router.receive(.snapshot([display, speakers, headphones], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: headphones, jackConnected: false), dropOutput: false)])
        _ = router.receive(.snapshot([display, speakers], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: speakers, jackConnected: false), dropOutput: true)])
        _ = router.receive(.pick(display.uid))
        XCTAssertEqual(router.target?.device, display)
    }

    func testHeadphonePresenceWithoutJackPropertyWinsOverAnEarlierExternal() {
        let dac = RouteDevice(uid: "DAC", id: 29, kind: .external)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers], jacks: [:]))
        _ = router.receive(.snapshot([speakers, dac], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, dac)
        _ = router.receive(.snapshot([speakers, dac, headphones], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: headphones, jackConnected: false), dropOutput: false)])
    }

    func testTopologyGenerationInvalidatesPendingWorkEvenWhenSelectedRouteDoesNotChange() {
        let display = RouteDevice(uid: "display", id: 85, kind: .display)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers], jacks: [:], deviceIDs: [speakers.id, 90]))
        _ = router.receive(.evaluate)
        let captured = router.topologyGeneration
        _ = router.receive(.snapshot([speakers], jacks: [:], deviceIDs: [speakers.id, 90]))
        XCTAssertEqual(router.topologyGeneration, captured)
        _ = router.receive(.snapshot([speakers], jacks: [:], deviceIDs: [speakers.id, 91]))
        XCTAssertNotEqual(router.topologyGeneration, captured)
        let afterReplacement = router.topologyGeneration
        _ = router.receive(.snapshot([speakers, display], jacks: [:]))
        XCTAssertNotEqual(router.topologyGeneration, afterReplacement)
        XCTAssertTrue(router.receive(.evaluate).isEmpty)
        XCTAssertEqual(router.target?.device, speakers)
    }

    func testFailedManualRouteFallsThroughAutomaticCandidatesUntilTopologyChanges() {
        let manual = RouteDevice(uid: "manual", id: 21, kind: .display)
        let dac = RouteDevice(uid: "DAC", id: 22, kind: .external)
        let devices = [speakers, manual, dac]
        var router = OutputPolicy.Router(manualUID: manual.uid)
        _ = router.receive(.snapshot(devices, jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, manual)
        let generation = router.topologyGeneration
        _ = router.receive(.startFailed(uid: manual.uid, generation: generation))
        XCTAssertEqual(router.target?.device, dac)
        _ = router.receive(.snapshot(devices.reversed(), jacks: [:]))
        XCTAssertTrue(router.receive(.evaluate).isEmpty)
        _ = router.receive(.startFailed(uid: dac.uid, generation: generation))
        XCTAssertEqual(router.target?.device, speakers)
        XCTAssertEqual(router.receive(.startFailed(uid: speakers.uid, generation: generation)),
                       [.bind(nil, dropOutput: false)])
        XCTAssertEqual(router.manualUID, manual.uid)
        _ = router.receive(.snapshot(devices, jacks: [:], deviceIDs: Set(devices.map(\.id) + [100])))
        _ = router.receive(.startFailed(uid: manual.uid, generation: generation))
        XCTAssertEqual(router.target?.device, manual)
    }

    func testExplicitPickerRetriesFailedUIDWithoutTopologyChange() {
        let dac = RouteDevice(uid: "DAC", id: 90, kind: .external)
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, dac], jacks: [:]))
        _ = router.receive(.evaluate)
        let generation = router.topologyGeneration
        _ = router.receive(.startFailed(uid: dac.uid, generation: generation))
        XCTAssertEqual(router.target?.device, speakers)
        XCTAssertEqual(router.receive(.pick(dac.uid)), [.bind(.init(device: dac, jackConnected: false), dropOutput: false)])
        XCTAssertEqual(router.reason, "manual selection")
        XCTAssertTrue(router.receive(.evaluate).isEmpty)
        XCTAssertEqual(router.topologyGeneration, generation)
        _ = router.receive(.startFailed(uid: dac.uid, generation: generation))
        XCTAssertEqual(router.target?.device, speakers)
        XCTAssertEqual(router.manualUID, dac.uid)
        XCTAssertEqual(router.preferredProbe?.device, dac)
        XCTAssertFalse(router.receive(.pick(dac.uid)).isEmpty)
        XCTAssertEqual(router.target?.device, dac)
    }

    func testPreferredProbeKeepsFallbackUntilSuccessAndRejectsStaleGeneration() throws {
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, headphones], jacks: [:]))
        _ = router.receive(.evaluate)
        _ = router.receive(.startFailed(uid: headphones.uid, generation: router.topologyGeneration))
        let probe = try XCTUnwrap(router.preferredProbe)
        XCTAssertEqual(probe.device, headphones)
        var schedule = OutputPolicy.ProbeSchedule()
        XCTAssertEqual((0..<4).map { _ in schedule.nextDelay(for: probe) }, [2, 5, 10, 10])
        XCTAssertEqual(router.target?.device, speakers)
        XCTAssertEqual(router.receive(.probeSucceeded(probe)),
                       [.bind(.init(device: headphones, jackConnected: false), dropOutput: false)])
        _ = router.receive(.snapshot([speakers, headphones], jacks: [:], deviceIDs: [speakers.id, headphones.id, 99]))
        _ = router.receive(.startFailed(uid: headphones.uid, generation: router.topologyGeneration))
        let fresh = try XCTUnwrap(router.preferredProbe)
        XCTAssertTrue(router.receive(.probeSucceeded(probe)).isEmpty)
        XCTAssertEqual(router.target?.device, speakers)
        XCTAssertEqual(schedule.nextDelay(for: fresh), 2)
        schedule.cancel()
        XCTAssertNil(schedule.target)
        XCTAssertEqual(schedule.nextDelay(for: fresh), 2)
    }

    func testBuiltInSpeakersAreSharedAndReleaseHogBeforeBindingOnUnplug() {
        XCTAssertFalse(speakers.allowsHog(enabled: true))
        XCTAssertFalse(headphones.allowsHog(enabled: true))
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers, headphones], jacks: [:]))
        _ = router.receive(.evaluate)
        _ = router.receive(.snapshot([speakers], jacks: [:]))
        guard case let .bind(target, dropOutput) = router.receive(.evaluate).first else {
            return XCTFail("Expected a binding after unplug")
        }
        XCTAssertTrue(dropOutput)
        XCTAssertEqual(target?.device, speakers)
        var steps: [String] = []
        XCTAssertTrue(OutputPolicy.replaceBinding(releaseHog: { steps.append("release"); return true },
                                                   bind: { steps.append("bind speakers") }))
        XCTAssertEqual(steps, ["release", "bind speakers"])
        XCTAssertFalse(OutputPolicy.replaceBinding(releaseHog: { false }, bind: { XCTFail("Hog still held") }))
    }

    func testHogIsLimitedToWiredExternalTransports() {
        for transport: OutputPolicy.Transport in [.usb, .thunderbolt, .fireWire] {
            let device = RouteDevice(uid: "wired", id: 20, kind: .external, transport: transport)
            XCTAssertTrue(device.allowsHog(enabled: true))
            XCTAssertFalse(device.allowsHog(enabled: false))
        }
        let wireless = RouteDevice(uid: "AirPods", id: 21, kind: .external, transport: .bluetooth)
        let display = RouteDevice(uid: "display", id: 22, kind: .display, transport: .usb)
        XCTAssertFalse(wireless.allowsHog(enabled: true))
        XCTAssertFalse(display.allowsHog(enabled: true))

        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot([speakers], jacks: [:]))
        _ = router.receive(.snapshot([speakers, wireless], jacks: [:]))
        _ = router.receive(.evaluate)
        XCTAssertEqual(router.target?.device, wireless)
    }

    func testUSBUnplugGatesBindingAndUsesTheFallbackTransportPolicy() {
        let dac = RouteDevice(uid: "DAC", id: 20, kind: .external, transport: .usb)
        let fireWire = RouteDevice(uid: "FireWire", id: 21, kind: .external, transport: .fireWire)
        for (fallback, expectsHog) in [(headphones, false), (fireWire, true)] {
            var router = OutputPolicy.Router(manualUID: nil)
            _ = router.receive(.snapshot([speakers, fallback], jacks: [:]))
            _ = router.receive(.snapshot([speakers, fallback, dac], jacks: [:]))
            _ = router.receive(.evaluate)
            XCTAssertEqual(router.target?.device, dac)
            XCTAssertTrue(dac.allowsHog(enabled: true))
            _ = router.receive(.snapshot([speakers, fallback], jacks: [:]))
            guard case let .bind(target, dropOutput) = router.receive(.evaluate).first else {
                return XCTFail("Expected a binding after DAC removal")
            }
            XCTAssertTrue(dropOutput)
            XCTAssertEqual(target?.device, fallback)
            for priorStillReachable in [true, false] {
                var steps: [String] = []
                XCTAssertTrue(OutputPolicy.replaceBinding(releaseHog: {
                    steps.append(priorStillReachable ? "release" : "skip missing device")
                    return true
                }, bind: {
                    steps.append("bind")
                    XCTAssertEqual(target?.device.allowsHog(enabled: true), expectsHog)
                }))
                XCTAssertEqual(steps, [priorStillReachable ? "release" : "skip missing device", "bind"])
            }
        }
    }

    func testMuteTransitionRestoresTargetOnceAndReconcilesOnlyAfterStart() {
        typealias Output = OutputPolicy.MuteState.Output
        let speakerOutput = Output(uid: speakers.uid, id: speakers.id)
        let headphoneOutput = Output(uid: headphones.uid, id: headphones.id)
        let dac = Output(uid: "DAC", id: 42)
        let outputs: Set<Output> = [speakerOutput, headphoneOutput, dac]
        var state = OutputPolicy.MuteState()
        XCTAssertEqual(state.reconcile(outputs, hoggedUID: dac.uid).mute, [speakerOutput, headphoneOutput])
        state.beginSwitch()
        var restores = 0
        for _ in 0..<5 {
            XCTAssertTrue(state.prepareTarget(speakerOutput) { restores += 1; return true })
            let pending = state.reconcile(outputs, hoggedUID: nil)
            XCTAssertTrue(pending.mute.isEmpty)
            XCTAssertTrue(pending.restore.isEmpty)
        }
        XCTAssertEqual(restores, 1)
        state.finishTransition()
        let shared = state.reconcile(outputs, hoggedUID: nil)
        XCTAssertTrue(shared.mute.isEmpty)
        XCTAssertEqual(shared.restore, [headphoneOutput])
        let idle = state.reconcile(outputs, hoggedUID: nil)
        XCTAssertTrue(idle.mute.isEmpty)
        XCTAssertTrue(idle.restore.isEmpty)
    }

    func testMuteDiffTouchesOnlyChangedOutputsAndNewDevices() {
        typealias Output = OutputPolicy.MuteState.Output
        let speakers = Output(uid: "speakers", id: 71)
        let headphones = Output(uid: "headphones", id: 128)
        let display = Output(uid: "display", id: 85)
        let repluggedDisplay = Output(uid: display.uid, id: 99)
        var state = OutputPolicy.MuteState()
        _ = state.reconcile([speakers, headphones], hoggedUID: nil)
        var changes = state.reconcile([speakers, headphones], hoggedUID: headphones.uid)
        XCTAssertEqual(changes.mute, [speakers])
        XCTAssertTrue(changes.restore.isEmpty)
        changes = state.reconcile([speakers, headphones], hoggedUID: headphones.uid)
        XCTAssertTrue(changes.mute.isEmpty)
        XCTAssertTrue(changes.restore.isEmpty)
        changes = state.reconcile([speakers, headphones, display], hoggedUID: headphones.uid)
        XCTAssertEqual(changes.mute, [display])
        XCTAssertTrue(changes.restore.isEmpty)
        changes = state.reconcile([speakers, headphones, repluggedDisplay], hoggedUID: headphones.uid)
        XCTAssertEqual(changes.mute, [repluggedDisplay])
        XCTAssertTrue(changes.restore.isEmpty)
        changes = state.reconcile([speakers, headphones, repluggedDisplay], hoggedUID: speakers.uid)
        XCTAssertEqual(changes.mute, [headphones])
        XCTAssertEqual(changes.restore, [speakers])
        changes = state.reconcile([speakers, headphones, repluggedDisplay], hoggedUID: nil)
        XCTAssertTrue(changes.mute.isEmpty)
        XCTAssertEqual(changes.restore, [headphones, repluggedDisplay])
    }

    func testStartFailureBackoffAllowsFourRetriesThenStops() {
        XCTAssertEqual((0...4).map { OutputPolicy.startRetryDelay(afterAttempt: $0) }, [100, 250, 500, 1_000, nil])
        XCTAssertNil(OutputPolicy.startRetryDelay(afterAttempt: -1))
    }

    func testOutputMuteJournalRecoversOutstandingControlsEvenFromLegacyCleanExit() throws {
        let legacy = Data(#"{"cleanExit":true,"controls":[{"uid":"speakers","element":0}]}"#.utf8)
        var ledger = try JSONDecoder().decode(OutputMuteLedger.self, from: legacy)
        let speakerMute = OutputMuteLedger.Control(uid: "speakers", element: 0)
        let unplugged = OutputMuteLedger.Control(uid: "USB", scope: 42, element: 1, priorValue: 2)
        XCTAssertEqual(ledger.controls(for: "speakers"), [speakerMute])
        ledger.record(unplugged)
        ledger.record(unplugged)
        ledger.remove(speakerMute)
        let data = try JSONEncoder().encode(ledger)
        let recovered = try JSONDecoder().decode(OutputMuteLedger.self, from: data)
        XCTAssertEqual(recovered.controls, [unplugged])
        XCTAssertEqual(recovered.controls(for: "USB"), [unplugged])
    }

    func testAutomaticFallbackMuteIsRestoredAndVerifiedBeforeResume() throws {
        let loopback = RouteDevice(uid: "loopback", id: 42, kind: .manualOnly)
        let dac = RouteDevice(uid: "DAC", id: 20, kind: .external, transport: .usb)
        let outputs = [speakers, dac, loopback]
        var router = OutputPolicy.Router(manualUID: nil)
        _ = router.receive(.snapshot(outputs, jacks: [:]))
        _ = router.receive(.evaluate)
        let activeUID = try XCTUnwrap(router.target?.device.uid)
        XCTAssertEqual(activeUID, dac.uid)
        var muteState = OutputPolicy.MuteState()
        let identities = Set(outputs.map { OutputPolicy.MuteState.Output(uid: $0.uid, id: $0.id) })
        let mutedUIDs = Set(muteState.reconcile(identities, hoggedUID: activeUID).mute.map(\.uid))
        XCTAssertEqual(mutedUIDs, [speakers.uid, loopback.uid])
        var ledger = OutputMuteLedger()
        var hardwareMutes: [String: UInt32] = [:]
        for uid in mutedUIDs {
            ledger.record(.init(uid: uid, element: 0))
            hardwareMutes[uid] = 1
        }

        _ = router.receive(.snapshot([speakers, loopback], jacks: [:]))
        XCTAssertEqual(router.receive(.evaluate), [.bind(.init(device: speakers, jackConnected: false), dropOutput: true)])
        let targetUID = try XCTUnwrap(router.target?.device.uid)
        XCTAssertEqual(hardwareMutes[targetUID], 1)
        let ignoredWrite = ledger.restore(uid: targetUID, read: { hardwareMutes[$0.uid] }, write: { _, _ in true })
        XCTAssertTrue(ignoredWrite.isEmpty)
        XCTAssertFalse(ledger.controls(for: targetUID).isEmpty)
        let restored = ledger.restore(uid: targetUID, read: { hardwareMutes[$0.uid] }, write: { control, observed in
            XCTAssertEqual(observed, 1)
            hardwareMutes[control.uid] = control.priorValue
            return true
        })
        XCTAssertEqual(restored.map(\.uid), [speakers.uid])
        XCTAssertTrue(ledger.controls(for: targetUID).isEmpty)
        XCTAssertEqual(hardwareMutes[targetUID], 0)
        XCTAssertEqual(hardwareMutes[loopback.uid], 1)
    }

    func testUnityRenderingIsBitExactFor16And24BitPCMWithFlatOrBypassedEQ() throws {
        let frames = 512
        let suite = "RenderBitExact.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let eq = EQEngine(defaults: defaults)
        let source = PCMPlanes(channels: 2, frames: frames)
        let destination = PCMPlanes(channels: 2, frames: frames)
        for depth in [16, 24] {
            let scale = 1 << (depth - 1)
            for channel in 0..<2 {
                for frame in 0..<frames {
                    let sample = (frame * (2 * channel + 71) + channel) % (2 * scale) - scale
                    source.pointers[channel][frame] = Float(sample) / Float(scale)
                }
                source.pointers[channel][1] = -0.0
                source.pointers[channel][2] = Float(scale - 1) / Float(scale)
            }
            for bypass in [false, true] {
                eq.setBypass(bypass)
                if bypass { eq.updateBand(index: 1, gainDB: 3) }
                else { eq.updateBand(index: 1, gainDB: 0) }
                let transport = PCMTransport(capacity: frames, channels: 2)
                let command = try XCTUnwrap(transport.seek.load())
                transport.beginSeek(generation: command.generation)
                XCTAssertEqual(transport.ring.write(source.pointers, count: frames), frames)
                transport.markReady(generation: command.generation)
                let pulled = transport.pull(destination.pointers, frames: frames)
                XCTAssertEqual(pulled, frames)
                eq.beginRender(resetHistory: true)
                for channel in 0..<2 {
                    eq.process(channel: channel, buffer: destination.pointers[channel], frames: pulled)
                    let mismatch = (0..<frames).first {
                        source.pointers[channel][$0].bitPattern != destination.pointers[channel][$0].bitPattern
                    }
                    XCTAssertNil(mismatch, "\(depth)-bit channel \(channel), EQ bypassed: \(bypass)")
                }
                let ramp = DeclickRamp()
                let rampFrames = 480
                ramp.request(up: false, frames: rampFrames)
                ramp.process(destination.pointers, channels: 2, frames: frames)
                XCTAssertTrue(ramp.isSilent)
                XCTAssertEqual(destination.pointers[0][frames - 1], 0)
                for channel in 0..<2 {
                    destination.pointers[channel].update(from: source.pointers[channel], count: frames)
                }
                ramp.request(up: true, frames: rampFrames)
                ramp.process(destination.pointers, channels: 2, frames: frames)
                for channel in 0..<2 {
                    for frame in rampFrames..<frames {
                        XCTAssertEqual(destination.pointers[channel][frame].bitPattern, source.pointers[channel][frame].bitPattern)
                    }
                    destination.pointers[channel].update(from: source.pointers[channel], count: frames)
                }
                ramp.process(destination.pointers, channels: 2, frames: frames)
                for channel in 0..<2 {
                    XCTAssertTrue((0..<frames).allSatisfy {
                        destination.pointers[channel][$0].bitPattern == source.pointers[channel][$0].bitPattern
                    })
                }
            }
        }
    }

    func testDownwardDeclickRequestDiscardsStaleCompletion() {
        let ramp = DeclickRamp()
        let buffer = PCMPlanes(channels: 1, frames: 16)
        buffer.pointers[0].update(repeating: 1, count: 16)
        ramp.request(up: false, frames: 16)
        ramp.process(buffer.pointers, channels: 1, frames: 16)
        XCTAssertTrue(ramp.isSilent)

        ramp.request(up: false, frames: 16)
        XCTAssertFalse(ramp.isSilent)
    }

    private func flacMetadata(values: [String] = ["albumartistsort=サンプル", "compilation=1"]) -> Data {
        let packed = (UInt64(48_000) << 44) | (UInt64(1) << 41) | (UInt64(23) << 36) | UInt64(96_000)
        let stream = [UInt8](repeating: 0, count: 10) +
            (0..<8).reversed().map { UInt8(truncatingIfNeeded: packed >> ($0 * 8)) } +
            [UInt8](repeating: 0, count: 16)
        var comments: [UInt8] = [0, 0, 0, 0, UInt8(values.count), 0, 0, 0]
        for value in values {
            comments += [UInt8(value.utf8.count), 0, 0, 0] + Array(value.utf8)
        }
        let size = comments.count
        let header: [UInt8] = [0x84, UInt8(truncatingIfNeeded: size >> 16), UInt8(truncatingIfNeeded: size >> 8),
                               UInt8(truncatingIfNeeded: size)]
        return Data(Array("fLaC".utf8) + [0, 0, 0, 34] + stream + header + comments)
    }
}

private final class PCMTestState: Sendable {
    let stop = Atomic<Bool>(false)
    let polls = Atomic<Int>(0)
    let stalled = Atomic<Bool>(false)
}

private final class PCMPlanes: @unchecked Sendable {
    let pointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let storage: UnsafeMutablePointer<Float>
    private let sampleCount: Int
    private let channels: Int

    init(channels: Int, frames: Int) {
        self.channels = channels
        sampleCount = channels * frames
        storage = .allocate(capacity: sampleCount)
        storage.initialize(repeating: 0, count: sampleCount)
        pointers = .allocate(capacity: channels)
        for channel in 0..<channels { (pointers + channel).initialize(to: storage + channel * frames) }
    }

    deinit {
        pointers.deinitialize(count: channels)
        pointers.deallocate()
        storage.deinitialize(count: sampleCount)
        storage.deallocate()
    }
}
