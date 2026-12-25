import Foundation

/// When a stream found while another one is already playing is worth changing to, and when that can be done
/// without the viewer noticing more than a sharper picture.
enum BetterStream {
    /// Whether `a` is an improvement on `b`, the one playing: a cleaner copy or sound the viewer understands, else a
    /// clearly better picture (4K against 1080p, HDR against none, a disc remux against a smaller copy) with sound
    /// that's no worse. Only a file that was opened counts, so it's what it says it is.
    static func improves(_ a: StreamItem, on b: StreamItem, probe: (StreamItem) -> ProbedFile?) -> Bool {
        guard let compared = compare(a, b, probe: probe) else { return false }
        return compared.basics > 0 || (compared.basics == 0 && compared.soundKept && BestStream.clearlyBetter(a, than: b, probe: probe))
    }

    /// The same kind of picture with at least half as many bits again. Worth offering to someone who asks for the best
    /// one there is, not worth changing a video that's playing.
    static func isRicher(_ a: StreamItem, than b: StreamItem, probe: (StreamItem) -> ProbedFile?) -> Bool {
        guard let compared = compare(a, b, probe: probe), compared.basics == 0, compared.soundKept,
              compared.b.megabits > 0,
              !BestStream.clearlyBetter(b, than: a, probe: probe) else { return false }
        return compared.a.megabits >= compared.b.megabits * 1.5
    }

    private static func compare(_ a: StreamItem, _ b: StreamItem, probe: (StreamItem) -> ProbedFile?)
        -> (basics: Int, soundKept: Bool, a: BestStream.Score, b: BestStream.Score)? {
        guard let file = probe(a), file.heightClass != nil, !isSame(a, b) else { return nil }
        let target = BestStream.targetHeight, languages = BestStream.audioLanguages
        let x = BestStream.Score(a, target: target, probe: file, languages: languages)
        let y = BestStream.Score(b, target: target, probe: probe(b), languages: languages)
        func basics(_ s: BestStream.Score) -> [Int] { [s.notJunk, s.decodable, s.showsPicture, s.hasSound, s.speaks] }
        let order = basics(x) == basics(y) ? 0 : basics(y).lexicographicallyPrecedes(basics(x)) ? 1 : -1
        return (order, x.surround >= y.surround && x.languageFit >= y.languageFit, x, y)
    }

    /// The same link, or the same release from two add-ons.
    static func isSame(_ a: StreamItem, _ b: StreamItem) -> Bool {
        a.id == b.id || BestStream.distinct([b, a], count: 2).count < 2
    }

    /// Two copies of one film are timed alike: the same spot in both shows the same scene. (A disc with an extra
    /// studio logo, or a copy at the European speed, is seconds or minutes longer.)
    static func isTimedAlike(_ a: Double, _ b: Double) -> Bool {
        a > 60 && b > 60 && abs(a - b) <= 2
    }

    /// Far enough from the end for it to matter, and before any credits.
    static func isWorthIt(position: Double, duration: Double) -> Bool {
        duration > 300 && position < duration * 0.8 && duration - position > 300
    }

    /// The track the viewer listens to, and their subtitles, are in the new file too. Subtitles from add-ons come along.
    static func keepsTracks(_ file: ProbedFile, audio: String?, subtitles: String?, addonSubtitles: Bool) -> Bool {
        if let audio = LanguageCode.canonical(audio), file.speaks([audio]) != true { return false }
        guard let subtitles = LanguageCode.canonical(subtitles) else { return true }
        return addonSubtitles || file.subtitles.contains { LanguageCode.canonical($0) == subtitles }
    }

    /// Whether the stream standing by loads fast enough to play without stopping: `gained` seconds of video in
    /// `time` seconds. A full buffer says it does.
    static func keepsUp(gained: Double, in time: Double, full: Bool) -> Bool {
        full || (time >= 1 && gained >= time * 1.5)
    }

    /// Enough of it is there to start: 10 seconds, or as much as it will hold.
    static func isLoaded(_ buffered: Double, full: Bool) -> Bool { buffered >= 10 || (full && buffered >= 3) }

    /// How far ahead to have the new stream wait, more each time it wasn't ready before the video got there.
    static func lead(attempt: Int, speed: Double) -> Double {
        [12, 20, 35, 60][min(max(attempt, 0), 3)] * max(1, speed)
    }

