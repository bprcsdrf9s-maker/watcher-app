import SwiftUI

// MARK: - Search

struct TVSearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var sections: [AddonClient.SearchSection] = []
    /// The trimmed query `sections` answer. Rows show only while it matches what's typed now.
    @State private var resultsFor = ""

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var typing: Bool { trimmed.count >= 2 }
    /// Typing something new hides the old rows at once (nothing from the old search can be picked)
    /// and shows loading until the new answer arrives.
    private var upToDate: Bool { resultsFor == trimmed }
    private var shown: [AddonClient.SearchSection] { typing && upToDate ? sections : [] }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TVSize.rowSpacing) {
                if !typing { TVSearchCategories() }
                ForEach(shown) { section in
                    TVPosterRow(title: section.catalog.title(addonName: section.addon.manifest.name),
                                items: section.items)
                }
            }
            .padding(.bottom, 60)
        }
        .searchable(text: $query, prompt: "Movies, series, channels")
        .overlay {
            if typing && !upToDate {
                ProgressView()
            } else if typing && shown.isEmpty {
                EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "magnifyingglass",
                               title: Connectivity.shared.offline ? "You're offline" : "No results for “\(trimmed)”",
                               message: Connectivity.shared.offline
                                   ? "Search needs a connection."
                                   : "Check the spelling, or try the title's original name.")
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: trimmed) {
            let q = trimmed
            // Clearing the box drops the old results.
            guard q.count >= 2 else { sections = []; resultsFor = ""; return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let found = await AddonClient.search(q, addons: model.addons)
            // An answer for a query that has since changed is dropped, never shown.
            guard !Task.isCancelled, q == trimmed else { return }
            sections = found
            resultsFor = q
        }
    }
}

/// Search before anything is typed: Movies, TV Shows, and a tile for each genre.
private struct TVSearchCategories: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Only kinds an addon can actually list, so no tile opens a blank page.
        let movies = model.canDiscover("movie"), shows = model.canDiscover("series")
        VStack(alignment: .leading, spacing: 30) {
            if movies || shows {
                HStack(spacing: TVSize.itemSpacing) {
                    if movies {
                        NavigationLink(value: TVRoute.discover(type: "movie")) {
                            CategoryTile(title: "Movies", symbol: "film.fill", tint: .indigo, height: 180)
                        }
                    }
                    if shows {
                        NavigationLink(value: TVRoute.discover(type: "series")) {
                            CategoryTile(title: "TV Shows", symbol: "tv.fill", tint: .orange, height: 180)
                        }
                    }
                }
                .focusSection()
            }
            Text("Genres").font(.watcher(.title3, .semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: TVSize.itemSpacing), count: 5),
                      spacing: TVSize.itemSpacing) {
                ForEach(BrowseGenre.allCases) { genre in
                    NavigationLink(value: TVRoute.genre(genre)) {
                        CategoryTile(title: genre.title, symbol: genre.symbol, tint: genre.tint, height: 150)
                    }
                }
            }
            .focusSection()
        }
        .buttonStyle(.card)
        .padding(.vertical, 20)
    }
}

/// One genre: its popular titles, with Movies and TV Shows to switch between.
struct TVGenreView: View {
    @Environment(AppModel.self) private var model
    @State private var titles: GenreListModel
    @State private var type: String

    init(genre: BrowseGenre) {
        _titles = State(initialValue: GenreListModel(genre))
        _type = State(initialValue: genre.types[0])
    }

    var body: some View {
        let list = titles.list(type)
        let hidden = NotInterested.ids(profile: model.activeProfileId)
        let items = list.items.filter { !hidden.contains($0.id) }
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 30) {
                    Text(titles.genre.title).font(.watcher(.title2)).lineLimit(1)
                    Spacer()
                    if titles.genre.types.count > 1 {
                        Picker("Show", selection: $type) {
                            Text("Movies").tag("movie")
                            Text("TV Shows").tag("series")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 560)
                    }
                }
                .focusSection()

                TVPosterGrid(items: items, onLastAppear: { Task { await titles.loadMore(type) } })
                if list.loading || (items.isEmpty && !list.ended) {
                    ProgressView().frame(maxWidth: .infinity).padding(30)
                } else if items.isEmpty {
                    EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "film.stack",
                                   title: Connectivity.shared.offline ? "You're offline" : "Couldn't load \(titles.genre.title)",
                                   message: "Check your connection and try again.",
                                   actionTitle: "Try Again") { Task { await titles.start(type) } }
                }
            }
            .padding(.bottom, 60)
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: type) { await titles.start(type) }
    }
}

// MARK: - Discover

