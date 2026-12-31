import Foundation
import CryptoKit

// MARK: - Filling in missing details

extension Optional where Wrapped == String {
    /// True when there's no text worth showing.
    fileprivate var isMissingText: Bool {
        (self ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension MetaItem {
    /// The summary, or nil if there's no real text.
    var summary: String? {
        guard let d = description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        return d
    }

    /// Cinemeta shortens a long story to 233 characters ending in "...", often in the middle of a word.
    var summaryCutOff: Bool {
        guard let summary, summary.count >= 200 else { return false }
        return summary.hasSuffix("...") || summary.hasSuffix("…")
    }

    /// There's no story, or only the start of one.
    var needsSummary: Bool { summary == nil || summaryCutOff }

    var missingEpisodes: Bool { type == "series" && videos.isEmpty }

    /// Keep looking for an episode list even if the first provider supplied a synopsis.
    var needsDetails: Bool {
        if missingEpisodes || description.isMissingText { return true }
        return videos.contains { $0.overview.isMissingText && !$0.isUpcoming }
    }

    /// This item with anything it's missing taken from `other`, another addon's answer for the same title.
    /// Nothing this item already has is replaced, except the start of a story by a whole one.
    func filling(from other: MetaItem) -> MetaItem {
        var m = self
        if m.name.isEmpty { m.name = other.name }
        if m.description.isMissingText { m.description = other.description }
        else if m.summaryCutOff, !other.summaryCutOff, let whole = other.summary, whole.count >= 40 { m.description = whole }
        if m.poster == nil { m.poster = other.poster }
        if m.background == nil { m.background = other.background }
        if m.logo == nil { m.logo = other.logo }
        if m.releaseInfo.isMissingText { m.releaseInfo = other.releaseInfo }
        if m.runtime.isMissingText { m.runtime = other.runtime }
        if m.imdbRating.isMissingText { m.imdbRating = other.imdbRating }
        if m.genres.isEmpty { m.genres = other.genres }
        if m.directors.isEmpty { m.directors = other.directors }
        if m.writers.isEmpty { m.writers = other.writers }
        if m.cast.isEmpty { m.cast = other.cast }
        if m.popularity == nil { m.popularity = other.popularity }
        if m.defaultVideoId == nil { m.defaultVideoId = other.defaultVideoId }
        if m.trailerIds.isEmpty { m.trailerIds = other.trailerIds }
        if m.country.isMissingText { m.country = other.country }
        m.event = WatcherEvent.merged(m.event, other.event)

        if m.videos.isEmpty {
            m.videos = other.videos
        } else if !other.videos.isEmpty {
            // Episode ids differ between addons, so fall back to matching season and episode numbers.
            var byId: [String: Video] = [:]
            var byNumber: [String: Video] = [:]
            for v in other.videos {
                if byId[v.id] == nil { byId[v.id] = v }
                if let s = v.season, let e = v.episode, byNumber["\(s):\(e)"] == nil { byNumber["\(s):\(e)"] = v }
            }
            m.videos = m.videos.map { v in
                let key = v.season.flatMap { s in v.episode.map { "\(s):\($0)" } }
                guard let match = byId[v.id] ?? key.flatMap({ byNumber[$0] }) else { return v }
                var filled = v
                if filled.overview.isMissingText { filled.overview = match.overview }
                if filled.thumbnail == nil { filled.thumbnail = match.thumbnail }
                if filled.title.isEmpty { filled.title = match.title }
                return filled
            }
        }
        return m
    }
}

extension MetaItem {
    /// These details under the name on the poster that was picked. Databases don't always agree on a foreign film's
    /// name ("Proxies" in one, "En nombre de otro" in the next), and a page with another name looks like another film.
    func named(like picked: MetaItem) -> MetaItem {
        let name = picked.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard type == "movie" || type == "series", !name.isEmpty, name != displayName else { return self }
        var m = self
        m.name = name
        return m
    }
}

/// Whether title art says a title's own name. The art comes without a language, and is often a foreign release's
/// ("L'accusé" for "The Invisible Guest"), which looks like another film was opened.
enum TitleNames {
    struct Reading { let text: String; let confidence: Double }

    /// `reads`: the words found in the art, once for each way it was looked at. Only lettering that was read for
    /// certain and has little in common with the name says no; art that can't be read is kept.
    static func art(reads: [[Reading]], matches name: String) -> Bool {
        let wanted = letters(name)
        // A name in another script can't be compared with what was read.
        guard wanted.count >= 2, wanted.allSatisfy(\.isASCII) else { return true }
        var certain = false
        for read in reads {
            if self.read(read, matches: name) { return true }
            let sure = read.filter { $0.confidence >= 0.9 && !networks.contains(letters($0.text)) }
            if sure.reduce(0, { $0 + letters($1.text).count }) >= 5 { certain = true }
        }
        return !certain
    }

    /// These words have the name in them, or most of it.
    static func read(_ words: [Reading], matches name: String) -> Bool {
        alike(letters(words.map(\.text).filter { !networks.contains(letters($0)) }.joined(separator: " ")), letters(name))
    }

    private static let networks: Set<String> = ["netflix", "anetflixseries", "anetflixfilm", "anetflixoriginalseries", "hbo", "hbooriginal", "original"]

    /// Letters and digits only, without capitals and accents.
    private static func letters(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "and")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// One inside the other, or at least two fifths of the shorter one's letter pairs in the other. (Decorative
    /// lettering is misread here and there; a translation shares far less.)
    private static func alike(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return false }
        if a.contains(b) || (a.count >= 3 && b.contains(a)) { return true }
        return likeness(a, b) >= 0.4
    }

    private static func likeness(_ a: String, _ b: String) -> Double {
        let first = pairs(a), second = pairs(b)
        let shared = first.reduce(0) { $0 + min($1.value, second[$1.key] ?? 0) }
        let fewest = min(first.values.reduce(0, +), second.values.reduce(0, +))
        return fewest > 0 ? Double(shared) / Double(fewest) : 0
    }

    // MARK: The official name

    /// `official` when it's another name altogether ("Proxies" for "En nombre de otro"); nil when it's the same one
    /// spelled its own way, longer or shorter.
    static func better(_ official: String?, than catalog: String) -> String? {
        guard let official = official?.trimmingCharacters(in: .whitespacesAndNewlines), !official.isEmpty,
              official != catalog else { return nil }
        let a = letters(official), b = letters(catalog)
        guard !a.isEmpty, a != b, likeness(a, b) < 0.6, compare(Words(official), Words(catalog)) == .different else { return nil }
        return official
    }

    // MARK: File names

    /// What a file's name says about what's in it.
    enum Fit { case right, unsure, other }

    /// Without the files named after something else, as long as one is named after the title itself. (With none, the
    /// names may be ones the app doesn't know, and nothing is left out.)
    static func fitting<T>(_ items: [T], by fit: (T) -> Fit) -> [T] {
        let fits = items.map(fit)
        guard fits.contains(.right), fits.contains(.other) else { return items }
        return zip(items, fits).filter { $0.1 != .other }.map(\.0)
    }

    /// `names`: the title's own names (English and original). `years`: when it came out, at home and here ("Spirited
    /// Away" is from 2001 in one database, 2003 in the next). A movie has no `season` and `episode`.
    static func fit(file: String, names: [String], years released: [Int], season: Int?, episode: Int?) -> Fit {
        let known = names.map(Words.init).filter { !$0.isEmpty }
        let text = (file.split(separator: "/").last.map(String.init) ?? file)
            .replacingOccurrences(of: #"\.(mkv|mp4|m4v|avi|mov|ts|m2ts|wmv|webm)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        guard !known.isEmpty, !text.isEmpty else { return .unsure }
        func match(_ part: String) -> Likeness? {
            let words = Words(part)
            guard !words.isEmpty else { return nil }
            let all = known.map { compare(words, $0) }
            return all.contains(.same) ? .same : all.contains(.unclear) ? .unclear : .different
        }
        let numbered = numbers(in: text)
        // Release years, not one in the name itself ("1917", "Blade Runner 2049").
        let own = Set(known.flatMap(\.numbers))
        let years = matches(#"(?<![0-9A-Za-z])(19|20)[0-9]{2}(?![0-9A-Za-z])"#, in: text).filter { !own.contains($0.text) }

        if season != nil || episode != nil {
            // Specials are numbered differently everywhere.
            guard let season, season > 0, let episode, let numbered else { return .unsure }
            guard numbered.season == season, numbered.episodes.contains(episode) else { return .other }
            var show = String(text[..<numbered.start])
            for year in years { show = show.replacingOccurrences(of: year.text, with: " ") }
            switch match(show) {
            case .same?: return .right
            case .different?: return .other
            default: return .unsure
            }
        }

        if numbered != nil { return .other }
        let tag = text.range(of: #"(?<![0-9A-Za-z])(2160p|1080p|720p|576p|480p|4k|uhd|blu-?ray|bdrip|brrip|remux|web|web-?dl|webrip|hdrip|dvdrip|hdtv|[xh]\.?26[45]|hevc|av1)(?![0-9A-Za-z])"#,
                             options: [.regularExpression, .caseInsensitive])?.lowerBound
        guard let end = [years.first?.start, tag].compactMap({ $0 }).min() else { return .unsure }
        let dated = years.contains { year in released.contains { abs((Int(year.text) ?? 0) - $0) <= 1 } }
        if !released.isEmpty, !years.isEmpty, !dated { return .other }
        switch match(String(text[..<end])) {
        case .same?:
            // Without a year, only the very same name is sure: a sequel's has the first film's in it.
            if dated { return .right }
            let name = letters(String(text[..<end]))
            return names.contains { letters($0) == name } ? .right : .unsure
        case .different?: return .other
        default: return .unsure
        }
    }

    /// "S01E02", "S01E02-E03", "1x02".
    private static func numbers(in text: String) -> (season: Int, episodes: ClosedRange<Int>, start: String.Index)? {
        let patterns = [#"(?<![0-9A-Za-z])s([0-9]{1,2})[ ._-]{0,3}e([0-9]{1,3})(?:[ ._-]{0,3}e([0-9]{1,3})|-([0-9]{1,3})(?![0-9p]))?"#,
                        #"(?<![0-9A-Za-z])([0-9]{1,2})x([0-9]{2,3})(?![0-9])"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let hit = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let whole = Range(hit.range, in: text) else { continue }
            let found = (1..<hit.numberOfRanges).map { Range(hit.range(at: $0), in: text).flatMap { Int(text[$0]) } }
            guard let season = found[0], let first = found[1] else { continue }
            let last = found.dropFirst(2).compactMap { $0 }.first ?? first
            return (season, first...max(first, last), whole.lowerBound)
        }
        return nil
    }

    private static func matches(_ pattern: String, in text: String) -> [(text: String, start: String.Index)] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }.map { (String(text[$0]), $0.lowerBound) }
    }

    private enum Likeness { case same, unclear, different }

    /// A name's words and numbers, however it's punctuated ("Vol. 2" and "Volume II" are the same).
    private struct Words {
        var words: Set<String> = [], numbers: Set<String> = []
        let joined: String
        var isEmpty: Bool { words.isEmpty && numbers.isEmpty }

        init(_ name: String) {
            let numerals = ["ii": "2", "iii": "3", "iv": "4", "vi": "6", "vii": "7", "viii": "8", "ix": "9", "one": "1", "two": "2", "three": "3"]
            var pieces = name.replacingOccurrences(of: "&", with: " and ")
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
                .replacingOccurrences(of: "['’]", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?<![a-z0-9])(part|pt|vol|volume|chapter)([0-9]+)", with: "$1 $2", options: .regularExpression)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
            joined = pieces.joined()
            pieces = pieces.enumerated().map { i, word in
                if word == "volume" { return "vol" }
                if word == "pt" { return "part" }
                if word == "i", i > 0, ["part", "pt", "vol", "volume", "chapter"].contains(pieces[i - 1]) { return "1" }
                return i > 0 ? numerals[word] ?? word : word
            }
            for word in pieces where !["the", "a", "an", "and"].contains(word) {
                if let number = Int(word) { numbers.insert(String(number)) } else { words.insert(word) }
            }
        }

        /// Every word of this one is in `other`.
        func inside(_ other: Words) -> Bool {
            words.allSatisfy { word in
                other.words.contains(word) || (word.count >= 5 && other.joined.contains(word))
                    || (word.count >= 5 && other.words.contains { near($0, word) })
            }
        }

        /// One letter apart: "Seven" and "Se7en".
        private func near(_ a: String, _ b: String) -> Bool {
            a.count == b.count && zip(a, b).filter { $0 != $1 }.count == 1
        }
    }

    private static func compare(_ a: Words, _ b: Words) -> Likeness {
        if a.joined == b.joined { return .same }
        // "Part 1" isn't "Part 2". A number only one of them has ("Episode IV") says nothing, and "1" is often left out.
        if !a.numbers.isEmpty, !b.numbers.isEmpty, !a.numbers.isSubset(of: b.numbers), !b.numbers.isSubset(of: a.numbers) { return .different }
        if a.words.isEmpty || b.words.isEmpty { return a.words == b.words && a.numbers == b.numbers ? .same : .different }
        guard a.inside(b) || b.inside(a) else { return .different }
        return a.numbers.subtracting(["1"]) == b.numbers.subtracting(["1"]) ? .same : .unclear
    }

    private static func pairs(_ text: String) -> [String: Int] {
        zip(text, text.dropFirst()).reduce(into: [:]) { $0["\($1.0)\($1.1)", default: 0] += 1 }
    }
}

extension StreamTarget {
    /// Restore the precise file requested, including unnumbered episodes and custom movie ids.
    static func offline(meta: MetaItem, videoID: String, season: Int?, episode: Int?, title: String?) -> StreamTarget {
        var item = meta
        item.defaultVideoId = videoID
        let isEpisode = item.type == "series" || season != nil || episode != nil
        let video = isEpisode ? Video(id: videoID, title: title ?? "", season: season, episode: episode) : nil
        return StreamTarget(meta: item, video: video)
    }
}

enum MediaRules {
    static func shouldNotify(previous: String?, newest: String, released: Date?, now: Date) -> Bool {
        guard let previous, previous != newest, let released else { return false }
        let age = now.timeIntervalSince(released)
        return age >= 0 && age < 4 * 86_400
    }

    /// Check both names since providers sometimes put a movie filename on a playlist URL.
    static func isPlaylist(url: URL, filename: String?, container: String?) -> Bool {
        if let format = container?.lowercased(), ["hls", "dash"].contains(format) { return true }
        let extensions = ["m3u", "m3u8", "mpd"]
        let hint = (filename ?? "").trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        return extensions.contains(url.pathExtension.lowercased()) || extensions.contains(hint.pathExtension.lowercased())
    }

    /// A missing or malformed size cannot establish that a file fits the download limit.
    static func bytes(in text: String) -> Int64? {
        guard let r = text.range(of: #"(?<![0-9])(?<![0-9][.,])([0-9]+(?:[.,][0-9]+)?)\s*(GiB|GB|MiB|MB)\b"#,
                                 options: [.regularExpression, .caseInsensitive]) else { return nil }
        let match = text[r]
        let digits = match.prefix { $0.isNumber || $0 == "." || $0 == "," }
        guard let number = Double(String(digits).replacingOccurrences(of: ",", with: ".")) else { return nil }
        let value = (number * (match.uppercased().contains("G") ? 1_073_741_824 : 1_048_576)).rounded(.down)
        guard value.isFinite, value > 0 else { return nil }
        return Int64(exactly: value)
    }

    /// Hash the ordered provider configuration so no provider links are stored in badge keys.
    static func badgeKey(type: String, videoID: String, height: Int, providers: [String]) -> String {
        let parts = [type, videoID, String(height)] + providers
        let input = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Rotate a limited batch so a stable list longer than the budget is eventually covered.
    static func alertBatch(_ ids: [String], offset: Int, limit: Int = 40) -> [String] {
        guard !ids.isEmpty, limit > 0 else { return [] }
        let start = max(0, offset) % ids.count
        return (0..<min(limit, ids.count)).map { ids[(start + $0) % ids.count] }
    }

    /// How big mpv has to draw subtitles for the same letters on screen whatever the film's shape, in mpv's measure:
    /// 720ths of the picture's height. `width` and `height` are what the player fills, in points; `aspect` is the
    /// film's width by its height. In a small player, upright on a phone, they don't get smaller than 20 points.
    static func subtitleSize(width: Double, height: Double, aspect: Double) -> Double? {
        guard width > 1, height > 1, aspect.isFinite, aspect > 0.1 else { return nil }
        let points = max(38 * min(height, width * 9 / 16) / 720, 20)
        let picture = min(height, width / aspect)
        return min(points / picture * 720, 120)
    }
}
