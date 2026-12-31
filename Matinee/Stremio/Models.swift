import Foundation
import CoreGraphics

// MARK: - Lenient decoding helpers

/// Decodes an element if possible and keeps going if it can't, so one malformed
/// addon, catalog item or stream never breaks a whole list.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

extension KeyedDecodingContainer {
    /// Reads a value that addons send as either a string or a number.
    func flexibleString(_ key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }

    func flexibleInt(_ key: Key) -> Int? {
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i }
        // `Int(exactly:)`: a number too big for an Int is left out, where `Int(_:)` would crash the app.
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int(exactly: d.rounded(.towardZero)) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }

    func lossyArray<T: Decodable>(_ type: T.Type, _ key: Key) -> [T] {
        ((try? decodeIfPresent([Lossy<T>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }

    /// A list of names sent as an array, or as one comma-separated string.
    func nameList(_ key: Key) -> [String] {
        if let a = try? decodeIfPresent([String].self, forKey: key) { return a.filter { !$0.isEmpty } }
        if let s = try? decodeIfPresent(String.self, forKey: key) {
            return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return []
    }

    func url(_ key: Key) -> URL? {
        guard let s = flexibleString(key)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        return URL(string: s)
    }
}

// MARK: - Addons

struct AddonDescriptor: Decodable, Identifiable, Hashable {
    let transportUrl: String
    let manifest: Manifest

    var id: String { transportUrl }

    static func == (lhs: AddonDescriptor, rhs: AddonDescriptor) -> Bool { lhs.transportUrl == rhs.transportUrl }
    func hash(into hasher: inout Hasher) { hasher.combine(transportUrl) }

    /// The manifest an addon link leads to: https://… or stremio://…, with or without /manifest.json, keeping a key
    /// after "?". Nil for anything else.
    static func manifestURL(fromLink link: String) -> URL? {
        var text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("stremio://") { text = "https://" + text.dropFirst("stremio://".count) }
        if !text.prefix(while: { !"/?#".contains($0) }).hasSuffix(":") { text = "https://" + text }
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        parts.scheme = "https"
        parts.fragment = nil
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path.hasSuffix("/manifest.json") ? path : path + "/manifest.json"
        return parts.url
    }

    /// Change the manifest path only. A query value can itself contain "/manifest.json".
    static func resourceURL(transport: String, encodedPath: String) -> URL? {
        let suffix = "/manifest.json"
        guard var url = URLComponents(string: transport), url.percentEncodedPath.hasSuffix(suffix) else { return nil }
        url.percentEncodedPath = String(url.percentEncodedPath.dropLast(suffix.count)) + encodedPath
        url.fragment = nil
        return url.url
    }

    /// Mirrors stremio-core's `Manifest::is_resource_supported` for meta, stream and subtitles.
    func supports(resource: String, type: String, id: String) -> Bool {
        guard let res = manifest.resources.first(where: { $0.name == resource }) else { return false }
        let types: [String]? = res.isShort ? manifest.types : res.types
        let prefixes: [String]? = res.isShort ? manifest.idPrefixes : res.idPrefixes
        guard let types, types.contains(type) else { return false }
        guard let prefixes, !prefixes.isEmpty else { return true }
        return prefixes.contains { id.hasPrefix($0) }
    }
}

struct Manifest: Decodable {
    let id: String
    let name: String
    let version: String
    let description: String?
    let logo: URL?
    let types: [String]
    let idPrefixes: [String]?
    let resources: [ManifestResource]
    let catalogs: [ManifestCatalog]

    enum CodingKeys: String, CodingKey { case id, name, version, description, logo, types, idPrefixes, resources, catalogs }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexibleString(.id) ?? UUID().uuidString
        name = c.flexibleString(.name) ?? "Addon"
        version = c.flexibleString(.version) ?? ""
        description = c.flexibleString(.description)
        logo = c.url(.logo)
        types = (try? c.decodeIfPresent([String].self, forKey: .types)) ?? []
        idPrefixes = (try? c.decodeIfPresent([String].self, forKey: .idPrefixes)) ?? nil
        resources = c.lossyArray(ManifestResource.self, .resources)
        var catalogs = c.lossyArray(ManifestCatalog.self, .catalogs)
        // An account keeps an addon's manifest from the day it was added, so Cinemeta's New lists miss the years that
        // have begun since.
        if id == "com.linvo.cinemeta" {
            for i in catalogs.indices where catalogs[i].id == "year" { catalogs[i].addYears(through: ReleaseYear.on(.now)) }
        }
        self.catalogs = catalogs
    }
}

/// Years as release dates have them, whatever calendar the device is set to.
enum ReleaseYear {
    static func on(_ date: Date) -> Int { Calendar(identifier: .gregorian).component(.year, from: date) }
}

/// A manifest resource is either a bare name ("stream") or an object with its own types and id prefixes.
struct ManifestResource: Decodable {
    let name: String
    let isShort: Bool
    let types: [String]?
    let idPrefixes: [String]?

    enum CodingKeys: String, CodingKey { case name, types, idPrefixes }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let s = try? single.decode(String.self) {
            name = s; isShort = true; types = nil; idPrefixes = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        isShort = false
        types = (try? c.decodeIfPresent([String].self, forKey: .types)) ?? nil
        idPrefixes = (try? c.decodeIfPresent([String].self, forKey: .idPrefixes)) ?? nil
    }
}

struct ManifestCatalog: Decodable, Hashable {
    let type: String
    let id: String
    let name: String?
    let requiredExtras: Set<String>
    let supportedExtras: Set<String>
    /// Values offered for the "genre" extra, if the catalog has one. (Cinemeta's New lists offer years, newest first.)
    private(set) var genres: [String]

    struct Extra: Decodable {
        let name: String
        let isRequired: Bool?
        let options: [String]?
    }

    enum CodingKeys: String, CodingKey { case type, id, name, extra, extraRequired, extraSupported }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        id = try c.decode(String.self, forKey: .id)
        name = c.flexibleString(.name)
        let extras = c.lossyArray(Extra.self, .extra)
        let legacyRequired = (try? c.decodeIfPresent([String].self, forKey: .extraRequired)) ?? nil
        let legacySupported = (try? c.decodeIfPresent([String].self, forKey: .extraSupported)) ?? nil
        var required = Set(extras.filter { $0.isRequired == true }.map(\.name))
        required.formUnion(legacyRequired ?? [])
        var supported = Set(extras.map(\.name))
        supported.formUnion(legacySupported ?? [])
        supported.formUnion(required)
        requiredExtras = required
        supportedExtras = supported
        genres = extras.first(where: { $0.name == "genre" })?.options ?? []
    }

    /// Puts the years after the newest one offered in front of it.
    mutating func addYears(through year: Int) {
        guard let newest = genres.first.flatMap({ Int($0) }), (year - 100..<year).contains(newest) else { return }
        genres.insert(contentsOf: (newest + 1...year).reversed().map(String.init), at: 0)
    }

    /// What Discover opens on when this needs a genre and none is picked: the first. A list picked by year stays on the
    /// old year through January, when hardly anything from the new one is out.
    func openingGenre(on date: Date = .now) -> String? {
        let monthAgo = ReleaseYear.on(date.addingTimeInterval(-31 * 86_400))
        guard genres.first == String(monthAgo + 1) else { return genres.first }
        return genres.first { $0 == String(monthAgo) } ?? genres.first
    }

    /// Why there's nothing in this list. (A new year's starts out empty.)
    func emptyNote(for genre: String?, on date: Date = .now) -> String {
        guard let genre, let year = Int(genre), year >= ReleaseYear.on(date) else { return "This catalog didn't return anything." }
        return "Titles from \(genre) will show up here as they come out."
    }

    /// Catalogs that load with no extra parameters are the ones shown on Home.
    var isBoard: Bool { requiredExtras.isEmpty }
    /// Discover (Movies, TV Shows) can show it: it needs nothing, or only a genre it lists.
    var isDiscoverable: Bool {
        requiredExtras.isSubset(of: ["genre"]) && !(requiredExtras.contains("genre") && genres.isEmpty)
    }
    /// Live sports and events: shown in the Live Sports section instead of as Home rows.
    var isSports: Bool { ["sport", "sports", "events"].contains(type.lowercased()) }
    /// A "Live Now" style list, shown first.
    var isLiveNow: Bool { (id + " " + (name ?? "")).lowercased().contains("live") }
    var isSearchable: Bool { supportedExtras.contains("search") && requiredExtras.isSubset(of: ["search"]) }
    var supportsSkip: Bool { supportedExtras.contains("skip") }

    func hash(into hasher: inout Hasher) { hasher.combine(type); hasher.combine(id) }
    static func == (l: ManifestCatalog, r: ManifestCatalog) -> Bool { l.type == r.type && l.id == r.id }
}

// MARK: - Meta

struct MetaItem: Decodable, Identifiable, Hashable {
    let id: String
    let type: String
    var name: String
    var poster: URL?
    var background: URL?
    var event: WatcherEvent? = nil
    /// Other file IDs grouped into this movie's poster. Its own ID remains the library key.
    var alternateVideoIds: [String] = []

    mutating func includeFiles(from other: MetaItem) {
        guard type == "movie", other.type == type, !hasEpisodes, !other.hasEpisodes else { return }
        for id in [other.playableVideoId] + other.alternateVideoIds
            where !id.isEmpty && id != playableVideoId && !alternateVideoIds.contains(id) {
            // Limit the number of extra lookups generated by a single poster.
            guard alternateVideoIds.count < 7 else { break }
            alternateVideoIds.append(id)
        }
    }
    var logo: URL?
    var posterShape: String?
    var description: String?
    var releaseInfo: String?
    var runtime: String?
    var imdbRating: String?
    var genres: [String]
    var videos: [Video]
    var defaultVideoId: String?
    /// People and popularity, used to recommend similar titles (Cinemeta sends these).
    var directors: [String]
    var writers: [String]
    var cast: [String]
    var popularity: Double?
    /// YouTube ids of the title's trailers (Cinemeta sends these), best first.
    var trailerIds: [String] = []
    /// Where it was made ("South Korea", "United States, United Kingdom").
    var country: String? = nil

    struct BehaviorHints: Decodable { let defaultVideoId: String? }
    struct Link: Decodable { let name: String?; let category: String? }
    struct TrailerStream: Decodable { let ytId: String?; let title: String? }
    struct Trailer: Decodable { let source: String?; let type: String? }

    enum CodingKeys: String, CodingKey {
        case id, type, name, poster, background, logo, posterShape, description, releaseInfo, year
        case runtime, imdbRating, genres, genre, videos, behaviorHints
        case director, writer, cast, links, popularity, trailerStreams, trailers, country
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = c.flexibleString(.type) ?? "movie"
        name = c.flexibleString(.name) ?? ""
        if Self.eventTypes.contains(type.lowercased()) {
            event = try? WatcherEvent(from: decoder)
        }
        poster = c.url(.poster)
        background = c.url(.background)
        logo = c.url(.logo)
        posterShape = c.flexibleString(.posterShape)
        description = c.flexibleString(.description)
        releaseInfo = c.flexibleString(.releaseInfo) ?? c.flexibleString(.year)
        runtime = c.flexibleString(.runtime)
        imdbRating = c.flexibleString(.imdbRating)
        let g = (try? c.decodeIfPresent([String].self, forKey: .genres)) ?? nil
        let g2 = (try? c.decodeIfPresent([String].self, forKey: .genre)) ?? nil
        let listedGenres = g ?? g2 ?? []
        videos = c.lossyArray(Video.self, .videos)
        defaultVideoId = ((try? c.decodeIfPresent(BehaviorHints.self, forKey: .behaviorHints)) ?? nil)?.defaultVideoId
        let links = c.lossyArray(Link.self, .links)
        func fromLinks(_ category: String) -> [String] {
            links.filter { $0.category == category }.compactMap(\.name)
        }
        let d = c.nameList(.director), w = c.nameList(.writer), ca = c.nameList(.cast)
        directors = d.isEmpty ? fromLinks("Directors") : d
        writers = w.isEmpty ? fromLinks("Writers") : w
        cast = ca.isEmpty ? fromLinks("Cast") : ca
        genres = listedGenres.isEmpty ? fromLinks("Genres") : listedGenres
        if let p = try? c.decodeIfPresent(Double.self, forKey: .popularity) { popularity = p }
        else { popularity = c.flexibleString(.popularity).flatMap(Double.init) }
        let streams = c.lossyArray(TrailerStream.self, .trailerStreams).compactMap(\.ytId)
        let listed = c.lossyArray(Trailer.self, .trailers)
            .filter { ($0.type ?? "Trailer").lowercased() == "trailer" }.compactMap(\.source)
        var seen = Set<String>()
        trailerIds = (streams + listed).filter { Self.isYouTubeId($0) && seen.insert($0).inserted }
        country = c.flexibleString(.country)
    }

    /// The running time in minutes: "132 min", "2h 12min", "45". Nil when there's none.
    var minutes: Double? {
        guard let text = runtime?.lowercased() else { return nil }
        func number(before unit: String) -> Double? {
            text.range(of: "[0-9]+(?= ?\(unit))", options: .regularExpression).flatMap { Double(text[$0]) }
        }
        let hours = number(before: "h"), rest = number(before: "m")
        let total = hours != nil || rest != nil ? (hours ?? 0) * 60 + (rest ?? 0) : Double(text.trimmingCharacters(in: .whitespaces)) ?? 0
        return total >= 5 && total < 1000 ? total : nil
    }

    /// An 11-character YouTube video id.
    static func isYouTubeId(_ s: String) -> Bool {
        s.count == 11 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    init(id: String, type: String, name: String, poster: URL?, background: URL? = nil, posterShape: String? = nil) {
        self.id = id; self.type = type; self.name = name; self.poster = poster; self.background = background
        self.posterShape = posterShape
        logo = nil; description = nil; releaseInfo = nil; runtime = nil
        imdbRating = nil; genres = []; videos = []; defaultVideoId = nil
        directors = []; writers = []; cast = []; popularity = nil
    }

    /// A preview built from another catalog (TMDB). The full details load from the addons when opened.
    init(id: String, type: String, name: String, poster: URL?, background: URL?,
         description: String?, releaseInfo: String?, imdbRating: String?) {
        self.id = id; self.type = type; self.name = name; self.poster = poster; self.background = background
        self.description = description; self.releaseInfo = releaseInfo; self.imdbRating = imdbRating
        posterShape = nil; logo = nil; runtime = nil; genres = []; videos = []; defaultVideoId = nil
        directors = []; writers = []; cast = []; popularity = nil
    }

    static func == (l: MetaItem, r: MetaItem) -> Bool { l.id == r.id && l.type == r.type }
    func hash(into hasher: inout Hasher) { hasher.combine(id); hasher.combine(type) }

    /// Height ÷ width of this item's poster, from the addon's posterShape.
    var posterAspect: CGFloat {
        switch posterShape {
        case "landscape": return 9.0 / 16.0
        case "square": return 1
        default: return 1.5
        }
    }

    /// Series and other multi-video items list their episodes in `videos`. A series with a single
    /// episode counts too, even when the provider left out its season.
    var hasEpisodes: Bool {
        videos.count > 1 || (videos.count == 1 && (videos[0].season != nil || type == "series"))
    }

    // MARK: Episode groups
    // One rule decides the season menu, the group a page opens on and the episodes listed under it,
    // on every device: numbered seasons in order, then episodes the provider gave no season
    // ("Episodes", or "More Episodes" next to numbered seasons), then Specials (an explicit season 0).

    /// The group for episodes that came with no season number.
    static let unnumberedSeason = -1

    /// The group an episode is listed under.
    func seasonGroup(_ video: Video) -> Int { video.season ?? Self.unnumberedSeason }

    /// Watch order of the groups: numbered seasons, then unnumbered episodes, then Specials.
    private static func groupRank(_ video: Video) -> Int {
        switch video.season {
        case nil: return 1
        case 0?: return 2
        default: return 0
        }
    }

    /// Videos in watch order: by season then episode, unnumbered episodes after the seasons, specials last.
    var sortedVideos: [Video] {
        videos.sorted { a, b in
            let ra = Self.groupRank(a), rb = Self.groupRank(b)
            if ra != rb { return ra < rb }
            let sa = a.season ?? 0, sb = b.season ?? 0
            if sa != sb { return sa < sb }
            let ea = a.episode ?? 0, eb = b.episode ?? 0
            if ea != eb { return ea < eb }
            return (a.releasedDate ?? .distantPast) < (b.releasedDate ?? .distantPast)
        }
    }

    /// Every group that has episodes, in menu order. Each video is in exactly one.
    var seasons: [Int] {
        let all = Set(videos.map(seasonGroup))
        let regular = all.filter { $0 > 0 }.sorted()
        return regular
            + (all.contains(Self.unnumberedSeason) ? [Self.unnumberedSeason] : [])
            + (all.contains(0) ? [0] : [])
    }

    /// The episodes listed under one group, in order.
    func videos(inSeason group: Int) -> [Video] {
        sortedVideos.filter { seasonGroup($0) == group }
    }

    /// The group's name in the menu and header.
    func seasonName(_ group: Int) -> String {
        switch group {
        case 0: return "Specials"
        case Self.unnumberedSeason: return seasons.contains(where: { $0 > 0 }) ? "More Episodes" : "Episodes"
        default: return "Season \(group)"
        }
    }

    /// The group to show: `wanted` when it has episodes, else the first group. A page never shows a
    /// group that isn't in the menu, even before its choice has been made.
    func shownSeason(_ wanted: Int?) -> Int {
        if let wanted, seasons.contains(wanted) { return wanted }
        return seasons.first ?? 1
    }

    /// The group a page opens on: the episode to continue, else the first of several matches, else the first group.
    func openingSeason(resume: Video?, unclear: [Video]) -> Int {
        shownSeason((resume ?? unclear.first).map(seasonGroup))
    }

    func video(after videoId: String) -> Video? {
        let list = sortedVideos
        guard let idx = list.firstIndex(where: { $0.id == videoId }), idx + 1 < list.count else { return nil }
        let next = list[idx + 1]
        // Next Episode stays in its group (season to season is fine). It never rolls from the regular
        // episodes into unnumbered extras or specials.
        let from = seasonGroup(list[idx]), to = seasonGroup(next)
        return from == to || (from > 0 && to > 0) ? next : nil
    }

    /// The episode a saved video id points to. The exact id first; if the addon has since renamed its
    /// episodes, the one episode with the same season and episode number. `ambiguous` is true when
    /// several episodes share that number, so the person should pick.
    func episode(savedAs savedId: String?) -> (video: Video?, ambiguous: Bool) {
        let matches = episodeMatches(savedAs: savedId)
        return matches.count == 1 ? (matches[0], false) : (nil, matches.count > 1)
    }

    /// Every episode a saved video id could mean: the exact id, else all with its season and episode number.
    func episodeMatches(savedAs savedId: String?) -> [Video] {
        guard let savedId, !savedId.isEmpty else { return [] }
        if let exact = videos.first(where: { $0.id == savedId }) { return [exact] }
        guard let number = Self.seasonEpisode(savedId) else { return [] }
        return videos.filter { $0.season == number.season && $0.episode == number.episode }
    }

    /// Season and episode from a video id like tt0903747:2:5.
    static func seasonEpisode(_ videoId: String) -> (season: Int, episode: Int)? {
        let parts = videoId.split(separator: ":")
        guard parts.count >= 3, let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]) else { return nil }
        return (s, e)
    }

    /// The video id to request streams for when the item has no episodes.
    var playableVideoId: String { defaultVideoId ?? id }
    /// Live sports, events and TV channels: they play right away and never go into Continue Watching.
    var isLive: Bool { ["sport", "sports", "events", "tv", "channel"].contains(type.lowercased()) }
    /// Types whose listings can carry a game's start time and live status.
    static let eventTypes: Set<String> = ["sports", "sport", "events"]
    var isSportsEvent: Bool { Self.eventTypes.contains(type.lowercased()) }

    /// A scheduled game that hasn't started: the provider gave a future start time and didn't mark it live.
    /// These open their details page instead of playing.
    var startsLater: Bool { event?.startsLater ?? false }

    /// Wide artwork: the addon's background, or Stremio's image service for IMDb titles.
    var backdrop: URL? {
        if let background { return background }
        let base = id.split(separator: ":").first.map(String.init) ?? id
        return base.hasPrefix("tt") ? URL(string: "https://images.metahub.space/background/medium/\(base)/img") : nil
    }

    var year: String? {
        guard let r = releaseInfo, !r.isEmpty else { return nil }
        return r
    }

    /// "New Episode" or "New Season" for a show with a regular episode out in the last `days` days, for the
    /// ribbon on its poster. A season opener reads "New Season". Nil when nothing new (or no episode list).
    func freshEpisodeLabel(now: Date = Date(), days: Double = 7) -> String? {
        guard type == "series" else { return nil }
        let since = now.addingTimeInterval(-days * 86_400)
        let fresh = videos.filter { v in
            guard let date = v.releasedDate, (v.season ?? 0) > 0 else { return false }
            return date <= now && date >= since
        }
        guard let newest = fresh.max(by: { ($0.releasedDate ?? .distantPast) < ($1.releasedDate ?? .distantPast) })
        else { return nil }
        // The first episode of season 2 or later out this week: a new season (a new show's first isn't).
        let opener = (newest.season ?? 0) > 1 && fresh.contains { $0.season == newest.season && $0.episode == 1 }
        return opener ? "New Season" : "New Episode"
    }

    /// The newest regular episode already out, for new-episode alerts.
    func newestReleasedEpisode(now: Date = Date()) -> Video? {
        videos.filter { ($0.season ?? 0) > 0 && ($0.releasedDate.map { $0 <= now } ?? false) }
            .max { a, b in
                let da = a.releasedDate ?? .distantPast, db = b.releasedDate ?? .distantPast
                if da != db { return da < db }
                return (a.season ?? 0, a.episode ?? 0) < (b.season ?? 0, b.episode ?? 0)
            }
    }
}

struct Video: Decodable, Identifiable, Hashable {
    let id: String
    var title: String
    let season: Int?
    let episode: Int?
    let released: String?
    /// `released` read once here: episode lists sort and filter by it many times per draw.
    let releasedDate: Date?
    var thumbnail: URL?
    var overview: String?

    enum CodingKeys: String, CodingKey { case id, title, name, season, episode, number, released, thumbnail, overview, description }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = c.flexibleString(.title) ?? c.flexibleString(.name) ?? ""
        season = c.flexibleInt(.season)
        episode = c.flexibleInt(.episode) ?? c.flexibleInt(.number)
        released = c.flexibleString(.released)
        releasedDate = released.flatMap(ISODate.parse)
        thumbnail = c.url(.thumbnail)
        overview = c.flexibleString(.overview) ?? c.flexibleString(.description)
    }

    /// An episode known only by its id and numbers (a download played offline).
    init(id: String, title: String, season: Int?, episode: Int?, released: String? = nil) {
        self.id = id; self.title = title; self.season = season; self.episode = episode; self.released = released
        releasedDate = released.flatMap(ISODate.parse)
        thumbnail = nil; overview = nil
    }

    var episodeLabel: String {
        switch (season, episode) {
        case let (s?, e?): return s == 0 ? "Special \(e)" : "S\(s) · E\(e)"
        case let (nil, e?): return "Episode \(e)"
        default: return title.isEmpty ? "Episode" : title
        }
    }

    var isUpcoming: Bool { (releasedDate ?? .distantPast) > Date() }
}

