import XCTest

final class EQEditorUITests: XCTestCase {
    private let app = XCUIApplication()

    private struct Band: Equatable {
        let frequency: Double
        let gain: Double
        let q: Double
        let kind: String
        let enabled: Bool
    }

    private struct State: Equatable {
        let bypass: Bool
        let preamp: Double
        let bands: [Band]
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = ["-UITestOpenEQEditor", "-UITestEQFixture", "-UITestEQStandardText", "-AppleLanguages", "(en)"]
        #if os(macOS)
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        #endif
        app.launch()
        #if os(macOS)
        app.activate()
        #endif
        try waitForGraph()
    }

    func testT1BandThreeWithDragAndStepButtons() throws {
        let before = try snapshot().bands[2]
        XCTAssertNotEqual(before.frequency, 2500)
        XCTAssertNotEqual(before.gain, -3.4)
        XCTAssertNotEqual(before.q, 1.80)
        var actions = 0
        try drag(band: before, gainDelta: -1)
        actions += 1
        activate(app.buttons["eq.freq.plus"])
        actions += 1
        for _ in 0..<2 {
            activate(app.buttons["eq.q.plus"])
            actions += 1
        }
        let band = try snapshot().bands[2]
        XCTAssertEqual(band.frequency, 2500, accuracy: 1e-10)
        XCTAssertEqual(band.gain, -3.4)
        XCTAssertEqual(band.q, 1.80)
        XCTAssertEqual(actions, 4)
        print("T1_ACTION_COUNT=\(actions) (one graph drag, one frequency +, two Q +)")
    }

    func testT2RelativeDragDoesNotMoveAdjacentBand() throws {
        let before = try snapshot()
        XCTAssertEqual(log2(before.bands[4].frequency / before.bands[3].frequency), 1.0 / 3, accuracy: 1e-12)
        activate(app.buttons["eq.band.4"])
        try drag(band: before.bands[3], gainDelta: 2)
        let after = try snapshot()
        XCTAssertEqual(after.bands[3].gain, before.bands[3].gain + 2)
        XCTAssertEqual(after.bands[3].frequency, before.bands[3].frequency)
        XCTAssertEqual(after.bands[3].q, before.bands[3].q)
        XCTAssertEqual(after.bands[4], before.bands[4])
    }

    func testT3TypeExactValues() throws {
        activate(app.buttons["eq.band.3"])
        try type("2500.125", in: "eq.freq.value", submitWithReturn: true)
        try type("-3.37", in: "eq.gain.value")
        try type("0.707", in: "eq.q.value")
        let band = try snapshot().bands[2]
        XCTAssertEqual(band.frequency, 2500.125)
        XCTAssertEqual(band.gain, -3.37)
        XCTAssertEqual(band.q, 0.707)
    }

    func testT4UndoRedoRestoresExactState() throws {
        activate(app.buttons["eq.band.3"])
        try type("-3.37", in: "eq.gain.value")
        try type("0.707", in: "eq.q.value")
        let before = try snapshot()
        activate(app.buttons["eq.gain.plus"])
        let after = try snapshot()
        XCTAssertNotEqual(before, after)
        activate(app.buttons["eq.undo"])
        XCTAssertEqual(try snapshot(), before)
        activate(app.buttons["eq.redo"])
        XCTAssertEqual(try snapshot(), after)
    }

    func testT5BypassLeavesAllValuesUntouched() throws {
        let before = try snapshot()
        for expected in [!before.bypass, before.bypass] {
            activate(app.buttons["eq.ab"])
            let after = try snapshot()
            XCTAssertEqual(after.bands, before.bands)
            XCTAssertEqual(after.preamp, before.preamp)
            XCTAssertEqual(after.bypass, expected)
        }
        XCTAssertEqual(try snapshot(), before)
    }

    func testT6UneditedPresetPrecisionSurvivesCloseAndReopen() throws {
        activate(element("eq.presets"))
        let preset = element("UI Test Precision")
        XCTAssertTrue(preset.waitForExistence(timeout: 4))
        activate(preset)
        activate(element("Apply"))
        let loaded = try snapshot()
        for index in [0, 2] {
            XCTAssertEqual(loaded.bands[index].gain, -3.37)
            XCTAssertEqual(loaded.bands[index].q, 0.707)
        }
        activate(app.buttons["eq.band.4"])
        activate(app.buttons["eq.gain.plus"])
        let edited = try snapshot()
        XCTAssertNotEqual(edited.bands[3], loaded.bands[3])
        activate(app.buttons["eq.close"])
        activate(app.buttons["eq.test.open"])
        try waitForGraph()
        let reopened = try snapshot()
        XCTAssertEqual(reopened, edited)
        for index in [0, 2] {
            XCTAssertEqual(reopened.bands[index], loaded.bands[index])
            XCTAssertEqual(reopened.bands[index].gain, -3.37)
            XCTAssertEqual(reopened.bands[index].q, 0.707)
        }
    }

    private func waitForGraph() throws {
        XCTAssertTrue(element("eq.graph").waitForExistence(timeout: 12), app.debugDescription)
        _ = try snapshot()
    }

    private func snapshot() throws -> State {
        let value = try XCTUnwrap(element("eq.graph").value as? String)
        let rows = value.split(separator: ";")
        XCTAssertEqual(rows.count, 12, value)
        let bands = try rows.dropFirst(2).map { row in
            let fields = row.split(separator: "|")
            XCTAssertEqual(fields.count, 5, String(row))
            return try Band(frequency: XCTUnwrap(Double(fields[0])), gain: XCTUnwrap(Double(fields[1])),
                            q: XCTUnwrap(Double(fields[2])), kind: String(fields[3]),
                            enabled: XCTUnwrap(Bool(String(fields[4]))))
        }
        return try State(bypass: XCTUnwrap(Bool(String(rows[0]))), preamp: XCTUnwrap(Double(rows[1])), bands: bands)
    }

    private func drag(band: Band, gainDelta: Double) throws {
        let graph = element("eq.graph")
        let start = graph.coordinate(withNormalizedOffset: CGVector(dx: log10(band.frequency / 20) / 3,
                                                                    dy: (12 - band.gain) / 24))
        let end = start.withOffset(CGVector(dx: 0, dy: -graph.frame.height * gainDelta / 24))
        #if os(macOS)
        start.click(forDuration: 0.06, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        #else
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        #endif
    }

    private func type(_ value: String, in identifier: String, submitWithReturn: Bool = false) throws {
        activate(element(identifier))
        let field = app.textFields[identifier]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        activate(field)
        field.typeText(value)
        XCTAssertEqual(field.value as? String, value)
        if submitWithReturn {
            field.typeText("\n")
        } else {
            activate(app.buttons[String(identifier.dropLast("value".count)) + "done"])
        }
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func activate(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }
}
