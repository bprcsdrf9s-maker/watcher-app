import Foundation
import Network
import VideoToolbox
#if os(iOS)
import UIKit
#elseif os(tvOS)
import AVFoundation
#endif

/// Picks the stream "Play Best Match" plays.
///
/// When a file has been opened (`ProbedFile`), what it really contains decides: its frame size, codec and
/// storage, Dolby Vision profile, HDR transfer, sound codec and channels, and size. Prefer checked files
/// within the same playback compatibility class. Callers exclude dead links and placeholder clips.
/// The description only fills in what a header can't say (camera copies, the release source, Atmos,
/// HDR10+), or everything for a file that couldn't be opened in time.
///
/// Rank clean copies first, then decoder support and picture compatibility, then sound in a language the
/// viewer (or the film itself) speaks, or any sound at all. Within that group, prefer files that were checked. Next compare target
/// resolution, then HDR or not, then a disc remux before anything else (it carries several times a web
/// release's bitrate), then the file size (a bitrate stand-in, counting that HEVC and AV1 need fewer bits). Files
/// within a fifth of the largest count as the same size: the viewer's first language, the source, the HDR format,
/// sound and channels decide between those, then exact size.
/// Preserve provider order for ties. On an HDR-capable Apple TV, a file Apple's player shows in HDR comes before one the
/// Universal Engine would turn into SDR, at the same resolution.
enum BestStream {
    /// A12-era Apple TVs and older iPhones/iPads decode AV1 in software, which stutters at 4K.
    static let hardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    /// Snapshot once per comparison. The command-line checks inject a display policy directly.
    struct Output {
        var preferNativeHDR = false
        var universalOnly = false
        var appleFirst = false
        var subtitleLanguages: String?
        var appleFailures: Set<String> = []

        static var current: Output {
            #if os(iOS) || os(tvOS)
            var result = Output()
            result.universalOnly = Pref.currentEngine == .mpv
            result.appleFirst = Pref.currentEngine == .apple
            if !result.appleFirst { result.appleFailures = AppleCantShow.known }
            if UserDefaults.standard.bool(forKey: Pref.autoSubtitles) {
                result.subtitleLanguages = UserDefaults.standard.string(forKey: Pref.subtitleLanguages) ?? "en,eng"
            }
            #if os(tvOS)
            // The tvOS Universal Engine requests an SDR display mode for frame matching.
            result.preferNativeHDR = AVPlayer.eligibleForHDRPlayback && !result.universalOnly
            #endif
            return result
            #else
            return Output()
            #endif
        }

        func usesApple(_ stream: StreamItem, file: ProbedFile, languages: String) -> Bool {
            guard !requiresMPV(stream) else { return false }
            let av1 = BestStream.hardwareAV1
            return appleFirst ? file.appleCanPlay(hardwareAV1: av1)
                : file.prefersApple(hardwareAV1: av1, languages: languages, subtitles: subtitleLanguages)
        }

        func requiresMPV(_ stream: StreamItem) -> Bool {
            universalOnly || (!appleFailures.isEmpty &&
                appleFailures.contains(BestStream.appleFailureKey(filename: stream.filename, url: stream.playURL)))
        }
    }

    static func pick(_ streams: [StreamItem], probe: (StreamItem) -> ProbedFile? = { _ in nil }) -> StreamItem? {
        ranked(streams, probe: probe).first
    }

    /// Every stream, best first.
    ///
    /// With `unread` it's the order to open files in: a file nobody has opened yet counts as what it says it is,
    /// next to the ones that were read. (To play, a file that was read goes first, so without this a better one
    /// that a slower addon found was never opened, and could never win.)
    static func ranked(_ streams: [StreamItem], probe: (StreamItem) -> ProbedFile? = { _ in nil },
                       unread: ((StreamItem) -> Bool)? = nil, output: Output = .current) -> [StreamItem] {
        let target = targetHeight, languages = audioLanguages
        let scored = streams.enumerated().map { index, stream in
            (index: index, stream: stream, score: Score(stream, target: target, probe: probe(stream), languages: languages,
                                                        hopeful: unread?(stream) ?? false, output: output))
        }
        var out: [StreamItem] = []
        let kinds = Dictionary(grouping: scored, by: \.score.picture)
        for kind in kinds.keys.sorted(by: { $1.lexicographicallyPrecedes($0) }) {
            var rest = kinds[kind, default: []].sorted { ($0.score.weight, $1.index) > ($1.score.weight, $0.index) }[...]
            while let largest = rest.first?.score.weight {
                let alike = rest.prefix { $0.score.weight >= largest * 0.8 }
                out += alike.sorted { a, b in
                    // Earlier in the addon's list wins a full tie.
                    a.score.details == b.score.details ? a.index < b.index : b.score.details.lexicographicallyPrecedes(a.score.details)
                }.map(\.stream)
                rest = rest.dropFirst(alike.count)
            }
        }
        return out
    }

