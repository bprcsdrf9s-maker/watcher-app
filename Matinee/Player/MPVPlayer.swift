import Foundation
import UIKit
import Combine
import Libmpv
import CoreVideo
import Accelerate

struct MPVTrack: Identifiable, Hashable {
    let id: Int
    let title: String
    let selected: Bool
}

/// Workarounds from MPVKit's Metal demo: MoltenVK sometimes sets a 1x1 drawable, and the
/// EDR flag only takes effect when set on the main thread.
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    #if os(iOS)
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
    #endif
}

/// A thin wrapper around libmpv (via MPVKit), rendering with Vulkan/MoltenVK into a Metal layer,
/// set up the way MPVKit's iOS demo does it.
final class MPVPlayer: ObservableObject {
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var paused = false
    @Published private(set) var buffering = true
    @Published private(set) var started = false
    @Published private(set) var ended = false
    @Published private(set) var speed: Double = 1
    /// The video's own frame rate (23.976, 25, 29.97…), once mpv knows it.
    @Published private(set) var videoFrameRate: Double = 0
    @Published private(set) var audioTracks: [MPVTrack] = []
    @Published private(set) var subtitleTracks: [MPVTrack] = []
    @Published var errorMessage: String?
    /// True while the stream hasn't started within 20 seconds, or has been stuck loading for 20
    /// seconds while playing (not paused or seeking); false again once it moves.
    @Published private(set) var longStall = false

    let layer = MPVMetalLayer()
    var onFileLoaded: (() -> Void)?
    /// Part of the (square) video layer hidden off-screen, as ratios: (sides, top/bottom).
    private var margins: (x: Double, y: Double) = (0, 0)

    private var mpv: OpaquePointer?
    private let eventQueue = DispatchQueue(label: "matinee.mpv.events", qos: .userInitiated)
    private let commandQueue = DispatchQueue(label: "matinee.mpv.commands", qos: .userInitiated)
    private var hardwareDecoding = true
    private var pictureTimer: DispatchSourceTimer?
    private var pictureWatch = PictureWatch()
    /// `started` and "failed" as eventQueue sees them. The watchdog runs there and must not read the
    /// main thread's published values.
    private var queueStarted = false
    private var queueFailed = false

    struct Options {
        var hardwareDecoding = true
        var audioLanguages = "en,eng"
        var subtitleLanguages = "en,eng"
        var autoSubtitles = false
    }

    deinit {
        pictureTimer?.cancel()
        #if os(iOS)
        // The PiP renderer's two option strings: freed last, on the renderer's own queue, after anything
        // drawn there (async: the last reference can be dropped on that queue).
        let api = pipAPI, swFormat = pipFormat, queue = pipQueue
        defer { queue.async { free(api); free(swFormat) } }
        #endif
        guard let h = mpv else { return }
        #if os(iOS)
        freePipRender()
        #endif
        mpv_set_wakeup_callback(h, nil, nil)
        Self.destroyLater(h, after: commandQueue, on: eventQueue, keeping: layer)
    }

    /// Frees mpv only once every command already queued for it has run, then on the event queue (the
    /// queue that reads its events), so nothing can touch the handle after it's gone. Freeing it while a
    /// queued command was still using it crashed the app when a player closed in its first seconds.
    private static func destroyLater(_ h: OpaquePointer, after commands: DispatchQueue, on events: DispatchQueue,
                             keeping layer: MPVMetalLayer) {
        commands.async {
            events.async {
                mpv_terminate_destroy(h)
                _ = layer   // mpv draws into it until it's destroyed
            }
        }
    }

    // MARK: Start / stop

