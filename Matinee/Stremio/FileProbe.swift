import Foundation

/// What a stream's file actually contains, read from the file itself (its container header: an MKV's
/// track list, an MP4's index) instead of the addon's description of it. `StreamProber` reads it;
/// Best Match, the backups and the choice of player use it whenever a file has been read.
struct ProbedFile: Equatable, Sendable {
    enum Transfer: Equatable, Sendable {
        case sdr, pq, hlg
        /// The header doesn't say (common for HEVC in MP4, where it's only inside the video itself).
        case unknown
    }

    struct Video: Equatable, Sendable {
        /// FFmpeg's codec name: "hevc", "h264", "av1", "vp9", ...
        var codec: String
        /// The MP4 sample entry ("hvc1", "hev1", "avc1", "dvh1", "dvhe", "av01"); empty for MKV.
        var tag: String
        var width: Int
        var height: Int
        var transfer: Transfer
        /// Dolby Vision profile (5, 7, 8 ...), nil when the file has none.
        var dvProfile: Int?
        /// What the Dolby Vision base layer is on its own: 1 HDR10, 2 SDR, 4 HLG, 6 Blu-ray HDR10, 0 nothing usable.
        var dvCompatibility: Int?
    }

    struct Audio: Equatable, Sendable {
        /// FFmpeg's codec name: "truehd", "eac3", "ac3", "dts", "aac", "flac", "opus", "mp3", ...
        var codec: String
        var channels: Int
        /// FFmpeg's profile name when the header gives one ("DTS-HD MA", "Dolby Digital Plus + Dolby Atmos").
        var profile: String?
    }

    /// FFmpeg's demuxer name: "matroska,webm", "mov,mp4,m4a,3gp,3g2,mj2", "hls", ...
    var container: String
    /// Seconds; 0 when the file doesn't say.
    var duration: Double
    /// Bytes; 0 when the server doesn't say.
    var size: Int64
    var video: Video?
    var audio: [Audio]
    /// The languages of the file's own subtitles ("eng"), without the ones only for signs and foreign lines.
    var subtitles: [String] = []

    var isMP4: Bool { container.contains("mp4") || container.contains("mov") }
    var isHLS: Bool { container == "hls" }

    /// Complete track tables in indexed files are conclusive. A playlist or a
    /// partial transport stream can expose its video track later.
    var audioOnlyFile: Bool {
        guard video == nil, !audio.isEmpty else { return false }
        return isMP4 || container.contains("matroska") || container.contains("webm")
            || ["mp3", "flac", "wav", "aac"].contains(container)
    }

    // MARK: Picture

    /// The picture height class from the real frame size (widths decide, so a 3840x1600 film is 4K).
    var heightClass: Int? {
        guard let v = video, v.width > 0 || v.height > 0 else { return nil }
        if v.width > 0 {
            return v.width >= 3200 ? 2160 : v.width >= 2200 ? 1440 : v.width >= 1700 ? 1080 : v.width >= 1100 ? 720 : 480
        }
        return v.height >= 1800 ? 2160 : v.height >= 1300 ? 1440 : v.height >= 900 ? 1080 : v.height >= 650 ? 720 : 480
    }

    /// Whether this device decodes the video in hardware (AV1 needs a decoder some devices don't have).
    func decodable(hardwareAV1: Bool) -> Bool {
        video?.codec != "av1" || hardwareAV1
    }

    /// Apple's player opens this file and shows its picture and plays its sound: an MP4 or MOV (or HLS) with
    /// video stored the way Apple draws it and sound it decodes.
    func appleCanPlay(hardwareAV1: Bool) -> Bool {
        guard isMP4 || isHLS else { return false }
        if let v = video {
            switch v.codec {
            case "h264", "mpeg4":
                break
            case "hevc":
                // HEVC (and Dolby Vision on it) has to be stored as hvc1/dvh1; hev1/dvhe play as sound only.
                if ["hev1", "dvhe"].contains(v.tag) { return false }
            case "av1":
                if !hardwareAV1 { return false }
            default:
                return false
            }
        }
        // The sound has to be something Apple decodes (no TrueHD, DTS or Opus).
        let appleAudio: Set<String> = ["aac", "ac3", "eac3", "alac", "mp3", "flac", "pcm_s16le", "pcm_s24le"]
        return audio.isEmpty || audio.contains { appleAudio.contains($0.codec) }
    }

