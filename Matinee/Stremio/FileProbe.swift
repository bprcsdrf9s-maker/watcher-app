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
        /// The track's language ("eng"); nil when the file doesn't say.
        var language: String? = nil
        /// The track's own name ("DTS-HD MA 7.1", "Director's Commentary").
        var title: String? = nil
        /// The file marks it as the track to play.
        var isDefault = false
        /// The file marks it as commentary, audio description or the like.
        var isExtra = false

        var supportedByApple: Bool {
            ["aac", "ac3", "eac3", "alac", "mp3", "flac", "pcm_s16le", "pcm_s24le"].contains(codec)
        }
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

    /// A playlist can declare its separate audio renditions later. Only penalize
    /// missing sound when the indexed movie itself has no audio track.
    var videoOnlyFile: Bool {
        video != nil && audio.isEmpty && (isMP4 || container.contains("matroska") || container.contains("webm"))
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
        guard isMP4 || isHLS, video?.dvProfile != 7 else { return false }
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
        return audio.isEmpty || audio.contains(where: \.supportedByApple)
    }

    /// Whether Apple's player opens this file when the engine is chosen automatically. Ranking and playback share it.
    /// `subtitles` are the languages to turn on, nil when they stay off.
    func prefersApple(hardwareAV1: Bool, languages: String, subtitles: String?) -> Bool {
        guard appleCanPlay(hardwareAV1: hardwareAV1) else { return false }
        if appleLosesSound(languages: languages) && mpvShowsPicture(hardwareAV1: hardwareAV1) { return false }
        guard let subtitles else { return true }
        return appleSuitsSubtitles(languages: subtitles, hardwareAV1: hardwareAV1)
    }

    /// The picture reaches the screen with the player that will play it: Apple's player when it can,
    /// otherwise mpv. Dolby Vision without an HDR10 picture under it (profile 5) can show wrong colors in mpv;
    /// Apple's player shows MP4 Dolby Vision properly. Blu-ray Dolby Vision (profile 7) always has an HDR10
    /// picture, and mpv plays that one (`MPVPlayer` leaves the Dolby Vision part out).
    func showsPicture(hardwareAV1: Bool) -> Bool {
        appleCanPlay(hardwareAV1: hardwareAV1) || mpvShowsPicture(hardwareAV1: hardwareAV1)
    }

    /// The same for mpv alone.
    func mpvShowsPicture(hardwareAV1: Bool) -> Bool {
        guard let v = video else { return true }
        guard decodable(hardwareAV1: hardwareAV1) else { return false }
        if v.dvProfile == 7 { return v.dvCompatibility != 0 && v.transfer != .sdr }
        return !(v.dvProfile == 5 || (v.dvProfile != nil && v.dvCompatibility == 0))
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
        // Blu-ray Dolby Vision plays as its HDR10 picture.
        if v.dvProfile == 7 {
            guard v.dvCompatibility != 0, v.transfer != .sdr else { return 1 }
            return saysHDR10Plus ? 4 : 3
        }
        if let profile = v.dvProfile {
            let base = v.dvCompatibility ?? (profile == 5 ? 0 : 1)
            // A PQ transfer alone does not give a DV-only file an HDR10 fallback.
            if base == 0 || profile == 5 { return 2 }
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

    /// The track that plays for a viewer with this audio language setting ("en,eng"): see `SoundChoice`.
    func playedAudio(languages: String, apple: Bool = false) -> Audio? {
        // A Dolby Vision-only MP4 needs Apple's player to show its picture: only the sound that one decodes counts.
        let needsApple = !mpvShowsPicture(hardwareAV1: true) && appleCanPlay(hardwareAV1: true)
        let tracks = (apple || needsApple) ? audio.filter(\.supportedByApple) : audio
        return SoundChoice.best(tracks, languages: languages).map { tracks[$0] }
    }

    /// The sound that will play, on `BestStream.Score.audio`'s scale. The header gives the codec and
    /// channel count; Atmos, DTS:X and DTS-HD MA ride inside the stream and the header often doesn't name
    /// them, so `labelRank` (the description's rank) only lifts a track of the same codec family.
    func audioRank(labelRank: Int, languages: String = "en,eng", apple: Bool = false) -> Int? {
        guard let track = playedAudio(languages: languages, apple: apple) else { return nil }
        let own = track.rank
        guard isDescribed(track) else { return own }
        let family: Set<Int>
        switch track.codec {
        // An "Atmos" in the description (rank 6 or 10) on a real TrueHD track is TrueHD Atmos.
        case "truehd": return [6, 10].contains(labelRank) ? 10 : own
        case "dts": family = [3, 5, 7, 9]
        case "eac3": family = [4, 6]
        default: family = []
        }
        return family.contains(labelRank) ? max(own, labelRank) : own
    }

    /// How wide the sound that will play is, on `BestStream.Score.channels`' scale (3 7.1, 2 5.1, 1 stereo).
    func channelsRank(languages: String = "en,eng", apple: Bool = false) -> Int? {
        guard let channels = playedAudio(languages: languages, apple: apple)?.channels, channels > 0 else { return nil }
        return channels >= 8 ? 3 : channels >= 6 ? 2 : channels >= 2 ? 1 : 0
    }

    /// Whether the file has sound in one of these languages ("en", "ja"). Nil when it can't say: no track
    /// names its language.
    func speaks(_ languages: Set<String>) -> Bool? {
        let main = audio.filter { !$0.isAside }
        let spoken = (main.isEmpty ? audio : main).map { LanguageCode.canonical($0.language) }
        if spoken.contains(where: { $0.map(languages.contains) ?? false }) { return true }
        return spoken.isEmpty || spoken.contains(nil) ? nil : false
    }

    /// The description's "Atmos" or "DTS:X" is about the first of the film's own tracks with that codec, not about
    /// a dub further down the file.
    private func isDescribed(_ track: Audio) -> Bool {
        // An Atmos label on a TrueHD release does not establish Atmos on its DD+ fallback.
        if track.codec == "eac3", audio.contains(where: { $0.codec == "truehd" && !$0.isAside }) { return false }
        return audio.first { $0.codec == track.codec && !$0.isAside } == track
    }

    /// Apple's player would leave out the track that should play (TrueHD, DTS) and has only a lesser one: stereo
    /// where that one is surround, another language, or a commentary.
    func appleLosesSound(languages: String) -> Bool {
        guard let wanted = SoundChoice.best(audio, languages: languages) else { return false }
        let track = audio[wanted]
        guard !track.supportedByApple else { return false }
        let others = audio.filter(\.supportedByApple)
        guard let best = SoundChoice.best(others, languages: languages) else { return true }
        let other = others[best]
        return other.isAside || LanguageCode.canonical(other.language) != LanguageCode.canonical(track.language)
            || (other.channels < 6 && other.channels < track.channels)
    }

    // MARK: Badges

    /// What a title page shows next to Play, from the file itself: "4K", "Dolby Vision", "Dolby Atmos" and so on.
    /// `description` (the stream's name and details) only adds what a header can't say: HDR10+ on a real HDR10
    /// picture, Atmos or DTS:X on sound that can carry them.
    func badges(description: String, hardwareAV1: Bool, languages: String = "en,eng", apple: Bool = false) -> [String] {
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
            if v.dvProfile != nil && v.dvProfile != 7 && showsPicture(hardwareAV1: hardwareAV1) {
                out.append("Dolby Vision")
            } else if (hdrRank(saysHDR10Plus: false) ?? 0) >= 3 && (v.transfer == .pq || (v.dvProfile != nil && [1, 6].contains(base))) {
                // A Dolby Vision file whose Dolby Vision part won't be used here still has its HDR10 picture.
                out.append(text.contains("hdr10+") || text.contains("hdr10plus") ? "HDR10+" : "HDR10")
            } else if v.transfer == .hlg || base == 4 {
                out.append("HLG")
            }
        }
        if let track = playedAudio(languages: languages, apple: apple) {
            let detail = ((track.profile ?? "") + " " + (track.title ?? "")).lowercased()
            let tagged = isDescribed(track) ? text : ""
            if ["truehd", "eac3"].contains(track.codec) && (detail.contains("atmos") || tagged.contains("atmos")) {
                out.append("Dolby Atmos")
            } else if track.codec == "dts" && (track.rank == 9 || tagged.contains("dts:x") || tagged.contains("dts-x") || tagged.contains("dtsx")) {
                out.append("DTS:X")
            } else if track.channels >= 6 {
                out.append(track.channels >= 8 ? "7.1" : "5.1")
            }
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

extension ProbedFile.Audio {
    /// Not the film's own sound: a commentary, a description for blind viewers, the music alone.
    var isAside: Bool {
        isExtra || (title ?? "").lowercased().range(
            of: #"comment(ary|aries)|descri(ptive|ption|bed)|visually|for the blind|isolated|(music|score|effects) only|karaoke|(^|[^a-z])(ad|dvs)([^a-z]|$)"#,
            options: .regularExpression) != nil
    }

    /// How good the track is, on `BestStream.Score.audio`'s scale, from its codec, profile and own name.
    var rank: Int {
        let says = ((profile ?? "") + " " + (title ?? "")).lowercased()
        switch codec {
        case "truehd": return says.contains("atmos") ? 10 : 8
        case "dts":
            if ["dts:x", "dts-x", "dtsx"].contains(where: says.contains) { return 9 }
            let master = says.range(of: #"dts[-. ]?hd[-. ]?ma|master audio|(^|[^a-z])ma([^a-z]|$)"#, options: .regularExpression) != nil
            // A plain DTS track has at most 6.1 channels.
            if master || channels >= 8 { return 7 }
            return says.contains("hd") ? 5 : 3
        case "eac3": return says.contains("atmos") ? 6 : 4
        case "ac3": return 2
        // Lossless, like DTS-HD MA.
        case "flac", "alac": return 7
        case _ where codec.hasPrefix("pcm_"): return 7
        case "aac", "opus", "mp3", "vorbis": return 1
        default: return 0
        }
    }
}

/// Which of a file's sound tracks plays: the viewer's language first, never a commentary while the film's own
/// sound is there, then the best one. Players go by the file's "default" mark alone, and many Blu-ray copies put
/// that on a small Dolby Digital track kept for old receivers, or have a commentary first.
enum SoundChoice {
    static func best(_ tracks: [ProbedFile.Audio], languages setting: String) -> Int? {
        let all = Array(tracks.indices)
        let film = all.filter { !tracks[$0].isAside }
        let pool = film.isEmpty ? all : film
        guard let first = pool.first else { return nil }

        let wanted = LanguageCode.list(setting)
        func place(_ i: Int) -> Int? { LanguageCode.canonical(tracks[i].language).flatMap(wanted.firstIndex(of:)) }
        var group: [Int]
        if let top = pool.compactMap(place).min() {
            group = pool.filter { place($0) == top }
            // A setting that names one kind of a language ("pt-BR", "pob") gets that one when it's there.
            for code in setting.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) })
            where (code.contains("-") || code == "pob") && LanguageCode.canonical(code) == wanted[top] {
                let exact = group.filter { tracks[$0].language?.lowercased() == code }
                if !exact.isEmpty { group = exact; break }
            }
        } else {
            // None in the viewer's language: the one the file says to play, and others in that same language.
            let marked = pool.filter { tracks[$0].isDefault }
            let home = marked.first ?? first
            let language = LanguageCode.canonical(tracks[home].language)
            if language == nil && marked.count == 1 { return home }
            group = pool.filter { LanguageCode.canonical(tracks[$0].language) == language }
        }
        return group.max { a, b in
            let x = order(tracks[a]), y = order(tracks[b])
            if x != y { return x.lexicographicallyPrecedes(y) }
            return a > b   // the earlier track wins a tie
        }
    }

    /// Surround before stereo, then the codec, then more channels, then the file's own mark.
    private static func order(_ track: ProbedFile.Audio) -> [Int] {
        // Headers seldom say that a DTS track is DTS-HD, and even a plain one has more bits than Dolby Digital Plus.
        let codec = track.codec == "dts" ? max(track.rank, 5) : track.rank
        return [track.channels >= 5 ? 1 : 0, codec, track.channels, track.isDefault ? 1 : 0]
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