    func start(url: URL, headers: [String: String], startAt: Double, options: Options) {
        guard mpv == nil else { return }
        guard let h = mpv_create() else {
            errorMessage = "Something went wrong starting playback."
            return
        }
        // Set peer verification explicitly for network playback and preview requests.
        if !url.isFileURL {
            guard let roots = Bundle.main.path(forResource: "WatcherRoots", ofType: "txt"),
                  mpv_set_option_string(h, "tls-verify", "yes") >= 0,
                  mpv_set_option_string(h, "tls-ca-file", roots) >= 0 else {
                mpv_destroy(h)
                errorMessage = "Could not configure secure playback."
                return
            }
        }
        mpv = h

        layer.framebufferOnly = true
        layer.backgroundColor = UIColor.black.cgColor
        // mpv takes the layer's address as a number (the layer stays alive in `layer`).
        var layerRef = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        mpv_set_option(h, "wid", MPV_FORMAT_INT64, &layerRef)

        set("vo", "gpu-next")
        set("gpu-api", "vulkan")
        set("gpu-context", "moltenvk")
        hardwareDecoding = options.hardwareDecoding
        set("hwdec", options.hardwareDecoding ? "videotoolbox" : "no")
        set("video-rotate", "no")
        set("sub-use-margins", "no")
        applyMargins(set)
        set("keep-open", "yes")
        set("ytdl", "no")
        set("cache", "yes")
        set("demuxer-max-bytes", "300MiB")
        set("demuxer-max-back-bytes", "100MiB")
        #if os(tvOS)
        // Older Apple TVs (A12) drop frames on 4K with mpv's default high-quality scalers and
        // per-frame HDR peak detection. The "fast" profile keeps playback smooth.
        set("profile", "fast")
        set("hdr-compute-peak", "no")
        #endif
        set("network-timeout", "30")
        set("alang", options.audioLanguages)
        set("audio-exclusive", "yes")

        set("subs-match-os-language", "no")
        if options.autoSubtitles {
            set("slang", options.subtitleLanguages)
            set("subs-fallback", "yes")
        } else {
            set("sid", "no")
        }
        if startAt > 1 { set("start", String(format: "%.3f", startAt)) }
        for (name, value) in headers where !name.isEmpty {
            set("http-header-fields-append", "\(name): \(value)")
        }

        guard mpv_initialize(h) >= 0 else {
            errorMessage = "Something went wrong starting playback."
            return
        }

        mpv_observe_property(h, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "container-fps", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "track-list/count", MPV_FORMAT_NONE)
        mpv_observe_property(h, 0, "aid", MPV_FORMAT_NONE)
        mpv_observe_property(h, 0, "sid", MPV_FORMAT_NONE)
        startPictureWatch(h)

        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            Unmanaged<MPVPlayer>.fromOpaque(ctx).takeUnretainedValue().drainEvents()
        }, Unmanaged.passUnretained(self).toOpaque())

        let target = url.isFileURL ? url.path : url.absoluteString
        command(["loadfile", target, "replace"])
    }

    /// Stops playback and frees mpv off the main thread. Holds on to self until mpv is gone,
    /// so the wakeup callback never sees a freed object.
    func shutdown() {
        guard let h = mpv else { return }
        #if os(iOS)
        freePipRender()   // the renderer has to go before mpv itself
        #endif
        mpv = nil
        pictureTimer?.cancel()
        mpv_set_wakeup_callback(h, nil, nil)
        // Picture and sound stop right away (a subtitle still downloading can't keep them going), and
        // anything mpv is loading for this file is dropped.
        var paused: Int32 = 1
        mpv_set_property_async(h, 0, "pause", MPV_FORMAT_FLAG, &paused)
        Self.asyncCommand(h, ["stop"])
        Self.destroyLater(h, after: commandQueue, on: eventQueue, keeping: layer)
    }

    // MARK: Controls

    func togglePause() { setFlag("pause", !paused) }
    func play() { setFlag("pause", false) }
    func pause() { setFlag("pause", true) }

    func seek(to seconds: Double) {
        position = seconds
        command(["seek", String(format: "%.3f", max(0, seconds)), "absolute+exact"])
    }

    func skip(_ seconds: Double) {
        command(["seek", String(format: "%.3f", seconds), "relative"])
    }

    func setSpeed(_ value: Double) {
        guard let h = mpv else { return }
        var v = value
        mpv_set_property(h, "speed", MPV_FORMAT_DOUBLE, &v)
    }

    func selectAudio(_ id: Int) { setString("aid", String(id)) }
    func selectSubtitle(_ id: Int?) { setString("sid", id.map(String.init) ?? "no") }

    /// Adds an external subtitle. mpv downloads it on its own thread (an async command), so nothing waits
    /// on the download, and closing the player simply drops any that haven't finished.
    func addSubtitle(url: URL, title: String, lang: String) {
        guard let h = mpv else { return }
        Self.asyncCommand(h, ["sub-add", url.absoluteString, "auto", title, lang])
    }

    /// Hands a command to mpv without waiting for it. mpv copies the arguments before this returns.
    private static func asyncCommand(_ h: OpaquePointer, _ args: [String]) {
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for ptr in cargs where ptr != nil { free(UnsafeMutablePointer(mutating: ptr)) } }
        _ = mpv_command_async(h, 0, &cargs)
    }

    /// mpv's MoltenVK output never notices the layer being resized (e.g. on rotation): it keeps
    /// drawing at the old size into the corner of the new one. Turning video off and back on
    /// makes mpv build a fresh output at the layer's current size. Works while paused, too.
    func rebuildVideoOutput() {
        guard let h = mpv else { return }
        commandQueue.async {
            guard self.mpv == h else { return }
            let current = self.getString(h, "vid") ?? "auto"
            mpv_set_property_string(h, "vid", "no")
            mpv_set_property_string(h, "vid", current == "no" ? "auto" : current)
        }
    }

    /// Keeps the picture inside the on-screen part of the square video layer. Cheap and instant:
    /// no output rebuild, so rotation doesn't interrupt playback.
    func setVisibleMargins(x: Double, y: Double) {
        guard margins.x != x || margins.y != y else { return }
        margins = (x, y)
        guard let h = mpv else { return }
        #if os(iOS)
        if pipRender != nil { return }   // PiP frames have no margins; they come back when PiP ends
        #endif
        applyMargins { name, value in mpv_set_property_string(h, name, value) }
        // Re-setting zoom forces mpv to recompute the video rect and redraw, even while paused.
        let zoom = getString(h, "video-zoom") ?? "0"
        mpv_set_property_string(h, "video-zoom", zoom)
    }

    private func applyMargins(_ apply: (String, String) -> Void) {
        let x = String(format: "%.5f", margins.x), y = String(format: "%.5f", margins.y)
        apply("video-margin-ratio-left", x)
        apply("video-margin-ratio-right", x)
        apply("video-margin-ratio-top", y)
        apply("video-margin-ratio-bottom", y)
    }

    /// MoltenVK can't draw while the app is in the background; turn video off and back on.
    func setVideoEnabled(_ enabled: Bool) {
        setString("vid", enabled ? "auto" : "no")
    }

    /// The file's chapter markers: (title, start time in seconds).
    func chapters() -> [(title: String, time: Double)] {
        guard let h = mpv else { return [] }
        let count = min(getInt(h, "chapter-list/count"), 200)
        guard count > 0 else { return [] }
        return (0..<count).map { i in
            var t: Double = 0
            mpv_get_property(h, "chapter-list/\(i)/time", MPV_FORMAT_DOUBLE, &t)
            return (getString(h, "chapter-list/\(i)/title") ?? "", t)
        }
    }

    // MARK: Intro detection helpers (any thread; serialised with mpv's own shutdown)

    /// How far into the file the player has downloaded (end of its demuxer cache), in seconds.
    func cachedUntil() -> Double? {
        eventQueue.sync {
            guard let h = mpv else { return nil }
            var value: Double = 0
            return mpv_get_property(h, "demuxer-cache-time", MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
        }
    }

    /// Average bytes per second of the file, from its size and length.
    func fileBytesPerSecond() -> Double? {
        eventQueue.sync {
            guard let h = mpv else { return nil }
            var size: Int64 = 0
            var length: Double = 0
            guard mpv_get_property(h, "file-size", MPV_FORMAT_INT64, &size) >= 0,
                  mpv_get_property(h, "duration", MPV_FORMAT_DOUBLE, &length) >= 0,
                  size > 0, length > 0 else { return nil }
            return Double(size) / length
        }
    }

    /// Writes the already-downloaded part of the file between two times to a local file. No network.
    func dumpCache(from: Double, to: Double, path: String) -> Bool {
        eventQueue.sync {
            guard let h = mpv else { return false }
            let args = ["dump-cache", String(format: "%.3f", from), String(format: "%.3f", to), path]
            var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
            cargs.append(nil)
            defer { for p in cargs where p != nil { free(UnsafeMutablePointer(mutating: p)) } }
            return mpv_command(h, &cargs) >= 0 && FileManager.default.fileExists(atPath: path)
        }
    }

    // MARK: Picture in Picture (iPhone/iPad)
    //
    // mpv normally draws straight into the Metal layer, which iOS can't float in a PiP window.
    // While PiP is on, mpv switches to its software renderer and hands each frame to
    // MPVPictureInPicture as a pixel buffer; turning PiP off switches back to the Metal output.

    #if os(iOS)
    /// Called on a background queue with each new frame while PiP rendering is on.
    var onPipFrame: ((CVPixelBuffer) -> Void)?
    private var pipRender: OpaquePointer?
    private let pipQueue = DispatchQueue(label: "matinee.mpv.pip", qos: .userInteractive)
    private var pipPool: CVPixelBufferPool?
    private var pipPoolSize = (0, 0)
    private let pipAPI = strdup("sw")
    private let pipFormat = strdup("bgra")

    var isRenderingForPip: Bool { pipRender != nil }

    /// One still frame of the current video for the PiP layer, without leaving the Metal output.
    /// With a frame already in place, iOS can start PiP by itself when the app is swiped away.
    func capturePipPreview() {
        pipQueue.async {
            guard self.pipRender == nil, let h = self.mpv, let buffer = self.snapshot(h) else { return }
            self.onPipFrame?(buffer)
        }
    }

    private func snapshot(_ h: OpaquePointer) -> CVPixelBuffer? {
        // Newer mpv takes a pixel format; older builds only know their default (bgr0).
        guard let shot = screenshotRaw(h, ["screenshot-raw", "video", "bgra"]) ?? screenshotRaw(h, ["screenshot-raw", "video"])
        else { return nil }
        defer { shot.free() }
        let width = min(shot.width, 1280) & ~1
        let height = max(2, (width * shot.height / shot.width) & ~1)
        guard let buffer = pipBuffer(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var src = vImage_Buffer(data: shot.data, height: vImagePixelCount(shot.height),
                                width: vImagePixelCount(shot.width), rowBytes: shot.stride)
        var dst = vImage_Buffer(data: CVPixelBufferGetBaseAddress(buffer), height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        guard vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        // bgr0 leaves the 4th byte at 0; make every pixel opaque.
        if shot.format != "bgra" {
            _ = vImageOverwriteChannelsWithScalar_ARGB8888(255, &dst, &dst, 0x1, vImage_Flags(kvImageNoFlags))
        }
        return buffer
    }

    private struct RawShot {
        var node: mpv_node
        let width: Int, height: Int, stride: Int
        let data: UnsafeMutableRawPointer
        let format: String
        func free() { var n = node; mpv_free_node_contents(&n) }
    }

    private func screenshotRaw(_ h: OpaquePointer, _ args: [String]) -> RawShot? {
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for p in cargs where p != nil { free(UnsafeMutablePointer(mutating: p)) } }
        var node = mpv_node()
        guard mpv_command_ret(h, &cargs, &node) >= 0 else { return nil }
        guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list?.pointee,
              let keys = list.keys, let values = list.values else {
            mpv_free_node_contents(&node); return nil
        }
        var width = 0, height = 0, stride = 0, format = ""
        var data: UnsafeMutableRawPointer?
        for i in 0..<Int(list.num) {
            guard let key = keys[i] else { continue }
            let value = values[i]
            switch String(cString: key) {
            case "w": width = Int(value.u.int64)
            case "h": height = Int(value.u.int64)
            case "stride": stride = Int(value.u.int64)
            case "format": if value.format == MPV_FORMAT_STRING, let s = value.u.string { format = String(cString: s) }
            case "data": if value.format == MPV_FORMAT_BYTE_ARRAY, let ba = value.u.ba { data = ba.pointee.data }
            default: break
            }
        }
        guard width > 16, height > 16, stride >= width * 4, let data else { mpv_free_node_contents(&node); return nil }
        return RawShot(node: node, width: width, height: height, stride: stride, data: data, format: format)
    }

    func startPictureInPictureRendering() {
        guard let h = mpv, pipRender == nil else { return }
        var params = [
            mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(pipAPI)),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
        ]
        var ctx: OpaquePointer?
        guard mpv_render_context_create(&ctx, h, &params) >= 0, let ctx else { return }
        pipRender = ctx
        mpv_render_context_set_update_callback(ctx, { raw in
            guard let raw else { return }
            Unmanaged<MPVPlayer>.fromOpaque(raw).takeUnretainedValue().pipFrameMayBeReady()
        }, Unmanaged.passUnretained(self).toOpaque())
        let hwdec = hardwareDecoding
        commandQueue.async {
            guard self.mpv == h else { return }
            // Software rendering needs decoded frames in memory.
            mpv_set_property_string(h, "hwdec", hwdec ? "videotoolbox-copy" : "no")
            // The margins only fit the picture into the square Metal layer; in PiP they would
            // shrink it inside a black frame. The PiP frames are sized to the video itself.
            for side in ["left", "right", "top", "bottom"] {
                mpv_set_property_string(h, "video-margin-ratio-\(side)", "0")
            }
            mpv_set_property_string(h, "vo", "libmpv")
        }
    }

    func stopPictureInPictureRendering() {
        guard let h = mpv, pipRender != nil else { return }
        let hwdec = hardwareDecoding
        commandQueue.async {
            guard self.mpv == h else { return }
            self.applyMargins { name, value in mpv_set_property_string(h, name, value) }
            mpv_set_property_string(h, "vo", "gpu-next")
            mpv_set_property_string(h, "hwdec", hwdec ? "videotoolbox" : "no")
            self.pipQueue.async { self.freePipRenderOnQueue() }
        }
    }

    private func freePipRender() {
        pipQueue.sync { freePipRenderOnQueue() }
    }

    private func freePipRenderOnQueue() {
        guard let ctx = pipRender else { return }
        pipRender = nil
        mpv_render_context_set_update_callback(ctx, nil, nil)
        mpv_render_context_free(ctx)
        pipPool = nil
        pipPoolSize = (0, 0)
    }

    private func pipFrameMayBeReady() {
        pipQueue.async {
            guard let ctx = self.pipRender, let h = self.mpv else { return }
            let flags = mpv_render_context_update(ctx)
            guard flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else { return }
            self.renderPipFrame(ctx, h)
        }
    }

    private func renderPipFrame(_ ctx: OpaquePointer, _ h: OpaquePointer) {
        let dw = getInt(h, "dwidth"), dh = getInt(h, "dheight")
        guard dw > 16, dh > 16 else { return }
        // PiP windows are small: up to 1280 px wide keeps it sharp without much CPU.
        let width = min(dw, 1280) & ~1
        let height = max(2, (width * dh / dw) & ~1)
        guard let buffer = pipBuffer(width: width, height: height) else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        var size: [Int32] = [Int32(width), Int32(height)]
        var stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)
        size.withUnsafeMutableBufferPointer { sizePtr in
            withUnsafeMutablePointer(to: &stride) { stridePtr in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: UnsafeMutableRawPointer(sizePtr.baseAddress)),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(pipFormat)),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: UnsafeMutableRawPointer(stridePtr)),
                    mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: base),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                _ = mpv_render_context_render(ctx, &params)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        onPipFrame?(buffer)
    }

    private func pipBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pipPool == nil || pipPoolSize != (width, height) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            pipPool = pool
            pipPoolSize = (width, height)
        }
        guard let pool = pipPool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
    #endif

    // MARK: libmpv plumbing

    private func set(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        mpv_set_option_string(h, name, value)
    }

    private func setFlag(_ name: String, _ value: Bool) {
        guard let h = mpv else { return }
        var flag: Int32 = value ? 1 : 0
        mpv_set_property(h, name, MPV_FORMAT_FLAG, &flag)
    }

    private func setString(_ name: String, _ value: String) {
        guard let h = mpv else { return }
        mpv_set_property_string(h, name, value)
    }

    private func command(_ args: [String]) {
        guard let h = mpv else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer {
            for ptr in cargs where ptr != nil { free(UnsafeMutablePointer(mutating: ptr)) }
        }
        _ = mpv_command(h, &cargs)
    }

    private func getString(_ h: OpaquePointer, _ name: String) -> String? {
        guard let cstr = mpv_get_property_string(h, name) else { return nil }
        defer { mpv_free(cstr) }
        return String(cString: cstr)
    }

    private func getInt(_ h: OpaquePointer, _ name: String) -> Int {
        var v: Int64 = 0
        mpv_get_property(h, name, MPV_FORMAT_INT64, &v)
        return Int(v)
    }

    private func getDouble(_ h: OpaquePointer, _ name: String) -> Double? {
        var v: Double = 0
        return mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &v) >= 0 ? v : nil
    }

    private func getFlag(_ h: OpaquePointer, _ name: String) -> Bool {
        var v: Int32 = 0
        mpv_get_property(h, name, MPV_FORMAT_FLAG, &v)
        return v != 0
    }

    private func drainEvents() {
        eventQueue.async { [weak self] in
            guard let self else { return }
            while let h = self.mpv {
                guard let event = mpv_wait_event(h, 0)?.pointee, event.event_id != MPV_EVENT_NONE else { break }
                self.process(event, h)
            }
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }

    private func process(_ event: mpv_event, _ h: OpaquePointer) {
        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let data = event.data else { return }
            let prop = data.assumingMemoryBound(to: mpv_event_property.self).pointee
            let name = String(cString: prop.name)
            switch name {
            case "time-pos":
                if let v = double(prop) { onMain { self.position = v } }
            case "duration":
                if let v = double(prop) { onMain { self.duration = v } }
            case "speed":
                if let v = double(prop) { onMain { self.speed = v } }
            case "container-fps":
                if let v = double(prop) { onMain { self.videoFrameRate = v } }
            case "pause":
                if let v = flag(prop) { onMain { self.paused = v } }
            case "paused-for-cache":
                if let v = flag(prop) { onMain { self.buffering = v } }
            case "eof-reached":
                if let v = flag(prop) { onMain { self.ended = v } }
            case "track-list/count", "aid", "sid":
                refreshTracks(h)
            default:
                break
            }
        case MPV_EVENT_FILE_LOADED:
            refreshTracks(h)
            onMain { self.onFileLoaded?() }
        case MPV_EVENT_PLAYBACK_RESTART:
            queueStarted = true
            onMain {
                self.buffering = false
                self.started = true
            }
        case MPV_EVENT_END_FILE:
            guard let data = event.data else { return }
            let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
            if end.reason == MPV_END_FILE_REASON_ERROR {
                queueFailed = true
                onMain {
                    self.buffering = false
                    self.errorMessage = "This stream couldn't be played."
                }
            }
        default:
            break
        }
    }

    private func double(_ prop: mpv_event_property) -> Double? {
        guard prop.format == MPV_FORMAT_DOUBLE, let d = prop.data else { return nil }
        return d.assumingMemoryBound(to: Double.self).pointee
    }

    private func flag(_ prop: mpv_event_property) -> Bool? {
        guard prop.format == MPV_FORMAT_FLAG, let d = prop.data else { return nil }
        return d.assumingMemoryBound(to: Int32.self).pointee != 0
    }

    // MARK: Picture watchdog

    /// Some files play their sound while no picture reaches the screen: a Dolby Vision layout or
    /// codec the device can't show, or a decoder that can't keep up (4K falling back to software).
    /// mpv doesn't report those as errors, so during the first minute of playback this checks that
    /// frames are actually being shown, and reports a failure so the next best stream takes over.
    private struct PictureWatch {
        var lastPosition: Double?
        var lastDrops = 0
        var played: Double = 0
        var strikes = 0
        var done = false
        var stuckTicks = 0
        var stallReported = false
    }

    private func startPictureWatch(_ h: OpaquePointer) {
        pictureWatch = PictureWatch()
        let timer = DispatchSource.makeTimerSource(queue: eventQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.checkPicture(h) }
        pictureTimer = timer
        timer.resume()
    }

    /// Runs on eventQueue, the queue that frees mpv, so the handle is still valid here.
    private func checkPicture(_ h: OpaquePointer) {
        guard mpv == h else {
            pictureTimer?.cancel()
            return
        }
        // Not started after 20 seconds, or stuck loading for 20 seconds while playing: the players
        // switch to a backup when there is one, at the same spot. Reported again after each recovery.
        let userPaused = getFlag(h, "pause"), seeking = getFlag(h, "seeking")
        let notStarted = !queueStarted && !queueFailed
        if !userPaused, !seeking, notStarted || getFlag(h, "paused-for-cache") {
            pictureWatch.stuckTicks += 1
            if pictureWatch.stuckTicks >= 10, !pictureWatch.stallReported {
                pictureWatch.stallReported = true
                onMain { self.longStall = true }
            }
        } else {
            if pictureWatch.stallReported { onMain { self.longStall = false } }
            pictureWatch.stuckTicks = 0
            pictureWatch.stallReported = false
        }
        guard !pictureWatch.done else { return }
        let drops = getInt(h, "frame-drop-count") + getInt(h, "decoder-frame-drop-count")
        let waiting = userPaused || getFlag(h, "paused-for-cache") || seeking
        guard let position = getDouble(h, "time-pos"), !waiting else {
            pictureWatch.lastPosition = nil
            pictureWatch.lastDrops = drops
            return
        }
        defer {
            pictureWatch.lastPosition = position
            pictureWatch.lastDrops = drops
        }
        // Only count steady playback: not the first tick, a seek, or a stall.
        guard let last = pictureWatch.lastPosition, position > last, position - last < 6 else { return }
        let advanced = position - last
        pictureWatch.played += advanced
        guard pictureWatch.played >= 4 else { return }
        guard pictureWatch.played < 60, hasVideoTrack(h) else {
            pictureWatch.done = true   // past the first minute, or an audio-only file
            return
        }
        // A movie file with no sound track at all.
        if !hasTrack(h, type: "audio") {
            pictureWatch.done = true
            queueFailed = true
            mpv_set_property_string(h, "pause", "yes")
            onMain { if self.errorMessage == nil { self.errorMessage = "This stream has no sound on this device." } }
            return
        }
        let fps = getDouble(h, "container-fps").flatMap { $0 > 1 ? $0 : nil } ?? 24
        let noOutput = getString(h, "vid") == "no" || !getFlag(h, "vo-configured")
        let shownTooFew = getDouble(h, "estimated-vf-fps").map { $0 < fps * 0.25 } ?? false
        let droppingMost = Double(drops - pictureWatch.lastDrops) > fps * advanced * 0.5
        pictureWatch.strikes = (noOutput || shownTooFew || droppingMost) ? pictureWatch.strikes + 1 : 0
        guard pictureWatch.strikes >= 2 else { return }
        pictureWatch.done = true
        queueFailed = true
        mpv_set_property_string(h, "pause", "yes")
        onMain {
            if self.errorMessage == nil {
                self.errorMessage = "This stream has no picture on this device."
            }
        }
    }

    private func hasTrack(_ h: OpaquePointer, type: String) -> Bool {
        let count = getInt(h, "track-list/count")
        return (0..<max(0, count)).contains { getString(h, "track-list/\($0)/type") == type }
    }

    private func hasVideoTrack(_ h: OpaquePointer) -> Bool {
        let count = getInt(h, "track-list/count")
        for i in 0..<max(0, count) where getString(h, "track-list/\(i)/type") == "video" {
            if !getFlag(h, "track-list/\(i)/albumart") { return true }
        }
        return false
    }

    private func refreshTracks(_ h: OpaquePointer) {
        var audio: [MPVTrack] = []
        var subs: [MPVTrack] = []
        let count = getInt(h, "track-list/count")
        for i in 0..<max(0, count) {
            let p = "track-list/\(i)"
            guard let type = getString(h, "\(p)/type") else { continue }
            let id = getInt(h, "\(p)/id")
            let lang = getString(h, "\(p)/lang")
            let title = getString(h, "\(p)/title")
            let selected = getFlag(h, "\(p)/selected")
            let forced = getFlag(h, "\(p)/forced")
            switch type {
            case "audio":
                audio.append(MPVTrack(id: id, title: Self.label(lang: lang, title: title, fallback: "Audio"),
                                      selected: selected))
            case "sub":
                subs.append(MPVTrack(id: id, title: Self.label(lang: lang, title: title, forced: forced, fallback: "Subtitles"),
                                     selected: selected))
            default:
                break
            }
        }
        let audioList = Self.numbered(audio), subList = Self.numbered(subs)
        onMain {
            self.audioTracks = audioList
            self.subtitleTracks = subList
        }
    }

    /// A plain menu name: the language ("English", "Spanish"), plus a word only when the track is
    /// something other than the main one (Commentary, SDH, Forced). File names, codecs and channel
    /// counts are left out; two tracks that would still read the same are numbered by `numbered`.
    static func label(lang: String?, title: String?, forced: Bool = false, fallback: String) -> String {
        let text = (title ?? "").lowercased()
        var name: String?
        if let lang, !lang.isEmpty, lang != "und" {
            name = Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
        } else if let title, !title.isEmpty, let code = languageCode(named: title) {
            name = Locale.current.localizedString(forLanguageCode: code)
        }
        var kind: String?
        if forced || text.contains("forced") { kind = "Forced" }
        else if text.contains("commentary") { kind = "Commentary" }
        else if text.contains("sdh") || text.contains("hearing impaired") { kind = "SDH" }
        else if text.contains("descriptive") || text.contains("audio description") { kind = "Audio Description" }
        guard let name else { return kind.map { "\(fallback) (\($0))" } ?? fallback }
        return kind.map { "\(name) (\($0))" } ?? name
    }

    /// The language code for a track title that is just a language's name ("English", "Español", "eng").
    private static func languageCode(named title: String) -> String? {
        let t = title.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, t.count <= 20 else { return nil }
        for code in Locale.LanguageCode.isoLanguageCodes.map(\.identifier) {
            if code == t { return code }
            if Locale.current.localizedString(forLanguageCode: code)?.lowercased() == t { return code }
            if Locale(identifier: code).localizedString(forLanguageCode: code)?.lowercased() == t { return code }
        }
        return nil
    }

    /// Numbers tracks whose names repeat: "English", "English 2", "English 3".
    static func numbered(_ tracks: [MPVTrack]) -> [MPVTrack] {
        var seen: [String: Int] = [:]
        return tracks.map { track in
            let count = seen[track.title, default: 0] + 1
            seen[track.title] = count
            return count > 1 ? MPVTrack(id: track.id, title: "\(track.title) \(count)", selected: track.selected) : track
        }
    }
}
