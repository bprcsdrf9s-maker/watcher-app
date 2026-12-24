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
    static let variant = ProcessInfo.processInfo.environment["PROBE_VARIANT"] ?? ""
    nonisolated(unsafe) static var started = false
    /// Looks at (and, in one variant, paints over) each frame on its way to the window.
    static func frame(_ b: CVPixelBuffer) {
        frames += 1
        CVPixelBufferLockBaseAddress(b, []); defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(b)
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        if variant == "paint" { for i in stride(from: 0, to: row * h, by: 4) { p[i] = 0; p[i+1] = 200; p[i+2] = 0; p[i+3] = 255 } }
        if frames % 60 == 20 {
            let px = [w / 8, w / 3, w * 2 / 3].map { x in (0..<4).map { p[row * (h / 2) + x * 4 + $0] } }
            log("FRAME \(frames) \(w)x\(h) row \(row) pixels \(px)")
        }
    }
    @MainActor static func start() {
        guard !started else { return }
        started = true
        let env = ProcessInfo.processInfo.environment
        guard let video = env["PROBE_VIDEO"] else { return }
        log("supported \(AVPictureInPictureController.isPictureInPictureSupported()) \(UIDevice.current.systemVersion)")
        let engine: PlayerEngine = env["PROBE_ENGINE"] == "apple" ? .apple : .mpv
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in log("** " + name.rawValue) }
        }
        if !variant.hasPrefix("mini") { DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            PlayerPresenter.shared.play(PlaybackRequest(url: URL(fileURLWithPath: video), title: "Probe"), engine: engine)
        } }
        if variant.hasPrefix("mini") { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MiniPip.shared.show(immediately: variant == "mininow") }; return }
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
            if variant == "hide", vc.player.position > 6 { vc.player.layer.isHidden = true }
            log("\(app) mpv \(vc.session.request.title) pos \(String(format: "%.1f", vc.player.position)) paused \(vc.player.paused) pipActive \(vc.pip?.isActive ?? false) possible \(vc.pip?.controller?.isPictureInPicturePossible ?? false) rendering \(vc.player.isRenderingForPip) frames \(frames) layer \(vc.pip?.displayLayer.frame ?? .zero) status \(vc.pip?.displayLayer.status.rawValue ?? -1) window \(vc.view.window != nil)")
        } else if let vc = top as? ApplePlayerViewController {
            log("\(app) apple \(vc.session.request.title) pos \(String(format: "%.1f", vc.player?.currentTime().seconds ?? -1)) rate \(vc.player?.rate ?? -1) pipActive \(vc.pip?.isPictureInPictureActive ?? false) possible \(vc.pip?.isPictureInPicturePossible ?? false)")
        } else { log("\(app) top \(top.map { "\(type(of: $0))" } ?? "none")") }
    }
}

/// The smallest thing that can work: green frames in a layer, and a window for it.
@MainActor final class MiniPip: NSObject, @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate, @preconcurrency AVPictureInPictureControllerDelegate {
    static let shared = MiniPip()
    let layer = AVSampleBufferDisplayLayer()
    var pip: AVPictureInPictureController?
    var clock: CMTimebase!
    var n = 0
    func show(immediately: Bool) {
        let view = UIView(frame: CGRect(x: 40, y: 300, width: 640, height: 360))
        PlayerPresenter.topViewController()?.view.addSubview(view)
        layer.frame = view.bounds; view.layer.addSublayer(layer)
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &clock)
        CMTimebaseSetRate(clock, rate: 1); layer.controlTimebase = clock
        try? AVAudioSession.sharedInstance().setActive(true)
        pip = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        pip?.delegate = self
        Timer.scheduledTimer(withTimeInterval: 1.0 / 24, repeats: true) { _ in MainActor.assumeIsolated { self.frame(immediately) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            PipProbe.log("mini possible \(self.pip?.isPictureInPicturePossible ?? false) status \(self.layer.status.rawValue)")
            self.pip?.startPictureInPicture()
        }
    }
    var reader: AVAssetReader?
    var output: AVAssetReaderTrackOutput?
    /// The test video as Apple's own reader gives it: compressed, or decoded to 420v.
    func feedFile(decoded: Bool) {
        let asset = AVURLAsset(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["PROBE_VIDEO"]!.replacingOccurrences(of: ".mkv", with: ".mp4")))
        guard let track = asset.tracks(withMediaType: .video).first, let r = try? AVAssetReader(asset: asset) else { PipProbe.log("mini no track"); return }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: decoded ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] : nil)
        r.add(o); r.startReading(); reader = r; output = o
        CMTimebaseSetTime(clock, time: .zero)
        layer.requestMediaDataWhenReady(on: .main) { MainActor.assumeIsolated {
            while self.layer.isReadyForMoreMediaData, let b = o.copyNextSampleBuffer() { self.layer.enqueue(b) }
        } }
    }
    func frame(_ immediately: Bool) {
        n += 1
        if n % 48 == 0 { PipProbe.log("mini active \(pip?.isPictureInPictureActive ?? false) status \(layer.status.rawValue) error \(String(describing: layer.error)) clock \(CMTimebaseGetTime(clock).seconds)") }
        if ["minifile", "minidecoded"].contains(PipProbe.variant) { if n == 1 { feedFile(decoded: PipProbe.variant == "minidecoded") }; return }
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
        guard let b else { return }
        CVPixelBufferLockBaseAddress(b, [])
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: CVPixelBufferGetDataSize(b) - 3, by: 4) { p[i] = 0; p[i+1] = 200; p[i+2] = 0; p[i+3] = 255 }
        CVPixelBufferUnlockBaseAddress(b, [])
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: b, formatDescriptionOut: &fd)
        var t = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTimeAdd(CMTimebaseGetTime(clock), CMTime(value: 1, timescale: 24)), decodeTimeStamp: .invalid)
        var s: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: b, formatDescription: fd!, sampleTiming: &t, sampleBufferOut: &s)
        if immediately, let a = CMSampleBufferGetSampleAttachmentsArray(s!, createIfNecessary: true) {
            CFDictionarySetValue(unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self),
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if PipProbe.variant == "minilayer" { layer.enqueue(s!) } else { layer.sampleBufferRenderer.enqueue(s!) }
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) { PipProbe.log("mini started") }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) { PipProbe.log("mini failed \(error)") }
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange { CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize s: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval i: CMTime, completion: @escaping () -> Void) { completion() }
}
#endif
