import SwiftUI

/// The Genre drop-down on the Search tab. Nil is All Genres.
struct GenreMenu: View {
    @Binding var genre: BrowseGenre?
    @Environment(\.sizing) private var sizing

    var body: some View {
        Menu {
            Picker("Genre", selection: $genre) {
                Text("All Genres").tag(BrowseGenre?.none)
                ForEach(BrowseGenre.allCases) { Label($0.title, systemImage: $0.symbol).tag(BrowseGenre?.some($0)) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 8) {
                Text("Genre").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(genre?.title ?? "All Genres").fontWeight(.semibold).foregroundStyle(.primary).lineLimit(1)
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: sizing.regular ? 340 : .infinity)
        .accessibilityLabel("Genre")
        .accessibilityValue(genre?.title ?? "All Genres")
    }
}

/// The picked genre's popular titles, in the Search tab's grid, with Movies and TV Shows to switch between.
/// Give it `.id(genre)`, so another genre starts afresh.
struct GenreTitles: View {
    let columns: [GridItem]
    @Environment(AppModel.self) private var model
    @State private var titles: GenreListModel
    @State private var type: String

    init(genre: BrowseGenre, columns: [GridItem]) {
        self.columns = columns
        _titles = State(initialValue: GenreListModel(genre))
        _type = State(initialValue: genre.types[0])
    }

    var body: some View {
        let list = titles.list(type)
        let hidden = NotInterested.ids(profile: model.activeProfileId)
        let items = list.items.filter { !hidden.contains($0.id) }
        VStack(alignment: .leading, spacing: 16) {
            if titles.genre.types.count > 1 {
                Picker("Show", selection: $type) {
                    Text("Movies").tag("movie")
                    Text("TV Shows").tag("series")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
            }
            LazyVGrid(columns: columns, spacing: 12) {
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
                ShimmerGrid(columns: columns, count: 6)
            } else if list.loading {
                ProgressView().frame(maxWidth: .infinity).padding(30)
            } else if items.isEmpty {
                EmptyStateView(symbol: Connectivity.shared.offline ? "wifi.slash" : "film.stack",
                               title: Connectivity.shared.offline ? "You're offline" : "Couldn't load \(titles.genre.title)",
                               message: "Check your connection and try again.",
                               actionTitle: "Try Again") { Task { await titles.start(type) } }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 30)
            }
        }
        .task(id: type) { await titles.start(type) }
    }
}
