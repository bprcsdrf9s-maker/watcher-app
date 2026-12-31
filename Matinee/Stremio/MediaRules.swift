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

    var missingEpisodes: Bool { type == "series" && videos.isEmpty }

    /// Keep looking for an episode list even if the first provider supplied a synopsis.
    var needsDetails: Bool {
        if missingEpisodes || description.isMissingText { return true }
        return videos.contains { $0.overview.isMissingText && !$0.isUpcoming }
    }

    /// This item with anything it's missing taken from `other`, another addon's answer for the same title.
    /// Nothing this item already has is replaced.
    func filling(from other: MetaItem) -> MetaItem {
        var m = self
        if m.name.isEmpty { m.name = other.name }
        if m.description.isMissingText { m.description = other.description }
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