// MARK: - Streams & subtitles

struct StreamItem: Decodable, Identifiable, Hashable {
    let id = UUID()
    let url: URL?
    let ytId: String?
    let infoHash: String?
    let externalUrl: URL?
    let name: String?
    let title: String?
    let description: String?
    let filename: String?
    let videoSize: Int64?
    let notWebReady: Bool
    let requestHeaders: [String: String]
    /// The name of the movie it was looked up for, or of the show and its episode.
    var lookedUpFor: [String] = []
    var sourceVideoId: String? = nil
    /// A possible original language inferred from the title's country, when known.
    var originalLanguage: String? = nil
    /// How long the movie or episode runs, when its title page says.
    var minutes: Double? = nil
    /// Whether its file is named after the title it was looked up for, or after another one.
    var fit = TitleNames.Fit.unsure

    struct Hints: Decodable {
        let filename: String?
        let videoSize: Int64?
        let notWebReady: Bool?
        let proxyHeaders: ProxyHeaders?
    }
    struct ProxyHeaders: Decodable { let request: [String: String]? }

    enum CodingKeys: String, CodingKey { case url, ytId, infoHash, externalUrl, name, title, description, behaviorHints }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.url(.url)
        ytId = c.flexibleString(.ytId)
        infoHash = c.flexibleString(.infoHash)
        externalUrl = c.url(.externalUrl)
        name = c.flexibleString(.name)
        title = c.flexibleString(.title)
        description = c.flexibleString(.description)
        let hints = (try? c.decodeIfPresent(Hints.self, forKey: .behaviorHints)) ?? nil
        filename = hints?.filename
        videoSize = hints?.videoSize
        notWebReady = hints?.notWebReady ?? false
        requestHeaders = hints?.proxyHeaders?.request ?? [:]
    }

    static func == (l: StreamItem, r: StreamItem) -> Bool { l.id == r.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// The text block addons put under the stream name (Torrentio puts the file name, size and source here).
    var details: String { (description ?? title ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Its name, description and file name in lower case, to look for a label in. `names` says whether a text has that
    /// label: a title that has it itself is left out ("Uncut Gems" isn't an uncut version, "Cam" no theater recording).
    func text(lookingFor names: (String) -> Bool) -> String {
        var text = [name ?? "", details, filename ?? ""].joined(separator: "\n").lowercased()
        for title in lookedUpFor.map({ $0.lowercased() }) where names(title) {
            var words = title.split { !$0.isLetter && !$0.isNumber }.map { NSRegularExpression.escapedPattern(for: String($0)) }
            if words.count > 1, ["the", "a", "an"].contains(words[0]) { words.removeFirst() }
            text = text.replacingOccurrences(
                of: #"(?<![\p{L}\p{N}])"# + words.joined(separator: #"[^\p{L}\p{N}]*"#) + #"(?![\p{L}\p{N}])"#,
                with: " ", options: .regularExpression)
        }
        return text
    }

    /// A link with different request headers may resolve to a different response.
    struct RequestKey: Hashable {
        let url: URL
        let headers: [String: String]

        init?(_ stream: StreamItem) {
            guard let url = stream.playURL else { return nil }
            self.url = url
            headers = stream.requestHeaders
        }
    }

    var isPlayableInApp: Bool { url != nil }

    /// Debrid results that aren't downloaded yet, e.g. Torrentio's "[TB download]" / "[RD download]".
    /// Tapping one only starts a download on the debrid service, so it can't play right away.
    var isUncachedDebrid: Bool {
        (name ?? "").range(of: #"\[[A-Za-z]{2,3}\s*download\]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Plays in Matinee right now: has a direct link, isn't waiting on a debrid download,
    /// and hasn't failed to play recently.
    var isWorking: Bool {
        guard let url, !isUncachedDebrid else { return false }
        return !BadStreams.isBad(url)
    }

    var playURL: URL? {
        if let url { return url }
        return nil
    }

    var openURL: URL? {
        if let externalUrl { return externalUrl }
        if let ytId { return URL(string: "https://www.youtube.com/watch?v=\(ytId)") }
        return nil
    }
}

struct AddonSubtitle: Decodable, Hashable {
    let id: String
    let url: URL
    let lang: String

    enum CodingKeys: String, CodingKey { case id, url, lang }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let u = c.url(.url) else {
            throw DecodingError.dataCorruptedError(forKey: .url, in: c, debugDescription: "missing url")
        }
        url = u
        id = c.flexibleString(.id) ?? u.absoluteString
        lang = c.flexibleString(.lang) ?? "und"
    }
}

// MARK: - Responses

struct CatalogResponse: Decodable {
    let metas: [MetaItem]
    /// Even entries that failed to decode occupy a position in the provider's list.
    let received: Int
    enum CodingKeys: String, CodingKey { case metas }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try c.decode([Lossy<MetaItem>].self, forKey: .metas)
        received = rows.count
        metas = rows.compactMap(\.value)
    }
}

struct MetaResponse: Decodable {
    let meta: MetaItem?
    enum CodingKeys: String, CodingKey { case meta }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        meta = (try? c.decodeIfPresent(MetaItem.self, forKey: .meta)) ?? nil
    }
}

struct StreamsResponse: Decodable {
    let streams: [StreamItem]
    enum CodingKeys: String, CodingKey { case streams }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streams = c.lossyArray(StreamItem.self, .streams)
    }
}

