import SwiftUI
import UniformTypeIdentifiers

// MARK: - Search

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var query = ""
    @State private var sections: [AddonClient.SearchSection] = []
    /// The trimmed query `sections` answer. Results show only while it matches what's typed now.
    @State private var resultsFor = ""
    /// Popular titles to browse before typing.
    @State private var popular = RecommendationsModel()
    /// The genre being browsed, from the drop-down. Typing searches everything, whatever it's set to.
    @State private var genre: BrowseGenre?
    @FocusState private var focused: Bool

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var typing: Bool { trimmed.count >= 2 }
    /// The results on hand belong to the query in the box. Typing something else hides them at once
    /// (nothing from the old search can be tapped) and shows loading until the new answer arrives.
    private var upToDate: Bool { resultsFor == trimmed }

    /// Every addon's answers in one grid, each title once, for the current query only.
    private var results: [MetaItem] {
        guard upToDate else { return [] }
        var seen = Set<String>()
        return sections.flatMap(\.items).filter { seen.insert($0.id).inserted }
    }

    private var suggestions: [MetaItem] {
        var seen = NotInterested.ids(profile: model.activeProfileId)
        return popular.charts.flatMap(\.items).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                field
                let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: sizing.bigGridColumns)
                if !typing { GenreMenu(genre: $genre) }
                if !typing, let genre {
                    GenreTitles(genre: genre, columns: columns).id(genre)
                } else {
                    let items = typing ? results : suggestions
                    if !typing && !items.isEmpty { RowHeader(title: "Popular Today").padding(.top, 6) }
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(items) { item in
                            NavigationLink(value: Route.poster(item)) {
                                TitledPoster(meta: item)
                            }
                            .buttonStyle(.plain)
                            .titlePreviewMenu(item, model: model)
                        }
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)
            .padding(.bottom, 16 + Theme.lastRowRoom)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollsToTopOnReselect()
        .overlay(alignment: .top) {
            if typing && !upToDate {
                ShimmerGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: sizing.bigGridColumns), count: 6)
                    .padding(.horizontal, sizing.hPad)
                    .padding(.top, 150)
                    .allowsHitTesting(false)
            } else if typing && results.isEmpty {
                EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "magnifyingglass",
                               title: Connectivity.shared.offline ? "You're offline" : "No results for “\(trimmed)”",
                               message: Connectivity.shared.offline
                                   ? "Search needs a connection. Your downloads are in Profile."
                                   : "Check the spelling, or try the title's original name.")
                    .padding(.top, 120)
            }
        }
        .background(Theme.background)
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.large)
        .task(id: model.activeProfileId) { await popular.loadCharts(profile: model.activeProfileId) }
        .task(id: trimmed) {
            let q = trimmed
            // Clearing the box drops the old results, so the suggestions come back.
            guard q.count >= 2 else { sections = []; resultsFor = ""; return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let found = await AddonClient.search(q, addons: model.addons)
            // An answer for a query that has since changed is dropped, never shown.
            guard !Task.isCancelled, q == trimmed else { return }
            sections = found
            resultsFor = q
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Movies and shows", text: $query)
                .focused($focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Library

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var filter = "all"
    @State private var sort = "Last watched"
    @State private var importing = false

    private let sorts = ["Last watched", "Recently added", "A–Z"]

    var body: some View {
        // Worked out once per redraw from the cached My List.
        let types = model.savedTypes
        let activeFilter = MyListRules.activeFilter(filter, types: types)
        let items = MyListRules.items(model.savedLibrary, filter: activeFilter, sort: sort)
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                     count: sizing.bigGridColumns), spacing: 12) {
                ForEach(items) { entry in
                    let meta = entry.asMeta
                    NavigationLink(value: Route.poster(meta)) {
                        TitledPoster(meta: meta, progress: entry.progress > 0 ? entry.progress : nil)
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(meta, model: model, showsLibraryToggle: false) {
                        Button(role: .destructive) {
                            model.toggleLibrary(LibrarySeed(meta))
                        } label: {
                            Label("Remove from My List", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)
            .padding(.top, 4)
            .padding(.bottom, 16 + Theme.lastRowRoom)
        }
        .refreshable { await model.refreshLibrary() }
        .scrollsToTopOnReselect()
        .overlay {
            if model.savedLibrary.isEmpty && !model.isRefreshing {
                // Only a truly empty list says this.
                EmptyStateView(symbol: "plus", title: "Nothing saved yet",
                               message: "Tap + on any movie or series to save it here.")
            } else if items.isEmpty && !model.savedLibrary.isEmpty {
                EmptyStateView(symbol: "line.3.horizontal.decrease.circle",
                               title: "Nothing in \(Format.typeName(activeFilter))",
                               message: "Your other saved titles are under All Types.",
                               actionTitle: "Clear Filter") { filter = "all" }
            }
        }
        .onChange(of: types) {
            // The last title of the chosen type was removed: go back to All Types.
            if filter != "all" && !model.savedTypes.contains(filter) { filter = "all" }
        }
        .background(Theme.background)
        .navigationTitle("My List")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Type", selection: Binding(get: { activeFilter }, set: { filter = $0 })) {
                        Text("All types").tag("all")
                        ForEach(types, id: \.self) { Text(Format.typeName($0)).tag($0) }
                    }
                    Picker("Sort", selection: $sort) {
                        ForEach(sorts, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    Image(systemName: activeFilter == "all" ? "line.3.horizontal.decrease.circle"
                                                      : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("Filter and sort")
                Button {
                    importing = true
                } label: {
                    Image(systemName: "folder")
                }
                .accessibilityLabel("Play a file")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .audiovisualContent, .data]) { result in
            if case let .success(url) = result {
                PlayerPresenter.shared.playLocalFile(url)
            }
        }
    }

}

// MARK: - Catalog "See All"

struct CatalogGridView: View {
    let addonUrl: String
    let type: String
    let catalogId: String
    let title: String

    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var items: [MetaItem] = []
    @State private var loadingMore = false
    @State private var reachedEnd = false
    /// Where in the catalog the next page starts, and the titles already shown.
    @State private var pager = CatalogPager()
    @State private var loadedKey: String?
    @State private var genre: String?
    /// Bumped on every reload so pages from an earlier genre choice are dropped.
    @State private var generation = 0
    @State private var showGenres = false

    private let allGenres = "All genres"

    private var source: (AddonDescriptor, ManifestCatalog)? {
        guard let addon = model.addons.first(where: { $0.transportUrl == addonUrl }),
              let cat = addon.manifest.catalogs.first(where: { $0.type == type && $0.id == catalogId }) else { return nil }
        return (addon, cat)
    }

    private var genres: [String] { source?.1.genres ?? [] }

    var body: some View {
        ScrollView {
            if !genres.isEmpty {
                HStack {
                    FilterPill(title: genre ?? allGenres) { showGenres = true }
                        .frame(maxWidth: 220)
                    Spacer()
                }
                .padding(.horizontal, sizing.hPad)
                .padding(.bottom, 6)
            }

            let sports = source?.1.isSports == true
            let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: sizing.regular ? 2 : 1)
            LazyVGrid(columns: sports ? columns : posterColumns(for: items, sizing: sizing), spacing: 10) {
                ForEach(items) { meta in
                    NavigationLink(value: Route.poster(meta)) {
                        if sports {
                            Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
                                .overlay {
                                    GeometryReader { geo in
                                        WatcherEventArt(meta: meta, width: geo.size.width)
                                    }
                                }
                        } else { TitledPoster(meta: meta) }
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(meta, model: model)
                    .onAppear {
                        if meta == items.last { Task { await loadMore() } }
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)

            if loadingMore && items.isEmpty {
                ShimmerGrid(columns: source?.1.isSports == true
                            ? Array(repeating: GridItem(.flexible(), spacing: 12), count: sizing.regular ? 2 : 1)
                            : posterColumns(for: [], sizing: sizing),
                            count: 9, aspect: source?.1.isSports == true ? 16.0 / 9.0 : 2.0 / 3.0)
                    .padding(.horizontal, sizing.hPad)
            } else if loadingMore { ProgressView().padding(30) }
        }
        .background(Theme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showGenres) {
            OptionSheet(title: "Genre", options: [allGenres] + genres, selected: genre ?? allGenres) { picked in
                genre = picked == allGenres ? nil : picked
            }
        }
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
