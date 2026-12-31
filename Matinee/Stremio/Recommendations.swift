import Foundation
import Observation

/// The Movie Database: "more like this" recommendations and what's trending.
/// Requests go through Watcher's own proxy (tmdb-proxy/ in this repo, a Cloudflare Worker) that holds
/// the TMDB key, so everyone gets TMDB's picks without entering a key. If the proxy is ever down,
/// recommendations quietly fall back to the ones built from Stremio's catalogs.
enum TMDB {
    static let proxyBase = "https://watcher-tmdb.danielayala.workers.dev/3"
    static let isConfigured = true

    struct Item: Decodable, Hashable {
        let id: Int
        let mediaType: String?
        let title: String?
        let name: String?
        var originalTitle: String? = nil
        var originalName: String? = nil
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let releaseDate: String?
        let firstAirDate: String?
        let voteAverage: Double?
        let popularity: Double?

        enum CodingKeys: String, CodingKey {
            case id, title, name, overview, popularity
            case mediaType = "media_type"
            case originalTitle = "original_title"
            case originalName = "original_name"
            case posterPath = "poster_path"
            case backdropPath = "backdrop_path"
            case releaseDate = "release_date"
            case firstAirDate = "first_air_date"
            case voteAverage = "vote_average"
        }
    }

    private struct Page: Decodable { let results: [Item] }
    private struct FindResult: Decodable {
        let movieResults: [Item]
        let tvResults: [Item]
        enum CodingKeys: String, CodingKey { case movieResults = "movie_results", tvResults = "tv_results" }
    }
    private struct ExternalIds: Decodable {
        let imdbId: String?
        enum CodingKeys: String, CodingKey { case imdbId = "imdb_id" }
    }

    enum Failure: Error { case http(Int) }