struct SubtitlesResponse: Decodable {
    let subtitles: [AddonSubtitle]
    enum CodingKeys: String, CodingKey { case subtitles }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subtitles = c.lossyArray(AddonSubtitle.self, .subtitles)
    }
}

// MARK: - Dates

enum ISODate {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ s: String) -> Date? {
        fractional.date(from: s) ?? plain.date(from: s)
    }

    /// Same shape stremio-core writes: 2026-11-15T18:40:12.345Z
    static func string(_ date: Date) -> String {
        fractional.string(from: date)
    }
}

/// Sports providers vary. Never infer a live game from its category or its scheduled time.
struct WatcherEvent: Decodable {
    let live: Bool
    let kickoff: Date?
    /// The provider says plainly the game is stopped: postponed, canceled, suspended or finished.
    let off: Bool
    /// The provider's live flag says "not live" (normal before kickoff). Not a stop: the countdown stays.
    let notLive: Bool
    /// The provider's own word for an "off" game (Postponed, Canceled, Final), for the details page.
    let offStatus: String?
    /// The answer carried a status or live flag at all (even "scheduled"), not just a title.
    let saysStatus: Bool
    /// `kickoff` is a reschedule accepted over an earlier stop (postponed) while it was still ahead. It stays
    /// accepted when that time arrives: the game doesn't fall back to the old "Postponed" just because the
    /// rescheduled time is no longer in the future when the status is merged again.
    let confirmedKickoff: Bool
    let homeLogo: URL?
    let awayLogo: URL?

