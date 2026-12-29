import SwiftUI

// MARK: - Search

struct TVSearchView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    /// Every addon's answers in one grid, each title once, as on iPhone and iPad.
    @State private var found: [MetaItem] = []
    /// The trimmed query `found` answers. Results show only while it matches what's typed now.
    @State private var resultsFor = ""
    /// Popular titles to browse before typing. Kept here, so they're still there when the box is cleared.
    @State private var popular = RecommendationsModel()
    /// The genre being browsed, from the drop-down. Typing searches everything, whatever it's set to.
    @State private var genre: BrowseGenre?

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var typing: Bool { trimmed.count >= 2 }
    /// Typing something new hides the old results at once (nothing from the old search can be picked)
    /// and shows loading until the new answer arrives.
    private var upToDate: Bool { resultsFor == trimmed }
    private var results: [MetaItem] { upToDate ? found : [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !typing {
                    TVSearchBrowse(genre: $genre, popular: popular)
                } else if !upToDate {
                    ShimmerGrid(columns: tvPosterColumns(for: []), count: 6).padding(.vertical, 20)
                } else {
                    TVPosterGrid(items: results)
                }
            }
            .padding(.bottom, 60)
        }
        .tvKeepsHighlightOnScreen()
        .searchable(text: $query, prompt: "Movies and shows")
        .overlay {
            if typing && upToDate && results.isEmpty {
                EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "magnifyingglass",
                               title: Connectivity.shared.offline ? "You're offline" : "No results for “\(trimmed)”",
                               message: Connectivity.shared.offline
                                   ? "Search needs a connection."
                                   : "Check the spelling, or try the title's original name.")
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: "\(model.activeProfileId ?? "")|\(Connectivity.shared.offline)") {
            await untilAnswered { await popular.loadCharts(profile: model.activeProfileId) }
        }
        .task(id: trimmed) {
            // The summary of a title from before this query would cover the new results.
            if resultsFor != trimmed { TVFocus.shared.meta = nil }
            // SwiftUI skips a change that lands in the same frame as the one before (dictation, fast typing)
            // and never restarts this for it. So it looks at the box again before it stops.
            while !Task.isCancelled {
                let q = trimmed
                // Clearing the box drops the old results, so the suggestions come back.
                if q.count < 2 { found = []; resultsFor = "" }
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                guard q == trimmed else { continue }
                guard q.count >= 2 else { return }
                let titles = await AddonClient.searchTitles(q, addons: model.addons)
                // An answer for a query that has since changed is dropped, never shown.
                guard !Task.isCancelled else { return }
                guard q == trimmed else { continue }
                found = titles
                resultsFor = q
                return
            }
        }
    }
}

/// Search before anything is typed: the Genre drop-down over that genre's popular titles, or today's.
private struct TVSearchBrowse: View {
    @Binding var genre: BrowseGenre?
    let popular: RecommendationsModel
    @Environment(AppModel.self) private var model

    private var suggestions: [MetaItem] {
        var seen = NotInterested.ids(profile: model.activeProfileId)
        return popular.charts.flatMap(\.items).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Menu {
                Picker("Genre", selection: $genre) {
                    Text("All Genres").tag(BrowseGenre?.none)
                    ForEach(BrowseGenre.allCases) { Label($0.title, systemImage: $0.symbol).tag(BrowseGenre?.some($0)) }
                }
                .pickerStyle(.inline)
            } label: {
                TVMenuLabel(title: genre?.title ?? "All Genres")
            }
            .accessibilityLabel("Genre")
            .accessibilityValue(genre?.title ?? "All Genres")
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()

            if let genre {
                TVGenreTitles(genre: genre).id(genre)
            } else if !suggestions.isEmpty {
                Text("Popular Today").font(.watcher(.title3, .semibold))
                TVPosterGrid(items: suggestions)
            }
        }
    }
}

/// The picked genre's popular titles, with Movies and TV Shows to switch between.
private struct TVGenreTitles: View {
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
        VStack(alignment: .leading, spacing: 20) {
            if titles.genre.types.count > 1 {
                Picker("Show", selection: $type) {
                    Text("Movies").tag("movie")
                    Text("TV Shows").tag("series")
                }
                .pickerStyle(.segmented)
                .frame(width: 560)
                .focusSection()
            }
            TVPosterGrid(items: items, onLastAppear: { Task { await list.loadMore() } })
            if list.failed {
                ListProblem(list: list, title: "Couldn't load \(titles.genre.title)")
            } else if list.loading || (items.isEmpty && !list.ended) {
                ProgressView().frame(maxWidth: .infinity).padding(30)
            } else if items.isEmpty {
                EmptyStateView(symbol: "film.stack", title: "Nothing here", message: "There are no titles in this list.")
                    .frame(maxWidth: .infinity)
            }
        }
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
    @State private var list = PagedList()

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
        return genreRequired ? currentSource?.catalog.openingGenre() : nil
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
                    TVPosterGrid(items: list.items, onLastAppear: { Task { await list.loadMore() } })
                    if list.loading && list.items.isEmpty {
                        ShimmerGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 40), count: 6), count: 12)
                            .padding(.horizontal, 80)
                    } else if list.loading {
                        ProgressView().frame(maxWidth: .infinity).padding(30)
                    } else if list.failed {
                        ListProblem(list: list)
                    } else if list.items.isEmpty && list.ended {
                        EmptyStateView(symbol: "film.stack", title: "Nothing here",
                                       message: currentSource?.catalog.emptyNote(for: currentGenre) ?? "")
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: "\(currentSource?.key ?? "")|\(currentGenre ?? "")") {
            guard let source = currentSource else { return }
            let genre = currentGenre
            await list.show("\(source.key)|\(genre ?? "")") {
                try await AddonClient.page(source.addon, source.catalog, genre: genre, skip: $0)
            }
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
    @State private var list = PagedList()
    @State private var genre: String?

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

                TVPosterGrid(items: list.items, sports: source?.1.isSports == true,
                             onLastAppear: { Task { await list.loadMore() } })
                if list.loading {
                    ProgressView().frame(maxWidth: .infinity).padding(30)
                } else if list.failed {
                    ListProblem(list: list)
                }
            }
            .padding(.bottom, 60)
        }
        .background(Theme.background.ignoresSafeArea())
        .tvFocusSummary()
        .task(id: genre) {
            guard case let (addon, catalog)? = source else { return }
            let genre = genre
            await list.show(genre ?? "") { try await AddonClient.page(addon, catalog, genre: genre, skip: $0) }
        }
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