    /// Empty and generic names ("video.mkv") are not release IDs.
    static func releaseName(_ filename: String?) -> String? {
        guard let name = filename?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !name.isEmpty else { return nil }
        let stem = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        return ["video", "movie", "stream", "file", "index", "master"].contains(stem) ? nil : name
    }

    /// Generic filenames such as "video.mp4" are reused by unrelated providers.
    /// Keep a failure specific to the link without persisting signed URL parameters.
    static func appleFailureKey(filename: String?, url: URL?) -> String {
        if let name = releaseName(filename) { return name }
        return MediaRules.badgeKey(type: "applePlayback", videoID: url?.absoluteString ?? "", height: 0, providers: [])
    }

    /// Use the same distinct files for inspection and backup selection.
    static func distinct(_ ranked: [StreamItem], count: Int) -> [StreamItem] {
        var out: [StreamItem] = []
        var seen = Set<StreamItem.RequestKey>()
        for stream in ranked {
            guard out.count < count else { break }
            guard let key = StreamItem.RequestKey(stream), seen.insert(key).inserted else { continue }
            if let file = releaseName(stream.filename), out.contains(where: {
                $0.playURL != key.url && releaseName($0.filename) == file
                    && ($0.videoSize == nil || stream.videoSize == nil || $0.videoSize == stream.videoSize)
            }) { continue }
            out.append(stream)
        }
        return out
    }

    /// Whether `a` shows a clearly better picture than `b` by what's known of each: a higher resolution, HDR against
    /// none, HDR that reaches the TV, or a disc remux against a smaller copy.
    static func clearlyBetter(_ a: StreamItem, than b: StreamItem, probe: (StreamItem) -> ProbedFile?) -> Bool {
        let target = targetHeight, languages = audioLanguages
        func picture(_ stream: StreamItem) -> [Int] {
            let file = probe(stream)
            let score = Score(stream, target: target, probe: file, languages: languages, hopeful: file == nil)
            return [score.resolution, score.hdrClass, score.nativeHDR, score.remux]
        }
        return picture(b).lexicographicallyPrecedes(picture(a))
    }

    /// The viewer's audio languages ("en,eng").
    static var audioLanguages: String {
        let set = UserDefaults.standard.string(forKey: Pref.audioLanguages) ?? ""
        return LanguageCode.list(set).isEmpty ? "en,eng" : set
    }

    /// Good enough to start before every provider has answered: target resolution at a sound bitrate, no camera
    /// copy or upscale, a WEB-DL/Blu-ray/remux source, a labeled 5.1 or 7.1 layout in a language the viewer
    /// speaks, and a picture Apple devices show. At 4K it must also be HDR: a slower provider often has the HDR
    /// or Dolby Vision version of a title whose first answer is SDR. Anything else waits for the 5-second window.
    static func isStrong(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil) -> Bool {
        let score = Score(stream, target: target, probe: probe, languages: audioLanguages)
        return score.notJunk == 1 && score.decodable == 1 && score.showsPicture == 1 && score.speaks == 1
            && score.hasSound == 1 && score.height == target && score.source >= 4 && score.channels >= 2
            && (target < 2160 || score.hdrClass == 1)
    }

    /// Strong, and about as good as it gets: a disc remux, or a file with a disc copy's bitrate. Waiting for
    /// slower providers wouldn't bring a picture that looks better.
    static func isTop(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil) -> Bool {
        guard isStrong(stream, target: target, probe: probe) else { return false }
        let score = Score(stream, target: target, probe: probe, languages: audioLanguages)
        return score.remux == 1 || score.megabits >= (target >= 2160 ? 48 : 20)
    }