    init(live: Bool, kickoff: Date?, off: Bool = false, notLive: Bool = false, offStatus: String? = nil,
         saysStatus: Bool = false, confirmedKickoff: Bool = false, homeLogo: URL? = nil, awayLogo: URL? = nil) {
        self.live = live && !off
        self.kickoff = kickoff
        self.off = off
        self.notLive = notLive && !live
        self.offStatus = offStatus
        self.saysStatus = saysStatus || live || off
        self.confirmedKickoff = confirmedKickoff && !off && kickoff != nil
        self.homeLogo = homeLogo
        self.awayLogo = awayLogo
    }

    /// Whether the game can start by itself: confirmed live, or its start time has passed and nothing
    /// says it's off. A game with neither a status nor a time is unclear, so it waits for Play.
    var readyToPlay: Bool {
        if off { return false }
        if live { return true }
        // Past its start time, unless the provider still says it isn't live.
        if let kickoff, !notLive { return kickoff <= Date() }
        return false
    }

    /// The one "hasn't started yet" rule, for the cards, both details pages and the stream lists: a start
    /// time still ahead, not live, and not stopped (a stopped game shows its status instead of a countdown).
    var startsLater: Bool {
        guard !live, !off, let kickoff else { return false }
        return kickoff > Date()
    }

