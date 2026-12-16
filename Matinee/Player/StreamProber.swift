import Foundation
import Libavformat
import Libavcodec
import Libavutil

/// Opens a stream's file the way a player would and reads only its header (an MKV's track list, an MP4's
/// index), without downloading or decoding the video, to learn what it really contains.
enum StreamProber {
    private static let setUp: Void = { _ = avformat_network_init() }()

    /// Stops a read once the time is up (FFmpeg asks this between network reads).
    private final class Clock {
        let deadline: Date
        init(seconds: TimeInterval) { deadline = Date().addingTimeInterval(seconds) }
        var expired: Bool { Date() >= deadline }
    }

    /// FFmpeg's error codes: FFERRTAG(a, b, c, d) = -(a | b << 8 | c << 16 | d << 24).
    private static func tag(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Int32 {
        -Int32(bitPattern: UInt32(a) | UInt32(b) << 8 | UInt32(c) << 16 | UInt32(d) << 24)
    }
    /// The server refused the link, or answered with something that isn't a video.
    private static let deadLink: Set<Int32> = [
        tag(0xF8, 0x34, 0x30, 0x30),   // HTTP 400
        tag(0xF8, 0x34, 0x30, 0x31),   // 401
        tag(0xF8, 0x34, 0x30, 0x33),   // 403
        tag(0xF8, 0x34, 0x30, 0x34),   // 404
        tag(0xF8, 0x34, 0x58, 0x58),   // other 4xx
        tag(0xF8, 0x35, 0x58, 0x58),   // 5xx
        tag(0x49, 0x4E, 0x44, 0x41),   // INDA: not a media file (an error page)
    ]

    /// Blocking; call off the main thread. `timeout` covers the whole read.
    static func probe(url: URL, headers: [String: String], timeout: TimeInterval) -> ProbeOutcome {
        _ = setUp
        let clock = Clock(seconds: timeout)
        let opaque = Unmanaged.passRetained(clock).toOpaque()
        defer { Unmanaged<Clock>.fromOpaque(opaque).release() }

        guard let context = avformat_alloc_context() else { return .unknown }
        context.pointee.interrupt_callback = AVIOInterruptCB(callback: { raw in
            guard let raw else { return 0 }
            return Unmanaged<Clock>.fromOpaque(raw).takeUnretainedValue().expired ? 1 : 0
        }, opaque: opaque)

        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        let microseconds = String(Int(timeout * 1_000_000))
        av_dict_set(&options, "rw_timeout", microseconds, 0)
        av_dict_set(&options, "timeout", microseconds, 0)
        av_dict_set(&options, "user_agent", "libmpv", 0)   // what mpv sends when it plays the same link
        av_dict_set(&options, "reconnect", "0", 0)
        if !headers.isEmpty {
            let lines = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&options, "headers", lines, 0)
        }

        var input: UnsafeMutablePointer<AVFormatContext>? = context
        let opened = avformat_open_input(&input, url.absoluteString, nil, &options)
        guard opened == 0, let fmt = input else {
            // On failure FFmpeg has already freed the context.
            return deadLink.contains(opened) ? .unplayable : .unknown
        }
        defer { avformat_close_input(&input) }

        let container = fmt.pointee.iformat.map { String(cString: $0.pointee.name) } ?? ""
        // The file's own length (an MKV's segment info); an MP4 gives it per track instead (its mdhd box),
        // since FFmpeg only fills in the overall length when it goes on to read the frames.
        let rawDuration = fmt.pointee.duration
        var duration = rawDuration > 0 && rawDuration != Int64.min ? Double(rawDuration) / Double(AV_TIME_BASE) : 0
        if duration == 0 {
            for i in 0..<Int(fmt.pointee.nb_streams) {
                guard let stream = fmt.pointee.streams[i] else { continue }
                let d = stream.pointee.duration, base = stream.pointee.time_base
                guard d > 0, d != Int64.min, base.den > 0 else { continue }
                duration = max(duration, Double(d) * Double(base.num) / Double(base.den))
            }
        }
        let size = fmt.pointee.pb.map { max(0, avio_size($0)) } ?? 0

        var video: ProbedFile.Video?
        var audio: [ProbedFile.Audio] = []
        for i in 0..<Int(fmt.pointee.nb_streams) {
            guard let stream = fmt.pointee.streams[i], let par = stream.pointee.codecpar else { continue }
            let codec = String(cString: avcodec_get_name(par.pointee.codec_id))
            switch par.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                // Cover art in an MKV or MP4 is a "video" stream too; it isn't the picture.
                guard stream.pointee.disposition & 0x0400 == 0, video == nil else { continue }
                var dvProfile: Int?
                var dvCompatibility: Int?
                if let side = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data,
                                                      AV_PKT_DATA_DOVI_CONF),
                   let data = side.pointee.data,
                   side.pointee.size >= MemoryLayout<AVDOVIDecoderConfigurationRecord>.size {
                    let record = UnsafeRawPointer(data).loadUnaligned(as: AVDOVIDecoderConfigurationRecord.self)
                    dvProfile = Int(record.dv_profile)
                    dvCompatibility = Int(record.dv_bl_signal_compatibility_id)
                }
                let transfer: ProbedFile.Transfer
                switch par.pointee.color_trc {
                case AVCOL_TRC_SMPTE2084: transfer = .pq
                case AVCOL_TRC_ARIB_STD_B67: transfer = .hlg
                case AVCOL_TRC_BT709, AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12, AVCOL_TRC_SMPTE170M, AVCOL_TRC_IEC61966_2_1:
                    transfer = .sdr
                default: transfer = .unknown
                }
                video = ProbedFile.Video(codec: codec, tag: fourCC(par.pointee.codec_tag),
                                         width: Int(par.pointee.width), height: Int(par.pointee.height),
                                         transfer: transfer, dvProfile: dvProfile, dvCompatibility: dvCompatibility)
            case AVMEDIA_TYPE_AUDIO:
                let profile = avcodec_profile_name(par.pointee.codec_id, par.pointee.profile).map { String(cString: $0) }
                audio.append(ProbedFile.Audio(codec: codec, channels: Int(par.pointee.ch_layout.nb_channels),
                                              profile: profile))
            default:
                break
            }
        }
        return .file(ProbedFile(container: container, duration: duration, size: Int64(size),
                                video: video, audio: audio))
    }

    /// An MP4 sample entry as text ("hvc1"); empty when the container has none.
    private static func fourCC(_ value: UInt32) -> String {
        guard value != 0 else { return "" }
        let bytes = [value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF, (value >> 24) & 0xFF].map { UInt8($0) }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "" }
        return String(decoding: bytes, as: UTF8.self).lowercased()
    }
}

