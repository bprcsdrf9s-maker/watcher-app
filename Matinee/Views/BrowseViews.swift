import SwiftUI
import UniformTypeIdentifiers

// MARK: - Search

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var query = ""
    @State private var sections: [AddonClient.SearchSection] = []
    @State private var searching = false
    @State private var searchedFor = ""
    /// Popular titles to browse before typing.
    @State private var popular = RecommendationsModel()
    @FocusState private var focused: Bool

    private var typing: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 }

    /// Every addon's answers in one grid, each title once.
    private var results: [MetaItem] {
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
                let items = typing ? results : suggestions
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                         count: sizing.bigGridColumns), spacing: 12) {
                    ForEach(items) { item in
                        NavigationLink(value: Route.poster(item)) {
                            PosterCard(meta: item)
                        }
                        .buttonStyle(.plain)
                        .titlePreviewMenu(item, model: model)
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollsToTopOnReselect()
        .overlay {
            if typing && searching && sections.isEmpty {
                ProgressView()
            } else if typing && !searching && sections.isEmpty && searchedFor == query {
                ContentUnavailableView.search(text: query)
            }
        }
        .background(Theme.background)
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.large)
        .task(id: model.activeProfileId) { await popular.loadCharts(profile: model.activeProfileId) }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            // Clearing the box mid-search must also clear the spinner the cancelled search left on.
            guard q.count >= 2 else { sections = []; searching = false; return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            searching = true
            let results = await AddonClient.search(q, addons: model.addons)
            guard !Task.isCancelled else { return }
            sections = results
            searchedFor = query
            searching = false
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

    private var types: [String] {
        var seen: [String] = []
        for e in model.savedLibrary where !seen.contains(e.type) { seen.append(e.type) }
        return seen
    }

    private var items: [LibraryEntry] {
        let list = model.savedLibrary.filter { filter == "all" || $0.type == filter }
        switch sort {
        case "A–Z": return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case "Recently added": return list.sorted { ($0.mtime ?? .distantPast) > ($1.mtime ?? .distantPast) }
        default: return list.sorted { $0.sortDate > $1.sortDate }
        }
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                     count: sizing.bigGridColumns), spacing: 12) {
                ForEach(items) { entry in
                    NavigationLink(value: Route.poster(entry.asMeta)) {
                        PosterCard(meta: entry.asMeta, progress: entry.progress > 0 ? entry.progress : nil)
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(entry.asMeta, model: model, showsLibraryToggle: false) {
                        Button(role: .destructive) {
                            model.toggleLibrary(LibrarySeed(entry.asMeta))
                        } label: {
                            Label("Remove from My List", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .refreshable { await model.refreshLibrary() }
        .scrollsToTopOnReselect()
        .overlay {
            if items.isEmpty && !model.isRefreshing {
                EmptyStateView(symbol: "plus", title: "Nothing saved yet",
                               message: "Tap + on any movie or series to save it here.")
            }
        }
        .background(Theme.background)
        .navigationTitle("My List")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Type", selection: $filter) {
                        Text("All types").tag("all")
                        ForEach(types, id: \.self) { Text(Format.typeName($0)).tag($0) }
                    }
                    Picker("Sort", selection: $sort) {
                        ForEach(sorts, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    Image(systemName: filter == "all" ? "line.3.horizontal.decrease.circle"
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
    @State private var genre: String?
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
                        } else { PosterCard(meta: meta) }
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(meta, model: model)
                    .onAppear {
                        if meta == items.last { Task { await loadMore() } }
                    }
                }
            }
            .padding(.horizontal, sizing.hPad)

            if loadingMore { ProgressView().padding(30) }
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
            items = []
            reachedEnd = false
            loadingMore = false
            await loadMore()
        }
    }

    private func loadMore() async {
        guard !loadingMore, !reachedEnd, case let (addon, cat)? = source else { return }
        loadingMore = true
        defer { loadingMore = false }
        var extra: [(String, String)] = []
        if let genre { extra.append(("genre", genre)) }
        if !items.isEmpty {
            guard cat.supportsSkip else { reachedEnd = true; return }
            extra.append(("skip", String(items.count)))
        }
        let requested = genre
        let page = (try? await AddonClient.catalog(addon, cat, extra: extra)) ?? []
        guard requested == genre else { return }
        let known = Set(items.map(\.id))
        let fresh = page.filter { !known.contains($0.id) }
        if fresh.isEmpty { reachedEnd = true }
        items.append(contentsOf: fresh)
    }
}