    /// "4K · Dolby Vision · Dolby Atmos", for a message or a button.
    static func label(_ stream: StreamItem, file: ProbedFile?) -> String {
        let text = [stream.name ?? "", stream.details, stream.filename ?? ""].joined(separator: " ")
        let badges = file?.badges(description: text, hardwareAV1: BestStream.hardwareAV1, languages: BestStream.audioLanguages) ?? []
        return badges.joined(separator: " · ")
    }
}

/// What the player is really showing right now, from the player itself.
struct StreamFacts: Equatable {
    var engine = ""
    var width = 0
    var height = 0
    /// FFmpeg's or Apple's codec name: "hevc", "h264", "av1".
    var videoCodec = ""
    /// "pq" and "hlg" are HDR; empty when it isn't known.
    var transfer = ""
    var dolbyVision = false
    /// The HDR picture reaches this screen as HDR.
    var showsHDR = true
    var framesPerSecond: Double = 0
    /// Bits a second for the whole file; 0 when it isn't known.
    var bitrate: Double = 0
    var audioCodec = ""
    var audioProfile = ""
    var audioChannels = 0
    var audioLanguage = ""
    /// Seconds loaded ahead.
    var buffered: Double = 0
    var size: Int64 = 0

    struct Row: Identifiable, Equatable {
        let name: String
        let value: String
        var id: String { name }
    }

    var rows: [Row] {
        var out: [Row] = []
        if width > 0, height > 0 {
            let kind = width >= 3200 ? "4K" : width >= 2200 ? "1440p" : width >= 1700 ? "1080p" : width >= 1100 ? "720p" : "SD"
            out.append(Row(name: "Picture", value: "\(kind) (\(width) × \(height))"))
        }
        let isHDR = dolbyVision || ["pq", "hlg"].contains(transfer)
        if isHDR {
            let kind = dolbyVision ? "Dolby Vision" : transfer == "hlg" ? "HLG" : "HDR10"
            out.append(Row(name: "Color", value: showsHDR ? kind : "\(kind), shown in standard color"))
        } else if !transfer.isEmpty {
            out.append(Row(name: "Color", value: "Standard"))
        }
        var video = Self.videoName(videoCodec)
        if bitrate >= 100_000 { video += (video.isEmpty ? "" : ", ") + String(format: "%.1f Mbps", bitrate / 1_000_000) }
        if !video.isEmpty { out.append(Row(name: "Video", value: video)) }
        var sound = [Self.audioName(audioCodec, profile: audioProfile)]
        switch audioChannels {
        case 8...: sound.append("7.1")
        case 6, 7: sound.append("5.1")
        case 2: sound.append("Stereo")
        case 1: sound.append("Mono")
        default: break
        }
        let named = sound.filter { !$0.isEmpty }.joined(separator: " ")
        let full = [named, audioLanguage].filter { !$0.isEmpty }.joined(separator: ", ")
        if !full.isEmpty { out.append(Row(name: "Sound", value: full)) }
        if size > 0 { out.append(Row(name: "File size", value: String(format: "%.1f GB", Double(size) / 1_000_000_000))) }
        if buffered >= 1 { out.append(Row(name: "Loaded ahead", value: "\(Int(buffered)) seconds")) }
        if !engine.isEmpty { out.append(Row(name: "Player", value: engine)) }
        return out
    }

    static func videoName(_ codec: String) -> String {
        switch codec.lowercased() {
        case "": return ""
        case "hevc", "hvc1", "hev1", "dvh1", "dvhe": return "HEVC"
        case "h264", "avc1", "avc3": return "H.264"
        case "av1", "av01": return "AV1"
        case "vp9": return "VP9"
        default: return codec.uppercased()
        }
    }

    static func audioName(_ codec: String, profile: String) -> String {
        let atmos = profile.lowercased().contains("atmos")
        switch codec.lowercased() {
        case "": return ""
        case "truehd": return atmos ? "Dolby TrueHD Atmos" : "Dolby TrueHD"
        case "eac3", "ec-3", "ec+3": return atmos ? "Dolby Atmos" : "Dolby Digital Plus"
        case "ac3", "ac-3": return "Dolby Digital"
        case "dts": return profile.uppercased().hasPrefix("DTS") ? profile : "DTS"
        case "aac": return "AAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        default: return codec.hasPrefix("pcm_") ? "PCM" : codec.uppercased()
        }
    }
}