/// Browse any addon catalog with Type, Catalog and Genre menus over a poster grid.
struct TVDiscoverView: View {
    @Environment(AppModel.self) private var model

    /// Opened from Explore's Movies or TV Shows tile: starts on that type.
    init(initialType: String? = nil) {
        _type = State(initialValue: initialType)
    }

    @State private var type: String?
    @State private var catalogKey: String?
    @State private var genre: String?
    @State private var items: [MetaItem] = []
    @State private var loading = false
    @State private var reachedEnd = false
    /// Where in the catalog the next page starts, and the titles already shown.
    @State private var pager = CatalogPager()
    /// Bumped on every reload so pages from an older filter choice are dropped.
    @State private var generation = 0
    /// The filters the grid was last loaded for. Coming back to the page (closing a player, Back from a
    /// title) keeps what's on screen; only a new filter, or a page that never finished loading, starts over.
    @State private var loadedKey: String?

    private struct Source {
        let addon: AddonDescriptor
        let catalog: ManifestCatalog
        var key: String { addon.transportUrl + "|" + catalog.type + "|" + catalog.id }
    }

    private let allGenres = "All Genres"

    private var sources: [Source] {
        model.addons.flatMap { addon in
            addon.manifest.catalogs
                .filter(\.isDiscoverable)
                .map { Source(addon: addon, catalog: $0) }
        }
    }

    private var types: [String] {
        var seen: [String] = []
        for s in sources where !seen.contains(s.catalog.type) { seen.append(s.catalog.type) }
        let order = ["movie", "series"]
        return seen.sorted { a, b in
            let ia = order.firstIndex(of: a) ?? Int.max, ib = order.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : false
        }
    }

    private var currentType: String? { type ?? types.first }
    private var catalogsForType: [Source] { sources.filter { $0.catalog.type == currentType } }

    private var currentSource: Source? {
        let list = catalogsForType
        return list.first { $0.key == catalogKey } ?? list.first
    }

    private func label(_ s: Source) -> String {
        let name = s.catalog.pickerName(addonName: s.addon.manifest.name)
        let dupes = catalogsForType.filter { $0.catalog.pickerName(addonName: $0.addon.manifest.name) == name }.count
        return dupes > 1 ? "\(name) (\(s.addon.manifest.name))" : name
    }

    private var genreRequired: Bool { currentSource?.catalog.requiredExtras.contains("genre") ?? false }

    private var currentGenre: String? {
        if let genre { return genre }
        return genreRequired ? currentSource?.catalog.genres.first : nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if sources.isEmpty {
                    if model.addons.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 200)
                    } else {
                        EmptyStateView(symbol: "square.grid.3x3", title: "Nothing to discover",
                                       message: "None of your addons have browsable catalogs. Add Cinemeta from Watcher on your phone (Profile → Advanced → Add-ons).")
                    }
                } else {
                    filters
                    TVPosterGrid(items: items, onLastAppear: { Task { await loadMore() } })
                    if loading && items.isEmpty {
                        ShimmerGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 40), count: 6), count: 12)
                            .padding(.horizontal, 80)
                    } else if loading {
                        ProgressView().frame(maxWidth: .infinity).padding(30)
                    } else if items.isEmpty && reachedEnd {
                        EmptyStateView(symbol: "film.stack", title: "Nothing here",
                                       message: "This catalog didn't return anything.")
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: "\(currentSource?.key ?? "")|\(currentGenre ?? "")") {
            let key = "\(currentSource?.key ?? "")|\(currentGenre ?? "")"
            guard key != loadedKey || items.isEmpty else { return }
            loadedKey = key
            await reload()
        }
    }

    private var filters: some View {
        HStack(spacing: 30) {
            Menu {
                ForEach(types, id: \.self) { t in
                    Button(Format.typeName(t)) {
                        if t != currentType { type = t; catalogKey = nil; genre = nil }
                    }
                }
            } label: {
                TVMenuLabel(title: currentType.map(Format.typeName) ?? "Type")
            }

            Menu {
                ForEach(catalogsForType, id: \.key) { s in
                    Button(label(s)) {
                        if s.key != currentSource?.key { catalogKey = s.key; genre = nil }
                    }
                }
            } label: {
                TVMenuLabel(title: currentSource.map(label) ?? "Catalog")
            }

            let genres = currentSource?.catalog.genres ?? []
            if !genres.isEmpty {
                Menu {
                    if !genreRequired {
                        Button(allGenres) { genre = nil }
                    }
                    ForEach(genres, id: \.self) { g in
                        Button(g) { genre = g }
                    }
                } label: {
                    TVMenuLabel(title: currentGenre ?? allGenres)
                }
            }
            Spacer()
        }
        .focusSection()
    }

    private func reload() async {
        generation += 1
        items = []
        pager = CatalogPager()
        reachedEnd = false
        loading = false
        await loadMore()
    }

    private func loadMore() async {
        guard !loading, !reachedEnd, let source = currentSource else { return }
        loading = true
        let gen = generation
        // A page for an older filter choice doesn't clear the spinner of the one loading now.
        defer { if gen == generation { loading = false } }
        let page = await AddonClient.nextPage(source.addon, source.catalog, genre: currentGenre, after: pager)
        guard gen == generation else { return }
        // Left the page mid-load: not "the end" of the catalog. It loads again when the page comes back.
        if Task.isCancelled { if items.isEmpty { loadedKey = nil }; return }
        pager = page.pager
        if page.ended { reachedEnd = true }
        items.append(contentsOf: page.titles)
    }
}

