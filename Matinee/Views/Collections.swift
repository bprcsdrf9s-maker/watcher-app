import SwiftUI

struct ResumeCard: View {
    let entry: LibraryEntry
    let width: CGFloat
    var body: some View {
        let meta = entry.asMeta
        VStack(alignment: .leading, spacing: 6) {
            Color.clear.frame(width: width, height: width * 9 / 16)
                .overlay { RemoteImage(url: meta.backdrop ?? entry.poster, placeholderText: entry.name, fallback: entry.poster) }
                .overlay { Color.black.opacity(0.15) }
                .overlay { Image(systemName: "play.circle.fill").font(.largeTitle).shadow(radius: 6) }
                .overlay(alignment: .bottom) { ProgressLine(value: entry.progress).padding(10) }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(entry.name).font(.subheadline.bold()).lineLimit(1)
            HStack {
                if let ep = entry.episodeLabel { Text(ep) }
                if entry.duration > entry.timeOffset && entry.timeOffset > 1 {
                    Text("\(max(1, Int(ceil((entry.duration - entry.timeOffset) / 60000)))) min left")
                } else { Text("Up next") }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct CollectionGrid: View {
    let title: String
    let items: [MetaItem]
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing

    var body: some View {
        ScrollView {
            LazyVGrid(columns: posterColumns(for: items, sizing: sizing), spacing: 12) {
                ForEach(items) { item in
                    NavigationLink(value: Route.poster(item)) {
                        PosterCard(meta: item)
                    }.buttonStyle(.plain).titlePreviewMenu(item, model: model)
                }
            }.padding(.horizontal, sizing.hPad)
        }
        .background(Theme.background)
        .overlay {
            if items.isEmpty { ContentUnavailableView("No titles yet", systemImage: "film") }
        }
        .navigationTitle(title)
    }
}

struct GenreGrid: View {
    let title: String
    let genre: String
    @State private var items: [MetaItem]?
    var body: some View {
        Group {
            if let items { CollectionGrid(title: title, items: items) }
            else { ProgressView() }
        }
        .task(id: genre) {
            async let movies = Cinemeta.catalog(type: "movie", id: genre.isEmpty ? "year" : "top", genre: genre.isEmpty ? nil : genre)
            async let shows = Cinemeta.catalog(type: "series", id: genre.isEmpty ? "year" : "top", genre: genre.isEmpty ? nil : genre)
            let titles = await (movies, shows)
            var seen = Set<String>()
            items = (titles.0 + titles.1).filter { seen.insert($0.id).inserted }
        }
    }
}

struct WatchHistory: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        CollectionGrid(title: "Watch History", items: model.library
            .filter { $0.isWatched || $0.timeOffset > 1 }
            .sorted { $0.sortDate > $1.sortDate }.map(\.asMeta))
    }
}

struct FavoriteGrid: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        CollectionGrid(title: "Favorites", items: model.favorites)
    }
}
