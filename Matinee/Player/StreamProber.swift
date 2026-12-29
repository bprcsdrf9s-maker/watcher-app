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
        tag(0x49, 0x4E, 0x44, 0x41),   // INDA: not a media file (an error page)
    ]
    /// The server can't send it right now.
    private static let busyServer: Set<Int32> = [
        tag(0xF8, 0x35, 0x58, 0x58),   // 5xx
        tag(0xF8, 0x34, 0x32, 0x39),   // 429: too many requests
    ]

    /// `probe`, off the main thread.
    static func look(at url: URL, headers: [String: String], timeout: TimeInterval = 10) async -> ProbeOutcome {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                done.resume(returning: probe(url: url, headers: headers, timeout: timeout))
            }
        }
    }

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
        // The shared iOS/tvOS resource supplies roots to builds without a system trust store.
        guard let roots = Bundle.main.path(forResource: "WatcherRoots", ofType: "txt"),
              av_dict_set(&options, "tls_verify", "1", 0) >= 0,
              av_dict_set(&options, "ca_file", roots, 0) >= 0 else {
            avformat_free_context(context)
            return .unknown
        }
        if !headers.isEmpty {
            let lines = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&options, "headers", lines, 0)
        }

        var input: UnsafeMutablePointer<AVFormatContext>? = context
        let opened = avformat_open_input(&input, url.absoluteString, nil, &options)
        guard opened == 0, let fmt = input else {
            // On failure FFmpeg has already freed the context.
            return deadLink.contains(opened) ? .unplayable : busyServer.contains(opened) ? .busy : .unknown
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
        var subtitles: [String] = []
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
                func tag(_ name: String) -> String? {
                    av_dict_get(stream.pointee.metadata, name, nil, 0)?.pointee.value.map { String(cString: $0) }
                }
                // Default (0x0001); comment, karaoke, for hard of hearing or blind viewers, effects only (0x03A8).
                let marks = stream.pointee.disposition
                audio.append(ProbedFile.Audio(codec: codec, channels: Int(par.pointee.ch_layout.nb_channels),
                                              profile: profile, language: tag("language"), title: tag("title") ?? tag("handler_name"),
                                              isDefault: marks & 0x0001 != 0, isExtra: marks & 0x03A8 != 0))
            case AVMEDIA_TYPE_SUBTITLE:
                // Forced tracks (0x0040) only translate signs and foreign lines.
                guard stream.pointee.disposition & 0x0040 == 0,
                      let language = av_dict_get(stream.pointee.metadata, "language", nil, 0)?.pointee.value else { continue }
                subtitles.append(String(cString: language))
            default:
                break
            }
        }
        let file = ProbedFile(container: container, duration: duration, size: Int64(size),
                              video: video, audio: audio, subtitles: subtitles)
        if video == nil && !file.audioOnlyFile { return .unknown }
        return .file(file)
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
/// at a time, and only for the few streams that are in the running to play. One that couldn't play is opened
/// again after a few minutes, in case it's ready by then.
@MainActor
final class ProbeCache {
    static let shared = ProbeCache()

    private typealias RequestKey = StreamItem.RequestKey
    private var outcomes: [RequestKey: (result: ProbeOutcome, at: Date)] = [:]
    private var running: [RequestKey: Task<ProbeOutcome, Never>] = [:]
    private static let capacity = 4
    private let gate = DispatchSemaphore(value: ProbeCache.capacity)
    private(set) var revision = 0
    private let queue = DispatchQueue(label: "watcher.probe", qos: .userInitiated, attributes: .concurrent)

    private func outcome(_ key: RequestKey) -> ProbeOutcome? {
        guard let known = outcomes[key] else { return nil }
        if Date().timeIntervalSince(known.at) < known.result.goodFor { return known.result }
        outcomes[key] = nil
        retried.remove(key)
        return nil
    }

    /// The file's contents, once it has been read.
    func file(for stream: StreamItem) -> ProbedFile? {
        RequestKey(stream).flatMap { outcome($0)?.file }
    }

