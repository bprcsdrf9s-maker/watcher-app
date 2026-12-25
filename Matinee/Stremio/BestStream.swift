import Foundation
import Network
import VideoToolbox
#if os(iOS)
import UIKit
#endif

/// Picks the stream "Play Best Match" plays.
///
/// When a file has been opened (`ProbedFile`), what it really contains decides: its frame size, codec and
/// storage, Dolby Vision profile, HDR transfer, sound codec and channels, and size. Prefer checked files
/// within the same playback compatibility class. Callers exclude dead links and placeholder clips.
/// The description only fills in what a header can't say (camera copies, the release source, Atmos,
/// HDR10+), or everything for a file that couldn't be opened in time.
///
/// Rank clean copies first, then decoder support and picture compatibility. Within a compatible
/// group, prefer files that were checked. Next compare target resolution, then HDR or not, then the
/// source (a disc remux carries several times a web release's bitrate), then the HDR format, then the
/// file size within a 1.25x band (a bitrate stand-in), then language, sound and channels, then exact size.
/// Preserve provider order for ties.
enum BestStream {
    /// A12-era Apple TVs and older iPhones/iPads decode AV1 in software, which stutters at 4K.
    static let hardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    static var audioLanguages: String {
        UserDefaults.standard.string(forKey: Pref.audioLanguages) ?? "en,eng"
    }

    /// Inspect by potential, play by evidence. Previously verified lower quality files
    /// must not crowd new 4K sources out of every probe slot.
    static func pick(_ streams: [StreamItem], forInspection: Bool = false,
                     probe: (StreamItem) -> ProbedFile? = { _ in nil }) -> StreamItem? {
        let target = targetHeight
        let languages = audioLanguages
        // A pairwise "close enough" comparison isn't transitive. Anchor the band to the largest
        // file with the winning picture score, independent of provider order and of other resolutions.
        let scored = streams.map { stream in
            (stream, Score(stream, target: target, probe: probe(stream), languages: languages, forInspection: forInspection))
        }
        guard let picture = scored.map({ $0.1.picture }).max(by: { $0.lexicographicallyPrecedes($1) }) else {
            return nil
        }
        let finalists = scored.filter { $0.1.picture == picture }
        let largest = finalists.map { $0.1.bytes }.max() ?? 0
        let minimum = largest - largest / 5   // ceil(largest * 0.8), with no overflow
        var best: (StreamItem, Score)?
        for candidate in finalists where candidate.1.bytes >= minimum {
            if let leader = best, !leader.1.soundAndSize.lexicographicallyPrecedes(candidate.1.soundAndSize) {
                continue
            }
            best = candidate
        }
        return best?.0
    }

    /// A promising match has the target resolution, no camera copy
    /// or upscale, a WEB-DL/Blu-ray/remux source, a labeled 5.1 or 7.1 layout, and a picture Apple
    /// devices show. At 4K it must also be HDR: a slower provider often has the HDR or Dolby Vision
    /// version of a title whose first answer is SDR.
    static func isStrong(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil) -> Bool {
        let score = Score(stream, target: target, probe: probe)
        return score.notJunk == 1 && score.decodable == 1 && score.showsPicture == 1 && score.hasSound == 1
            && (probe?.heightClass ?? Labels.of(stream).height) == target && score.source >= 4 && score.channels >= 2
            && (target < 2160 || score.hdrClass == 1)
    }

    /// While providers are outstanding, an ordinary 4K WEB-DL can still lose to a
    /// better file. Give them the existing five-second window unless a checked,
    /// high quality file is ready. When everyone has answered there is no extra wait.
    static func canStartEarly(_ stream: StreamItem, target: Int, probe: ProbedFile?) -> Bool {
        guard let probe, probe.video != nil, !probe.audio.isEmpty,
              isStrong(stream, target: target, probe: probe) else { return false }
        let score = Score(stream, target: target, probe: probe)
        guard score.languageFit >= 0 else { return false }
        if target < 2160 { return true }
        return score.source == 6 && score.audio >= 6 && (probe.hdrRank(saysHDR10Plus: false) ?? 0) >= 2
    }