    /// The picture reaches the screen with the player that will play it: Apple's player when it can,
    /// otherwise mpv. In mpv, Dolby Vision profile 7 (Blu-ray dual layer) can play as sound over a black
    /// screen and profile 5 (Dolby Vision only, no HDR10 base) shows wrong colors; Apple's player shows
    /// MP4 Dolby Vision properly.
    func showsPicture(hardwareAV1: Bool) -> Bool {
        appleCanPlay(hardwareAV1: hardwareAV1) || mpvShowsPicture(hardwareAV1: hardwareAV1)
    }

    /// The same for mpv alone.
    func mpvShowsPicture(hardwareAV1: Bool) -> Bool {
        guard let v = video else { return true }
        guard decodable(hardwareAV1: hardwareAV1) else { return false }
        return !(v.dvProfile == 7 || v.dvProfile == 5 || (v.dvProfile != nil && v.dvCompatibility == 0))
    }

    /// Whether Apple's player, which can't load addon subtitles, should play this file (one it can play) when
    /// the viewer wants subtitles: when the file has its own in one of `languages` ("en,eng"), or when only
    /// Apple's player shows its picture properly.
    func appleSuitsSubtitles(languages: String, hardwareAV1: Bool) -> Bool {
        subtitles.contains { LanguageCode.rank($0, in: languages) != nil } || !mpvShowsPicture(hardwareAV1: hardwareAV1)
    }

    /// HDR on the same scale as `BestStream.Score.hdr` (5 Dolby Vision with an HDR10 base, 4 HDR10+,
    /// 3 HDR10/HLG, 2 Dolby Vision only, 1 SDR). Nil when the header doesn't say; HDR10+ can only come from
    /// the description (its metadata is inside the video), so `saysHDR10Plus` lifts a real HDR10 file to it.
    func hdrRank(saysHDR10Plus: Bool) -> Int? {
        guard let v = video else { return nil }
        if let profile = v.dvProfile {
            let base = v.dvCompatibility ?? (profile == 5 ? 0 : 1)
            if [1, 6].contains(base) || v.transfer == .pq { return 5 }
            if base == 4 || v.transfer == .hlg { return 3 }
            return 2
        }
        switch v.transfer {
        case .pq: return saysHDR10Plus ? 4 : 3
        case .hlg: return 3
        case .sdr: return 1
        case .unknown: return nil
        }
    }

    // MARK: Sound

    /// The best sound in the file, on `BestStream.Score.audio`'s scale. The header gives the codec and
    /// channel count; Atmos, DTS:X and DTS-HD MA ride inside the stream and the header often doesn't name
    /// them, so `labelRank` (the description's rank) only lifts a track of the same codec family.
    func audioRank(labelRank: Int) -> Int? {
        guard !audio.isEmpty else { return nil }
        return audio.map { a -> Int in
            let profile = (a.profile ?? "").lowercased()
            let own: Int
            let family: Set<Int>
            switch a.codec {
            case "truehd":
                // An "Atmos" in the description (rank 6 or 10) on a real TrueHD track is TrueHD Atmos.
                own = (profile.contains("atmos") || [6, 10].contains(labelRank)) ? 10 : 8; family = [8, 10]
            case "dts":
                own = profile.contains("dts:x") ? 9 : profile.contains("ma") ? 7 : profile.contains("hd") ? 5 : 3
                family = [3, 5, 7, 9]
            case "eac3":
                own = profile.contains("atmos") ? 6 : 4; family = [4, 6]
            case "ac3": own = 2; family = [2]
            case "flac", "alac", "pcm_s16le", "pcm_s24le": own = 3; family = []
            case "aac", "opus", "mp3", "vorbis": own = 1; family = []
            default: own = 0; family = []
            }
            return family.contains(labelRank) ? max(own, labelRank) : own
        }.max()
    }

