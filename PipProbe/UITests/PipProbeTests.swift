import XCTest

final class PipProbeTests: XCTestCase {
    let out = "/tmp/probe"
    var dir = ""
    let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    func shot(_ name: String) { try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir + "/" + name + ".png")) }
    func note(_ text: String) {
        guard let h = FileHandle(forWritingAtPath: dir + "/log.txt") else { return }
        h.seekToEndOfFile(); h.write(Data(("----- TEST: " + text + "\n").utf8)); try? h.close()
    }
    func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
    func home() { note("home"); XCUIDevice.shared.press(.home) }

    func open(_ engine: String, _ test: String, next: Bool = false, variant: String = "") -> XCUIApplication {
        let set = (try? String(contentsOfFile: out + "/set", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "x"
        dir = "\(out)/\(set)-\(engine)-\(test)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let app = XCUIApplication(), ext = engine == "mpv" ? "mkv" : "mp4"
        app.launchEnvironment = ["PROBE_DIR": dir, "PROBE_VIDEO": "\(out)/probe.\(ext)", "PROBE_ENGINE": engine, "PROBE_VARIANT": variant]
        if next { app.launchEnvironment["PROBE_NEXT"] = "\(out)/second.\(ext)" }
        app.launch()
        wait(20); shot("1-playing")
        return app
    }
    /// Shows the small window's buttons, then taps in it: dx from the left (or, below zero, the right) edge, dy from the top.
    func tapWindow(_ dx: Double, _ dy: Double, _ name: String) {
        let w = board.windows["PIP-SBInteractionPassThroughView"].frame
        note("window \(w), \(name)")
        let zero = board.coordinate(withNormalizedOffset: .init(dx: 0, dy: 0))
        zero.withOffset(.init(dx: w.midX, dy: w.midY)).tap()
        wait(0.8); shot("buttons")
        for id in ["com.apple.springboard", "com.apple.pegasus", "com.apple.PIPUIService"] {
            let a = XCUIApplication(bundleIdentifier: id)
            if a.state == .runningForeground { try? a.debugDescription.write(toFile: dir + "/" + id + ".txt", atomically: true, encoding: .utf8) }
        }
        zero.withOffset(.init(dx: w.midX, dy: w.midY)).tap(); wait(0.6)   // hidden by now, or hides them
        zero.withOffset(.init(dx: w.midX, dy: w.midY)).tap(); wait(0.5)
        zero.withOffset(.init(dx: dx < 0 ? w.maxX + dx : w.minX + dx, dy: w.minY + dy)).tap()
    }

    func swipe(_ engine: String) {
        let app = open(engine, "swipe")
        home(); wait(4); shot("2-home"); wait(5); shot("3-home-later")
        note("reopen"); app.activate(); wait(3); shot("4-reopened"); wait(3); shot("5-reopened-later")
        home(); wait(5); shot("6-home-again")
        app.terminate()
    }
    func close(_ engine: String) {
        let app = open(engine, "close")
        home(); wait(5); tapWindow(24, 24, "tap X"); wait(3); shot("2-closed"); wait(3)
        note("reopen"); app.activate(); wait(4); shot("3-reopened")
        app.terminate()
    }
    func expand(_ engine: String) {
        let app = open(engine, "expand")
        home(); wait(5); tapWindow(-24, 24, "tap back to app"); wait(5); shot("2-back")
        app.terminate()
    }
    func next(_ engine: String) {
        let app = open(engine, "next", next: true)
        home(); wait(4); shot("2-home"); wait(12); shot("3-next"); wait(4); shot("4-next-later")
        note("reopen"); app.activate(); wait(4); shot("5-reopened"); wait(2); shot("6-reopened-later")
        app.terminate()
    }
    /// The window's own pause and skip buttons, then back into the app.
    func buttons(_ engine: String) {
        let app = open(engine, "pause")
        home(); wait(5); tapWindow(167, 94, "tap pause"); wait(4); shot("2-paused")
        tapWindow(258, 94, "tap skip forward"); wait(4); shot("3-skipped")
        note("reopen"); app.activate(); wait(4); shot("4-reopened"); app.terminate()
    }
    func testButtonsMPV() { buttons("mpv") }
    func testButtonsApple() { buttons("apple") }
    /// mpv can't hand over a still: does the window start all the same?
    func testNoStillMPV() {
        let app = open("mpv", "nostill", variant: "nostill")
        home(); wait(1); shot("2-home-soon"); wait(5); shot("3-home-later"); app.terminate()
    }
    func testSwipeMPV() { swipe("mpv") }
    func testSwipeApple() { swipe("apple") }
    func testCloseMPV() { close("mpv") }
    func testCloseApple() { close("apple") }
    func testExpandMPV() { expand("mpv") }
    func testExpandApple() { expand("apple") }
    func testNextMPV() { next("mpv") }
    func testNextApple() { next("apple") }
    func mini(_ v: String) {
        let app = open("mpv", v, variant: v)
        home(); wait(4); shot("2-home"); wait(4); shot("3-home-later"); app.terminate()
    }
    func testMiniRenderer() { mini("mini") }
    func testMiniLayer() { mini("minilayer") }
    func testMiniFile() { mini("minifile") }
    func testMiniDecoded() { mini("minidecoded") }
    /// Does the window start every time?
    func again(_ engine: String) {
        let app = open(engine, "again")
        for _ in 1...6 { home(); wait(5); note("reopen"); app.activate(); wait(6) }
        app.terminate()
    }
    func testAgainMPV() { again("mpv") }
    func testAgainApple() { again("apple") }
}