    /// Opening the file showed it can't play: a dead link, or a debrid "not cached yet" clip where the movie
    /// or episode should be.
    func isUnplayable(_ stream: StreamItem, isTitle: Bool, isLive: Bool) -> Bool {
        guard let key = RequestKey(stream), let outcome = outcome(key) else { return false }
        switch outcome {
        case .unplayable, .busy: return true
        case let .file(f): return (isTitle && !isLive && f.audioOnlyFile) || f.isPlaceholderClip(isTitle: isTitle, isLive: isLive)
        case .unknown: return false
        }
    }

    func isChecked(_ stream: StreamItem) -> Bool {
        RequestKey(stream).map { outcome($0) != nil } ?? true
    }

    private var retried: Set<RequestKey> = []

    /// Reads that ran out of time (a debrid link still being fetched on the service's side) are tried once
    /// more, with longer to answer. Waits up to `timeout`.
    func recheckSlow(_ streams: [StreamItem], timeout: TimeInterval) async {
        let slow = streams.filter { stream in
            guard let key = RequestKey(stream) else { return false }
            return outcome(key) == .unknown && running[key] == nil && !retried.contains(key)
        }
        guard !slow.isEmpty else { return }
        for stream in slow {
            guard let key = RequestKey(stream) else { continue }
            retried.insert(key)
            outcomes[key] = nil
        }
        start(slow, timeout: timeout)
        await check(slow, upTo: timeout + 1)
    }

