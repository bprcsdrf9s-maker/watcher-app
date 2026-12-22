import Foundation

// Cast, crew and filmographies, looked up on Wikidata (free, no key needed).
// Titles are matched by their IMDb id, so anything from Cinemeta works; other addons fall back to their own names.

// MARK: - Models

/// Someone in a title's cast or crew.
struct Person: Hashable, Identifiable {
    /// Wikidata id ("Q…") when known; otherwise the person is found by name when opened.
    var wikidataId: String?
    let name: String
    var photo: URL?
    /// The character they play, or "Director".
    var role: String?
    var isDirector: Bool = false

    var id: String { (wikidataId ?? name) + (isDirector ? "|director" : "|cast") }

    /// Two letters shown when there's no photo.
    var initials: String {
        let parts = name.split(separator: " ")
        let letters = [parts.first, parts.count > 1 ? parts.last : nil].compactMap { $0?.first }
        return String(letters).uppercased()
    }
}

/// A title someone acted in or directed.
struct Credit: Identifiable, Hashable {
    let meta: MetaItem
    let year: Int?
    /// How well known the title is (number of Wikipedia languages covering it).
    let fame: Int
    var acted: Bool
    var directed: Bool

    var id: String { meta.id }
}

struct PersonBio: Hashable {
    var name: String
    /// Wikidata's one-liner, e.g. "American actor (born 1969)".
    var tagline: String?
    /// The opening of their English Wikipedia article.
    var biography: String?
    var photo: URL?
    var born: Date?
    var died: Date?
    var birthPlace: String?

    /// "Born November 4, 1969 (age 57) in Uvalde, Texas" or "1937 – 2021".
    var lifeLine: String? {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .none
        // Wikidata dates are midnight UTC; show them as written.
        f.timeZone = TimeZone(identifier: "UTC")
        guard let born else { return nil }
        if let died {
            let years = Calendar.current.dateComponents([.year], from: born, to: died).year ?? 0
            return "\(f.string(from: born)) – \(f.string(from: died)) (aged \(years))"
        }
        let age = Calendar.current.dateComponents([.year], from: born, to: .now).year ?? 0
        var line = "Born \(f.string(from: born)) (age \(age))"
        if let birthPlace, !birthPlace.isEmpty { line += " in \(birthPlace)" }
        return line
    }
}

struct Filmography: Hashable {
    var bio: PersonBio
    var credits: [Credit]

    /// Their best-known titles, most famous first.
    var knownFor: [Credit] {
        Array(credits.sorted { $0.fame > $1.fame }.prefix(15))
    }

    var acting: [Credit] { Self.newestFirst(credits.filter(\.acted)) }
    var directing: [Credit] { Self.newestFirst(credits.filter(\.directed)) }

    private static func newestFirst(_ list: [Credit]) -> [Credit] {
        list.sorted { a, b in
            switch (a.year, b.year) {
            case let (x?, y?) where x != y: return x > y
            case (nil, _?): return false
            case (_?, nil): return true
            default: return a.fame > b.fame
            }
        }
    }
}

// MARK: - Lookups

@MainActor
final class People {
    static let shared = People()

    /// An answer, kept for a day, so a new title gets onto its cast's pages without reopening the app. Only whole
    /// answers are kept: what couldn't be looked up is asked for again.
    private struct Kept<Value> {
        let value: Value
        private let since = Date()
        init(_ value: Value) { self.value = value }
        var isFresh: Bool { Date().timeIntervalSince(since) < 86_400 }
    }
    private var castCache: [String: Kept<[Person]>] = [:]
    private var filmCache: [String: Kept<Filmography>] = [:]

    private func keptFilmography(_ id: String?) -> Filmography? {
        guard let id, let kept = filmCache[id], kept.isFresh else { return nil }
        return kept.value
    }

    /// The cast (top-billed first) and directors of a title. When they can't be looked up, the names the addon
    /// sent, with `answered` false.
    func castAndCrew(for meta: MetaItem) async -> (people: [Person], answered: Bool) {
        let key = "\(meta.type)|\(meta.id)"
        if let kept = castCache[key], kept.isFresh { return (kept.value, true) }

        let imdb = meta.id.split(separator: ":").first.map(String.init) ?? meta.id
        // (Nil when it couldn't be looked up. Other addons' own ids aren't on Wikidata.)
        var found: [Person]? = []
        if imdb.hasPrefix("tt") { found = try? await Wikidata.castAndCrew(imdb: imdb) }
        let list = Self.merge(found: found ?? [], billed: meta.cast, directorNames: meta.directors, isSeries: meta.hasEpisodes)
        if found != nil, !list.isEmpty { castCache[key] = Kept(list) }
        return (list, found != nil)
    }

