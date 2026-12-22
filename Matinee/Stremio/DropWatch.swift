import Foundation

/// Tells a lost connection from the real end of a video, and remembers where to pick it up again.
///
/// When the connection drops, mpv plays what it already has and then reports the end of the file, wherever
/// that is. A jump it can't load lands on the very last second instead. So the place is kept here, from times
/// playback really reached or the viewer asked for.
struct DropWatch {
    /// Where playback is, or where the viewer jumped to: the spot to come back to.
    private(set) var place: Double
    /// Times the stream was opened again since it last played for `settled` seconds in a row.
    private(set) var tries = 0

    /// The player's last time, whether or not it counted.
    private var last: Double?
    /// Seconds played in a row, without a jump.
    private var steady: Double = 0
    /// A jump that hasn't landed yet: until it does, the player still reports the old spot.
    private var jumping = false

    /// This much steady playback means a lost connection is behind us.
    private static let settled: Double = 10
    /// How long to wait before each new try. After the last one the player gives up.
    private static let waits: [TimeInterval] = [0, 2, 4, 8, 15, 30, 30, 30]

    init(startAt: Double) { place = max(0, startAt) }

    /// The player reports this time. False when it isn't one to show: the old spot during a jump, or the
    /// last second of the file that nobody jumped to.
    mutating func moved(to time: Double, duration: Double) -> Bool {
        guard time.isFinite else { return false }
        let step = last.map { time - $0 } ?? 0
        last = time
        steady = step >= -1 && step <= 3 ? steady + max(0, step) : 0
        if steady >= Self.settled { tries = 0 }
        // Playing on from here: this is the place, whatever was expected.
        if steady >= 2 { jumping = false; place = time; return true }
        if jumping { return false }
        if abs(time - place) <= 20 { place = time; return true }
        return !(duration > 0 && time >= duration - 2)
    }

    /// The viewer (or a skip button) jumped here.
    mutating func jumped(to time: Double) {
        guard time.isFinite else { return }
        place = max(0, time)
        jumping = true
        steady = 0
    }

    /// The player finished a jump (or opened the file at its start).
    mutating func landed() {
        jumping = false
        steady = 0
    }

    /// The player says the file ended. True when the video is really over; false when the connection was lost.
    /// A live stream is never over. Without a known length there's no telling, so that counts as over.
    func isOver(duration: Double, isLive: Bool) -> Bool {
        if isLive { return false }
        guard duration > 0 else { return true }
        // Some files say they're longer than they are. Opened twice and still stopping here, a little further
        // from the end counts too.
        let margin = min(tries >= 2 ? 300 : 60, duration * 0.1)
        return place >= duration - margin
    }

    /// How long to wait before opening the stream again; nil when it's time to give up.
    var wait: TimeInterval? { tries < Self.waits.count ? Self.waits[tries] : nil }

    mutating func triedAgain() { tries += 1 }

    /// The network is back: the tries before that say nothing about the stream.
    mutating func networkReturned() { tries = 0 }
}

/// Language codes from files, add-ons and the settings, compared the way people mean them: "eng", "en" and
/// "en-US" are all English.
enum LanguageCode {
    /// Three-letter codes (both kinds: "fre" and "fra"), and a few that subtitle sites made up, to the two-letter ones.
    private static let short: [String: String] = {
        let pairs = """
        eng:en spa:es spl:es spn:es lat-es:es fre:fr fra:fr ger:de deu:de ita:it por:pt pob:pt pb:pt dut:nl nld:nl \
        swe:sv nor:no nob:no nb:no nno:no nn:no dan:da fin:fi ice:is isl:is pol:pl cze:cs ces:cs slo:sk slk:sk slv:sl \
        hun:hu rum:ro ron:ro mol:ro bul:bg hrv:hr scr:hr srp:sr scc:sr bos:bs mac:mk mkd:mk alb:sq sqi:sq gre:el ell:el \
        tur:tr rus:ru ukr:uk bel:be est:et lav:lv lit:lt geo:ka kat:ka arm:hy hye:hy aze:az kaz:kk uzb:uz mon:mn \
        ara:ar heb:he iw:he per:fa fas:fa urd:ur hin:hi ben:bn tam:ta tel:te mal:ml kan:kn mar:mr guj:gu pan:pa sin:si nep:ne \
        tha:th vie:vi ind:id in:id may:ms msa:ms tgl:tl fil:tl khm:km lao:lo bur:my mya:my \
        chi:zh zho:zh zht:zh zhe:zh cmn:zh yue:zh jpn:ja kor:ko \
        cat:ca glg:gl baq:eu eus:eu gle:ga wel:cy cym:cy afr:af swa:sw amh:am som:so epo:eo ltz:lb mlt:mt
        """
        return Dictionary(pairs.split(whereSeparator: \.isWhitespace).compactMap { pair in
            let halves = pair.split(separator: ":")
            return halves.count == 2 ? (String(halves[0]), String(halves[1])) : nil
        }, uniquingKeysWith: { a, _ in a })
    }()

    /// "en" for "eng", "EN" and "en-US"; a code it doesn't know stays as it is. Nil when there's no language.
    static func canonical(_ code: String?) -> String? {
        let whole = (code ?? "").trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "_", with: "-")
        guard let first = whole.split(separator: "-").first.map(String.init),
              !["und", "unk", "mis", "mul", "zxx", "qaa"].contains(first) else { return nil }
        return short[first] ?? first
    }

    /// How well a language fits a setting like "en,eng" (lower is better), or nil when it isn't in it.
    /// "pob,por" keeps Brazilian Portuguese ahead of the European one.
    static func rank(_ code: String?, in setting: String) -> Int? {
        guard let code, let language = canonical(code) else { return nil }
        let raw = code.trimmingCharacters(in: .whitespaces).lowercased()
        var best: Int?
        for (i, wanted) in setting.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).enumerated() {
            let rank = wanted == raw ? i * 2 : canonical(wanted) == language ? i * 2 + 1 : nil
            if let rank, rank < best ?? .max { best = rank }
        }
        return best
    }

    /// The setting's languages, one two-letter code each: ["en"] for "en,eng".
    static func list(_ setting: String) -> [String] {
        var out: [String] = []
        for part in setting.split(separator: ",") {
            if let code = canonical(String(part)), !out.contains(code) { out.append(code) }
        }
        return out
    }

    /// Which of these languages to turn on first, second and so on: the ones in the setting, best fit first,
    /// each language in the order it came.
    static func order(_ codes: [String?], for setting: String) -> [Int] {
        // In plain steps with the types written out: as one chain, Xcode 27 gave up on working out its types.
        var fits: [(index: Int, rank: Int)] = []
        for (index, code) in codes.enumerated() {
            if let fit = rank(code, in: setting) { fits.append((index: index, rank: fit)) }
        }
        fits.sort { (a: (index: Int, rank: Int), b: (index: Int, rank: Int)) -> Bool in
            if a.rank != b.rank { return a.rank < b.rank }
            return a.index < b.index
        }
        return fits.map { $0.index }
    }
}
