import Foundation

/// Talks to addons over the HTTP addon protocol, building URLs exactly like stremio-core's
/// AddonHTTPTransport: <base>/<resource>/<type>/<id>[/<extra>].json, every part percent-encoded.
enum AddonClient {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: config)
    }()

    // Same set as stremio-core's URI_COMPONENT_ENCODE_SET (like JS encodeURIComponent).
    private static let componentAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()")
        return set
    }()

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: componentAllowed) ?? s
    }

    static func resourceURL(_ addon: AddonDescriptor, resource: String, type: String, id: String,
                            extra: [(String, String)] = []) -> URL? {
        var path = "/\(encode(resource))/\(encode(type))/\(encode(id))"
        if !extra.isEmpty {
            path += "/" + extra.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        }
        path += ".json"
        return AddonDescriptor.resourceURL(transport: addon.transportUrl, encodedPath: path)
    }

    /// The addon answered with an error page.
    struct Refusal: Error { let status: Int }

    static func fetch<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Refusal(status: http.statusCode)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Catalogs

    static func catalog(_ addon: AddonDescriptor, _ catalog: ManifestCatalog,
                        extra: [(String, String)] = []) async throws -> [MetaItem] {
        // Each title once: some addons list one more than once.
        MetaItem.unique(try await entries(addon, catalog, extra: extra).metas)
    }

    /// A catalog's entries after the first `skip`, repeats included, for a list that grows as it's scrolled
    /// (`PagedList`). Nil past its end. A page that didn't arrive throws.
    static func page(_ addon: AddonDescriptor, _ catalog: ManifestCatalog, genre: String?, skip: Int) async throws -> CatalogResponse? {
        var extra: [(String, String)] = []
        if let genre { extra.append(("genre", genre)) }
        if skip > 0 {
            guard catalog.supportsSkip else { return nil }
            extra.append(("skip", String(skip)))
        }
        do { return try await entries(addon, catalog, extra: extra) }
        // Some addons say "not found" for the page after the last one.
        catch let refusal as Refusal where skip > 0 && refusal.status == 404 { return nil }
    }

    /// Everything the addon sent, repeats included.
    private static func entries(_ addon: AddonDescriptor, _ catalog: ManifestCatalog,
                                extra: [(String, String)]) async throws -> CatalogResponse {
        guard let url = resourceURL(addon, resource: "catalog", type: catalog.type, id: catalog.id, extra: extra) else {
            throw URLError(.badURL)
        }
        return try await fetch(CatalogResponse.self, from: url)
    }

    // MARK: Meta

    static let cinemetaBase = "https://v3-cinemeta.strem.io"

    /// Asks each addon that serves meta for this id, in addon order. The first answer wins, and later
    /// addons (then Cinemeta, for IMDb ids) only fill in what it left out: the summary, episode
    /// summaries, artwork, rating and cast. TMDB (`facts`) has the official name, kept in `OfficialNames`, and the
    /// story when it's missing or was shortened.
    static func meta(addons: [AddonDescriptor], type: String, id: String, facts: Bool = true) async -> MetaItem? {
        guard facts, let imdb = OfficialNames.key(type: type, id: id) else { return await details(addons: addons, type: type, id: id) }
        async let asked = try? TMDB.facts(imdb: imdb, type: type)
        guard let found = await details(addons: addons, type: type, id: id) else { return nil }
        guard let facts = await asked else { return found }
        await OfficialNames.shared.remember(facts, for: imdb)
        guard found.needsSummary, let story = facts.story else { return found }
        var other = found
        other.description = story
        return found.filling(from: other)
    }

    private static func details(addons: [AddonDescriptor], type: String, id: String) async -> MetaItem? {
        var result: MetaItem?
        var askedCinemeta = false
        var extraLookups = 0
        for addon in addons where addon.supports(resource: "meta", type: type, id: id) {
            // Don't hold the page up asking every addon for one missing episode summary.
            if result != nil { extraLookups += 1; if extraLookups > 2 { break } }
            guard let url = resourceURL(addon, resource: "meta", type: type, id: id) else { continue }
            guard let meta = try? await fetch(MetaResponse.self, from: url).meta else { continue }
            if addon.transportUrl.hasPrefix(cinemetaBase) { askedCinemeta = true }
            result = result.map { $0.filling(from: meta) } ?? meta
            if result?.needsDetails == false { return result }
        }
        // Cinemeta has a summary for nearly every IMDb title, even if it isn't installed.
        if !askedCinemeta, result?.needsDetails ?? true, id.hasPrefix("tt"), type == "movie" || type == "series",
           let url = URL(string: "\(cinemetaBase)/meta/\(encode(type))/\(encode(id)).json"),
           let meta = try? await fetch(MetaResponse.self, from: url).meta {
            result = result.map { $0.filling(from: meta) } ?? meta
        }
        return result
    }

    // MARK: Streams

    struct StreamGroup: Identifiable {
        let addon: AddonDescriptor
        var streams: [StreamItem]
        var failed: Bool
        var id: String { addon.transportUrl }
    }

    static func streams(_ addon: AddonDescriptor, type: String, videoId: String) async throws -> [StreamItem] {
        guard let url = resourceURL(addon, resource: "stream", type: type, id: videoId) else { return [] }
        return try await fetch(StreamsResponse.self, from: url).streams
    }

    // MARK: Subtitles

    static func subtitles(addons: [AddonDescriptor], type: String, videoId: String,
                          filename: String?, videoSize: Int64?) async -> [AddonSubtitle] {
        var extra: [(String, String)] = []
        if let videoSize { extra.append(("videoSize", String(videoSize))) }
        if let filename { extra.append(("filename", filename)) }
        let targets = addons.filter { $0.supports(resource: "subtitles", type: type, id: videoId) }
        return await withTaskGroup(of: (Int, [AddonSubtitle]).self) { group in
            for (i, addon) in targets.enumerated() {
                group.addTask {
                    guard let url = resourceURL(addon, resource: "subtitles", type: type, id: videoId, extra: extra),
                          let res = try? await fetch(SubtitlesResponse.self, from: url) else { return (i, []) }
                    return (i, res.subtitles)
                }
            }
            var results: [(Int, [AddonSubtitle])] = []
            for await r in group { results.append(r) }
            return results.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }

    // MARK: Search

    struct SearchSection: Identifiable {
        let addon: AddonDescriptor
        let catalog: ManifestCatalog
        let items: [MetaItem]
        var id: String { addon.transportUrl + "|" + catalog.type + "|" + catalog.id }
    }

    static func search(_ query: String, addons: [AddonDescriptor]) async -> [SearchSection] {
        var targets: [(Int, AddonDescriptor, ManifestCatalog)] = []
        for addon in addons {
            for cat in addon.manifest.catalogs where cat.isSearchable {
                targets.append((targets.count, addon, cat))
            }
        }
        return await withTaskGroup(of: (Int, SearchSection?).self) { group in
            for (i, addon, cat) in targets {
                group.addTask {
                    guard let items = try? await catalog(addon, cat, extra: [("search", query)]), !items.isEmpty else {
                        return (i, nil)
                    }
                    return (i, SearchSection(addon: addon, catalog: cat, items: items))
                }
            }
            var results: [(Int, SearchSection?)] = []
            for await r in group { results.append(r) }
            return results.sorted { $0.0 < $1.0 }.compactMap(\.1)
        }
    }

    /// Every addon's answers as one list, each title once: what Search shows on every device.
    static func searchTitles(_ query: String, addons: [AddonDescriptor]) async -> [MetaItem] {
        // (Two addons can list one title under different ids.)
        MetaItem.unique(await search(query, addons: addons).flatMap(\.items))
    }
}

extension ManifestCatalog {
    /// The row title: "Popular – Movie", or just "Trending Movies" when the name already says what's in it.
    func title(addonName: String) -> String {
        let base = (name?.isEmpty == false ? name! : addonName)
        return Self.rowTitle(name: base, type: type, typeName: Format.typeName(type))
    }

    /// Name for the Discover catalog picker.
    func pickerName(addonName: String) -> String {
        name?.isEmpty == false ? name! : addonName
    }
}