    /// Everything a person acted in or directed, with their bio. Nil when nobody by that name is found; throws
    /// when it can't be looked up right now.
    func filmography(for person: Person) async throws -> Filmography? {
        if let kept = keptFilmography(person.wikidataId) { return kept }
        let qid: String?
        if let id = person.wikidataId { qid = id } else { qid = try await Wikidata.findPerson(named: person.name) }
        guard let qid else { return nil }
        if let kept = keptFilmography(qid) { return kept }
        let (film, whole) = try await Wikidata.filmography(qid: qid, fallbackName: person.name, fallbackPhoto: person.photo)
        if whole { filmCache[qid] = Kept(film) }
        return film
    }

    /// Orders cast like the credits: the addon's billed names first, then everyone else
    /// with a named character, then the rest by how well known they are. Directors go last.
    private static func merge(found: [Person], billed: [String], directorNames: [String], isSeries: Bool) -> [Person] {
        func norm(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

        let foundCast = found.filter { !$0.isDirector }
        var byName: [String: Person] = [:]
        for p in foundCast where byName[norm(p.name)] == nil { byName[norm(p.name)] = p }

        var cast: [Person] = []
        var used: Set<String> = []
        for name in billed {
            let k = norm(name)
            guard !used.contains(k) else { continue }
            used.insert(k)
            cast.append(byName[k] ?? Person(wikidataId: nil, name: name, photo: nil, role: nil))
        }
        let rest = foundCast.filter { !used.contains(norm($0.name)) }
        let withRole = rest.filter { !($0.role ?? "").isEmpty }
        let withoutRole = rest.filter { ($0.role ?? "").isEmpty }
        cast += withRole + withoutRole
        cast = Array(cast.prefix(30))

        var directors = found.filter(\.isDirector)
        let castNames = Set(cast.map { norm($0.name) })
        if isSeries { directors.removeAll { castNames.contains(norm($0.name)) } }
        let directorKeys = Set(directors.map { norm($0.name) })
        for name in directorNames where !directorKeys.contains(norm(name)) {
            directors.append(Person(wikidataId: nil, name: name, photo: nil, role: "Director", isDirector: true))
        }
        return cast + Array(directors.prefix(isSeries ? 4 : 6))
    }
}

// MARK: - Wikidata

/// Every lookup throws when it can't be answered (no connection, too busy), so that's never taken for "nothing".
enum Wikidata {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.urlCache = URLCache(memoryCapacity: 8_000_000, diskCapacity: 40_000_000)
        return URLSession(configuration: config)
    }()

    struct NoAnswer: Error {}

    /// Wikidata asks every app to identify itself.
    private static let userAgent = "Watcher/1.0 (personal media app; iOS/tvOS)"

    /// Instance-of types that make a title a series in Stremio.
    private static let seriesTypes: Set<String> = [
        "Q5398426", "Q1259759", "Q526877", "Q117467246", "Q581714", "Q63952888", "Q15416",
    ]
    /// Things with IMDb ids that aren't movies or shows: episodes, seasons, games, music videos.
    private static let skipTypes: Set<String> = [
        "Q21191270", "Q3464665", "Q7889", "Q193977", "Q21664088", "Q1261214", "Q482994",
    ]

    // MARK: Cast of a title

    static func castAndCrew(imdb: String) async throws -> [Person] {
        guard let work = try await search("haswbstatement:P345=\(imdb)", limit: 1).first else { return [] }
        let query = """
        SELECT ?p ?pLabel ?rel (SAMPLE(?img) AS ?photo) (GROUP_CONCAT(DISTINCT ?roleText; separator=" / ") AS ?roles) (MAX(?sl) AS ?fame) WHERE {
          VALUES ?work { wd:\(work) }
          { ?work p:P161 ?st . ?st ps:P161 ?p . BIND("cast" AS ?rel)
            OPTIONAL { ?st pq:P4633 ?rn }
            OPTIONAL { ?st pq:P453 ?ch . ?ch rdfs:label ?chl . FILTER(LANG(?chl) = "en") }
            BIND(COALESCE(?rn, ?chl) AS ?roleText) }
          UNION { ?work wdt:P57 ?p . BIND("director" AS ?rel) }
          OPTIONAL { ?p wdt:P18 ?img }
          OPTIONAL { ?p wikibase:sitelinks ?sl }
          SERVICE wikibase:label { bd:serviceParam wikibase:language "en,mul". }
        } GROUP BY ?p ?pLabel ?rel ORDER BY DESC(?fame) LIMIT 150
        """
        let rows = try await sparql(query)
        return rows.compactMap { r in
            guard let qid = r["p"].flatMap(entityId), let name = r["pLabel"], !isBareId(name) else { return nil }
            let director = r["rel"] == "director"
            let role = director ? "Director" : r["roles"].flatMap { $0.isEmpty ? nil : $0 }
            return Person(wikidataId: qid, name: name, photo: r["photo"].flatMap { commonsThumb($0, width: 300) },
                          role: role, isDirector: director)
        }
    }

