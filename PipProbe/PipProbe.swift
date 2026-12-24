#if os(iOS)
import AVKit
import UIKit

/// Test branch only.
enum PipProbe {
    nonisolated(unsafe) static var frames = 0
    static let began = Date()
    static let on = ProcessInfo.processInfo.environment["PROBE_VIDEO"] != nil
    nonisolated(unsafe) static var inWindow = 0
    static let dir = ProcessInfo.processInfo.environment["PROBE_DIR"] ?? NSTemporaryDirectory()
    static let lock = NSLock()
    static func log(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let line = String(format: "%7.2f ", Date().timeIntervalSince(began)) + text + "\n"
        let path = dir + "/log.txt"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    }
    @MainActor static func start() {
        let env = ProcessInfo.processInfo.environment
        guard let video = env["PROBE_VIDEO"] else { return }
        log("supported \(AVPictureInPictureController.isPictureInPictureSupported()) \(UIDevice.current.systemVersion)")
        let engine: PlayerEngine = env["PROBE_ENGINE"] == "apple" ? .apple : .mpv
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in log("** " + name.rawValue) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            PlayerPresenter.shared.play(PlaybackRequest(url: URL(fileURLWithPath: video), title: "Probe"), engine: engine)
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { state() } }
    }
    @MainActor static func state() {
        let app = ["active", "inactive", "background"][UIApplication.shared.applicationState.rawValue]
        let top = PlayerPresenter.topViewController()
        let session = (top as? MPVPlayerViewController)?.session ?? (top as? ApplePlayerViewController)?.session
        let window = (top as? MPVPlayerViewController)?.pip?.isActive ?? (top as? ApplePlayerViewController)?.pip?.isPictureInPictureActive ?? false
        inWindow = app == "background" && window ? inWindow + 1 : 0
        if inWindow == 5, let next = ProcessInfo.processInfo.environment["PROBE_NEXT"], let session, session.request.title == "Probe" {
            log("NEXT EPISODE")
            session.onPlayNext?(PlaybackRequest(url: URL(fileURLWithPath: next), title: "Second"))
        }
        if let vc = top as? MPVPlayerViewController {
            log("\(app) mpv \(vc.session.request.title) pos \(String(format: "%.1f", vc.player.position)) paused \(vc.player.paused) pipActive \(vc.pip?.isActive ?? false) possible \(vc.pip?.controller?.isPictureInPicturePossible ?? false) rendering \(vc.player.isRenderingForPip) frames \(frames) layer \(vc.pip?.displayLayer.frame ?? .zero) status \(vc.pip?.displayLayer.sampleBufferRenderer.status.rawValue ?? -1) window \(vc.view.window != nil)")
        } else if let vc = top as? ApplePlayerViewController {
            log("\(app) apple \(vc.session.request.title) pos \(String(format: "%.1f", vc.player?.currentTime().seconds ?? -1)) rate \(vc.player?.rate ?? -1) pipActive \(vc.pip?.isPictureInPictureActive ?? false) possible \(vc.pip?.isPictureInPicturePossible ?? false)")
        } else { log("\(app) top \(top.map { "\(type(of: $0))" } ?? "none")") }
    }
}
#endif
