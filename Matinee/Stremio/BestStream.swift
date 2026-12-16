import Foundation
import Network
import VideoToolbox
#if os(iOS)
import UIKit
#endif

/// Picks the stream "Play Best Match" plays.
///
/// When a file has been opened (`ProbedFile`), what it really contains decides: its frame size, codec and
/// storage, Dolby Vision profile, HDR transfer, sound codec and channels, and size. Files that were opened
/// and checked beat files that weren't; a dead link or a debrid "not cached yet" clip is never picked.
/// The description only fills in what a header can't say (camera copies, the release source, Atmos,
/// HDR10+), or everything for a file that couldn't be opened in time.
///
/// Among streams that play right away (cached, with a direct link, not recently failed) it prefers, in order:
/// 1. The target resolution: 4K on Apple TV and on Wi-Fi; 1080p on cellular or a phone hotspot.
/// 2. Untouched picture: no cam/telesync/screener copies, nothing marked upscaled.
/// 2b. Picture that shows on Apple devices: Dolby Vision Blu-ray remuxes (dual-layer profile 7) and
///     Dolby Vision-only files (profile 5) often play with sound over a black screen, so anything
///     else comes first, even at a lower resolution. They're still used when nothing else is available.
/// 3. HDR: Dolby Vision with an HDR10 base, HDR10+, HDR10, then Dolby Vision only, then SDR.
/// 4. Source: Remux, Blu-ray encode, WEB-DL, WEBRip, then HDTV/DVD.
/// 5. Audio: TrueHD Atmos, DTS:X, TrueHD, DTS-HD MA, DD+ Atmos, DTS-HD, DD+, DTS, DD, AAC; more channels win ties.
/// 6. Bigger file (more bitrate), then the addon's own order.
enum BestStream {
    /// A12-era Apple TVs and older iPhones/iPads decode AV1 in software, which stutters at 4K.
    static let hardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    static func pick(_ streams: [StreamItem], probe: (StreamItem) -> ProbedFile? = { _ in nil }) -> StreamItem? {
        let target = targetHeight
        let scored = streams.enumerated().map { ($0.offset, $0.element, Score($0.element, target: target, probe: probe($0.element))) }
        return scored.max { a, b in
            if a.2 != b.2 { return a.2 < b.2 }
            return a.0 > b.0 // earlier in the addon's list wins a full tie
        }?.1
    }

    /// Good enough to start without waiting for slower providers: target resolution, no camera copy
    /// or upscale, a WEB-DL/Blu-ray/remux source, a labeled 5.1 or 7.1 layout, and a picture Apple
    /// devices show. Unlabeled, mono or stereo audio waits for the 5-second window instead.
    static func isStrong(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil) -> Bool {
        let score = Score(stream, target: target, probe: probe)
        return score.notJunk == 1 && score.decodable == 1 && score.showsPicture == 1
            && (probe?.heightClass ?? Labels.of(stream).height) == target && score.source >= 4 && score.channels >= 2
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

    struct Score: Comparable {
        let notJunk: Int
        /// 1 when the file itself was opened and read; those beat files known only by their description.
        let verified: Int
        let decodable: Int
        let resolution: Int
        let showsPicture: Int
        let hdr: Int
        let source: Int
        let audio: Int
        let channels: Int
        let bytes: Int64

        private var tuple: [Int64] {
            [Int64(notJunk), Int64(verified), Int64(decodable), Int64(showsPicture), Int64(resolution), Int64(hdr), Int64(source), Int64(audio), Int64(channels), bytes]
        }

        static func < (a: Score, b: Score) -> Bool {
            for (x, y) in zip(a.tuple, b.tuple) where x != y { return x < y }
            return false
        }

        init(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil) {
            let labels = Labels.of(stream)
            notJunk = labels.notJunk

            // Streams this device can't hardware-decode lose to any that it can.
            verified = probe == nil ? 0 : 1
            if let probe, probe.video != nil {
                decodable = probe.decodable(hardwareAV1: BestStream.hardwareAV1) ? 1 : 0
            } else {
                decodable = (labels.saysAV1 && !BestStream.hardwareAV1) ? 0 : 1
            }

            let height = probe?.heightClass ?? labels.height
            let order: [Int] = target >= 2160 ? [2160, 1440, 1080, 720, 480] : (target == 720 ? [720, 480, 1080, 1440, 2160] : [1080, 720, 1440, 480, 2160])
            if let height, let i = order.firstIndex(of: height) { resolution = order.count - i } else { resolution = 0 }

            hdr = probe?.hdrRank(saysHDR10Plus: labels.saysHDR10Plus) ?? labels.hdr

            if let probe, probe.video != nil {
                // The real Dolby Vision profile and storage, and the player that will open it.
                showsPicture = probe.showsPicture(hardwareAV1: BestStream.hardwareAV1) ? 1 : 0
            } else {
                showsPicture = labels.showsPicture
            }

            source = labels.source
            audio = probe?.audioRank(labelRank: labels.audio) ?? labels.audio
            channels = probe?.channelsRank ?? labels.channels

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
            let labels = lower.replacingOccurrences(of: #"(?m)\.ts(?=\s|$)"#, with: "", options: .regularExpression)
            let junk = labels.range(of: "(^|[^a-z0-9])(cam|camrip|hdcam|ts|hdts|telesync|tc|telecine|scr|screener|dvdscr)([^a-z0-9]|$)",
                                    options: .regularExpression) != nil
                || has("upscale", "upscaling", "ai-enhanced", "ai enhanced")
            notJunk = junk ? 0 : 1

            saysAV1 = word("av1")
            height = BestStream.height(lower)

            let dv = has("dolby vision", "dovi") || word("dv")
            let hdr10plus = has("hdr10+", "hdr10plus", "hdr10 plus")
            // "HDRip"/"HDRRip" is a low-quality rip, not HDR.
            let hdr10 = lower.range(of: "hdr(?!-?r?ip)", options: .regularExpression) != nil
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

            if let m = text.range(of: #"(\d+(?:\.\d+)?)\s?(GB|GiB|MB|MiB)"#, options: .regularExpression) {
                let match = String(text[m])
                let number = Double(match.filter { $0.isNumber || $0 == "." }) ?? 0
                let gb = match.uppercased().contains("G")
                // A size too big for the score (or not a number) is ignored rather than crashing.
                let value = (number * (gb ? 1_073_741_824 : 1_048_576)).rounded(.down)
                bytes = value.isFinite && value >= 0 ? (Int64(exactly: value) ?? 0) : 0
            } else {
                bytes = 0
            }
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
