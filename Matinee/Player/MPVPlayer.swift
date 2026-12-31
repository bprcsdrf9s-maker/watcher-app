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

/// Why a stream can't go on.
enum StreamFailure {
    /// It played without a picture or sound here: this device can't show the file.
    case cantShow
    /// It opened, but isn't something that plays (a web page instead of a video, for one).
    case notVideo
    /// It didn't open, or its connection was lost and never came back.
    case connection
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
    /// The video reached its real end (never just a lost connection).
    @Published private(set) var ended = false
    /// The connection was lost: the stream opens again by itself, at the same spot, once it can.
    @Published private(set) var reconnecting = false
    @Published private(set) var speed: Double = 1
    /// The video's own frame rate (23.976, 25, 29.97…), once mpv knows it.
    @Published private(set) var videoFrameRate: Double = 0
    @Published private(set) var audioTracks: [MPVTrack] = []
    @Published private(set) var subtitleTracks: [MPVTrack] = []
    @Published var errorMessage: String?
    /// Goes with `errorMessage`, and is set just before it.
    private(set) var failure = StreamFailure.connection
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
    private var hdrScreen = false
    private var pictureTimer: DispatchSourceTimer?
    private var pictureWatch = PictureWatch()
    /// `started` and "failed" as eventQueue sees them. The watchdog runs there and must not read the
    /// main thread's published values.
    private var queueStarted = false
    private var queueFailed = false

    /// What to open, now and again after a lost connection. Set once, in start().
    private struct Source {
        var target = ""
        var isFile = true
        var isLive = false
    }
    private var source = Source()
    /// Where playback really is, and whether the connection is lost right now. Jumps come from the main
    /// thread and times from eventQueue, so both are only touched through `withDrop`.
    private var drop = DropWatch(startAt: 0)
    private var lost = false
    private let dropLock = NSLock()

    // Only on eventQueue:
    private var length: Double = 0
    private var atEnd = false
    /// mpv was asked to open the stream again and hasn't answered yet.
    private var reopening = false
    /// It opened (while still lost): the next picture means playback goes on.
    private var reopened = false
    private var reopenedAt: Double = 0
    private var nextTry = Date.distantPast
    private var wasOffline = false
    /// Wi-Fi with nothing behind it (an outage, a router starting up) counts as no network at all.
    private var internetDown = false
    private var checkingInternet = false
    private var kept = KeptTracks()

    /// The audio and subtitles to go back to when the stream opens again. mpv forgets them, and an addon's
    /// subtitles have to be added again.
    private struct KeptTracks {
        var audio: String?
        var subtitle: String?
        /// The chosen subtitle is an addon's: its link.
        var addonSubtitle: String?
    }

    /// Subtitles from addons, in the order they came. Only on eventQueue.
    private struct ExternalSubtitle {
        let url: String
        let title: String
        let language: String
    }
    private var externals: [ExternalSubtitle] = []
    /// With Subtitles on: the addon subtitles in the viewer's language, best first, until one is on.
    private var wantedSubtitles: [String] = []
    /// Links whose subtitle couldn't be loaded.
    private var failedSubtitles: Set<String> = []
    /// How often the 2-second timer has seen a wanted subtitle still loading.
    private var subtitleWaits = 0
    private var subtitleLanguages = ""
    private var autoSubtitles = false
    private var audioLanguages = ""

    struct Options {
        var hardwareDecoding = true
        var audioLanguages = "en,eng"
        var subtitleLanguages = "en,eng"
        var autoSubtitles = false
        /// A live channel or game: reopened at the live edge, never at an old time.
        var isLive = false
        /// This screen can show HDR: send it HDR pictures as they are, instead of converted to ordinary colors.
        var hdrScreen = false
        /// Opened behind a Picture in Picture window that's already up (the next episode): frames go there from
        /// the start.
        var pictureInPicture = false
        /// Opened behind another player to take over from it: it stands still, silent, at the last whole picture
        /// before `startAt`, and loads ahead. See `takeOver`.
        var standby = false

        /// Stands by with the sound and subtitles that are on now.
        mutating func standBy(with tracks: TracksOn) {
            standby = true
            if let audio = tracks.audio { audioLanguages = "\(audio),\(audioLanguages)" }
            autoSubtitles = tracks.subtitles
            if let language = tracks.subtitleLanguage { subtitleLanguages = "\(language),\(subtitleLanguages)" }
        }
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
        Self.destroyLater(h, after: commandQueue, on: eventQueue, keeping: output)
    }

    /// What mpv draws into until it's destroyed.
    private var output: [AnyObject] {
        #if os(iOS)
        return live.map { [layer, $0] } ?? [layer]
        #else
        return [layer]
        #endif
    }

