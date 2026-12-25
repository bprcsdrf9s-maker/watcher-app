import SwiftUI
import AVFoundation
import CoreImage

/// Test only: plays a film with numbered pictures, sends it to the small window's layer and back, and writes down
/// when every picture came and how the sound went on.
struct LiveTestHost: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> LiveTest { LiveTest() }
    func updateUIViewController(_ vc: LiveTest, context: Context) {}
}

final class LiveTest: UIViewController {
    let player = MPVPlayer()
    let small = AVSampleBufferDisplayLayer()
    let lock = NSLock()
    var pictures: [(t: Double, n: Int, kind: String)] = []
    var sound: [(t: Double, a: Double)] = []
    var log = ""
    var last: CVPixelBuffer?
    let out = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    func say(_ s: String) { log += s + "\n"; try? log.write(to: out.appendingPathComponent("live.txt"), atomically: true, encoding: .utf8) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        view.backgroundColor = .darkGray
        let w = view.bounds.width
        player.layer.frame = CGRect(x: 0, y: 60, width: w, height: w * 9 / 16)
        player.layer.contentsScale = 2
        player.layer.drawableSize = CGSize(width: w * 2, height: w * 9 / 8)
        small.frame = CGRect(x: 0, y: 100 + w * 9 / 16, width: w, height: w * 9 / 16)
        small.videoGravity = .resizeAspect
        view.layer.addSublayer(player.layer)
        view.layer.addSublayer(small)
        player.onPipFrame = { [weak self] in self?.got($0) }
        var o = MPVPlayer.Options()
        o.hdrScreen = ProcessInfo.processInfo.environment["HDR"] == "1"
        player.start(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["FILM"]!), headers: [:], startAt: 0, options: o)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self {
                if let a = self.player.probe("audio-pts").flatMap(Double.init) {
                    self.lock.withLock { self.sound.append((CACurrentMediaTime(), a)) }
                }
                usleep(5000)
            }
        }
        Task { await run() }
    }

    func got(_ b: CVPixelBuffer) {
        let t = CACurrentMediaTime()
        CVPixelBufferLockBaseAddress(b, .readOnly)
        let w = CVPixelBufferGetWidth(b), stride = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var n = 0
        if let base = CVPixelBufferGetBaseAddressOfPlane(b, 0) {
            let row = (base + 40 * stride).assumingMemoryBound(to: UInt16.self)
            for i in 0..<16 where row[(i * 80 + 40) * w / 1280] >> 6 > 356 { n |= 1 << i }
        }
        CVPixelBufferUnlockBaseAddress(b, .readOnly)
        let f = CVPixelBufferGetPixelFormatType(b)
        let code = String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: f >> $0) }, encoding: .ascii) ?? "?"
        let tr = CVBufferCopyAttachment(b, kCVImageBufferTransferFunctionKey, nil) as? String ?? "no label"
        lock.withLock { pictures.append((t, n, "\(code) \(w)x\(CVPixelBufferGetHeight(b)) \(tr)")); last = b }
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: b, formatDescriptionOut: &fd)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var s: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: b, formatDescription: fd!, sampleTiming: &timing, sampleBufferOut: &s)
        let all = CMSampleBufferGetSampleAttachmentsArray(s!, createIfNecessary: true)!
        CFDictionarySetValue(unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self),
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        small.sampleBufferRenderer.enqueue(s!)
    }

    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    func report(_ name: String, from: Double, to: Double) {
        let (p, a) = lock.withLock { (pictures.filter { $0.t >= from && $0.t <= to }, sound.filter { $0.t >= from - 0.3 && $0.t <= to + 0.3 }) }
        let gaps = zip(p, p.dropFirst()).map { $1.t - $0.t }
        let steps = zip(p, p.dropFirst()).map { $1.n - $0.n }
        var still = 0.0, since = a.first?.t ?? 0, jump = 0.0
        for (x, y) in zip(a, a.dropFirst()) {
            if abs(y.a - x.a) > 1e-4 { since = y.t; jump = min(jump, y.a - x.a) }
            still = max(still, y.t - since)
        }
        let drift = a.isEmpty ? 0 : (a.last!.a - a.first!.a) - (a.last!.t - a.first!.t)
        say(String(format: "%@: %d pictures in %.2f s, longest wait %.3f s, picture steps min %d max %d, back %d times; sound still at most %.3f s, back %.3f s, drift %+.3f s; %@",
                   name, p.count, to - from, gaps.max() ?? -1, steps.min() ?? 0, steps.max() ?? 0, steps.filter { $0 < 0 }.count, still, jump, drift, p.last?.kind ?? "none"))
        for (x, y) in zip(p, p.dropFirst()) where y.t - x.t > 0.07 {
            say(String(format: "    a wait of %.3f s, %.2f s after the start, pictures %d to %d", y.t - x.t, x.t - from, x.n, y.n))
        }
        for (x, y) in zip(a, a.dropFirst()) where y.t - x.t > 0.05 {
            say(String(format: "    the engine didn't answer for %.3f s, %.2f s after the start", y.t - x.t, x.t - from))
        }
    }

    func save(_ name: String) {
        guard let b = lock.withLock({ last }) else { return }
        let image = CIImage(cvPixelBuffer: b)
        if let data = CIContext().pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) {
            try? data.write(to: out.appendingPathComponent(name + ".png"))
        }
    }

    @MainActor func goOut() async -> Double {
        let t = CACurrentMediaTime()
        player.warmUpForPip()
        await wait(0.25)
        player.startPictureInPictureRendering()
        say("  live \(player.isLive), first picture \(String(format: "%.3f", (lock.withLock { pictures.first { $0.t >= t }?.t } ?? -1) - t)) s after the swipe began")
        player.restMetal()
        return t
    }

    @MainActor func comeBack() async -> Double {
        let t = CACurrentMediaTime(), d = player.drawnForTest
        player.wakeMetal()
        await wait(0.01)
        return await withCheckedContinuation { c in
            player.leavePictureInPicture {
                let took = CACurrentMediaTime() - t
                self.say(String(format: "  full screen again after %.3f s, %d pictures drawn since", took, self.player.drawnForTest - d))
                c.resume(returning: took)
            }
        }
    }

    @MainActor func run() async {
        while !player.started || player.position < 2 { await wait(0.05) }
        if ProcessInfo.processInfo.environment["COLORS"] != nil {
            player.warmUpForPip()
            say("screen headroom now \(UIScreen.main.currentEDRHeadroom), at most \(UIScreen.main.potentialEDRHeadroom), hint \(player.probe("target-colorspace-hint") ?? "-"), Metal wants HDR \(player.layer.wantsExtendedDynamicRangeContent), its colors \(player.layer.colorspace.map { String(describing: $0.name) } ?? "none"), format \(player.layer.pixelFormat.rawValue)")
            await wait(6); say("DONE"); await wait(20); return
        }
        say("decoder \(player.probe("hwdec-current") ?? "-"), output \(player.probe("current-vo") ?? "-") \(player.probe("current-gpu-context") ?? "-"), sound \(player.probe("current-ao") ?? "-"), drawn so far \(player.drawnForTest)")
        for round in 1...2 {
            // For comparison: the same pictures watched for as long, and nothing else
            player.warmUpForPip()
            let c = CACurrentMediaTime(); await wait(3.5)
            report("only playing \(round)", from: c, to: CACurrentMediaTime())
            player.coolDownFromPip(); await wait(0.3)
            let t = await goOut()
            await wait(0.2)
            let d = player.drawnForTest
            await wait(3.5)
            say("  drawn by Metal while it rests: \(player.drawnForTest - d)")
            if round == 1 { save("small") }
            _ = await comeBack()
            await wait(0.3)
            report("there and back \(round)", from: t, to: CACurrentMediaTime() - 0.35)
            await wait(1)
        }
        // With subtitles
        player.selectSubtitle(player.subtitleTracks.first?.id)
        await wait(1)
        player.warmUpForPip()
        let c = CACurrentMediaTime(); await wait(3)
        report("only playing, with subtitles", from: c + 0.2, to: CACurrentMediaTime())
        let t = await goOut(); await wait(2.5); save("subtitles"); _ = await comeBack()
        report("with subtitles", from: t + 0.3, to: CACurrentMediaTime() - 0.05)
        player.selectSubtitle(nil)
        // Paused
        player.pause(); await wait(0.5)
        player.startPictureInPictureRendering(); player.restMetal(); await wait(1)
        say("paused: live \(player.isLive)"); _ = await comeBack()
        player.play(); await wait(1)
        // Closed with its X outside the app, then opened again
        _ = await goOut(); await wait(1)
        player.pause(); player.stopPictureInPictureRendering(showing: false)
        say("closed outside: live \(player.isLive), picture \(player.probe("vid") ?? "-")")
        await wait(1)
        let d = player.drawnForTest, q = CACurrentMediaTime()
        player.setVideoEnabled(true); player.play()
        while player.drawnForTest < d + 2, CACurrentMediaTime() - q < 5 { await wait(0.01) }
        say(String(format: "opened again: picture after %.2f s, position %.2f", CACurrentMediaTime() - q, player.position))
        await wait(1)
        say("error: \(player.errorMessage ?? "none")")
        player.shutdown { self.say("DONE") }
    }
}