    // MARK: Finding a person by name

    static func findPerson(named name: String) async throws -> String? {
        let quoted = name.replacingOccurrences(of: "\"", with: "")
        return try await search("\"\(quoted)\" haswbstatement:P31=Q5", limit: 1).first
    }

    // MARK: Filmography

    /// `whole` is false when part of it (the bio, some of the titles) couldn't be looked up.
    static func filmography(qid: String, fallbackName: String,
                            fallbackPhoto: URL?) async throws -> (film: Filmography, whole: Bool) {
        async let actedIn = search("haswbstatement:P161=\(qid)", limit: 500)
        async let directedIn = search("haswbstatement:P57=\(qid)", limit: 500)
        async let about = try? bio(qid: qid)
        let acted = Set(try await actedIn), directed = Set(try await directedIn)
        let found = await about
        var whole = found?.whole ?? false
        var bio = found?.bio ?? PersonBio(name: fallbackName)
        if bio.photo == nil { bio.photo = fallbackPhoto }

        let all = Array(acted.union(directed))
        guard !all.isEmpty else { return (Filmography(bio: bio, credits: []), whole) }

        // Look the titles up in batches, all at once.
        let batches = stride(from: 0, to: all.count, by: 150).map { Array(all[$0..<min($0 + 150, all.count)]) }
        var rows: [[String: String]] = []
        await withTaskGroup(of: [[String: String]]?.self) { group in
            for batch in batches { group.addTask { try? await titleRows(batch) } }
            for await part in group {
                if let part { rows += part } else { whole = false }
            }
        }
        if rows.isEmpty, !whole { throw NoAnswer() }

        struct Work { var imdb: String?; var title: String?; var fame = 0; var year: Int?; var types: Set<String> = [] }
        var works: [String: Work] = [:]
        for r in rows {
            guard let w = r["w"].flatMap(entityId) else { continue }
            var work = works[w] ?? Work()
            if let tt = r["tt"], tt.hasPrefix("tt"), work.imdb == nil { work.imdb = tt }
            if let l = r["l"] ?? r["lm"], work.title == nil || r["l"] != nil { work.title = l }
            if let s = r["sl"].flatMap(Int.init) { work.fame = max(work.fame, s) }
            if let d = r["d"], let y = Int(d.prefix(4)) {
                // Dates come as "2014-10-26T00:00:00Z"; keep the earliest (the premiere).
                work.year = work.year.map { min($0, y) } ?? y
            }
            if let t = r["inst"].flatMap(entityId) { work.types.insert(t) }
            works[w] = work
        }

        var seen: Set<String> = []
        let credits: [Credit] = works.compactMap { qid, work in
            guard let imdb = work.imdb, let title = work.title, !seen.contains(imdb) else { return nil }
            if !work.types.isDisjoint(with: skipTypes) { return nil }
            seen.insert(imdb)
            let isSeries = !work.types.isDisjoint(with: seriesTypes)
            let meta = MetaItem(id: imdb, type: isSeries ? "series" : "movie", name: title,
                                poster: URL(string: "https://images.metahub.space/poster/medium/\(imdb)/img"))
            return Credit(meta: meta, year: work.year, fame: work.fame,
                          acted: acted.contains(qid), directed: directed.contains(qid))
        }
        return (Filmography(bio: bio, credits: credits), whole)
    }

    private static func titleRows(_ ids: [String]) async throws -> [[String: String]] {
        let values = ids.map { "wd:\($0)" }.joined(separator: " ")
        let query = """
        SELECT ?w ?tt ?l ?lm ?sl ?d ?inst WHERE {
          VALUES ?w { \(values) }
          ?w wdt:P345 ?tt .
          OPTIONAL { ?w rdfs:label ?l . FILTER(LANG(?l) = "en") }
          OPTIONAL { ?w rdfs:label ?lm . FILTER(LANG(?lm) = "mul") }
          OPTIONAL { ?w wikibase:sitelinks ?sl }
          OPTIONAL { ?w wdt:P577 ?d }
          OPTIONAL { ?w wdt:P31 ?inst }
        }
        """
        return try await sparql(query)
    }