    /// The picture height a stream's text names, for ranking, badges and when to start. Explicit
    /// dimensions come first ("1080p" beats a "UHD BluRay" source label; "2160p60" and "3840x2160"
    /// count; widths decide pixel sizes, so a cropped 3840x1600 film is still 4K); 4K/UHD only count
    /// as whole words, so "144kbps" isn't 4K.
    static func height(_ lower: String) -> Int? {
        func word(_ pattern: String) -> Bool {
            lower.range(of: "(^|[^a-z0-9])(\(pattern))([^a-z0-9]|$)", options: .regularExpression) != nil
        }
        for h in [2160, 1440, 1080, 720, 576, 480] where word("\(h)[pi](?:24|25|30|48|50|60|100|120)?(?:fps)?") {
            return h == 576 ? 480 : h
        }
        if let m = lower.range(of: "(?:^|[^0-9])[1-9][0-9]{2,3} ?[x×] ?[1-9][0-9]{2,3}(?![0-9])", options: .regularExpression) {
            let digits = lower[m].split(whereSeparator: { !$0.isNumber })
            if let width = digits.first.flatMap({ Int($0) }) {
                return width >= 3200 ? 2160 : width >= 2200 ? 1440 : width >= 1700 ? 1080 : width >= 1100 ? 720 : 480
            }
        }
        return word("4k|uhd|2160") ? 2160 : nil
    }

    /// Why Best Match aims below 4K right now, for the stream list; nil when it aims for 4K.
    static var targetReason: String? {
        let preferred = UserDefaults.standard.integer(forKey: Pref.quality)
        if [720, 1080].contains(preferred) { return "Your video quality is set to \(preferred)p (Profile → Playback → Video Quality)." }
        #if os(iOS)
        if preferred == 0, NetworkStatus.shared.isCellular {
            return "Aiming for 1080p on cellular data or a hotspot. To always prefer 4K, go to Profile → Playback → Video Quality."
        }
        #endif
        return nil
    }

    /// 2160 or 1080, from the device and the current network.
    static var targetHeight: Int {
        let preferred = UserDefaults.standard.integer(forKey: Pref.quality)
        if [720, 1080, 2160].contains(preferred) { return preferred }
        #if os(iOS)
        return NetworkStatus.shared.isCellular ? 1080 : 2160
        #else
        return 2160
        #endif
    }

    struct Score {
        let notJunk: Int
        /// 1 when the file itself was opened and read; used after picture and decoder compatibility.
        let verified: Int
        let hasSound: Int
        let languageFit: Int
        let decodable: Int
        let resolution: Int
        let showsPicture: Int
        /// 1 for any HDR picture (HDR10, HDR10+, HLG, Dolby Vision), 0 for SDR.
        let hdrClass: Int
        let hdr: Int
        let source: Int
        let audio: Int
        let channels: Int
        let bytes: Int64

        var picture: [Int] {
            [notJunk, decodable, showsPicture, hasSound, verified, resolution, hdrClass, source, hdr]
        }

        var soundAndSize: [Int64] { [Int64(languageFit), Int64(audio), Int64(channels), bytes] }

        init(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil,
             languages: String = BestStream.audioLanguages, forInspection: Bool = false) {
            let labels = Labels.of(stream)
            notJunk = labels.notJunk

            // Streams this device can't hardware-decode lose to any that it can.
            verified = forInspection || probe?.video == nil ? 0 : 1
            hasSound = probe?.videoOnlyFile == true ? 0 : 1
            if let probe, probe.video != nil {
                decodable = probe.decodable(hardwareAV1: BestStream.hardwareAV1) ? 1 : 0
            } else {
                decodable = (labels.saysAV1 && !BestStream.hardwareAV1) ? 0 : 1
            }

            let height = probe?.heightClass ?? labels.height
            let order: [Int] = target >= 2160 ? [2160, 1440, 1080, 720, 480] : (target == 720 ? [720, 480, 1080, 1440, 2160] : [1080, 720, 1440, 480, 2160])
            if let height, let i = order.firstIndex(of: height) { resolution = order.count - i } else { resolution = 0 }

            hdr = probe?.hdrRank(saysHDR10Plus: labels.saysHDR10Plus) ?? labels.hdr
            hdrClass = hdr >= 2 ? 1 : 0

            if probe?.audioOnlyFile == true {
                showsPicture = 0
            } else if let probe, probe.video != nil {
                // The real Dolby Vision profile and storage, and the player that will open it.
                showsPicture = probe.showsPicture(hardwareAV1: BestStream.hardwareAV1) ? 1 : 0
            } else {
                showsPicture = labels.showsPicture
            }

            source = labels.source
            if let probe, let track = probe.soundtrack(languages: languages) {
                let wanted = LanguageCode.list(languages)
                if !forInspection, !wanted.isEmpty, let language = LanguageCode.canonical(track.language) {
                    languageFit = wanted.firstIndex(of: language).map { wanted.count - $0 } ?? -1
                } else {
                    languageFit = 0
                }
                audio = track.rank(label: probe.audio.count == 1 ? labels.audio : 0)
                channels = track.channelRank
            } else {
                languageFit = 0
                audio = hasSound == 1 ? labels.audio : 0
                channels = hasSound == 1 ? labels.channels : 0
            }

            if let probe, probe.size > 0 {
                bytes = probe.size
            } else if let size = stream.videoSize, size > 0 {
                bytes = size
            } else {
                bytes = labels.bytes
            }
        }
    }