    /// Frees mpv only once every command already queued for it has run, then on the event queue (the
    /// queue that reads its events), so nothing can touch the handle after it's gone. Freeing it while a
    /// queued command was still using it crashed the app when a player closed in its first seconds.
    private static func destroyLater(_ h: OpaquePointer, after commands: DispatchQueue, on events: DispatchQueue,
                             keeping output: [AnyObject], then done: (() -> Void)? = nil) {
        commands.async {
            events.async {
                mpv_terminate_destroy(h)
                withExtendedLifetime(output) {}   // mpv draws into it until it's destroyed
                if let done { DispatchQueue.main.async(execute: done) }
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

        #if os(iOS)
        live = LiveOutput(layer) { [weak self] picture in self?.onPipFrame?(picture) }
        #endif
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
        #if os(iOS)
        // The layer is a square bigger than the screen: subtitles go by the picture inside it (see `fitSubtitles`).
        set("sub-scale-with-window", "no")
        set("sub-margin-y", "68")
        #endif
        applyMargins(set)
        // mpv stops at the end of the file and says so; `fileEnded` tells the real end from a lost connection.
        set("keep-open", "yes")
        set("keep-open-pause", "no")
        set("ytdl", "no")
        set("cache", "yes")
        // Two players share the memory while one stands by.
        set("demuxer-max-bytes", options.standby ? "150MiB" : "300MiB")
        set("demuxer-max-back-bytes", "100MiB")
        #if os(tvOS)
        // Older Apple TVs (A12) drop frames on 4K with mpv's default high-quality scalers and
        // per-frame HDR peak detection. The "fast" profile keeps playback smooth.
        set("profile", "fast")
        set("hdr-compute-peak", "no")
        #endif
        set("network-timeout", "30")
        audioLanguages = options.audioLanguages
        set("alang", options.audioLanguages)
        set("audio-exclusive", "yes")
        if options.standby {
            set("pause", "yes")
            set("ao", "null")      // the audio session belongs to the player that's still going
            set("hr-seek", "no")   // stand on a whole picture, which starts again at once
        }

        set("subs-match-os-language", "no")
        autoSubtitles = options.autoSubtitles
        subtitleLanguages = options.subtitleLanguages
        if options.autoSubtitles {
            set("slang", options.subtitleLanguages)
            set("subs-fallback", "yes")
            // Full subtitles, not the track that only translates signs and foreign lines.
            set("subs-fallback-forced", "no")
        } else {
            set("sid", "no")
        }
        if startAt > 1 { set("start", String(format: "%.3f", startAt)) }

        guard mpv_initialize(h) >= 0 else {
            errorMessage = "Something went wrong starting playback."
            return
        }
        // Choose from mpv's own track IDs before decoding. On reconnect restoreTracks
        // preserves any manual selection, including an explicitly disabled track.
        if !options.isLive { mpv_hook_add(h, 0, "on_preloaded", 0) }
        hdrScreen = options.hdrScreen
        if options.hdrScreen { mpv_observe_property(h, 0, "video-params/gamma", MPV_FORMAT_STRING) }
        for field in Self.headerFields(headers) { command(["change-list", "http-header-fields", "append", field]) }

        mpv_observe_property(h, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 0, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 0, "container-fps", MPV_FORMAT_DOUBLE)
        #if os(iOS)
        mpv_observe_property(h, 0, "video-params/aspect", MPV_FORMAT_DOUBLE)
        #endif
        mpv_observe_property(h, 0, "track-list/count", MPV_FORMAT_NONE)
        mpv_observe_property(h, 0, "aid", MPV_FORMAT_NONE)
        mpv_observe_property(h, 0, "sid", MPV_FORMAT_NONE)
        startPictureWatch(h)

        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            Unmanaged<MPVPlayer>.fromOpaque(ctx).takeUnretainedValue().drainEvents()
        }, Unmanaged.passUnretained(self).toOpaque())

        source = Source(target: url.isFileURL ? url.path : url.absoluteString, isFile: url.isFileURL, isLive: options.isLive)
        withDrop { drop = DropWatch(startAt: startAt) }
        #if os(iOS)
        if options.pictureInPicture {
            startPictureInPictureRendering()
            commandQueue.sync {}   // before the file opens: Metal can't draw outside the app
        }
        #endif
        command(["loadfile", source.target, "replace"])
    }

    /// The request headers a stream needs, as mpv takes them: one "Name: value" each. (Added one at a time
    /// with change-list, so a value may contain commas.)
    static func headerFields(_ headers: [String: String]) -> [String] {
        headers.sorted { $0.key < $1.key }.compactMap { name, value in
            let field = "\(name): \(value)"
            return name.isEmpty || field.contains(where: \.isNewline) ? nil : field
        }
    }

    /// Stops playback and frees mpv off the main thread. Holds on to self until mpv is gone,
    /// so the wakeup callback never sees a freed object. `done` runs on the main thread once mpv is gone (and
    /// has let go of the audio).
    func shutdown(then done: (() -> Void)? = nil) {
        guard let h = mpv else { done?(); return }
        #if os(iOS)
        freePipRender()   // the renderer has to go before mpv itself
        live?.feed(false)
        isLive = false
        #endif
        mpv = nil
        pictureTimer?.cancel()
        mpv_set_wakeup_callback(h, nil, nil)
        // Picture and sound stop right away (a subtitle still downloading can't keep them going), and
        // anything mpv is loading for this file is dropped.
        var paused: Int32 = 1
        mpv_set_property_async(h, 0, "pause", MPV_FORMAT_FLAG, &paused)
        Self.asyncCommand(h, ["stop"])
        Self.destroyLater(h, after: commandQueue, on: eventQueue, keeping: output, then: done)
    }

    // MARK: Changing to a better stream

    /// Where a player that stands by is, and how much it has loaded from there.
    struct Standing {
        var place: Double
        var buffered: Double
        /// It has loaded all it will hold for now.
        var full: Bool
    }

    /// Nil while it's still opening, or on its way to another spot.
    func standing() async -> Standing? {
        await ask { h in
            guard !self.getFlag(h, "seeking"), self.getFlag(h, "vo-configured"), let place = self.getDouble(h, "time-pos") else { return nil }
            return Standing(place: place, buffered: self.getDouble(h, "demuxer-cache-duration") ?? 0,
                            full: self.getFlag(h, "demuxer-cache-idle"))
        }
    }

    /// Stands by further on instead.
    func standBy(at seconds: Double) {
        withDrop { drop.jumped(to: seconds) }
        inLine { h in self.run(h, ["seek", String(format: "%.3f", seconds), "absolute+keyframes"]) }
    }

    /// Stops the picture and the sound where they are, and lets go of the audio session. `done` runs on the main
    /// thread once that's so: letting go of it later would silence the player that takes over.
    func letGo(then done: @escaping () -> Void) {
        inLine({ h in
            mpv_set_property_string(h, "pause", "yes")
            mpv_set_property_string(h, "ao", "null")
        }, then: done)
    }

    /// Takes the audio session back after `letGo`, when nothing took over after all.
    func carryOn() {
        inLine { h in
            mpv_set_property_string(h, "ao", "")
            mpv_set_property_string(h, "pause", "no")
        }
    }

    /// Goes on from where it stood by, with sound.
    func takeOver(from place: Double, speed: Double) {
        paused = false   // now, so the controls that come up with it never show it as paused
        inLine { h in
            mpv_set_property_string(h, "hr-seek", "default")
            mpv_set_property_string(h, "demuxer-max-bytes", "300MiB")
            if speed != 1 { mpv_set_property_string(h, "speed", String(format: "%.3f", speed)) }
            mpv_set_property_string(h, "ao", "")
            // The sound output is new: picture and sound start together from the picture it stands on.
            self.run(h, ["seek", String(format: "%.3f", place + 0.1), "absolute+keyframes"])
            mpv_set_property_string(h, "pause", "no")
        }
    }