/// What's been learned about each stream's file this session. Each link is opened once, at most four
/// at a time, and only for the few streams that are in the running to play.
@MainActor
final class ProbeCache {
    static let shared = ProbeCache()

    private var outcomes: [URL: ProbeOutcome] = [:]
    private var running: [URL: Task<ProbeOutcome, Never>] = [:]
    private let gate = DispatchSemaphore(value: 4)
    private let queue = DispatchQueue(label: "watcher.probe", qos: .userInitiated, attributes: .concurrent)

    /// The file's contents, once it has been read.
    func file(for stream: StreamItem) -> ProbedFile? {
        stream.playURL.flatMap { outcomes[$0]?.file }
    }

    /// Opening the file showed it can't play: a dead link, or a debrid "not cached yet" clip where the movie
    /// or episode should be.
    func isUnplayable(_ stream: StreamItem, isTitle: Bool, isLive: Bool) -> Bool {
        guard let url = stream.playURL, let outcome = outcomes[url] else { return false }
        switch outcome {
        case .unplayable: return true
        case let .file(f): return f.isPlaceholderClip(isTitle: isTitle, isLive: isLive)
        case .unknown: return false
        }
    }

    func isChecked(_ stream: StreamItem) -> Bool {
        stream.playURL.map { outcomes[$0] != nil } ?? true
    }

    /// Starts reading the files not read yet (no waiting).
    func start(_ streams: [StreamItem], timeout: TimeInterval = 6) {
        for stream in streams {
            guard let url = stream.playURL, outcomes[url] == nil, running[url] == nil else { continue }
            let headers = stream.requestHeaders
            let gate = gate, queue = queue
            running[url] = Task { [weak self] in
                let outcome = await withCheckedContinuation { (done: CheckedContinuation<ProbeOutcome, Never>) in
                    queue.async {
                        gate.wait()
                        let result = StreamProber.probe(url: url, headers: headers, timeout: timeout)
                        gate.signal()
                        done.resume(returning: result)
                    }
                }
                self?.outcomes[url] = outcome
                self?.running[url] = nil
                return outcome
            }
        }
    }

    /// Reads these files (if not read yet) and waits for them, up to `seconds`. Files still being read
    /// after that keep going in the background; until they finish they're judged by their description.
    func check(_ streams: [StreamItem], upTo seconds: TimeInterval) async {
        start(streams)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled,
              streams.contains(where: { $0.playURL.map { running[$0] != nil } ?? false }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// The quality badges a title page shows next to Play: read from the file Play would choose (its top stream,
/// opened the same way Best Match opens files), never from descriptions alone. Once per video per session.
@MainActor
final class TitleQuality {
    static let shared = TitleQuality()

    private var known: [String: [String]] = [:]
    private var running: [String: Task<[String], Never>] = [:]

    func badges(for target: StreamTarget, addons: [AddonDescriptor]) async -> [String] {
        guard !target.meta.isLive, !addons.isEmpty else { return [] }
        let key = target.videoId
        if let done = known[key] { return done }
        if let task = running[key] { return await task.value }
        let task = Task { () -> [String] in
            // Shared with Play: the streams looked up here are the ones Play starts from.
            let streams = StreamPrefetch.shared.model(for: target, addons: addons)
            await streams.load(addons: addons, type: target.meta.type, videoId: target.videoId)
            // Only the leading file (and the next one if it turns out dead): the one Play would choose.
            await UpNext.checkFiles(target, streams: streams, upTo: 8, count: 1)
            let probes = ProbeCache.shared
            let pool = streams.groups.flatMap(\.streams).filter {
                $0.isWorking && !probes.isUnplayable($0, isTitle: true, isLive: false)
            }
            guard let best = BestStream.pick(pool, probe: { probes.file(for: $0) }),
                  let file = probes.file(for: best) else { return [] }
            let text = [best.name ?? "", best.details, best.filename ?? ""].joined(separator: " ")
            return file.badges(description: text, hardwareAV1: BestStream.hardwareAV1)
        }
        running[key] = task
        let result = await task.value
        running[key] = nil
        if !result.isEmpty { known[key] = result }
        return result
    }
}