    /// A details answer with the listing's gaps filled in: a details response that leaves out the start
    /// time must not hide the one the card showed.
    /// `primary` is the newer answer (the details). An explicit "off" status there (postponed, canceled)
    /// always stands, and when it gives a start time its live status stands too, so an old "live" card
    /// can't override details that moved, postponed or ended the game.
    /// `fallback` is the last thing known (the card, or the previous details on Check Again): a postponed or
    /// canceled game stays that way until fresh details say it's on (a status) or give it a new start time.
    /// Missing fields alone never bring back an older "live".
    static func merged(_ primary: WatcherEvent?, _ fallback: WatcherEvent?, now: Date = Date()) -> WatcherEvent? {
        guard let primary else { return fallback }
        guard let fallback else { return primary }
        let homeLogo = primary.homeLogo ?? fallback.homeLogo
        let awayLogo = primary.awayLogo ?? fallback.awayLogo
        let kickoff = primary.kickoff ?? fallback.kickoff
        // A confirmed reschedule stays confirmed as long as the time is the same one (a newer answer that
        // repeats it, or leaves the time out, keeps it).
        let keepsConfirmed = (primary.confirmedKickoff && primary.kickoff != nil)
            || (fallback.confirmedKickoff && kickoff == fallback.kickoff)
        func fresh(confirmed: Bool) -> WatcherEvent {
            WatcherEvent(live: primary.live, kickoff: kickoff, off: primary.off, notLive: primary.notLive,
                         offStatus: primary.offStatus, saysStatus: primary.saysStatus, confirmedKickoff: confirmed,
                         homeLogo: homeLogo, awayLogo: awayLogo)
        }
        let known = WatcherEvent(live: fallback.live, kickoff: kickoff, off: fallback.off, notLive: fallback.notLive,
                                 offStatus: fallback.offStatus, saysStatus: fallback.saysStatus,
                                 confirmedKickoff: fallback.confirmedKickoff && kickoff == fallback.kickoff,
                                 homeLogo: homeLogo, awayLogo: awayLogo)
        if fallback.off {
            // A stopped game stays stopped until the provider says it's live, names another stop (canceled
            // after postponed), or reschedules it to a new start time that is still ahead. An unknown status
            // like "TBD", a missing time, the old time again, or any time that has already passed (even one
            // edited by a second) isn't evidence the game is back on, so nothing can start from it.
            if primary.live || primary.off { return fresh(confirmed: false) }
            if let new = primary.kickoff, new != fallback.kickoff {
                // Judged once, when the answer arrives. An accepted reschedule is marked, so merging it
                // with the old card again after its time has come still keeps it.
                if new > now || keepsConfirmed { return fresh(confirmed: true) }
            }
            return known
        }
        if primary.saysStatus { return fresh(confirmed: keepsConfirmed) }
        return primary.kickoff != nil ? fresh(confirmed: keepsConfirmed) : known
    }