/// A grid of posters that asks for more when its last poster appears.
struct TVPosterGrid: View {
    let items: [MetaItem]
    var sports = false
    var onLastAppear: (() -> Void)? = nil

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: TVSize.itemSpacing), count: 3)
        LazyVGrid(columns: sports ? columns : tvPosterColumns(for: items), spacing: 60) {
            ForEach(items) { meta in
                VStack(alignment: .leading, spacing: 24) {
                    TVPosterLink(meta: meta, sports: sports)
                    if !sports { TVPosterName(meta: meta) }
                }
                .onAppear {
                    if meta == items.last { onLastAppear?() }
                }
            }
        }
        .padding(.vertical, 20)
        .focusSection()
    }
}

// MARK: - Library

struct TVLibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = "all"
    @State private var sort = "Last Watched"
    @State private var libraryLoaded: Date?

    private let sorts = ["Last Watched", "Recently Added", "A–Z"]

    var body: some View {
        // Worked out once per redraw from the cached My List.
        let types = model.savedTypes
        let activeFilter = MyListRules.activeFilter(filter, types: types)
        let items = MyListRules.items(model.savedLibrary, filter: activeFilter, sort: sort)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 30) {
                    Menu {
                        Button("All Types") { filter = "all" }
                        ForEach(types, id: \.self) { t in
                            Button(Format.typeName(t)) { filter = t }
                        }
                    } label: {
                        TVMenuLabel(title: activeFilter == "all" ? "All Types" : Format.typeName(activeFilter))
                    }
                    Menu {
                        ForEach(sorts, id: \.self) { s in
                            Button(s) { sort = s }
                        }
                    } label: {
                        TVMenuLabel(title: sort)
                    }
                    Spacer()
                }
                .focusSection()

                let metas = items.map(\.asMeta)
                LazyVGrid(columns: tvPosterColumns(for: metas), spacing: 60) {
                    ForEach(items) { entry in
                        let meta = entry.asMeta
                        VStack(alignment: .leading, spacing: 24) {
                            TVPosterLink(meta: meta, progress: entry.progress > 0 ? entry.progress : nil)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        model.toggleLibrary(LibrarySeed(meta))
                                    } label: {
                                        Label("Remove from My List", systemImage: "trash")
                                    }
                                }
                            TVPosterName(meta: meta)
                        }
                    }
                }
                .padding(.vertical, 20)
                .focusSection()

                if model.savedLibrary.isEmpty && !model.isRefreshing {
                    // Only a truly empty list says this.
                    EmptyStateView(symbol: "square.stack", title: "Nothing saved yet",
                                   message: "Choose My List on any movie or series to save it here.")
                } else if items.isEmpty && !model.savedLibrary.isEmpty {
                    VStack(spacing: 24) {
                        EmptyStateView(symbol: "line.3.horizontal.decrease.circle",
                                       title: "Nothing in \(Format.typeName(activeFilter))",
                                       message: "Your other saved titles are under All Types.")
                        Button("Clear Filter") { filter = "all" }
                    }
                    .frame(maxWidth: .infinity)
                    .focusSection()
                }
            }
            .padding(.bottom, 60)
        }
        .onChange(of: types) {
            // The last title of the chosen type was removed: go back to All Types.
            if filter != "all" && !model.savedTypes.contains(filter) { filter = "all" }
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task {
            // Coming back to the tab (or Back from a title) reuses a load from the last minute instead of
            // downloading the whole library again.
            if let libraryLoaded, Date().timeIntervalSince(libraryLoaded) < 60 { return }
            await model.refreshLibrary()
            if !Task.isCancelled { libraryLoaded = Date() }
        }
    }
}

// MARK: - Catalog "See All"

struct TVCatalogGridView: View {
    let addonUrl: String
    let type: String
    let catalogId: String
    let title: String

