import SwiftUI

/// The Search tab before anything is typed: Movies, TV Shows, and a tile for each genre.
struct SearchCategories: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing

    var body: some View {
        // Only kinds an addon can actually list, so no tile opens a blank page.
        let movies = model.canDiscover("movie"), shows = model.canDiscover("series")
        VStack(alignment: .leading, spacing: 12) {
            if movies || shows {
                HStack(spacing: 12) {
                    if movies {
                        NavigationLink(value: Route.discover(type: "movie")) {
                            CategoryTile(title: "Movies", symbol: "film.fill", tint: .indigo, height: 92)
                        }
                    }
                    if shows {
                        NavigationLink(value: Route.discover(type: "series")) {
                            CategoryTile(title: "TV Shows", symbol: "tv.fill", tint: .orange, height: 92)
                        }
                    }
                }
            }
            RowHeader(title: "Genres").padding(.top, 6)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: sizing.regular ? 4 : 2), spacing: 12) {
                ForEach(BrowseGenre.allCases) { genre in
                    NavigationLink(value: Route.genre(genre)) {
                        CategoryTile(title: genre.title, symbol: genre.symbol, tint: genre.tint, height: 68)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// One genre: its popular titles, with Movies and TV Shows to switch between.
struct GenreView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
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
            VStack(spacing: 14) {
                if titles.genre.types.count > 1 {
                    Picker("Show", selection: $type) {
                        Text("Movies").tag("movie")
                        Text("TV Shows").tag("series")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 420)
                }
                LazyVGrid(columns: posterColumns(for: items, sizing: sizing), spacing: 10) {
                    ForEach(items) { meta in
                        NavigationLink(value: Route.poster(meta)) { TitledPoster(meta: meta) }
                            .buttonStyle(.plain)
                            .titlePreviewMenu(meta, model: model)
                            .onAppear {
                                if meta.id == items.last?.id { Task { await titles.loadMore(type) } }
                            }
                    }
                }
                if items.isEmpty && !list.ended {
                    ShimmerGrid(columns: posterColumns(for: [], sizing: sizing))
                } else if list.loading {
                    ProgressView().padding(30)
                } else if items.isEmpty {
                    EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "film.stack",
                                   title: Connectivity.shared.offline ? "You're offline" : "Couldn't load \(titles.genre.title)",
                                   message: "Check your connection and try again.",
                                   actionTitle: "Try Again") { Task { await titles.start(type) } }
                        .padding(.top, 40)
                }
            }
            .padding(.horizontal, sizing.hPad)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .scrollsToTopOnReselect()
        .background(Theme.background)
        .navigationTitle(titles.genre.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: type) { await titles.start(type) }
    }
}