    private enum CodingKeys: String, CodingKey {
        case status, isLive, live, startTime, start, scheduledAt, released
        case homeTeamLogo, awayTeamLogo, homeLogo, awayLogo
    }

    private static let offStatuses: Set<String> = [
        "postponed", "canceled", "cancelled", "suspended", "abandoned", "delayed",
        "final", "finished", "ended", "completed", "ft", "full time", "full-time", "aet"
    ]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = c.flexibleString(.status)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = raw?.lowercased() ?? ""
        let flag = (try? c.decode(Bool.self, forKey: .isLive)) ?? (try? c.decode(Bool.self, forKey: .live))
        let timestamp = c.flexibleString(.startTime) ?? c.flexibleString(.scheduledAt)
            ?? c.flexibleString(.start) ?? c.flexibleString(.released)
        let start = timestamp.flatMap(Self.startDate)
        kickoff = start
        let playing = ["live", "in progress", "in_progress", "inprogress"].contains(status)
        let upcoming = start.map { $0 > Date() } ?? false
        let stopped = Self.offStatuses.contains(status)
        off = stopped
        notLive = flag == false && !playing
        offStatus = stopped ? raw?.capitalized : nil
        saysStatus = !status.isEmpty || flag != nil
        confirmedKickoff = false
        live = !off && !upcoming && (flag ?? playing) && (status.isEmpty || playing)
        homeLogo = c.url(.homeTeamLogo) ?? c.url(.homeLogo)
        awayLogo = c.url(.awayTeamLogo) ?? c.url(.awayLogo)
    }

    private static func startDate(_ text: String) -> Date? {
        if let parsed = ISODate.parse(text) { return parsed }
        guard [10, 13].contains(text.count), text.allSatisfy({ $0.isNumber }),
              let n = Double(text) else { return nil }
        return Date(timeIntervalSince1970: text.count == 13 ? n / 1000 : n)
    }
}

