import XCTest

final class PipProbeTests: XCTestCase {
    let out = ProcessInfo.processInfo.environment["PROBE_OUT"] ?? "/tmp/probe"
    func shot(_ name: String, _ dir: String) { try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir + "/" + name + ".png")) }
    func note(_ text: String, _ dir: String) {
        let path = dir + "/log.txt"
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        h.seekToEndOfFile(); h.write(Data(("----- TEST: " + text + "\n").utf8)); try? h.close()
    }
    func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

    func run(_ engine: String, _ video: String) {
        let dir = out + "/" + engine
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let app = XCUIApplication()
        app.launchEnvironment = ["PROBE_DIR": dir, "PROBE_VIDEO": out + "/" + video, "PROBE_ENGINE": engine]
        app.launch()
        wait(20); shot("1-playing", dir)
        note("home", dir); XCUIDevice.shared.press(.home)
        wait(4); shot("2-home", dir); wait(5); shot("3-home-later", dir)
        note("reopen", dir); app.activate()
        wait(3); shot("4-reopened", dir); wait(3); shot("5-reopened-later", dir)
        note("home again", dir); XCUIDevice.shared.press(.home)
        wait(5); shot("6-home-again", dir)
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        try? board.debugDescription.write(toFile: dir + "/springboard.txt", atomically: true, encoding: .utf8)
        for id in ["com.apple.springboard", "com.apple.pegasus", "com.apple.PIPUIService"] {
            let a = XCUIApplication(bundleIdentifier: id)
            if a.state != .notRunning { try? a.debugDescription.write(toFile: dir + "/" + id + ".txt", atomically: true, encoding: .utf8) }
        }
        // The window's own buttons show when it is tapped.
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").coordinate(withNormalizedOffset: .init(dx: 0, dy: 0))
        let size = XCUIScreen.main.screenshot().image.size
        func tap(_ x: Double, _ y: Double) { screen.withOffset(.init(dx: size.width * x, dy: size.height * y)).tap() }
        tap(0.74, 0.11); wait(0.7); shot("7-buttons", dir)
        try? board.debugDescription.write(toFile: dir + "/springboard-buttons.txt", atomically: true, encoding: .utf8)
        app.activate(); wait(2); app.terminate()
    }
    func testMPV() { run("mpv", "probe.mkv") }
    func testApple() { run("apple", "probe.mp4") }
}
