import XCTest

final class PanelTests: XCTestCase {
    private var app: XCUIApplication!
    private var launched = Date()

    /// Until the video has been playing for a second (see PanelTestHost).
    private func waitForPlaying() { Thread.sleep(until: launched.addingTimeInterval(16)) }

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        if name.contains("test1") { app.launchEnvironment["PLAY"] = "1" }
        app.launch()
        launched = Date()
        sleep(1)
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private var state: String { app.staticTexts["state"].label }

    /// The controls may have gone: a tap in an empty spot brings them back.
    private func press(_ names: [String]) {
        let button = app.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@", names, names)).firstMatch
        if !button.waitForExistence(timeout: 2) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.75)).tap() }
        if !button.waitForExistence(timeout: 3) { XCTFail("no \(names): " + app.buttons.allElementsBoundByIndex.map(\.label).joined(separator: "|")) }
        button.tap()
    }

    private func openSubtitles() {
        press(["Audio and Subtitles", "captions.bubble", "Closed Captioning", "Closed Captions", "Captions"])
        XCTAssertTrue(app.buttons["Off"].firstMatch.waitForExistence(timeout: 3), "the list didn't open")
    }

    /// Slow drags over the list, like a finger.
    private func drag(at x: CGFloat, until name: String, tries: Int = 14) -> Bool {
        let wanted = app.buttons[name].firstMatch
        for _ in 0..<tries {
            if wanted.exists, wanted.isHittable { return true }
            let size = app.frame.size
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: size.height * 0.80))
            let to = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: size.height * 0.35))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return wanted.exists && wanted.isHittable
    }

    func test1StaysOpen() {
        openSubtitles()
        shot("1 open")
        sleep(7)
        shot("1 after 7 seconds")
        XCTAssertTrue(app.buttons["Off"].firstMatch.exists, "the list closed by itself")
    }

    func test2LastLanguage() {
        openSubtitles()
        waitForPlaying()
        let x = app.buttons["Off"].firstMatch.frame.midX
        let found = drag(at: x, until: "Zulu sub")
        shot("2 scrolled")
        XCTAssertTrue(found, "couldn't scroll to the last language")
        sleep(2)
        XCTAssertTrue(app.buttons["Zulu sub"].firstMatch.isHittable, "it jumped back")
        app.buttons["Zulu sub"].firstMatch.tap()
        sleep(1)
        XCTAssertTrue(state.hasPrefix("sub=Zulu sub"), state)
    }

    func test3Off() {
        XCTAssertTrue(state.hasPrefix("sub=English sub"), state)
        openSubtitles()
        waitForPlaying()
        XCTAssertTrue(app.buttons["Off"].firstMatch.exists, "the list closed by itself")
        app.buttons["Off"].firstMatch.tap()
        sleep(1)
        shot("3 off")
        XCTAssertTrue(state.hasPrefix("sub=none"), state)
    }

    func test4AudioAndSpeed() {
        openSubtitles()
        app.buttons["Spanish"].firstMatch.tap()
        sleep(1)
        XCTAssertTrue(state.contains("audio=Spanish"), state)
        press(["Speed", "gauge.with.dots.needle.67percent"])
        let x = app.buttons["Normal"].firstMatch.frame.midX
        shot("4 speed")
        XCTAssertTrue(drag(at: x, until: "2x", tries: 4), "2x is out of reach")
        app.buttons["2x"].firstMatch.tap()
        sleep(1)
        XCTAssertTrue(state.contains("speed=2.0"), state)
    }

    func test5Portrait() {
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        openSubtitles()
        waitForPlaying()
        shot("5 portrait")
        let x = app.buttons["Off"].firstMatch.frame.midX
        XCTAssertTrue(drag(at: x, until: "Zulu sub"), "couldn't scroll to the last language")
        shot("5 portrait scrolled")
    }

    func test6StreamCheckScrolls() {
        press(["Stream Check"])
        sleep(3)
        shot("6 stream check")
        let last = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Universal Engine'")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 3), "no facts")
        let x = last.frame.midX, size = app.frame.size
        for _ in 0..<4 where last.frame.maxY > size.height - 20 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: size.height * 0.8))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: size.height * 0.35)))
        }
        shot("6 stream check scrolled")
        XCTAssertLessThanOrEqual(last.frame.maxY, size.height - 12, "its last row is out of reach")
    }
}
