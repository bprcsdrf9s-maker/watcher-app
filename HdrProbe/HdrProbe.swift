#if os(iOS)
import AVFoundation
import UIKit

/// Test branch only: plays one file and writes down what reaches the screen and the speakers.
enum HdrProbe {
    static let env = ProcessInfo.processInfo.environment
    static let on = env["PROBE_VIDEO"] != nil
    static let hdr = env["PROBE_HDR"] == "1"
    static let began = Date()
    static let lock = NSLock()
    static func log(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        guard let path = env["PROBE_LOG"] else { return }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        h.seekToEndOfFile(); h.write(Data((String(format: "%6.2f ", Date().timeIntervalSince(began)) + text + "\n").utf8)); try? h.close()
    }
    @MainActor static func start() {
        guard let video = env["PROBE_VIDEO"] else { return }
        let url = URL(fileURLWithPath: video)
        let outcome = StreamProber.probe(url: url, headers: [:], timeout: 5)
        log("PROBED \(outcome)")
        if let f = outcome.file { log("badges \(f.badges(description: "", hardwareAV1: false)) plays \(f.playedAudio(languages: "en,eng").map { "\($0)" } ?? "-")") }
        log("headroom \(UIScreen.main.potentialEDRHeadroom)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            var request = PlaybackRequest(url: url, title: "Probe")
            request.probe = outcome.file
            log("engine \(request.automaticEngine)")
            PlayerPresenter.shared.play(request, engine: request.automaticEngine)
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated {
            let top = PlayerPresenter.topViewController()
            if let vc = top as? MPVPlayerViewController {
                let l = vc.player.layer
                log("mpv pos \(vc.player.position) error \(vc.player.errorMessage ?? "-") space \(l.colorspace?.name as String? ?? "nil") format \(l.pixelFormat.rawValue) edr \(l.wantsExtendedDynamicRangeContent) meta \(l.edrMetadata.map { "\($0)" } ?? "nil") size \(l.drawableSize) | \(vc.player.probeState())")
            } else if let vc = top as? ApplePlayerViewController, let item = vc.player?.currentItem {
                Task {
                    let group = try? await item.asset.loadMediaSelectionGroup(for: .audible)
                    let names = group?.options.map { o in "\(o.displayName) \(o.extendedLanguageTag ?? "-") \(o.mediaSubTypes.map { String(format: "%08x", $0.uint32Value) })" } ?? []
                    let chosen = group.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
                    log("apple pos \(item.currentTime().seconds) options \(names) chosen \(chosen.flatMap { c in group?.options.firstIndex(of: c) } ?? -1)")
                }
            } else { log("top \(top.map { "\(type(of: $0))" } ?? "none")") }
        } }
    }
}
#endif
