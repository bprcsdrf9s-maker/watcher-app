import SwiftUI

struct ResumeCard: View {
    let entry: LibraryEntry
    let width: CGFloat
    /// Outlined in white: the one Resume on Home would start.
    var highlighted = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Color.clear.frame(width: width, height: width * 9 / 16)
                .overlay { WatcherStill(entry: entry) }
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if entry.timeOffset > 1 && entry.progress > 0 {
                        ProgressLine(value: entry.progress).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
                .clipShape(shape)
                .overlay { if highlighted { shape.strokeBorder(.white, lineWidth: 2) } }
            Text(entry.name).font(.subheadline.bold()).lineLimit(1)
            Text([entry.episodeLabel, entry.watcherTimeLabel].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                        TitledPoster(meta: item)
                    }.buttonStyle(.plain).titlePreviewMenu(item, model: model)
                }
            }.padding(.horizontal, sizing.hPad)
        }
        .background(Theme.background)
        .overlay {
            if items.isEmpty {
                EmptyStateView(symbol: "film", title: "No titles yet", message: "Nothing's in this list right now.")
            }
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


/// Live Sports: every sports list from your addons ("Live Now" first), refreshed every minute while open.
/// Tapping an event starts it right away (unless Opening a Movie is set to Show Details First).
struct LiveSportsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @Environment(\.scenePhase) private var phase
    @State private var sports = HomeModel()
    @State private var lastRefresh = Date()

    /// Listings refresh only while someone can see them: not under a playing video or in the background.
    private var refreshing: Bool { phase == .active && !PlaybackActivity.shared.playing }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(sports.rows) { row in
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: row.catalog.pickerName(addonName: row.addon.manifest.name),
                                  destination: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type,
                                                        id: row.catalog.id, title: row.catalog.pickerName(addonName: row.addon.manifest.name)))
                            .padding(.horizontal, sizing.hPad)
                        WatcherSportsRow(items: row.items)
                    }
                }
                if sports.loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else if sports.rows.isEmpty {
                    if sports.failures > 0 {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load live sports",
                                       message: "Some of your sports add-ons didn't answer, so there may be games that aren't shown.")
                            .padding(.top, 40)
                        Button("Try Again") { Task { await sports.load(model.sportsCatalogs, force: true) } }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity)
                    } else {
                        EmptyStateView(symbol: "sportscourt", title: "No live sports",
                                       message: model.sportsCatalogs.isEmpty
                                           ? "None of your addons list sports. Add a sports addon in Profile → Advanced → Add-ons."
                                           : "Nothing is listed right now. Check back closer to game time.")
                            .padding(.top, 40)
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .background(Theme.background)
        .navigationTitle("Live Sports")
        .refreshable { await sports.load(model.sportsCatalogs, force: true) }
        .task(id: "\(model.addons.map(\.transportUrl))|\(refreshing)") {
            await sports.load(model.sportsCatalogs)
            guard refreshing else { return }
            // Live listings change through the day: every minute, and at once after a game that ran longer.
            while !Task.isCancelled {
                let wait = lastRefresh.addingTimeInterval(60).timeIntervalSinceNow
                if wait > 0 { do { try await Task.sleep(for: .seconds(wait)) } catch { return } }
                lastRefresh = Date()
                await sports.load(model.sportsCatalogs, force: true)
            }
        }
    }
}

/// The "Live Now" list for Home, refreshed every two minutes while Home is showing.
struct LiveSportsRow: View {
    /// Hands Home the first game's artwork, for Explore's Sports tile.
    var onArt: (URL?) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @Environment(\.watcherTabVisible) private var tabVisible
    @Environment(\.scenePhase) private var phase
    @State private var live = HomeModel()

    /// Home is showing, in the foreground, with no video playing over it.
    private var visible: Bool { tabVisible && phase == .active && !PlaybackActivity.shared.playing }

    var body: some View {
        // The first sports list that has games, however far down: an empty or offline list falls through
        // to the next. Explore's Live Sports tile stays as the way in when none have games.
        let catalogs = model.sportsCatalogs
        Group {
            if let row = live.rows.first, !row.items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    RowHeader(title: "Live Sports", destination: .liveSports).padding(.horizontal, sizing.hPad)
                    WatcherSportsRow(items: Array(row.items.prefix(20)))
                }
            } else if live.answered && live.failures > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    RowHeader(title: "Live Sports", destination: .liveSports).padding(.horizontal, sizing.hPad)
                    HStack(spacing: 12) {
                        Text("Couldn't reach your sports add-ons.").font(.subheadline).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await live.loadFirstWithItems(catalogs) } }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(.horizontal, sizing.hPad)
                }
            }
        }
        .onChange(of: live.rows.first?.items.first?.id, initial: true) { _, _ in
            let first = live.rows.first?.items.first
            onArt(first?.background ?? first?.poster)
        }
        .task(id: catalogs.map { $0.addon.transportUrl + $0.catalog.id }.joined() + "\(visible)") {
            guard visible, !catalogs.isEmpty else { return }
            await live.loadFirstWithItems(catalogs)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                await live.loadFirstWithItems(catalogs)
            }
        }
    }
}

struct WatcherSportsRow: View {
    let items: [MetaItem]
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 12) {
                ForEach(items) { item in
                    NavigationLink(value: Route.poster(item)) {
                        let width = sizing.landscapeWidth
                        VStack(alignment: .leading, spacing: 6) {
                            WatcherEventArt(meta: item, width: width, textBelow: true)
                            Text(item.name).font(.subheadline.bold()).lineLimit(1)
                            if let status = WatcherEventArt.status(item) {
                                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(width: width, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(item, model: model)
                }
            }.padding(.horizontal, sizing.hPad)
        }
    }
}