    /// The languages of the sound and the subtitles that are on.
    struct TracksOn: Equatable {
        var audio: String?
        /// Subtitles are showing, in this language when the file names it.
        var subtitles = false
        var subtitleLanguage: String?
        /// The sound was picked by hand from the film's extras (a commentary).
        var isAside = false
    }

    func tracksOn() async -> TracksOn {
        await ask { h in
            var out = TracksOn()
            for i in 0..<max(0, self.getInt(h, "track-list/count")) where self.getFlag(h, "track-list/\(i)/selected") {
                let language = self.getString(h, "track-list/\(i)/lang")
                switch self.getString(h, "track-list/\(i)/type") {
                case "audio":
                    out.audio = language
                    out.isAside = ProbedFile.Audio(codec: "", channels: 0, profile: nil, title: self.getString(h, "track-list/\(i)/title"),
                                                   isExtra: self.getFlag(h, "track-list/\(i)/visual-impaired")).isAside
                case "sub":
                    out.subtitles = true
                    out.subtitleLanguage = language
                default: break
                }
            }
            return out
        } ?? TracksOn()
    }

    /// Seconds loaded ahead, and whether that's all it will hold for now.
    func loadedAhead() async -> (seconds: Double, full: Bool) {
        await ask { h in (self.getDouble(h, "demuxer-cache-duration") ?? 0, self.getFlag(h, "demuxer-cache-idle")) } ?? (0, false)
    }

    /// What it's really showing and playing.
    func facts() async -> StreamFacts? {
        await ask { h in
            var out = StreamFacts()
            out.engine = "Universal Engine"
            out.width = self.getInt(h, "video-params/w")
            out.height = self.getInt(h, "video-params/h")
            out.videoCodec = self.getString(h, "video-format") ?? ""
            out.transfer = self.getString(h, "video-params/gamma") ?? ""
            out.showsHDR = self.hdrScreen
            out.framesPerSecond = self.getDouble(h, "container-fps") ?? 0
            out.size = Int64(self.getInt(h, "file-size"))
            let length = self.getDouble(h, "duration") ?? 0
            if out.size > 0, length > 1 { out.bitrate = Double(out.size) * 8 / length }
            out.audioCodec = self.getString(h, "audio-codec-name") ?? ""
            out.audioProfile = self.getString(h, "current-tracks/audio/codec-profile") ?? ""
            out.audioChannels = self.getInt(h, "audio-params/channel-count")
            if let language = self.getString(h, "current-tracks/audio/lang"), let code = LanguageCode.canonical(language) {
                out.audioLanguage = Locale.current.localizedString(forLanguageCode: code) ?? ""
            }
            out.buffered = self.getDouble(h, "demuxer-cache-duration") ?? 0
            return out
        }
    }

    /// Asks mpv off the main thread, in line with the commands sent to it. Nil once it has closed.
    private func ask<T>(_ question: @escaping (OpaquePointer) -> T?) async -> T? {
        guard let h = mpv else { return nil }
        return await withCheckedContinuation { answer in
            commandQueue.async { answer.resume(returning: self.mpv == h ? question(h) : nil) }
        }
    }