    /// The widest sound track, on `BestStream.Score.channels`' scale (3 7.1, 2 5.1, 1 stereo).
    var channelsRank: Int? {
        guard let most = audio.map(\.channels).max(), most > 0 else { return nil }
        return most >= 8 ? 3 : most >= 6 ? 2 : most >= 2 ? 1 : 0
    }

    // MARK: Badges

    /// What a title page shows next to Play, from the file itself: "4K", "Dolby Vision", "Dolby Atmos" and so on.
    /// `description` (the stream's name and details) only adds what a header can't say: HDR10+ on a real HDR10
    /// picture, Atmos or DTS:X on sound that can carry them.
    func badges(description: String, hardwareAV1: Bool) -> [String] {
        let text = description.lowercased()
        var out: [String] = []
        switch heightClass {
        case 2160?: out.append("4K")
        case 1440?: out.append("1440p")
        case 1080?: out.append("1080p")
        case 720?: out.append("720p")
        case .some: out.append("SD")
        case nil: break
        }
        if let v = video {
            let base = v.dvCompatibility ?? (v.dvProfile == 5 ? 0 : 1)
            if v.dvProfile != nil && showsPicture(hardwareAV1: hardwareAV1) {
                out.append("Dolby Vision")
            } else if v.transfer == .pq || (v.dvProfile != nil && [1, 6].contains(base)) {
                // A Dolby Vision file whose Dolby Vision part won't be used here still has its HDR10 picture.
                out.append(text.contains("hdr10+") || text.contains("hdr10plus") ? "HDR10+" : "HDR10")
            } else if v.transfer == .hlg || base == 4 {
                out.append("HLG")
            }
        }
        let codecs = Set(audio.map(\.codec))
        let atmos = text.contains("atmos") || audio.contains { ($0.profile ?? "").lowercased().contains("atmos") }
        if atmos && !codecs.isDisjoint(with: ["truehd", "eac3"]) {
            out.append("Dolby Atmos")
        } else if codecs.contains("dts") && (text.contains("dts:x") || text.contains("dts-x") || text.contains("dtsx")) {
            out.append("DTS:X")
        } else if let most = audio.map(\.channels).max(), most >= 6 {
            out.append(most >= 8 ? "7.1" : "5.1")
        }
        return out
    }

    // MARK: Not the real thing

    /// A debrid service's "not cached yet" clip (about 30 seconds saying the file is downloading) where a
    /// movie or episode should be.
    func isPlaceholderClip(isTitle: Bool, isLive: Bool) -> Bool {
        ProgressRules.isPlaceholderClip(duration: duration, isLive: isLive, isTitle: isTitle)
    }
}

/// What opening a stream's file found.
enum ProbeOutcome: Equatable, Sendable {
    /// The file opened and its header was read.
    case file(ProbedFile)
    /// The link is dead: the server refused it (an HTTP error) or sent something that isn't a video.
    case unplayable
    /// The server answered that it can't send the file right now (an error on its side, or too many requests).
    case busy
    /// No answer in time (or a network error): unknown, so the stream is judged by its description.
    case unknown

    var file: ProbedFile? {
        if case let .file(f) = self { return f }
        return nil
    }

    /// How long this answer counts. A file that was read stays what it is. A refused link, a busy server or a
    /// "not cached yet" clip can be the real file a few minutes later, once the service has finished with it.
    var goodFor: TimeInterval {
        if let file, !file.isPlaceholderClip(isTitle: true, isLive: false) { return .infinity }
        return 180
    }
}