    /// `fresh`: not from this device's own cache of web answers.
    private static func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], fresh: Bool = false,
                                          timeout: TimeInterval = 15) async throws -> T {
        // An id with a character a URL can't hold fails this lookup instead of the app.
        guard var parts = URLComponents(string: proxyBase + path) else { throw URLError(.badURL) }
        let items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.queryItems = items.isEmpty ? nil : items
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if fresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Failure.http(status) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: IMDb ↔ TMDB ids. A match never changes, so it's kept for good

    private static let tmdbForImdb = IdMap("tmdb.byImdb")
    private static let imdbForTmdb = IdMap("tmdb.toImdb")

    /// One direction of the id cache: read from disk once and kept in memory (Home looks up dozens at a time),
    /// saved a moment after a burst of new ids, and kept to a few thousand entries.
    private final class IdMap: @unchecked Sendable {
        private let key: String
        private let lock = NSLock()
        private var map: [String: String]?
        /// Titles with no match, and when that was the answer. A new release often gets its match days after it
        /// comes out, so this is only remembered for an hour, and never saved.
        private var unmatched: [String: Date] = [:]
        private var savePending = false
        private static let limit = 4000

        init(_ key: String) { self.key = key }

        subscript(id: String) -> String? {
            lock.withLock { loaded()[id] }
        }

        /// There was no match when this was asked, less than an hour ago.
        func hasNoMatch(_ id: String) -> Bool {
            lock.withLock { unmatched[id].map { Date().timeIntervalSince($0) < 3600 } ?? false }
        }

        func setNoMatch(_ id: String) {
            lock.withLock { unmatched[id] = Date() }
        }

        func set(_ id: String, _ value: String) {
            let scheduleSave: Bool = lock.withLock {
                var current = loaded()
                if current.count >= Self.limit {
                    // Ids never change, so any of them can go; a dropped one is just looked up again.
                    for old in Array(current.keys.prefix(current.count / 4)) { current.removeValue(forKey: old) }
                }
                current[id] = value
                map = current
                guard !savePending else { return false }
                savePending = true
                return true
            }
            guard scheduleSave else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { self.save() }
        }

        /// Call with the lock held.
        private func loaded() -> [String: String] {
            if let map { return map }
            // (Older versions also saved "none", for good.)
            let stored = (UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]).filter { $0.value != "none" }
            map = stored
            return stored
        }

        private func save() {
            let snapshot: [String: String] = lock.withLock {
                savePending = false
                return map ?? [:]
            }
            UserDefaults.standard.set(snapshot, forKey: key)
        }
    }

    /// "movie:603" or "tv:1396" for an IMDb id.
    static func tmdbId(imdb: String, type: String) async -> (kind: String, id: Int)? {
        try? await match(imdb: imdb, type: type)
    }

    /// The same, but it throws when TMDB can't be asked, which isn't the same as having no match.
    private static func match(imdb: String, type: String) async throws -> (kind: String, id: Int)? {
        if let hit = tmdbForImdb[imdb] {
            let parts = hit.split(separator: ":")
            if parts.count == 2, let n = Int(parts[1]) { return (String(parts[0]), n) }
            return nil
        }
        if tmdbForImdb.hasNoMatch(imdb) { return nil }
        let found: FindResult = try await get("/find/\(imdb)", ["external_source": "imdb_id"], fresh: true)
        let pick: (String, Item)?
        if type == "series" {
            pick = found.tvResults.first.map { ("tv", $0) } ?? found.movieResults.first.map { ("movie", $0) }
        } else {
            pick = found.movieResults.first.map { ("movie", $0) } ?? found.tvResults.first.map { ("tv", $0) }
        }
        guard let (kind, item) = pick else {
            tmdbForImdb.setNoMatch(imdb)
            return nil
        }
        tmdbForImdb.set(imdb, "\(kind):\(item.id)")
        return (kind, item.id)
    }

    /// What TMDB calls an IMDb title in English, its original name, the year it first came out, and its story in English.
    struct Facts { let name: String; let original: String?; let year: String; let story: String? }

    /// Nil when TMDB doesn't have the title. A page waits for this, so not for long.
    static func facts(imdb: String, type: String) async throws -> Facts? {
        let found: FindResult = try await get("/find/\(imdb)", ["external_source": "imdb_id", "language": "en-US"], timeout: 4)
        guard let item = (type == "series" ? found.tvResults : found.movieResults).first,
              let name = item.title ?? item.name else { return nil }
        let story = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Facts(name: name, original: item.originalTitle ?? item.originalName,
                     year: String((item.releaseDate ?? item.firstAirDate ?? "").prefix(4)), story: story?.isEmpty == false ? story : nil)
    }

    static func imdbId(kind: String, id: Int) async -> String? {
        let key = "\(kind):\(id)"
        if let hit = imdbForTmdb[key] { return hit }
        guard !imdbForTmdb.hasNoMatch(key),
              let ids: ExternalIds = try? await get("/\(kind)/\(id)/external_ids", fresh: true) else { return nil }
        guard let imdb = ids.imdbId, imdb.hasPrefix("tt") else {
            imdbForTmdb.setNoMatch(key)
            return nil
        }
        imdbForTmdb.set(key, imdb)
        return imdb
    }

    // MARK: Age ratings and trailers

    private struct ReleaseDates: Decodable {
        struct Country: Decodable {
            let country: String
            let dates: [Entry]
            enum CodingKeys: String, CodingKey { case country = "iso_3166_1", dates = "release_dates" }
        }
        struct Entry: Decodable { let certification: String?; let type: Int? }
        let results: [Country]
    }
    private struct ContentRatings: Decodable {
        struct Country: Decodable {
            let country: String
            let rating: String?
            enum CodingKeys: String, CodingKey { case country = "iso_3166_1", rating }
        }
        let results: [Country]
    }
    private struct Videos: Decodable {
        struct Video: Decodable {
            let key: String
            let site: String?
            let type: String?
            let official: Bool?
            let language: String?
            enum CodingKeys: String, CodingKey { case key, site, type, official, language = "iso_639_1" }
        }
        let results: [Video]
    }

    /// The US age rating ("PG-13", "TV-MA") for an IMDb title, or nil when TMDB has none. Throws when it can't
    /// be asked.
    static func certification(imdb: String, type: String) async throws -> String? {
        guard let (kind, id) = try await match(imdb: imdb, type: type) else { return nil }
        if kind == "movie" {
            let answer: ReleaseDates = try await get("/movie/\(id)/release_dates")
            guard let us = answer.results.first(where: { $0.country == "US" }) else { return nil }
            // Theatrical first, then digital, physical, TV, premiere, limited.
            let order = [3, 4, 5, 6, 1, 2]
            let rated = us.dates.filter { !($0.certification ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
            let best = rated.min { (order.firstIndex(of: $0.type ?? 0) ?? 9) < (order.firstIndex(of: $1.type ?? 0) ?? 9) }
            return best?.certification?.trimmingCharacters(in: .whitespaces)
        }
        let answer: ContentRatings = try await get("/tv/\(id)/content_ratings")
        guard let rating = answer.results.first(where: { $0.country == "US" })?.rating?
                .trimmingCharacters(in: .whitespaces), !rating.isEmpty else { return nil }
        return rating
    }

    /// A YouTube trailer for an IMDb title: an official English trailer first, then any trailer, then a teaser.
    /// Nil when TMDB has none; throws when it can't be asked.
    static func trailer(imdb: String, type: String) async throws -> String? {
        guard let (kind, id) = try await match(imdb: imdb, type: type) else { return nil }
        let answer: Videos = try await get("/\(kind)/\(id)/videos")
        let youtube = answer.results.filter { $0.site == "YouTube" && MetaItem.isYouTubeId($0.key) }
        func score(_ v: Videos.Video) -> Int {
            var s = 0
            if v.type == "Trailer" { s += 4 } else if v.type == "Teaser" { s += 2 } else { return -1 }
            if v.official == true { s += 2 }
            if v.language == nil || v.language == "en" { s += 1 }
            return s
        }
        return youtube.filter { score($0) >= 0 }.max { score($0) < score($1) }?.key
    }

    // MARK: Sequels and prequels (a movie's TMDB collection)

    private struct MovieDetails: Decodable {
        struct Collection: Decodable { let id: Int }
        let belongsToCollection: Collection?
        let releaseDate: String?
        enum CodingKeys: String, CodingKey { case belongsToCollection = "belongs_to_collection", releaseDate = "release_date" }
    }
    private struct CollectionParts: Decodable { let parts: [Item] }

    /// The other released movies in a movie's collection, in release order: the ones after it (sequels) and the
    /// ones before it. Both empty for a movie in no collection, a series, or when TMDB can't be reached.
    static func collectionParts(imdb: String) async -> (later: [MetaItem], earlier: [MetaItem]) {
        guard let (kind, id) = await tmdbId(imdb: imdb, type: "movie"), kind == "movie",
              let details: MovieDetails = try? await get("/movie/\(id)", ["language": "en-US"]),
              let collection = details.belongsToCollection,
              let answer: CollectionParts = try? await get("/collection/\(collection.id)", ["language": "en-US"])
        else { return ([], []) }
        let today = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        // Released ones only: an announced sequel can't be played yet.
        let released = answer.parts
            .filter { $0.id != id }
            .filter { if let d = $0.releaseDate, !d.isEmpty { return d <= today } else { return false } }
            .sorted { ($0.releaseDate ?? "") < ($1.releaseDate ?? "") }
        let mine = details.releaseDate ?? ""
        let later = released.filter { ($0.releaseDate ?? "") > mine }
        // Earlier ones nearest first: the film just before this one leads.
        let ordered = later + released.filter { ($0.releaseDate ?? "") <= mine }.reversed()
        let found: [(Int, MetaItem)] = await withTaskGroup(of: (Int, MetaItem?).self) { group in
            for (index, part) in ordered.prefix(10).enumerated() {
                group.addTask {
                    guard let key = await imdbId(kind: "movie", id: part.id) else { return (index, nil) }
                    return (index, part.with(kind: "movie").meta(imdb: key))
                }
            }
            var rows: [(Int, MetaItem)] = []
            for await (index, item) in group { if let item { rows.append((index, item)) } }
            return rows.sorted { $0.0 < $1.0 }
        }
        let firstEarlier = min(later.count, 10)
        return (found.filter { $0.0 < firstEarlier }.map(\.1), found.filter { $0.0 >= firstEarlier }.map(\.1))
    }

    static func recommendations(kind: String, id: Int) async -> [Item] {
        let page: Page? = try? await get("/\(kind)/\(id)/recommendations", ["language": "en-US", "page": "1"])
        return (page?.results ?? []).map { $0.with(kind: kind) }
    }

    static func chart(_ kind: String) async -> [MetaItem] {
        let page: Page? = try? await get("/trending/\(kind)/day", ["language": "en-US"])
        let candidates = Array((page?.results ?? []).prefix(10))
        return await withTaskGroup(of: (Int, MetaItem?).self) { group in
            for (index, result) in candidates.enumerated() {
                group.addTask {
                    guard let key = await imdbId(kind: kind, id: result.id) else { return (index, nil) }
                    return (index, result.with(kind: kind).meta(imdb: key))
                }
            }
            var ordered: [(Int, MetaItem?)] = []
            for await row in group { ordered.append(row) }
            return ordered.sorted { $0.0 < $1.0 }.compactMap(\.1)
        }
    }

    static func trending() async -> [Item] {
        let page: Page? = try? await get("/trending/all/week", ["language": "en-US"])
        return (page?.results ?? []).filter { $0.mediaType == "movie" || $0.mediaType == "tv" }
    }
}

extension TMDB.Item {
    var kind: String { mediaType == "tv" ? "tv" : "movie" }
    var key: String { "\(kind):\(id)" }

    fileprivate func with(kind: String) -> TMDB.Item {
        TMDB.Item(id: id, mediaType: mediaType ?? kind, title: title, name: name, overview: overview,
                  posterPath: posterPath, backdropPath: backdropPath, releaseDate: releaseDate,
                  firstAirDate: firstAirDate, voteAverage: voteAverage, popularity: popularity)
    }

    func meta(imdb: String) -> MetaItem {
        let year = (releaseDate ?? firstAirDate).map { String($0.prefix(4)) }
        return MetaItem(
            id: imdb,
            type: kind == "tv" ? "series" : "movie",
            name: title ?? name ?? "",
            poster: posterPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w342\($0)") },
            background: backdropPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w1280\($0)") },
            description: overview,
            releaseInfo: year?.isEmpty == false ? year : nil,
            imdbRating: voteAverage.flatMap { $0 > 0 ? String(format: "%.1f", $0) : nil }
        )
    }
}

/// Builds the profile's recommendation rows from what it has been watching.
/// Works with no key, from Cinemeta; a TMDB key, if added, blends TMDB's picks into "Recommended for You".
@MainActor
@Observable
final class RecommendationsModel {
    struct Row: Identifiable {
        let id: String
        let title: String
        let items: [MetaItem]
    }

    private(set) var charts: [Row] = []
    private(set) var recommended: [MetaItem] = []
    private(set) var trending: [MetaItem] = []
    private(set) var newForYou: [MetaItem] = []
    private(set) var hiddenGems: [MetaItem] = []
    private(set) var becauseYouWatched: [Row] = []
    private(set) var loading = false
    /// Nothing could be reached the last time: the rows are older ones, or none.
    private(set) var unanswered = false
    @ObservationIgnored private var loadedKey = ""
    /// Goes up with every load, so only the newest one's rows are shown.
    @ObservationIgnored private var generation = 0

    /// Rows in display order, after Continue Watching.
    var leadingRows: [Row] {
        var rows: [Row] = []
        var seen = Set<String>()
        let picks = recommended.filter { seen.insert($0.id).inserted }
        if !picks.isEmpty { rows.append(Row(id: "rec", title: "Picked for You", items: picks)) }
        return rows
    }

    /// `trendingToo`: with the built-in Trending Now, for a Home that shows every row or has no addon lists.
    func trailingRows(trendingToo: Bool) -> [Row] {
        var rows: [Row] = []
        if trendingToo, !trending.isEmpty { rows.append(Row(id: "trending", title: "Trending Now", items: trending)) }
        if !newForYou.isEmpty { rows.append(Row(id: "new", title: "New for You", items: newForYou)) }
        if !hiddenGems.isEmpty { rows.append(Row(id: "gems", title: "Hidden Gems", items: hiddenGems)) }
        // Preserve the actual chart rankings and avoid repeats in the later suggestions.
        var seen = Set(recommended.map(\.id))
        for row in charts { seen.formUnion(row.items.map(\.id)) }
        return (rows + becauseYouWatched).compactMap { row in
            let fresh = row.items.filter { seen.insert($0.id).inserted }
            return fresh.isEmpty ? nil : Row(id: row.id, title: row.title, items: fresh)
        }
    }

    /// Returns whether both answered. One that didn't keeps the titles it had.
    @discardableResult
    func loadCharts(profile: String?) async -> Bool {
        async let films = TMDB.chart("movie")
        async let series = TMDB.chart("tv")
        let ranked = await (films, series)
        guard !Task.isCancelled else { return false }
        let excluded = NotInterested.ids(profile: profile)
        func row(_ id: String, _ title: String, _ new: [MetaItem]) -> Row {
            let items = new.isEmpty ? charts.first { $0.id == id }?.items ?? [] : new
            return Row(id: id, title: title, items: items.filter { !excluded.contains($0.id) })
        }
        charts = [row("top-films", "Top 10 Movies Today", ranked.0), row("top-series", "Top 10 Shows Today", ranked.1)]
            .filter { !$0.items.isEmpty }
        return !ranked.0.isEmpty && !ranked.1.isEmpty
    }

    /// A title for the big banner at the top of Home.
    var heroCandidates: [MetaItem] {
        Array((recommended.prefix(6) + trending.prefix(4)).filter { $0.background != nil })
    }

    /// `allRows` also looks up New for You, Hidden Gems and a second Because You Watched, which the simple Home
    /// leaves out. When nothing can be reached, what's showing stays. Returns whether it was answered.
    @discardableResult
    func load(library: [LibraryEntry], profileId: String?, allRows: Bool, force: Bool = false) async -> Bool {
        let seeds = TasteRecommender.seeds(from: library)
        let key = (profileId ?? "") + "|" + seeds.map(\.0.id).joined(separator: ",") + "|" + (TMDB.isConfigured ? "t" : "") + (allRows ? "a" : "")
        guard force || key != loadedKey else { return true }
        loadedKey = key
        generation += 1
        let mine = generation
        // (Trying again by itself after a failure doesn't bring the placeholders back.)
        loading = recommended.isEmpty && trending.isEmpty && (force || !unanswered)

        // Titles this profile marked Not Interested never come back, and nudge its taste away from them.
        let dismissed = NotInterested.entries(profile: profileId)
        let known = Set(library.filter { $0.isWatched || $0.isInLibrary || $0.isInContinueWatching }.map(\.id))
            .union(dismissed.map(\.id))

        // Trending: Cinemeta's Popular movies and shows, alternated.
        async let popularMovies = Cinemeta.catalog(type: "movie", id: "top")
        async let popularShows = Cinemeta.catalog(type: "series", id: "top")
        async let tmdbPicks = tmdbRecommendations(seeds: seeds.prefix(8).map(\.0), known: known)

        let seeded = await TasteRecommender.features(for: seeds)
        var taste = TasteRecommender.taste(seeded)
        if !taste.isEmpty {
            // Together, Not Interested titles can take away at most half of what the watched titles add,
            // so a few dismissals never empty the rows for someone who's only watched one or two things.
            let dislikes = await TasteRecommender.dislikeFeatures(Array(dismissed.prefix(15)))
            let watchedWeight = seeded.reduce(0) { $0 + $1.1 }
            let penalty = min(0.35, 0.5 * watchedWeight / Double(max(1, dislikes.count)))
            for (f, type) in dislikes { taste.add(f, type: type, weight: -penalty) }
        }

        var rec: [MetaItem] = []
        var fresh: [MetaItem] = []
        var gems: [MetaItem] = []
        var because: [Row] = []
        if !taste.isEmpty {
            // A fixed copy for the lookups that run side by side.
            let settled = taste
            async let candidates = TasteRecommender.pool(TasteRecommender.requests(for: settled))
            async let newCandidates = allRows ? TasteRecommender.newPool(for: settled) : []
            async let gemCandidates = allRows ? TasteRecommender.gemPool(for: settled) : []
            rec = TasteRecommender.rank(await candidates, taste: taste, excluding: known, limit: 24)
            fresh = TasteRecommender.rank(await newCandidates, taste: taste, excluding: known.union(rec.map(\.id)), limit: 20, minRating: 6.0)
            gems = TasteRecommender.hiddenGems(await gemCandidates, taste: taste,
                                               excluding: known.union(rec.map(\.id)).union(fresh.map(\.id)))

            // Because You Watched: the two most recent titles you finished or are watching (the simple Home shows
            // one row: the latest title with enough like it).
            let anchors = seeded.filter { $0.0.isWatched || $0.0.timeOffset > 0 }.prefix(2)
            for (entry, _, f) in anchors where because.count < (allRows ? 2 : 1) {
                var t = Taste()
                t.add(f, type: entry.type, weight: 1)
                var reqs: [(type: String, catalog: String, genre: String?)] = []
                for g in f.genres.prefix(2) { reqs += [(entry.type, "top", g), (entry.type, "imdbRating", g)] }
                let row = TasteRecommender.rank(await TasteRecommender.pool(reqs), taste: t,
                                                excluding: known.union([entry.id]), limit: 15, perGenre: 15)
                if row.count >= 4 {
                    because.append(Row(id: "because-\(entry.id)", title: "Because You Watched \(entry.name)", items: row))
                }
            }
        }

        // With a TMDB key, alternate its picks into Recommended for You.
        let tmdb = await tmdbPicks
        if !tmdb.isEmpty {
            var merged: [MetaItem] = []
            var seen = Set<String>()
            for i in 0..<max(rec.count, tmdb.count) {
                for list in [rec, tmdb] where i < list.count && seen.insert(list[i].id).inserted { merged.append(list[i]) }
            }
            rec = Array(merged.prefix(24))
        }

        let movies = await popularMovies, shows = await popularShows
        var trend: [MetaItem] = []
        for i in 0..<max(movies.count, shows.count) {
            if i < movies.count { trend.append(movies[i]) }
            if i < shows.count { trend.append(shows[i]) }
        }
        trend = Array(trend.filter { !known.contains($0.id) }.prefix(20))

        // A newer load, for what changed while this one ran, is on its way.
        guard mine == generation else { return true }
        loading = false
        // Home was left before this finished (its .task was cancelled, so lookups came back empty), or nothing
        // answered: keep what's showing, and load again when Home comes back or the connection does.
        if Task.isCancelled || (movies.isEmpty && shows.isEmpty) {
            loadedKey = ""
            unanswered = !Task.isCancelled
            return false
        }
        unanswered = false
        recommended = rec
        trending = trend
        newForYou = fresh
        hiddenGems = gems
        becauseYouWatched = because
        return true
    }

    /// "Not Interested": saved for this profile and taken out of every row right away.
    /// Bumped on every Not Interested, so views that filter by it redraw.
    private(set) var dismissals = 0

    func notInterested(_ meta: MetaItem, profileId: String?) {
        NotInterested.add(id: meta.id, type: meta.type, profile: profileId)
        dismissals += 1
        let drop: (MetaItem) -> Bool = { $0.id == meta.id }
        charts = charts.compactMap { row in
            let keep = row.items.filter { !drop($0) }
            return keep.isEmpty ? nil : Row(id: row.id, title: row.title, items: keep)
        }
        recommended.removeAll(where: drop)
        trending.removeAll(where: drop)
        newForYou.removeAll(where: drop)
        hiddenGems.removeAll(where: drop)
        becauseYouWatched = becauseYouWatched.map { Row(id: $0.id, title: $0.title, items: $0.items.filter { !drop($0) }) }
    }

    /// TMDB's "recommended because you watched" picks, combined across recent titles.
    private func tmdbRecommendations(seeds: [LibraryEntry], known: Set<String>) async -> [MetaItem] {
        let perSeed: [(Int, [TMDB.Item])] = await withTaskGroup(of: (Int, [TMDB.Item]).self) { group in
            for (i, seed) in seeds.enumerated() {
                group.addTask {
                    let base = String(seed.id.split(separator: ":").first ?? Substring(seed.id))
                    guard let ref = await TMDB.tmdbId(imdb: base, type: seed.type) else { return (i, []) }
                    return (i, await TMDB.recommendations(kind: ref.kind, id: ref.id))
                }
            }
            var out: [(Int, [TMDB.Item])] = []
            for await r in group { out.append(r) }
            return out
        }
        var score: [String: Double] = [:]
        var items: [String: TMDB.Item] = [:]
        for (i, recs) in perSeed {
            let weight = 1.0 / Double(i + 1)
            for (rank, item) in recs.enumerated() {
                score[item.key, default: 0] += weight * (1.0 - Double(rank) / 40.0)
                items[item.key] = item
            }
        }
        let top = score.sorted { $0.value > $1.value }.prefix(24).compactMap { items[$0.key] }
        let resolved: [(Int, MetaItem?)] = await withTaskGroup(of: (Int, MetaItem?).self) { group in
            for (i, item) in top.enumerated() {
                group.addTask {
                    guard let imdb = await TMDB.imdbId(kind: item.kind, id: item.id) else { return (i, nil) }
                    return (i, item.meta(imdb: imdb))
                }
            }
            var out: [(Int, MetaItem?)] = []
            for await r in group { out.append(r) }
            return out
        }
        return resolved.sorted { $0.0 < $1.0 }.compactMap(\.1).filter { !known.contains($0.id) }
    }
}