    /// Everything a stream's name, description and filename say, read once per stream: Instant Play ranks the
    /// same list many times a second while providers answer, and these take about fifteen text searches.
    struct Labels {
        let notJunk: Int
        let saysAV1: Bool
        let height: Int?
        let saysHDR10Plus: Bool
        let hdr: Int
        /// For a file that hasn't been opened.
        let showsPicture: Int
        let source: Int
        let audio: Int
        let channels: Int
        /// A size written in the text ("4.2 GB"), 0 when there's none.
        let bytes: Int64

        private static let lock = NSLock()
        nonisolated(unsafe) private static var cache: [UUID: Labels] = [:]

        static func of(_ stream: StreamItem) -> Labels {
            if let hit = lock.withLock({ cache[stream.id] }) { return hit }
            let labels = Labels(stream)
            lock.withLock {
                // Stream lists come and go: keep a few thousand.
                if cache.count > 3000 { cache.removeAll(keepingCapacity: true) }
                cache[stream.id] = labels
            }
            return labels
        }

        private init(_ stream: StreamItem) {
            let text = [stream.name ?? "", stream.details, stream.filename ?? ""].joined(separator: "\n")
            let lower = text.lowercased()
            func has(_ needles: String...) -> Bool { needles.contains { lower.contains($0) } }
            func word(_ pattern: String) -> Bool {
                lower.range(of: "(^|[^a-z0-9])(\(pattern))([^a-z0-9]|$)", options: .regularExpression) != nil
            }

            // Theater recordings and fake 4K never win while anything else is available. A ".ts" at the end
            // of a name is the MPEG transport-stream file type, not a telesync label, so it's taken off
            // first; "HDTS", "telesync" or a "ts" label before the extension still count.
            func saysTheater(_ text: String) -> Bool {
                text.replacingOccurrences(of: #"(?m)\.ts(?=\s|$)"#, with: "", options: .regularExpression)
                    .range(of: "(^|[^a-z0-9])(cam|camrip|hdcam|ts|hdts|telesync|tc|telecine|scr|screener|dvdscr)([^a-z0-9]|$)",
                           options: .regularExpression) != nil
            }
            let junk = saysTheater(stream.text(lookingFor: saysTheater))
                || has("upscale", "upscaling", "ai-enhanced", "ai enhanced")
            notJunk = junk ? 0 : 1

            saysAV1 = word("av1")
            height = BestStream.height(lower)

            let dv = has("dolby vision", "dovi") || word("dv")
            let hdr10plus = has("hdr10+", "hdr10plus", "hdr10 plus")
            // "HDRip"/"HDRRip" is a low-quality rip, not HDR; HDRezka is a site.
            let hdr10 = lower.range(of: "hdr(?!-?r?ip|ezka)", options: .regularExpression) != nil
            saysHDR10Plus = hdr10plus
            if dv && (hdr10plus || hdr10) { hdr = 5 }   // DV with an HDR10 base layer
            else if hdr10plus { hdr = 4 }
            else if hdr10 { hdr = 3 }
            else if dv { hdr = 2 }                      // DV only: no HDR10 fallback
            else { hdr = 1 }

            let discDV = dv && (has("remux", "bluray", "blu-ray", "bdremux", "bdrip") || word("bd|p7|fel|mel"))
                && !(has("hybrid") || word("p8"))
            showsPicture = (discDV || (dv && !(hdr10plus || hdr10))) ? 0 : 1

            if has("remux") { source = 6 }
            else if has("bluray", "blu-ray", "bdrip", "brrip") || word("bd") { source = 5 }
            else if has("web-dl", "webdl", "web dl") { source = 4 }
            else if has("webrip", "web-rip", "web rip") || word("web") { source = 3 }
            else if has("hdtv", "dvdrip", "dvd") { source = 1 }
            else { source = 2 }

            let atmos = has("atmos")
            if has("truehd", "true-hd") && atmos { audio = 10 }
            else if has("dts:x", "dts-x", "dtsx") { audio = 9 }
            else if has("truehd", "true-hd") { audio = 8 }
            else if has("dts-hd ma", "dts-hd.ma", "dts-hd-ma", "dtshd-ma", "dts-hdma", "dts hd ma") { audio = 7 }
            else if has("ddp", "dd+", "eac3", "e-ac-3", "e-ac3") && atmos { audio = 6 }
            else if has("dts-hd", "dtshd") { audio = 5 }
            else if atmos { audio = 6 }
            else if has("ddp", "dd+", "eac3", "e-ac-3", "e-ac3") { audio = 4 }
            else if word("dts") { audio = 3 }
            else if has("ac3", "dd5", "dd 5", "dd2", "dd 2") || word("dd") { audio = 2 }
            else if word("aac|opus|flac") { audio = has("flac") ? 3 : 1 }
            else { audio = 0 }

            // Channel counts like "DDP5.1", but not file sizes like "5.1 GB" or "17.1 GB".
            func layout(_ n: String) -> Bool {
                lower.range(of: "(?<![0-9])\(n)(?![0-9]|\\s?(gb|gib|mb|mib))", options: .regularExpression) != nil
            }
            if layout("7\\.1") { channels = 3 }
            else if layout("5\\.1") { channels = 2 }
            else if layout("2\\.0") || has("stereo") { channels = 1 }
            else { channels = 0 }

            bytes = MediaRules.bytes(in: text) ?? 0
        }
    }
}

/// Whether the device is on cellular data right now, counting a phone's hotspot as cellular.
final class NetworkStatus: @unchecked Sendable {
    static let shared = NetworkStatus()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var cellular = false
    private var online = true
    private var constrained = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Wi-Fi or Ethernet wins when present: a cellular iPad on home Wi-Fi can list both
            // interfaces. A phone's hotspot is Wi-Fi marked expensive, so it still counts as cellular.
            let onLocal = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let onCellular = onLocal ? (path.isExpensive && !path.usesInterfaceType(.wiredEthernet))
                                     : path.usesInterfaceType(.cellular)
            let reachable = path.status == .satisfied
            self.lock.lock()
            let changed = self.online != reachable || self.cellular != onCellular
            self.cellular = onCellular
            self.online = reachable
            self.constrained = path.isConstrained
            self.lock.unlock()
            if changed {
                NotificationCenter.default.post(name: .watcherReachabilityChanged, object: nil,
                                                userInfo: ["online": reachable, "cellular": onCellular])
            }
        }
        monitor.start(queue: DispatchQueue(label: "matinee.network"))
    }

    /// Call at launch so the first answer is ready before the stream list opens.
    func start() {}

    var isCellular: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cellular
    }

    /// Any network at all.
    var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }

    /// Whether the internet really answers. Wi-Fi can be connected with nothing behind it: a router starting
    /// up, or a hotel's sign-in page. Any reply from either of two well-known servers will do.
    func reachesInternet() async -> Bool {
        guard isOnline else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for address in ["https://www.apple.com/library/test/success.html", "https://v3-cinemeta.strem.io/manifest.json"] {
                group.addTask {
                    guard let url = URL(string: address) else { return false }
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 6)
                    request.httpMethod = "HEAD"
                    return (try? await URLSession.shared.data(for: request)) != nil
                }
            }
            for await answered in group where answered {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    /// Low Data Mode is on for this network.
    var isConstrained: Bool {
        lock.lock()
        defer { lock.unlock() }
        return constrained
    }
}

extension Notification.Name {
    /// Posted (on the network queue) when the device goes offline or comes back; userInfo["online"] is a Bool.
    static let watcherReachabilityChanged = Notification.Name("watcher.reachabilityChanged")
}