/// Lets each title through once. Some catalogs list a title more than once: under the same id, under another
/// one (an IMDb id and a TMDB one), or once per file ("Step.Brothers.2008.UNRATED.2160p.UHD.BluRay…"), each
/// spelled its own way ("Spider-Man: Brand New Day" and "Spider-Man Brand New Day", "Vol. 3" and "vol 3").
struct TitleFilter {
    private struct Seen { var year: Int?; var imdb: String?; let index: Int; let file: Bool }
    private var ids = Set<String>()
    private var titles: [String: [Seen]] = [:]
    private var artwork = Set<String>()

    /// Append new rows or keep additional playable files on an existing poster.
    mutating func append(_ item: MetaItem, to rows: inout [MetaItem]) {
        guard ids.insert(item.id).inserted else { return }
        // A rematch on a different day is a distinct event, even with the same name and year.
        guard item.type == "movie" || item.type == "series" else { rows.append(item); return }
        let release = item.parsedRelease
        let (name, namedYear) = Self.splitYear(release?.title ?? item.name)
        guard !name.isEmpty else { rows.append(item); return }
        let year = Self.year(in: item.year) ?? Self.year(in: release?.year) ?? namedYear
        let key = item.type + "|" + Self.key(name)
        let imdb = Self.imdbId(item.id) ?? Self.imdbId(item.poster?.absoluteString)
        var seen = titles[key] ?? []
        let match = seen.firstIndex { other in
            // Two IMDb ids decide it: two movies can share a name and even a year ("Alone", twice in 2020).
            if let imdb, let theirs = other.imdb { return imdb == theirs }
            // Otherwise two known years do: a remake has another year.
            if let year, let theirs = other.year { return year == theirs }
            return true
        }
        if let match {
            let old = seen[match]
            // Only combine file lookups where there is more evidence than a shared name.
            if old.file || release != nil || !item.alternateVideoIds.isEmpty {
                if (year != nil && old.year == year) || (imdb != nil && old.imdb == imdb) {
                    rows[old.index].includeFiles(from: item)
                }
            }
            if seen[match].year == nil { seen[match].year = year }
            if seen[match].imdb == nil { seen[match].imdb = imdb }
        } else {
            if item.type == "movie", let art = Self.artworkId(item.poster), !artwork.insert(art).inserted {
                // Distinct IMDb IDs trump even a shared poster.
                if imdb == nil || seen.isEmpty { return }
            }
            seen.append(Seen(year: year, imdb: imdb, index: rows.count, file: release != nil))
            rows.append(item)
        }
        titles[key] = seen
    }