    /// `whole` is false when Wikipedia couldn't be reached for the biography.
    private static func bio(qid: String) async throws -> (bio: PersonBio?, whole: Bool) {
        let query = """
        SELECT (COALESCE(?le, ?lm) AS ?l) ?desc ?img ?born ?died ?placeLabel ?article WHERE {
          VALUES ?p { wd:\(qid) }
          OPTIONAL { ?p rdfs:label ?le . FILTER(LANG(?le) = "en") }
          OPTIONAL { ?p rdfs:label ?lm . FILTER(LANG(?lm) = "mul") }
          OPTIONAL { ?p schema:description ?desc . FILTER(LANG(?desc) = "en") }
          OPTIONAL { ?p wdt:P18 ?img }
          OPTIONAL { ?p wdt:P569 ?born }
          OPTIONAL { ?p wdt:P570 ?died }
          OPTIONAL { ?p wdt:P19 ?place }
          OPTIONAL { ?article schema:about ?p ; schema:isPartOf <https://en.wikipedia.org/> }
          SERVICE wikibase:label { bd:serviceParam wikibase:language "en,mul". }
        } LIMIT 1
        """
        guard let r = try await sparql(query).first else { return (nil, true) }
        let iso = ISO8601DateFormatter()
        var bio = PersonBio(name: r["l"] ?? "")
        bio.tagline = r["desc"].map(capitalizedFirst)
        bio.photo = r["img"].flatMap { commonsThumb($0, width: 600) }
        bio.born = r["born"].flatMap { iso.date(from: $0) }
        bio.died = r["died"].flatMap { iso.date(from: $0) }
        if let place = r["placeLabel"], !isBareId(place) { bio.birthPlace = place }
        if let article = r["article"], let title = article.components(separatedBy: "/wiki/").last, !title.isEmpty {
            do { bio.biography = try await wikipediaSummary(title: title) } catch { return (bio, false) }
        }
        return (bio, true)
    }

    /// The opening paragraph of an English Wikipedia article.
    /// `title` is already escaped for a URL, as Wikidata gives it.
    private static func wikipediaSummary(title: String) async throws -> String? {
        guard let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(title)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 404 else { throw NoAnswer() }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let extract = obj["extract"] as? String else { return nil }
        let text = extract.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: Plumbing

    /// Item ids ("Q…") whose statements match a search, best matches first. Much faster than a
    /// reverse lookup in SPARQL.
    private static func search(_ text: String, limit: Int) async throws -> [String] {
        var c = URLComponents(string: "https://www.wikidata.org/w/api.php")!
        c.queryItems = [
            .init(name: "action", value: "query"), .init(name: "list", value: "search"),
            .init(name: "srsearch", value: text), .init(name: "srlimit", value: String(limit)),
            .init(name: "srnamespace", value: "0"), .init(name: "srprop", value: ""),
            .init(name: "format", value: "json"),
        ]
        guard let url = c.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = obj["query"] as? [String: Any],
              let results = query["search"] as? [[String: Any]] else { throw NoAnswer() }
        return results.compactMap { $0["title"] as? String }.filter { $0.hasPrefix("Q") }
    }

    /// Runs a SPARQL query and returns each row as variable → value.
    private static func sparql(_ query: String) async throws -> [[String: String]] {
        guard let url = URL(string: "https://query.wikidata.org/sparql") else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/sparql-results+json", forHTTPHeaderField: "Accept")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        req.httpBody = Data("query=\(encoded)".utf8)
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [String: Any],
              let bindings = results["bindings"] as? [[String: Any]] else { throw NoAnswer() }
        return bindings.map { row in
            var out: [String: String] = [:]
            for (k, v) in row {
                if let v = v as? [String: Any], let value = v["value"] as? String { out[k] = value }
            }
            return out
        }
    }

    /// "http://www.wikidata.org/entity/Q42" → "Q42".
    private static func entityId(_ uri: String) -> String? {
        guard let last = uri.split(separator: "/").last, last.hasPrefix("Q") else { return nil }
        return String(last)
    }

    /// Labels fall back to the bare id when nothing is in English.
    private static func isBareId(_ s: String) -> Bool {
        s.hasPrefix("Q") && s.dropFirst().allSatisfy(\.isNumber)
    }

    private static func capitalizedFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    /// A small version of a Wikimedia Commons photo.
    private static func commonsThumb(_ raw: String, width: Int) -> URL? {
        guard var c = URLComponents(string: raw) else { return nil }
        c.scheme = "https"
        c.queryItems = [URLQueryItem(name: "width", value: String(width))]
        return c.url
    }
}