    /// Whether to play this one while some providers still haven't answered. Only a file that was opened, so it's
    /// what it says it is: at once when it's about as good as it gets, after 3 seconds when it's strong.
    static func canStartEarly(_ stream: StreamItem, target: Int, probe: ProbedFile?, after seconds: Double) -> Bool {
        guard let probe, probe.heightClass != nil else { return false }
        // On an HDR TV, a slower provider may still have one that plays in HDR.
        if target >= 2160, Output.current.preferNativeHDR,
           Score(stream, target: target, probe: probe, languages: audioLanguages).nativeHDR == 0 { return false }
        return isTop(stream, target: target, probe: probe)
            || (seconds >= 3 && isStrong(stream, target: target, probe: probe))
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
        let decodable: Int
        let showsPicture: Int
        /// 0 when its sound is only in languages neither the viewer nor the film speaks (a dub).
        let speaks: Int
        /// 0 for a movie file without any sound track, or with only a commentary.
        let hasSound: Int
        /// How high the sound's language is in the viewer's list: the top when the file doesn't name one, 0 for one that
        /// isn't in it.
        let languageFit: Int
        /// 1 when the file itself was opened and read; used after picture, decoder and language.
        let verified: Int
        /// The picture height it counts as: the next one down when the file is too small for its frame size.
        let height: Int?
        let resolution: Int
        /// 1 for any HDR picture (HDR10, HDR10+, HLG, Dolby Vision), 0 for SDR.
        let hdrClass: Int
        /// 1 for HDR that Apple's player sends to an HDR TV (the Universal Engine shows SDR there).
        let nativeHDR: Int
        /// 1 for an untouched copy of the disc.
        let remux: Int
        /// The size in bytes, as H.264 (HEVC counts for more); a usual one when the size isn't known.
        let weight: Double
        let source: Int
        let hdr: Int
        /// 1 for 5.1 and up.
        let surround: Int
        let audio: Int
        let channels: Int
        let bytes: Int64
        /// The bitrate, as H.264 megabits a second (HEVC counts for more); 0 when no size is known.
        let megabits: Double

        /// What comes before the size.
        let picture: [Int]
        /// What decides between files of about the same size.
        let details: [Int]

        init(_ stream: StreamItem, target: Int, probe: ProbedFile? = nil, languages: String = "en,eng", hopeful: Bool = false,
             output: Output = .current) {
            let labels = Labels.of(stream)
            notJunk = labels.notJunk

            // Streams this device can't hardware-decode lose to any that it can.
            let read = probe?.video != nil
            verified = probe?.heightClass != nil || hopeful ? 1 : 0
            if let probe, read {
                decodable = probe.decodable(hardwareAV1: BestStream.hardwareAV1) ? 1 : 0
            } else {
                decodable = (labels.saysAV1 && !BestStream.hardwareAV1) ? 0 : 1
            }

            // The viewer's languages, and the film's own (English unless its title page says otherwise): a Korean
            // film's Korean sound is never "the wrong one".
            let spoken = Set(LanguageCode.list(languages) + [stream.originalLanguage ?? "en"])
            // When the film's own language isn't known, its sound may well be the original: nothing is held against it.
            let unclear = stream.originalLanguage == SpokenLanguages.unclear
            let apple = probe.map { output.usesApple(stream, file: $0, languages: languages) } ?? false
            let track = probe?.playedAudio(languages: languages, apple: apple)
            let language = LanguageCode.canonical(track?.language)
            let matches = apple ? language.map(spoken.contains) : probe?.speaks(spoken)
            speaks = unclear || (matches ?? labels.speaks(spoken)) ? 1 : 0
            hasSound = probe?.videoOnlyFile == true || track?.isAside == true ? 0 : 1
            let wanted = LanguageCode.list(languages)
            let place = language.flatMap(wanted.firstIndex(of:))
            languageFit = language == nil ? wanted.count : place.map { wanted.count - $0 } ?? 0

            if let probe, probe.size > 0 {
                bytes = probe.size
            } else if let size = stream.videoSize, size > 0 {
                bytes = size
            } else {
                bytes = labels.bytes
            }
            let frame = probe?.heightClass ?? labels.height
            // HEVC needs about 60% of H.264's bits for the same picture, AV1 about half. 4K is HEVC unless it says so.
            let worth: Double
            switch probe?.video?.codec ?? labels.codec ?? (frame == 2160 ? "hevc" : "h264") {
            case "av1": worth = 1.9
            case "hevc", "vp9": worth = 1.6
            default: worth = 1
            }
            var minutes: Double = stream.minutes ?? (labels.isEpisode ? 45 : 110)
            if let probe, probe.duration.isFinite, probe.duration > 60 { minutes = probe.duration / 60 }
            let megabytes = Double(bytes) / 1_000_000
            megabits = megabytes > 1 ? megabytes * 8 / (minutes * 60) * worth : 0

            // Too few bits for its frame size: a 2 GB "4K" film shows less than a good 1080p one, whatever it says.
            let starved = megabits > 0 && ((frame == 2160 && megabits < 8) || (frame == 1080 && megabits < 1.8))
            height = starved && (frame ?? 0) <= target ? (frame == 2160 ? 1080 : 720) : frame
            let order: [Int] = target >= 2160 ? [2160, 1440, 1080, 720, 480] : (target == 720 ? [720, 480, 1080, 1440, 2160] : [1080, 720, 1440, 480, 2160])
            if let height, let i = order.firstIndex(of: height) { resolution = order.count - i } else { resolution = 0 }

            hdr = probe?.hdrRank(saysHDR10Plus: labels.saysHDR10Plus) ?? labels.hdr
            hdrClass = hdr >= 2 && !starved ? 1 : 0

            let requiresMPV = output.requiresMPV(stream)
            if probe?.audioOnlyFile == true {
                showsPicture = 0
            } else if let probe, read {
                // The real Dolby Vision profile and storage, and the player that will open it.
                let av1 = BestStream.hardwareAV1
                let shows = requiresMPV ? probe.mpvShowsPicture(hardwareAV1: av1) : probe.showsPicture(hardwareAV1: av1)
                showsPicture = shows ? 1 : 0
            } else {
                showsPicture = labels.showsPicture
            }

            // Prefer a confirmed HDR path. During inspection reserve a chance for a
            // slower MP4/HLS result even when several remuxes have already arrived.
            if output.preferNativeHDR, !requiresMPV, hdrClass == 1 {
                if let probe, read {
                    nativeHDR = apple && (probe.hdrRank(saysHDR10Plus: false) ?? 0) >= 2 ? 1 : 0
                } else {
                    let ext = ((stream.filename ?? stream.playURL?.lastPathComponent ?? "") as NSString).pathExtension.lowercased()
                    nativeHDR = hopeful && ["mp4", "mov", "m4v", "m3u8"].contains(ext) ? 1 : 0
                }
            } else {
                nativeHDR = 0
            }

            // A "remux" with a web copy's bitrate isn't one.
            let fake = labels.source == 6 && megabits > 0 && megabits < (frame == 2160 ? 25 : frame == 1080 ? 9 : 2)
            source = fake ? 4 : labels.source
            remux = source == 6 ? 1 : 0
            audio = probe?.audioRank(labelRank: labels.audio, languages: languages, apple: apple) ?? labels.audio
            channels = probe?.channelsRank(languages: languages, apple: apple) ?? labels.channels
            // TrueHD and DTS-HD tracks are surround when nothing says how many channels they have.
            surround = channels >= 2 || (channels == 0 && [5, 6, 8, 9, 10].contains(audio)) ? 1 : 0

            // A file that doesn't say its size counts as a usual one of its kind.
            weight = worth * (bytes > 0 ? Double(bytes) : Self.usualBytes(height: frame, source: source, episode: labels.isEpisode))

            picture = [notJunk, decodable, showsPicture, hasSound, speaks, verified, resolution, hdrClass, nativeHDR, remux]
            details = [languageFit, source, hdr, surround, audio, channels, Int(bytes)]
        }

        private static func usualBytes(height: Int?, source: Int, episode: Bool) -> Double {
            let gigabytes: [Double]   // hdtv, unknown, webrip, web-dl, blu-ray, remux
            switch height {
            case 2160?, 1440?: gigabytes = [6, 8, 10, 16, 18, 55]
            case 1080?: gigabytes = [3, 3, 4, 6, 8, 26]
            case 720?: gigabytes = [1.5, 1.5, 2, 3, 4, 6]
            default: gigabytes = [1, 1, 1, 1, 1, 4]
            }
            return gigabytes[min(max(source, 1), 6) - 1] * 1_073_741_824 * (episode ? 0.4 : 1)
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
        /// "hevc", "av1" or "h264" when it says so.
        let codec: String?
        let isEpisode: Bool
        /// The languages it says its sound is in, when it names any but not that there are more ("MULTi", "Dual Audio").
        let languages: Set<String>

        func speaks(_ spoken: Set<String>) -> Bool { languages.isEmpty || !languages.isDisjoint(with: spoken) }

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
                    .range(of: "(^|[^a-z0-9])((hd|hq|new)?-?(cam|ts|tc)(-?rip)?|telesync|telecine|pdvd(rip)?|(hq)?pre-?dvd(-?rip)?|scr|screener|dvd-?scr(eener)?)([^a-z0-9]|$)",
                           options: .regularExpression) != nil
            }
            // Made for 3D glasses: on a normal screen it's two squeezed pictures side by side (or one above the other).
            // ("SBS" alone is a TV network in South Korea and Australia.)
            func says3D(_ text: String) -> Bool {
                text.replacingOccurrences(of: "auro[-. ]?3d", with: "", options: .regularExpression)
                    .range(of: "(^|[^a-z0-9])(3d|(half|full|h|f)[-. ]?sbs|(half|full)[-. ]?ou|h-?ou|h-?tab)([^a-z0-9]|$)",
                           options: .regularExpression) != nil
            }
            let junk = saysTheater(stream.text(lookingFor: saysTheater)) || says3D(stream.text(lookingFor: says3D))
                || has("upscale", "upscaling", "ai-enhanced", "ai enhanced")
            notJunk = junk ? 0 : 1

            saysAV1 = word("av1")
            codec = saysAV1 ? "av1" : has("hevc") || word("[xh][ .]?265") ? "hevc" : has("avc") || word("[xh][ .]?264") ? "h264" : nil
            isEpisode = stream.lookedUpFor.count > 1 || word("s[0-9]{1,2}[ ._-]?e[0-9]{1,3}")
            languages = SpokenLanguages.named(in: stream.text { !SpokenLanguages.named(in: $0).isEmpty })
            height = BestStream.height(lower)

            let dv = has("dolby vision", "dovi") || word("dv")
            let hdr10plus = has("hdr10+", "hdr10plus", "hdr10 plus")
            // "HDRip"/"HDRRip" is a low-quality rip, not HDR; HDRezka is a site.
            let hdr10 = lower.range(of: "hdr(?!-?r?ip|ezka)", options: .regularExpression) != nil
            saysHDR10Plus = hdr10plus
            // Dolby Vision straight from a Blu-ray (profile 7), unless it says it was converted.
            let discDV = dv && (has("remux", "bluray", "blu-ray", "bdremux", "bdrip") || word("bd|p7|fel|mel"))
                && !(has("hybrid") || word("p8"))
            if dv && !discDV && (hdr10plus || hdr10) { hdr = 5 }   // DV with an HDR10 base layer
            else if hdr10plus { hdr = 4 }
            else if hdr10 || discDV { hdr = 3 }         // a disc's Dolby Vision plays as its HDR10 picture
            else if dv { hdr = 2 }                      // DV only: no HDR10 fallback
            else { hdr = 1 }
            showsPicture = dv && !discDV && !(hdr10plus || hdr10) ? 0 : 1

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
            else if word("flac") { audio = 7 }   // lossless, like DTS-HD MA
            else if word("aac|opus") { audio = 1 }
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

/// The languages a release names for its sound ("iTA", "TRUEFRENCH", "Hindi Dubbed", a flag).
enum SpokenLanguages {
    private static let words: [String: String] = [
        "eng": "en", "english": "en", "ita": "it", "italian": "it", "italiano": "it",
        "french": "fr", "truefrench": "fr", "vff": "fr", "vfq": "fr", "vf2": "fr", "vfi": "fr", "vof": "fr",
        "german": "de", "deutsch": "de", "spanish": "es", "español": "es", "espanol": "es", "castellano": "es", "latino": "es",
        "portuguese": "pt", "dublado": "pt", "hindi": "hi", "hin": "hi", "tamil": "ta", "telugu": "te", "malayalam": "ml",
        "kannada": "kn", "bengali": "bn", "punjabi": "pa", "rus": "ru", "russian": "ru", "ukr": "uk", "ukrainian": "uk",
        "polish": "pl", "lektor": "pl", "czech": "cs", "hungarian": "hu", "turkish": "tr", "korean": "ko",
        "japanese": "ja", "jpn": "ja", "chinese": "zh", "mandarin": "zh", "cantonese": "zh", "thai": "th",
        "vietnamese": "vi", "arabic": "ar", "persian": "fa", "farsi": "fa", "dutch": "nl", "swedish": "sv",
        "danish": "da", "norwegian": "no", "finnish": "fi", "romanian": "ro", "greek": "el",
    ]
    private static let flags: [Character: String] = [
        "🇬🇧": "en", "🇺🇸": "en", "🇦🇺": "en", "🇨🇦": "en", "🇮🇹": "it", "🇫🇷": "fr", "🇩🇪": "de", "🇪🇸": "es", "🇲🇽": "es", "🇵🇹": "pt",
        "🇧🇷": "pt", "🇮🇳": "hi", "🇷🇺": "ru", "🇺🇦": "uk", "🇵🇱": "pl", "🇨🇿": "cs", "🇭🇺": "hu", "🇹🇷": "tr", "🇰🇷": "ko", "🇯🇵": "ja",
        "🇨🇳": "zh", "🇹🇼": "zh", "🇹🇭": "th", "🇻🇳": "vi", "🇸🇦": "ar", "🇮🇷": "fa", "🇳🇱": "nl", "🇸🇪": "sv", "🇩🇰": "da", "🇳🇴": "no",
        "🇫🇮": "fi", "🇷🇴": "ro", "🇬🇷": "el",
    ]
    /// Any of the words, but not when it's about the subtitles: "ITA SUB", "English subs", "Sub.ITA", "subs: french".
    private static let anyWord = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}])(?<!subs?[ ._:-])(?<!subs?: )(?:"# + words.keys.sorted().joined(separator: "|")
        + #")(?![\p{L}\p{N}])(?![ ._-]?(?:subs?|subtitles?|subbed)(?![\p{L}]))"#)
    /// It has more than one sound track, or its own sound with subtitles: the names don't tell it all.
    private static let more = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}])(?:multi|dual|(?<!web[-. ])dl|original[ ._-]audio|vost[a-z]*|subfrench)(?![\p{L}\p{N}])"#)

    /// Two-letter codes; empty when the text (in lower case) names none, or says there are more.
    static func named(in text: String) -> Set<String> {
        let whole = NSRange(text.startIndex..., in: text)
        var out = Set(text.compactMap { flags[$0] })
        for match in anyWord.matches(in: text, range: whole) {
            if let range = Range(match.range, in: text), let code = words[String(text[range])] { out.insert(code) }
        }
        return out.isEmpty || more.firstMatch(in: text, range: whole) != nil ? [] : out
    }

    /// Made somewhere that isn't mainly English-speaking, in a language the country alone doesn't tell (India has many).
    static let unclear = "unclear"
    private static let english: Set<String> = [
        "united states", "united states of america", "usa", "us", "united kingdom", "uk", "england", "scotland", "wales",
        "canada", "australia", "new zealand", "ireland",
    ]

    /// The language of a film or show from this country ("South Korea"). Nil when it's English or no country is given.
    static func ofCountry(_ country: String?) -> String? {
        // The first one listed is where it was made; the others often only paid for it.
        guard let first = country?.split(separator: ",").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !first.isEmpty, first != "n/a", !english.contains(first) else { return nil }
        let known: [String: String] = ["south korea": "ko", "japan": "ja", "china": "zh", "hong kong": "zh", "taiwan": "zh", "thailand": "th",
                "vietnam": "vi", "france": "fr", "germany": "de", "west germany": "de", "austria": "de", "italy": "it",
                "spain": "es", "mexico": "es", "argentina": "es", "colombia": "es", "chile": "es", "brazil": "pt",
                "portugal": "pt", "russia": "ru", "soviet union": "ru", "ukraine": "uk", "poland": "pl", "turkey": "tr",
                "sweden": "sv", "denmark": "da", "norway": "no", "finland": "fi", "netherlands": "nl", "greece": "el",
                "hungary": "hu", "czech republic": "cs", "romania": "ro", "iran": "fa", "egypt": "ar"]
        return known[first] ?? unclear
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