    /// A name without what differs between listings: capitals, accents, punctuation, spaces, "&" for "and",
    /// "Volume" for "Vol", "II" for "2".
    static func key(_ name: String) -> String {
        let words = name.replacingOccurrences(of: "&", with: " and ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let numerals = ["ii": "2", "iii": "3", "iv": "4", "vi": "6", "vii": "7", "viii": "8", "ix": "9"]
        let key = words.enumerated().map { i, word -> String in
            if word == "volume" { return "vol" }
            guard i > 0 else { return word }
            if word == "i", ["part", "vol", "volume", "chapter"].contains(words[i - 1]) { return "1" }
            return numerals[word] ?? word
        }.joined()
        return key.isEmpty ? name.lowercased() : key
    }

    /// "Dune (2021)" is "Dune", 2021.
    private static func splitYear(_ name: String) -> (String, Int?) {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tail = text.range(of: #"\s*[\(\[](19|20)\d{2}[\)\]]$"#, options: .regularExpression),
              tail.lowerBound > text.startIndex else { return (text, nil) }
        return (String(text[..<tail.lowerBound]), year(in: String(text[tail])))
    }

    private static func year(in text: String?) -> Int? {
        guard let text, let hit = text.range(of: #"(19|20)\d{2}"#, options: .regularExpression) else { return nil }
        return Int(text[hit])
    }

    private static func imdbId(_ text: String?) -> String? {
        guard let text, let hit = text.range(of: #"(?<![A-Za-z0-9])tt\d{5,}"#, options: .regularExpression) else { return nil }
        return String(text[hit])
    }

    /// What names a poster in the movie databases: the IMDb id in its address (Stremio's image service), or
    /// TMDB's file name, the same at every size. Nil elsewhere, where one stand-in image can serve many titles.
    private static func artworkId(_ poster: URL?) -> String? {
        guard let poster else { return nil }
        if let imdb = imdbId(poster.absoluteString) { return imdb }
        guard poster.host()?.lowercased().hasSuffix("tmdb.org") == true, poster.lastPathComponent.count > 8 else { return nil }
        return poster.lastPathComponent
    }
}

/// Goes through a catalog page by page, each title once across all of them. The next page is asked for by how
/// many entries the addon has sent, not how many were shown, so left-out repeats don't shift it.
struct CatalogPager {
    private(set) var skip = 0
    private var filter = TitleFilter()
    private(set) var items: [MetaItem] = []

    /// A nonempty page of repeats can be followed by new movies. PagedList bounds the
    /// number of automatic requests for providers that ignore the offset.
    mutating func add(_ page: [MetaItem], received: Int? = nil) -> (titles: [MetaItem], ended: Bool) {
        let count = received ?? page.count
        skip += count
        let previous = items.count
        for item in page { filter.append(item, to: &items) }
        return (Array(items.dropFirst(previous)), count == 0)
    }
}

extension MetaItem {
    static func unique(_ items: [MetaItem]) -> [MetaItem] {
        var filter = TitleFilter()
        var result: [MetaItem] = []
        for item in items { filter.append(item, to: &result) }
        return result
    }

    fileprivate var parsedRelease: (title: String, year: String?)? {
        Self.releaseTitle(name, releaseInfo: releaseInfo)
    }

    /// The name to show under a poster: "Step Brothers" for an addon entry named after a file
    /// ("Step.Brothers.2008.UNRATED.2160p…"), otherwise the name as it is.
    var displayName: String { parsedRelease?.title ?? name }

    /// The title and year inside a release file name ("Step.Brothers.2008.UNRATED.2160p.UHD.BluRay" is
    /// "Step Brothers", 2008), or nil for an ordinary title ("Blade Runner 2049", "Apollo 13").
    static func releaseTitle(_ name: String, releaseInfo: String? = nil) -> (title: String, year: String?)? {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = #"2160p|1080p|720p|576p|480p|4k|uhd|bluray|blu-ray|bdrip|brrip|remux|web-?dl|webrip|hdrip|dvdrip|hdtv|x264|x265|hevc|h\.?26[45]|av1"#
        // "S.W.A.T." and "If...." have dots too, but aren't several words joined with them.
        let pieces = text.split { $0 == "." || $0 == "_" }
        let joined = !text.contains(" ") && pieces.count >= 3 && !pieces.allSatisfy { $0.count == 1 }
        let tagged = text.range(of: #"(^|[ ._\-\[\(])(\#(tags))($|[ ._\-\]\)])"#,
                                options: [.regularExpression, .caseInsensitive]) != nil
        guard joined || tagged else { return nil }
        /// Dots and underscores become spaces, except in an acronym: "S.W.A.T.2017…" is "S.W.A.T.".
        func clean(_ s: Substring) -> String {
            var out = "", rest = String(s)
            while let run = rest.range(of: #"(?<![\p{L}\p{N}])\p{L}(\.\p{L})+(?![\p{L}\p{N}])"#, options: .regularExpression) {
                // ("Am.I.A.Monster" is words.)
                let letters = rest[run] == "I.A" ? "I A" : rest[run].replacingOccurrences(of: ".", with: "\u{0}") + "\u{0}"
                out += "\(rest[..<run.lowerBound])\(letters) "
                rest = String(rest[run.upperBound...])
            }
            return (out + rest).replacingOccurrences(of: #"[._\s]+"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\u{0}", with: ".")
                .trimmingCharacters(in: CharacterSet(charactersIn: " -([")).trimmingCharacters(in: .whitespaces)
        }
        let ns = text as NSString
        let tag = text.range(of: #"[ ._\-\[\(]+(\#(tags))(?=$|[ ._\-\]\)])"#, options: [.regularExpression, .caseInsensitive])
        let tagStart = tag.map { NSRange($0, in: text).location } ?? ns.length
        // The name ends at the year ("…2008.UNRATED…"): the last one before the quality tags, so
        // "Blade.Runner.2049.2017.2160p" is "Blade Runner 2049" from 2017.
        if let years = try? NSRegularExpression(pattern: #"[ ._\-\(\[]+((?:19|20)\d{2})(?=$|[ ._\-\)\]])"#),
           let hit = years.matches(in: text, range: NSRange(location: 0, length: ns.length))
               .last(where: { $0.range.location > 0 && $0.range.location < tagStart }) {
            let title = clean(Substring(ns.substring(to: hit.range.location)))
            let value = ns.substring(with: hit.range(at: 1))
            // With no separate release year, the number may belong to the title (Blade Runner 2049).
            // Preserve it when the catalog supplies a different year or it's well into the future.
            let known = releaseInfo.flatMap { info in
                info.range(of: #"(19|20)\d{2}"#, options: .regularExpression).map { String(info[$0]) }
            }
            let plausible = (Int(value) ?? 0) <= ReleaseYear.on(Date()) + 2
            if !title.isEmpty, known == value || (known == nil && plausible) { return (title, value) }
        }
        // No year: the name ends at the first quality tag.
        if let tag, tag.lowerBound > text.startIndex {
            let title = clean(text[..<tag.lowerBound])
            if !title.isEmpty { return (title, nil) }
        }
        return joined ? (clean(Substring(text)), nil) : nil
    }
}

extension ManifestCatalog {
    /// The lists the simple Home shows, by position: one of movies, then one of shows. A trending list if there
    /// is one, else a popular one, else the first. With neither movies nor shows, the first two lists there are.
    static func homePicks(_ catalogs: [ManifestCatalog]) -> [Int] {
        func score(_ c: ManifestCatalog) -> Int {
            let words = Set("\(c.name ?? "") \(c.id)".lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
            if words.contains(where: { $0.hasPrefix("trend") }) { return 2 }
            return words.isDisjoint(with: ["popular", "top"]) ? 0 : 1
        }
        let picks = ["movie", "series"].compactMap { type -> Int? in
            let ofType = catalogs.indices.filter { catalogs[$0].type == type }
            guard let best = ofType.map({ score(catalogs[$0]) }).max() else { return nil }
            return ofType.first { score(catalogs[$0]) == best }
        }
        return picks.isEmpty ? Array(catalogs.indices.prefix(2)) : picks
    }

    /// A row's title, Stremio style ("Popular – Movie"), without the type when the name already says it:
    /// "Trending Movies", not "Trending Movies – Movie".
    static func rowTitle(name: String, type: String, typeName: String) -> String {
        let words = Set(name.lowercased().split { !$0.isLetter }.map(String.init))
        let saying: Set<String>
        switch type {
        case "movie": saying = ["movie", "movies", "film", "films", "cinema"]
        case "series": saying = ["series", "show", "shows", "tv"]
        case "tv": saying = ["tv", "channel", "channels", "live"]
        default:
            let t = typeName.lowercased()
            saying = [t, t + "s"]
        }
        return words.isDisjoint(with: saying) ? "\(name) – \(typeName)" : name
    }
}