    private func inLine(_ work: @escaping (OpaquePointer) -> Void, then done: (() -> Void)? = nil) {
        guard let h = mpv else { done?(); return }
        commandQueue.async {
            if self.mpv == h { work(h) }
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    // MARK: Controls

    func togglePause() { setFlag("pause", !paused) }
    func play() { setFlag("pause", false) }
    func pause() { setFlag("pause", true) }

    func seek(to seconds: Double) {
        let target = max(0, seconds)
        position = target
        leaveEnd()
        // While the connection is lost, the stream opens again at the new spot instead.
        let waiting = withDrop { drop.jumped(to: target); return lost }
        if !waiting { command(["seek", String(format: "%.3f", target), "absolute+exact"]) }
    }

    func skip(_ seconds: Double) {
        leaveEnd()
        let (target, waiting) = withDrop {
            let limit = duration > 1 ? duration - 1 : .greatestFiniteMagnitude
            drop.jumped(to: min(drop.place + seconds, max(limit, drop.place)))
            return (drop.place, lost)
        }
        if waiting {
            position = target
        } else {
            command(["seek", String(format: "%.3f", seconds), "relative"])
        }
    }

    /// A jump away from the end: Play pressed right after it counts.
    private func leaveEnd() { eventQueue.async { self.atEnd = false } }

    func setSpeed(_ value: Double) {
        guard let h = mpv else { return }
        var v = value
        mpv_set_property(h, "speed", MPV_FORMAT_DOUBLE, &v)
    }

    func selectAudio(_ id: Int) { setString("aid", String(id)) }
    func selectSubtitle(_ id: Int?) {
        // The viewer's own choice (Off included) is never changed by subtitles that arrive later.
        eventQueue.async {
            self.wantedSubtitles = []
            self.autoSubtitles = false
        }
        setString("sid", id.map(String.init) ?? "no")
    }

    /// Adds an addon's subtitles to the menu, a few per language. With Subtitles on, the first one in the
    /// viewer's language comes on, unless the file already shows its own.
    func addSubtitles(_ subtitles: [AddonSubtitle]) {
        var perLanguage: [String: Int] = [:]
        let picked = subtitles.compactMap { sub -> ExternalSubtitle? in
            let count = perLanguage[sub.lang, default: 0] + 1
            guard count <= 3 else { return nil }
            perLanguage[sub.lang] = count
            let name = Locale.current.localizedString(forLanguageCode: sub.lang) ?? sub.lang
            return ExternalSubtitle(url: sub.url.absoluteString, title: "\(name) \(count)", language: sub.lang)
        }
        eventQueue.async {
            guard let h = self.mpv, !picked.isEmpty else { return }
            self.externals = picked
            if self.autoSubtitles {
                self.wantedSubtitles = LanguageCode.order(picked.map(\.language), for: self.subtitleLanguages)
                    .map { picked[$0].url }
                self.subtitleWaits = 0
            }
            self.loadExternals(h)
        }
    }

    /// mpv downloads each one on its own thread (an async command), so nothing waits on them, and closing the
    /// player simply drops any that haven't finished. The answer comes back in `process`, with the place in
    /// `externals` as its number.
    private func loadExternals(_ h: OpaquePointer) {
        failedSubtitles = []
        for (i, sub) in externals.enumerated() {
            Self.asyncCommand(h, ["sub-add", sub.url, sub.url == kept.addonSubtitle ? "select" : "auto",
                                  sub.title, sub.language], reply: Self.subtitleReply + UInt64(i))
        }
    }
    private static let subtitleReply: UInt64 = 1000

    /// With Subtitles on: the file's own full subtitles in the viewer's language. (Left alone, mpv can settle on
    /// a forced track, which only translates signs and foreign lines, or on none.)
    private func showOwnSubtitle(_ h: OpaquePointer) {
        guard autoSubtitles else { return }
        var ids: [Int] = [], languages: [String?] = []
        for i in 0..<max(0, getInt(h, "track-list/count")) where getString(h, "track-list/\(i)/type") == "sub" {
            let title = (getString(h, "track-list/\(i)/title") ?? "").lowercased()
            if getFlag(h, "track-list/\(i)/external") || getFlag(h, "track-list/\(i)/forced")
                || title.contains("forced") || title.contains("commentary") { continue }
            // The file's default track goes first among those in the same language.
            let place = getFlag(h, "track-list/\(i)/default") ? 0 : ids.count
            ids.insert(getInt(h, "track-list/\(i)/id"), at: place)
            languages.insert(getString(h, "track-list/\(i)/lang"), at: place)
        }
        if let best = LanguageCode.order(languages, for: subtitleLanguages).first {
            mpv_set_property_string(h, "sid", String(ids[best]))
        }
    }

    /// Turns on the best addon subtitle in the viewer's language that has loaded, waiting a few seconds for a
    /// better one that's still loading.
    private func showWantedSubtitle(_ h: OpaquePointer, patient: Bool = true) {
        guard !wantedSubtitles.isEmpty else { return }
        var loaded: [String: Int] = [:]
        for i in 0..<max(0, getInt(h, "track-list/count")) where getString(h, "track-list/\(i)/type") == "sub" {
            if getFlag(h, "track-list/\(i)/selected") {
                // Already showing one that will do: in the viewer's language, or with none given.
                let language = getString(h, "track-list/\(i)/lang")
                let fits = LanguageCode.canonical(language) == nil || LanguageCode.rank(language, in: subtitleLanguages) != nil
                if fits, !getFlag(h, "track-list/\(i)/forced") { wantedSubtitles = []; return }
            }
            if let link = getString(h, "track-list/\(i)/external-filename") { loaded[link] = getInt(h, "track-list/\(i)/id") }
        }
        for link in wantedSubtitles {
            if let id = loaded[link] {
                wantedSubtitles = []
                mpv_set_property_string(h, "sid", String(id))
                return
            }
            if patient, !failedSubtitles.contains(link) { return }
        }
    }

    /// Hands a command to mpv without waiting for it. mpv copies the arguments before this returns.
    private static func asyncCommand(_ h: OpaquePointer, _ args: [String], reply: UInt64 = 0) {
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for ptr in cargs where ptr != nil { free(UnsafeMutablePointer(mutating: ptr)) } }
        _ = mpv_command_async(h, reply, &cargs)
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
        #if os(iOS)
        defer { fitSubtitles() }
        #endif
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

    #if os(iOS)
    /// The film's width by its height, once known. Main thread.
    private var aspect: Double = 0

    /// Subtitles look the same size in every film on this screen. Main thread.
    private func fitSubtitles() {
        let side = Double(layer.bounds.width)
        guard let h = mpv, let size = MediaRules.subtitleSize(width: side * (1 - 2 * margins.x), height: side * (1 - 2 * margins.y),
                                                              aspect: aspect) else { return }
        // Without waiting for it: while a film opens, mpv may itself be waiting for the main thread.
        var value = size
        mpv_set_property_async(h, 0, "sub-font-size", MPV_FORMAT_DOUBLE, &value)
    }
    #endif

    private func applyMargins(_ apply: (String, String) -> Void) {
        let x = String(format: "%.5f", margins.x), y = String(format: "%.5f", margins.y)
        apply("video-margin-ratio-left", x)
        apply("video-margin-ratio-right", x)
        apply("video-margin-ratio-top", y)
        apply("video-margin-ratio-bottom", y)
    }

    /// MoltenVK can't draw while the app is in the background; turn video off and back on. In line with the
    /// switches to and from Picture in Picture; off has happened when this returns.
    func setVideoEnabled(_ enabled: Bool) {
        guard let h = mpv else { return }
        let change = {
            guard self.mpv == h else { return }
            _ = mpv_set_property_string(h, "vid", enabled ? "auto" : "no")
        }
        if enabled { commandQueue.async(execute: change) } else { commandQueue.sync(execute: change) }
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
    // mpv normally draws straight into the Metal layer, which iOS can't float in a PiP window. While PiP is on, each
    // picture also goes to MPVPictureInPicture just as it was decoded, and the Metal drawing rests: nothing in the
    // video stops or starts, so there's no pause either way (LiveOutput).
    // A player that opens while the window is up (the next episode) has no Metal output yet, and can't get one outside
    // the app. There, mpv's software renderer makes the frames until PiP ends and mpv switches to the Metal output.

    #if os(iOS)
    /// Called on a background queue with each new frame while PiP rendering is on.
    var onPipFrame: ((CVPixelBuffer) -> Void)?
    private var pipRender: OpaquePointer?
    private let pipQueue = DispatchQueue(label: "matinee.mpv.pip", qos: .userInteractive)
    private var pipPool: CVPixelBufferPool?
    private var pipPoolSize = (0, 0)
    private let pipAPI = strdup("sw")
    private let pipFormat = strdup("bgra")
    /// Frames for the small window are at most this wide, which keeps it sharp without much CPU; more once they
    /// fill the screen. On pipQueue, like the two below.
    private var pipWidth = 1280
    private var lastFullFrame: Double?
    private var whenToLeave: (() -> Void)?
    /// Main thread. The latest wish to leave Picture in Picture counts.
    private var leaving = 0
    /// Main thread: going back to the Metal output, and a new window opened before that was done.
    private(set) var isSwitchingBack = false
    private var startsAgain = false

    private var live: LiveOutput?
    /// The window gets its pictures from the output that also draws the full screen. Main thread, like the two below.
    private(set) var isLive = false
    private(set) var isResting = false
    /// How many pictures Metal had drawn when it last went on.
    private var drawnBefore: Int64 = 0

    var isRenderingForPip: Bool { isLive || pipRender != nil }
    /// A small window is what the frames are for, and not just until the Metal output is back.
    var isStayingInPip: Bool { startsAgain || isLive || (pipRender != nil && !isSwitchingBack) }

    /// The finger is swiping up: the layer the window opens from shows the video itself from now on.
    func warmUpForPip() {
        guard !isRenderingForPip else { return }
        live?.feed(true)
    }

    /// No window came of it.
    func coolDownFromPip() {
        guard !isLive else { return }
        live?.feed(false)
    }

    /// The window is up: nothing sees the Metal layer, and outside the app it can't be drawn into.
    func restMetal() {
        guard isLive, !isResting else { return }
        isResting = true
        live?.rest(true)
    }

    /// The window is on its way back into the app: by the time it's there, so is the full picture.
    func wakeMetal() {
        guard isLive, isResting, let live else { return }
        isResting = false
        drawnBefore = live.drawn
        live.rest(false)
    }

    /// `done` runs on the main thread once the Metal layer, just woken, shows the video of right now.
    func whenMetalShows(_ done: @escaping () -> Void) {
        let started = Date()
        func look() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                guard let self, self.isLive, !self.isResting, let live = self.live else { return }
                let new = live.drawn - self.drawnBefore, waited = Date().timeIntervalSince(started)
                // The next one starting means the one before is on screen. Paused, there's only one.
                guard new >= 2 || (new == 1 && waited > 0.15) || waited > 1.5 else { look(); return }
                done()
            }
        }
        look()
    }

    private func leaveLive(_ done: @escaping () -> Void) {
        wakeMetal()
        leaving += 1
        let request = leaving
        whenMetalShows { [weak self] in
            guard let self, self.leaving == request else { return }
            self.isLive = false
            self.live?.feed(false)
            done()
        }
    }

    /// One still frame of the current video for the PiP layer, without leaving the Metal output.
    /// With a frame already in place, iOS can start PiP by itself when the app is swiped away.
    func capturePipPreview() {
        pipQueue.async {
            guard self.pipRender == nil, let h = self.mpv else { return }
            if self.live?.showNow() == true { return }
            guard let buffer = self.snapshot(h) ?? self.blackFrame(h) else { return }
            self.onPipFrame?(buffer)
        }
    }

    /// For a picture mpv can't copy: the window opens on black, and the video follows at once.
    private func blackFrame(_ h: OpaquePointer) -> CVPixelBuffer? {
        let dw = getInt(h, "dwidth"), dh = getInt(h, "dheight")
        guard dw > 16, dh > 16 else { return nil }
        let width = min(dw, 1280) & ~1
        guard let buffer = pipBuffer(width: width, height: max(2, (width * dh / dw) & ~1)) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var dst = vImage_Buffer(data: CVPixelBufferGetBaseAddress(buffer), height: vImagePixelCount(CVPixelBufferGetHeight(buffer)),
                                width: vImagePixelCount(CVPixelBufferGetWidth(buffer)), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        var black: [UInt8] = [0, 0, 0, 255]
        return vImageBufferFill_ARGB8888(&dst, &black, vImage_Flags(kvImageNoFlags)) == kvImageNoError ? buffer : nil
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
        if isSwitchingBack { startsAgain = true; return }
        guard let h = mpv, pipRender == nil, !isLive else { return }
        if let live, live.showNow() {
            leaving += 1
            isLive = true
            isResting = false
            drawnBefore = live.drawn
            live.feed(true)
            return
        }
        var params = [
            mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(pipAPI)),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
        ]
        var ctx: OpaquePointer?
        guard mpv_render_context_create(&ctx, h, &params) >= 0, let ctx else { return }
        pipRender = ctx
        pipQueue.async {
            self.pipWidth = 1280
            self.lastFullFrame = nil
        }
        mpv_render_context_set_update_callback(ctx, { raw in
            guard let raw else { return }
            Unmanaged<MPVPlayer>.fromOpaque(raw).takeUnretainedValue().pipFrameMayBeReady()
        }, Unmanaged.passUnretained(self).toOpaque())
        let hwdec = hardwareDecoding
        commandQueue.async {
            guard self.mpv == h else { return }
            self.changeOutput(h) {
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
    }

    /// Changes how the picture gets out with the picture off, so the sound plays on and no time is lost. Changed
    /// while it's on, mpv stops the sound too and starts both again from the last full frame, once per setting.
    private func changeOutput(_ h: OpaquePointer, thenShow: Bool = true, _ change: () -> Void) {
        let video = getString(h, "vid") ?? "auto"
        mpv_set_property_string(h, "vid", "no")
        change()
        if thenShow { mpv_set_property_string(h, "vid", video) }
    }

    /// The small window has closed into the app. Its frames go on, filling the screen, until a good moment to
    /// go back to the Metal output. The new output needs the film's last full frame and everything since, and mpv
    /// goes back at least a second for it: just over a second after one is when the least has to be caught up.
    /// `drawn` runs on the main thread once the Metal layer shows the video.
    func leavePictureInPicture(drawn: @escaping () -> Void) {
        if isLive { leaveLive(drawn); return }
        leaving += 1
        let request = leaving
        let leave: () -> Void = { [weak self] in
            guard let self, self.leaving == request else { return }
            self.leaving += 1
            self.stopPictureInPictureRendering(showing: true, drawn: drawn)
        }
        if paused { leave(); return }
        pipQueue.async {
            self.pipWidth = 1920
            self.whenToLeave = { DispatchQueue.main.async(execute: leave) }
        }
        // Films have a full frame every 10 seconds or so at most.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: leave)
    }

    /// A new window opened before that: the frames are for it now.
    func stayInPictureInPicture() {
        leaving += 1
        pipQueue.async {
            self.whenToLeave = nil
            self.pipWidth = 1280
        }
    }

    /// On pipQueue, after each frame.
    private func leaveIfDue(_ h: OpaquePointer) {
        guard let now = getDouble(h, "time-pos") else { return }
        let kind = getString(h, "video-frame-info/picture-type")
        if kind == "I" { lastFullFrame = now }
        if let last = lastFullFrame, last > now { lastFullFrame = nil }   // went back in the video
        guard let leave = whenToLeave else { return }
        let since = lastFullFrame.map { now - $0 }
        // A file that doesn't say which frames are full ones has no better moment than now.
        guard kind == nil || since.map({ $0 >= 1.15 && $0 < 2 }) == true else { return }
        whenToLeave = nil
        leave()
    }

    /// `showing` is false when the window was closed outside the app: the picture stays off until
    /// `setVideoEnabled(true)`, since Metal can't draw there.
    func stopPictureInPictureRendering(showing: Bool, drawn: (() -> Void)? = nil) {
        startsAgain = false
        if isLive {
            if showing { leaveLive { drawn?() }; return }
            leaving += 1
            isLive = false
            live?.feed(false)
            setVideoEnabled(false)   // closes the Metal output, so nothing is drawn when it's woken
            isResting = false
            live?.rest(false)
            return
        }
        guard let h = mpv, pipRender != nil else { drawn?(); return }
        let hwdec = hardwareDecoding
        leaving += 1
        isSwitchingBack = true
        pipQueue.async { self.whenToLeave = nil }
        commandQueue.async {
            guard self.mpv == h else { return }
            self.changeOutput(h, thenShow: showing) {
                self.applyMargins { name, value in mpv_set_property_string(h, name, value) }
                mpv_set_property_string(h, "vo", "gpu-next")
                mpv_set_property_string(h, "hwdec", hwdec ? "videotoolbox" : "no")
                self.pipQueue.sync { self.freePipRenderOnQueue() }
            }
            self.onMain {
                self.isSwitchingBack = false
                if self.startsAgain {
                    self.startsAgain = false
                    self.startPictureInPictureRendering()
                }
            }
            if let drawn { self.whenDrawn(h, until: Date().addingTimeInterval(5), drawn) }
        }
    }

    /// Waits for the new output's first picture, on the queue that frees mpv, so the handle is still valid.
    private func whenDrawn(_ h: OpaquePointer, until: Date, _ done: @escaping () -> Void) {
        eventQueue.asyncAfter(deadline: .now() + 0.02) {
            guard self.mpv == h else { return }
            if self.getString(h, "video-frame-info/interlaced") != nil || Date() > until {
                // Known a moment before it's on screen; until then the layer shows the picture from before the window.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: done)
            } else {
                self.whenDrawn(h, until: until, done)
            }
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
        let width = min(dw, pipWidth) & ~1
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
        labelColors(of: buffer, h)
        onPipFrame?(buffer)
        leaveIfDue(h)
    }

    /// mpv's software renderer hands over HDR colors as they are in the file. Without a label iOS takes them for
    /// ordinary ones, and the film looks gray.
    private func labelColors(of buffer: CVPixelBuffer, _ h: OpaquePointer) {
        let transfer: CFString
        switch getString(h, "video-params/gamma") {
        case "pq": transfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case "hlg": transfer = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: return
        }
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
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
        if let buffer { CVBufferRemoveAllAttachments(buffer) }   // it may have held an HDR frame before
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
        run(h, args)
    }

    private func run(_ h: OpaquePointer, _ args: [String]) {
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
        return mpv_get_property(h, name, MPV_FORMAT_DOUBLE, &v) >= 0 && v.isFinite ? v : nil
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
                if let v = double(prop) { moved(to: v) }
            case "duration":
                if let v = double(prop) {
                    length = v
                    onMain { self.duration = v }
                }
            case "speed":
                if let v = double(prop) { onMain { self.speed = v } }
            case "container-fps":
                if let v = double(prop) { onMain { self.videoFrameRate = v } }
            case "pause":
                guard let v = flag(prop) else { break }
                if !v, atEnd {
                    mpv_set_property_string(h, "pause", "yes")   // nothing left to play: stay paused there
                } else {
                    onMain { self.paused = v }
                }
            case "paused-for-cache":
                if let v = flag(prop), !isLost { onMain { self.buffering = v } }
            case "eof-reached":
                guard let v = flag(prop) else { break }
                if v {
                    fileEnded(h)
                } else {
                    atEnd = false
                    onMain { self.ended = false }
                }
            #if os(iOS)
            case "video-params/aspect":
                if let v = double(prop) {
                    onMain {
                        self.aspect = v
                        self.fitSubtitles()
                    }
                }
            #endif
            case "track-list/count", "aid", "sid":
                refreshTracks(h)
            case "video-params/gamma":
                // Observed only on an HDR screen.
                if let gamma = getString(h, "video-params/gamma") { showHDR(["pq", "hlg"].contains(gamma), h) }
            default:
                break
            }
        case MPV_EVENT_HOOK:
            guard let data = event.data else { return }
            // A stream opened again after a lost connection keeps the tracks it had (`restoreTracks`).
            if !reopening { chooseTracks(h) }
            mpv_hook_continue(h, data.assumingMemoryBound(to: mpv_event_hook.self).pointee.id)
        case MPV_EVENT_FILE_LOADED:
            if reopening {
                reopening = false
                reopened = true
                restoreTracks(h)
            } else {
                showOwnSubtitle(h)
            }
            refreshTracks(h)
            onMain { self.onFileLoaded?() }
        case MPV_EVENT_PLAYBACK_RESTART:
            playbackRestarted(h)
        case MPV_EVENT_END_FILE:
            guard let data = event.data else { return }
            let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
            if end.reason == MPV_END_FILE_REASON_ERROR { openingFailed(h, error: end.error) }
        case MPV_EVENT_COMMAND_REPLY:
            guard event.reply_userdata >= Self.subtitleReply else { return }
            let i = Int(event.reply_userdata - Self.subtitleReply)
            if event.error < 0, externals.indices.contains(i) { failedSubtitles.insert(externals[i].url) }
            showWantedSubtitle(h)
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

    // MARK: A lost connection
    //
    // When the connection drops, mpv tries again for about 11 seconds, then takes it for the end of the file:
    // it plays what it has and stops, and nothing makes it go on. So an end that comes too early opens the
    // stream again at the same spot, as soon as there's a network, for a couple of minutes at most.

    private func withDrop<T>(_ work: () -> T) -> T {
        dropLock.lock()
        defer { dropLock.unlock() }
        return work()
    }

    private var isLost: Bool { withDrop { lost } }

    private func moved(to time: Double) {
        guard withDrop({ drop.moved(to: time, duration: length) }) else { return }
        onMain { self.position = time }
    }

    /// The picture is there: the file opened, or a jump landed.
    private func playbackRestarted(_ h: OpaquePointer) {
        queueStarted = true
        let back = reopened
        reopened = false
        if !back, isLost { return }   // the old file, still waiting where it stopped
        let elsewhere = withDrop { () -> Double? in
            guard back else {
                drop.landed()
                return nil
            }
            lost = false
            internetDown = false
            // The viewer jumped somewhere else while the stream was opening again: go there.
            if !source.isLive, abs(drop.place - reopenedAt) > 1 { return drop.place }
            drop.landed()
            return nil
        }
        if let elsewhere {
            run(h, ["seek", String(format: "%.3f", elsewhere), "absolute+exact"])
        } else if let time = getDouble(h, "time-pos") {
            moved(to: time)
        }
        onMain {
            self.buffering = false
            self.reconnecting = false
            self.started = true
        }
    }

    /// mpv has nothing left to play: the end of the video, or of what it got before the connection dropped.
    private func fileEnded(_ h: OpaquePointer) {
        guard !queueFailed else { return }
        // A live channel whose playlist is finished is a recording now, with a real end.
        let live = source.isLive && !(getFlag(h, "seekable") && !getFlag(h, "partially-seekable"))
        let (over, first) = withDrop { (drop.isOver(duration: length, isLive: live), drop.tries == 0) }
        if source.isFile || over {
            atEnd = true
            mpv_set_property_string(h, "pause", "yes")
            onMain {
                self.buffering = false
                self.ended = true
            }
            return
        }
        if first { keepTracks(h) }
        waitForConnection(h)
    }

    /// The stream didn't open. With no internet that says nothing about it, and one that was already playing
    /// gets a few more tries.
    private func openingFailed(_ h: OpaquePointer, error: Int32) {
        reopening = false
        if source.isFile {
            fail(.notVideo, Self.cantPlay)
        } else if isLost {
            waitForConnection(h)
        } else if error == MPV_ERROR_LOADING_FAILED.rawValue {
            checkInternet(h) { reached in
                if reached { self.fail(.connection, Self.cantPlay) } else { self.waitForConnection(h) }
            }
        } else {
            fail(.notVideo, Self.cantPlay)
        }
    }
    private static let cantPlay = "This stream couldn't be played."

    private func waitForConnection(_ h: OpaquePointer) {
        guard let wait = withDrop({ lost = true; return drop.wait }) else {
            // The last try failed too. But that isn't the stream's doing while the internet is what's missing.
            nextTry = .distantFuture
            checkInternet(h) { reached in
                if reached { self.fail(.connection, "The connection to this stream was lost.") }
            }
            return
        }
        nextTry = Date().addingTimeInterval(wait)
        onMain {
            self.buffering = true
            self.reconnecting = true
        }
        checkInternet(h)
        reopenIfDue(h)
    }

    /// Asks whether the internet answers, and keeps the answer in `internetDown`.
    private func checkInternet(_ h: OpaquePointer, then done: ((Bool) -> Void)? = nil) {
        guard !checkingInternet || done != nil else { return }
        checkingInternet = true
        Task { [weak self] in
            let reached = await NetworkStatus.shared.reachesInternet()
            guard let self else { return }
            self.eventQueue.async {
                guard self.mpv == h else { return }
                self.checkingInternet = false
                self.internetDown = !reached
                done?(reached)
            }
        }
    }

    /// Opens the stream again where playback was. Also asked every 2 seconds, by the picture watchdog's timer.
    private func reopenIfDue(_ h: OpaquePointer) {
        guard isLost, !reopening, !queueFailed else { return }
        guard NetworkStatus.shared.isOnline, !internetDown else {
            wasOffline = true
            if internetDown { checkInternet(h) }
            return
        }
        if wasOffline {
            wasOffline = false
            nextTry = .distantPast
            withDrop { drop.networkReturned() }
        }
        guard Date() >= nextTry else { return }
        reopening = true
        reopened = false
        reopenedAt = withDrop { drop.triedAgain(); return drop.place }
        mpv_set_property_string(h, "start", source.isLive || reopenedAt < 1 ? "none" : String(format: "%.3f", reopenedAt))
        run(h, ["loadfile", source.target, "replace"])
    }

    private func fail(_ why: StreamFailure, _ message: String) {
        queueFailed = true
        withDrop { lost = false }
        onMain {
            self.buffering = false
            self.reconnecting = false
            guard self.errorMessage == nil else { return }
            self.failure = why
            self.errorMessage = message
        }
    }

    /// Sends an HDR picture to the screen as it is. (mpv can't tell what an Apple screen can do, so left alone it
    /// converts it to ordinary colors.) Ordinary video stays as it was.
    private func showHDR(_ on: Bool, _ h: OpaquePointer) {
        guard mpv_set_property_string(h, "target-colorspace-hint", on ? "yes" : "auto") >= 0 else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // MoltenVK does this on the Mac only. Without it everything brighter than white is cut off. iOS fits the
        // film's brightest point to what the screen can show at the moment.
        let peaks = ["max-cll", "max-luma"].compactMap { getDouble(h, "video-params/\($0)") }.filter { $0 >= 100 && $0 <= 10_000 }
        let range = CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: Float(peaks.max() ?? 1000), opticalOutputScale: 10_000)
        let layer = layer
        onMain {
            layer.wantsExtendedDynamicRangeContent = on
            layer.edrMetadata = on ? range : nil
        }
        #endif
    }

    /// Choose the soundtrack from mpv's own list and use the HDR10 base layer for
    /// Blu-ray Dolby Vision profile 7. mpv cannot play its enhancement layer.
    private func chooseTracks(_ h: OpaquePointer) {
        var ids: [Int] = [], sounds: [ProbedFile.Audio] = [], programs: Set<Int> = []
        for i in 0..<max(0, getInt(h, "track-list/count")) {
            let track = "track-list/\(i)"
            switch getString(h, "\(track)/type") {
            case "audio":
                let id = getInt(h, "\(track)/id")
                guard id > 0, !getFlag(h, "\(track)/external") else { continue }
                ids.append(id)
                programs.insert(getInt(h, "\(track)/program-id"))
                sounds.append(ProbedFile.Audio(
                    codec: getString(h, "\(track)/codec") ?? "", channels: getInt(h, "\(track)/demux-channel-count"),
                    profile: getString(h, "\(track)/codec-profile"), language: getString(h, "\(track)/lang"),
                    title: getString(h, "\(track)/title"), isDefault: getFlag(h, "\(track)/default"),
                    isExtra: getFlag(h, "\(track)/visual-impaired") || getFlag(h, "\(track)/hearing-impaired")))
            case "video" where getInt(h, "\(track)/dolby-vision-profile") == 7:
                mpv_set_property_string(h, "vf", "format:dolbyvision=no")
            default:
                break
            }
        }
        // A live stream's sound belongs to one of its picture qualities; mpv keeps those together.
        guard sounds.count > 1, programs.count == 1,
              getString(h, "file-format")?.contains("hls") != true, getString(h, "file-format")?.contains("dash") != true,
              let best = SoundChoice.best(sounds, languages: audioLanguages) else { return }
        mpv_set_property_string(h, "aid", String(ids[best]))
    }

    private func keepTracks(_ h: OpaquePointer) {
        kept = KeptTracks(audio: "no", subtitle: "no")
        for i in 0..<max(0, getInt(h, "track-list/count")) where getFlag(h, "track-list/\(i)/selected") {
            let id = String(getInt(h, "track-list/\(i)/id"))
            switch getString(h, "track-list/\(i)/type") {
            case "audio": kept.audio = id
            case "sub":
                if getFlag(h, "track-list/\(i)/external") {
                    kept.addonSubtitle = getString(h, "track-list/\(i)/external-filename")
                } else {
                    kept.subtitle = id
                }
            default: break
            }
        }
    }

    private func restoreTracks(_ h: OpaquePointer) {
        if let audio = kept.audio { mpv_set_property_string(h, "aid", audio) }
        if let subtitle = kept.subtitle { mpv_set_property_string(h, "sid", subtitle) }
        loadExternals(h)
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
        reopenIfDue(h)
        if !wantedSubtitles.isEmpty, !externals.isEmpty {
            subtitleWaits += 1
            if subtitleWaits > 2 { showWantedSubtitle(h, patient: false) }
        }
        // Not started after 20 seconds, or stuck loading for 20 seconds while playing: the players
        // switch to a backup when there is one, at the same spot. Reported again after each recovery.
        let userPaused = getFlag(h, "pause"), seeking = getFlag(h, "seeking")
        let notStarted = !queueStarted && !queueFailed
        // With no internet, another stream couldn't do better.
        let offline = !source.isFile && (!NetworkStatus.shared.isOnline || internetDown)
        if !userPaused, !seeking, !offline, notStarted || isLost || getFlag(h, "paused-for-cache") {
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
        #if os(iOS)
        // The Picture in Picture window has its own way of drawing: this check goes on when that's over.
        if isRenderingForPip {
            pictureWatch.lastPosition = nil
            pictureWatch.strikes = 0
            return
        }
        #endif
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
            mpv_set_property_string(h, "pause", "yes")
            fail(.cantShow, "This stream has no sound on this device.")
            return
        }
        let fps = getDouble(h, "container-fps").flatMap { $0 > 1 ? $0 : nil } ?? 24
        let noOutput = getString(h, "vid") == "no" || !getFlag(h, "vo-configured")
        let shownTooFew = getDouble(h, "estimated-vf-fps").map { $0 < fps * 0.25 } ?? false
        let droppingMost = Double(drops - pictureWatch.lastDrops) > fps * advanced * 0.5
        pictureWatch.strikes = (noOutput || shownTooFew || droppingMost) ? pictureWatch.strikes + 1 : 0
        guard pictureWatch.strikes >= 2 else { return }
        pictureWatch.done = true
        mpv_set_property_string(h, "pause", "yes")
        fail(.cantShow, "This stream has no picture on this device.")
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
            let external = getFlag(h, "\(p)/external")
            let forced = getFlag(h, "\(p)/forced")
            switch type {
            case "audio":
                audio.append(MPVTrack(id: id, title: Self.label(lang: lang, title: title, forced: false, fallback: "Audio"),
                                      selected: selected))
            case "sub":
                // Addon subtitles arrive titled "English 1", "English 2": the language says it all.
                subs.append(MPVTrack(id: id, title: Self.label(lang: lang, title: external ? nil : title, forced: forced,
                                                               fallback: "Subtitles"),
                                     selected: selected))
            default:
                break
            }
        }
        audio = Self.numbered(audio)
        subs = Self.numbered(subs)
        onMain {
            self.audioTracks = audio
            self.subtitleTracks = subs
            #if os(iOS)
            self.live?.drawSubtitles(subs.contains(where: \.selected))
            #endif
        }
    }

    /// "English", "English 2", "English 3" where several tracks would read the same.
    private static func numbered(_ tracks: [MPVTrack]) -> [MPVTrack] {
        let totals = Dictionary(tracks.map { ($0.title, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return tracks.map { track in
            guard totals[track.title, default: 0] > 1 else { return track }
            let n = seen[track.title, default: 0] + 1
            seen[track.title] = n
            return MPVTrack(id: track.id, title: n == 1 ? track.title : "\(track.title) \(n)", selected: track.selected)
        }
    }

    /// A track's menu name: just its language ("English", "Spanish"). The embedded title is often the
    /// release's file name, so it's only read for a few words that matter: Commentary, Forced, SDH.
    /// A track with no language uses a short title when it has one, otherwise `fallback`.
    static func label(lang: String?, title: String?, forced: Bool, fallback: String) -> String {
        let lower = (title ?? "").lowercased()
        var tags: [String] = []
        if lower.contains("commentary") { tags.append("Commentary") }
        if forced || lower.contains("forced") { tags.append("Forced") }
        if lower.contains("sdh") || lower.contains("hearing impaired") || lower.range(of: #"(^|[^a-z])cc([^a-z]|$)"#, options: .regularExpression) != nil {
            tags.append("SDH")
        }
        var name: String
        if let lang, !lang.isEmpty, !["und", "unk", "mis", "zxx"].contains(lang.lowercased()) {
            // "pt-BR" keeps its region ("Portuguese (Brazil)") so two variants stay apart.
            let regional = lang.contains("-") || lang.contains("_") ? Locale.current.localizedString(forIdentifier: lang) : nil
            // "fre" and "pob" (subtitle sites' own codes) read "French" and "Portuguese".
            name = regional ?? Locale.current.localizedString(forLanguageCode: LanguageCode.canonical(lang) ?? lang)
                ?? lang.uppercased()
        } else if let title, !title.isEmpty, title.count <= 24, !title.contains("."), tags.isEmpty {
            name = title
        } else {
            name = fallback
        }
        if !tags.isEmpty { name += " (" + tags.joined(separator: ", ") + ")" }
        return name
    }
}