    @Environment(AppModel.self) private var model
    @State private var items: [MetaItem] = []
    @State private var loadingMore = false
    @State private var reachedEnd = false
    /// Where in the catalog the next page starts, and the titles already shown.
    @State private var pager = CatalogPager()
    @State private var loadedKey: String?
    @State private var genre: String?
    /// Bumped on every reload so pages from an earlier genre choice are dropped.
    @State private var generation = 0

    private let allGenres = "All Genres"

    private var source: (AddonDescriptor, ManifestCatalog)? {
        guard let addon = model.addons.first(where: { $0.transportUrl == addonUrl }),
              let cat = addon.manifest.catalogs.first(where: { $0.type == type && $0.id == catalogId }) else { return nil }
        return (addon, cat)
    }

    private var genres: [String] { source?.1.genres ?? [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 30) {
                    Text(title).font(.watcher(.title2)).lineLimit(1)
                    if !genres.isEmpty {
                        Menu {
                            Button(allGenres) { genre = nil }
                            ForEach(genres, id: \.self) { g in
                                Button(g) { genre = g }
                            }
                        } label: {
                            TVMenuLabel(title: genre ?? allGenres)
                        }
                    }
                    Spacer()
                }
                .focusSection()

                TVPosterGrid(items: items, sports: source?.1.isSports == true,
                             onLastAppear: { Task { await loadMore() } })
                if loadingMore { ProgressView().frame(maxWidth: .infinity).padding(30) }
            }
            .padding(.bottom, 60)
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: genre) {
            // Coming back to the page keeps what's on screen; only a new genre (or a page that never
            // finished loading) starts over.
            let key = genre ?? ""
            guard key != loadedKey || items.isEmpty else { return }
            loadedKey = key
            generation += 1
            items = []
            pager = CatalogPager()
            reachedEnd = false
            loadingMore = false
            await loadMore()
        }
    }

    private func loadMore() async {
        guard !loadingMore, !reachedEnd, case let (addon, cat)? = source else { return }
        loadingMore = true
        let gen = generation
        // A page for an earlier genre choice doesn't clear the spinner of the one loading now.
        defer { if gen == generation { loadingMore = false } }
        let page = await AddonClient.nextPage(addon, cat, genre: genre, after: pager)
        guard gen == generation else { return }
        // Left the page mid-load: not "the end" of the catalog.
        if Task.isCancelled { if items.isEmpty { loadedKey = nil }; return }
        pager = page.pager
        if page.ended { reachedEnd = true }
        items.append(contentsOf: page.titles)
    }
}

/// Live Sports: every sports list from your addons ("Live Now" first), refreshed every minute while open.
struct TVLiveSportsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var sports = HomeModel()
    @State private var focused: MetaItem?
    @State private var lastRefresh = Date()

    /// Listings refresh only while someone can see them: not under a playing video or in the background.
    private var refreshing: Bool { phase == .active && !PlaybackActivity.shared.playing }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TVSize.rowSpacing) {
                Text("Live Sports").font(.watcher(.title2))
                ForEach(sports.rows) { row in
                    TVPosterRow(
                        title: row.catalog.pickerName(addonName: row.addon.manifest.name),
                        items: row.items,
                        seeAll: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type, id: row.catalog.id,
                                         title: row.catalog.pickerName(addonName: row.addon.manifest.name)),
                        sports: true, onFocus: { focused = $0 }
                    )
                }
                if sports.loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                } else if sports.rows.isEmpty {
                    if sports.failures > 0 {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load live sports",
                                       message: "Some of your sports add-ons didn't answer, so there may be games that aren't shown.")
                    } else {
                        EmptyStateView(symbol: "sportscourt", title: "No live sports",
                                       message: model.sportsCatalogs.isEmpty
                                           ? "None of your addons list sports. Add a sports addon from Watcher on your phone (Profile → Advanced → Add-ons)."
                                           : "Nothing is listed right now. Check back closer to game time.")
                    }
                    if !model.sportsCatalogs.isEmpty {
                        // Something to focus, so the page never looks stuck.
                        Button("Check Again") {
                            Task { await sports.load(model.sportsCatalogs, force: true) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .background { TVBackdrop(meta: focused) }
        .task(id: "\(model.addons.map(\.transportUrl))|\(refreshing)") {
            await sports.load(model.sportsCatalogs)
            guard refreshing else { return }
            // Every minute, and at once after a game that ran longer.
            while !Task.isCancelled {
                let wait = lastRefresh.addingTimeInterval(60).timeIntervalSinceNow
                if wait > 0 { do { try await Task.sleep(for: .seconds(wait)) } catch { return } }
                lastRefresh = Date()
                await sports.load(model.sportsCatalogs, force: true)
            }
        }
    }
}