    /// Starts reading the files not read yet (no waiting).
    func start(_ streams: [StreamItem], timeout: TimeInterval = 6, reserve: Int = 0) {
        for stream in streams {
            guard let key = RequestKey(stream), outcome(key) == nil, running[key] == nil else { continue }
            // Keep a slot free while providers are still arriving. Never queue a
            // speculative read ahead of a better file from a different provider.
            if reserve > 0 && running.count >= Self.capacity - reserve { return }
            let url = key.url, headers = key.headers
            let gate = gate, queue = queue
            running[key] = Task { [weak self] in
                let outcome = await withCheckedContinuation { (done: CheckedContinuation<ProbeOutcome, Never>) in
                    queue.async {
                        gate.wait()
                        let result = StreamProber.probe(url: url, headers: headers, timeout: timeout)
                        gate.signal()
                        done.resume(returning: result)
                    }
                }
                self?.outcomes[key] = (outcome, Date())
                self?.running[key] = nil
                self?.revision &+= 1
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
              streams.contains(where: { RequestKey($0).map { running[$0] != nil } ?? false }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// The quality badges a title page shows next to Play: read from the file Play would choose (its top stream,
/// opened the same way Best Match opens files), never from descriptions alone. Remembered on the device for a
/// few days, so a page seen before shows them at once.
@MainActor
final class TitleQuality {
    static let shared = TitleQuality()

    private var known: [String: (badges: [String], at: TimeInterval)] = [:]
    private var running: [String: Task<[String], Never>] = [:]

    private static let storeKey = "watcher.qualityBadges"
    private static let keepFor: TimeInterval = 3 * 86_400

    /// The same video can pick a 4K file on Wi-Fi and a 1080p one on cellular data.
    func key(_ target: StreamTarget, addons: [AddonDescriptor]) -> String {
        // The version picked for the title is part of the key: Unrated and Theatrical can be different files.
        var parts = addons.map(\.transportUrl) + [target.meta.id] + target.streamVideoIds
        let output = BestStream.Output.current
        parts.append("edition:" + (EditionChoice.shared.picked(for: target.meta.id)?.rawValue ?? ""))
        parts.append("audio-v2:" + BestStream.audioLanguages)
        parts.append("engine:" + Pref.currentEngine.rawValue)
        parts.append("subs:" + (output.subtitleLanguages ?? "off"))
        parts.append("nativeHDR:" + String(output.preferNativeHDR))
        return MediaRules.badgeKey(type: target.meta.type, videoID: target.videoId,
                                   height: BestStream.targetHeight, providers: parts)
    }

    /// Badges already worked out for this video (this session or the last few days), without looking anything up.
    func remembered(for target: StreamTarget, addons: [AddonDescriptor]) -> [String]? {
        let key = key(target, addons: addons)
        let now = Date().timeIntervalSince1970
        if let done = known[key], now >= done.at, now - done.at < Self.keepFor { return done.badges }
        known[key] = nil
        guard let line = (UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String])?[key],
              let bar = line.firstIndex(of: "|"), let at = Double(line[..<bar]),
              now >= at, now - at < Self.keepFor else { return nil }
        let badges = line[line.index(after: bar)...].split(separator: ",").map(String.init)
        guard !badges.isEmpty else { return nil }
        known[key] = (badges, at)
        return badges
    }

    private func remember(_ badges: [String], key: String) {
        let now = Date().timeIntervalSince1970
        known[key] = (badges, now)
        var all = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
        all = all.filter { _, line in
            guard let bar = line.firstIndex(of: "|"), let at = Double(line[..<bar]) else { return false }
            return now - at < Self.keepFor
        }
        if all.count > 400 { all = Dictionary(uniqueKeysWithValues: all.prefix(300).map { ($0.key, $0.value) }) }
        all[key] = "\(Int(now))|\(badges.joined(separator: ","))"
        UserDefaults.standard.set(all, forKey: Self.storeKey)
    }

    func badges(for target: StreamTarget, addons: [AddonDescriptor]) async -> [String] {
        guard !target.meta.isLive, !addons.isEmpty else { return [] }
        if let done = remembered(for: target, addons: addons) { return done }
        let key = key(target, addons: addons)
        if let task = running[key] { return await task.value }
        let task = Task { () -> [String] in
            // Shared with Play: the streams looked up here are the ones Play starts from. If Play or the stream
            // list already asked, this waits for that same answer.
            let streams = StreamPrefetch.shared.model(for: target, addons: addons)
            await streams.load(addons: addons, for: target)
            let probes = ProbeCache.shared
            @MainActor func readBest() -> [String]? {
                guard let best = streams.best,
                      let file = probes.file(for: best) else { return nil }
                let text = [best.name ?? "", best.details, best.filename ?? ""].joined(separator: " ")
                let languages = BestStream.audioLanguages
                let apple = BestStream.Output.current.usesApple(best, file: file, languages: languages)
                return file.badges(description: text, hardwareAV1: BestStream.hardwareAV1, languages: languages, apple: apple)
            }
            let began = Date()
            @MainActor func note(_ step: String, _ found: [String]?) {
                let leaders = UpNext.contenders(target, streams: streams, count: 2)
                let states = leaders.map { probes.file(for: $0) != nil ? "file" : (probes.isChecked($0) ? "no" : "unread") }
                QualityLog.add("\(target.videoId) \(step) streams=\(streams.groups.reduce(0) { $0 + $1.streams.count }) "
                    + "leaders=\(states.joined(separator: ",")) \(String(format: "%.1f", Date().timeIntervalSince(began)))s "
                    + "-> \(found?.joined(separator: ",") ?? "none")")
            }
            // On unrestricted connections use the same shortlist as Play.
            let network = NetworkStatus.shared
            let count = network.isCellular || network.isConstrained ? 2 : 4
            await UpNext.checkFiles(target, streams: streams, upTo: 12, count: count)
            if let found = readBest() { note("first", found); return found }
            note("first", nil)
            // Debrid services can take a while to hand over a file the first time: one longer try.
            await probes.recheckSlow(UpNext.contenders(target, streams: streams, count: 2), timeout: 15)
            let found = readBest()
            note("retry", found)
            return found ?? []
        }
        running[key] = task
        let result = await task.value
        running[key] = nil
        if !result.isEmpty, self.key(target, addons: addons) == key { remember(result, key: key) }
        return result
    }
}

/// A short record of how the quality badges were worked out (no links or account details), kept in the app's
/// caches so a problem on a device can be looked at. The newest 200 lines.
enum QualityLog {
    private static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("quality-log.txt")

    static func add(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        DispatchQueue.global(qos: .utility).async {
            var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            lines.append("\(stamp) \(line)")
            try? lines.suffix(200).joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
