import SwiftUI

/// Home, kept short: a featured title up top, then Continue Watching, Explore, My List, Picked for You, Live
/// Sports, the Top 10s, a trending list of movies and one of shows, and one "Because You Watched". Explore's
/// Movies, TV Shows and Sports tiles lead to every other list. Show Every Row on Home (Profile → Advanced) brings the rest back.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var home = HomeModel()
    @State private var recs = RecommendationsModel()
    @State private var featuredID: String?
    @State private var leadingResume: String?
    @AppStorage(Pref.homeAllRows) private var allRows = false
    /// Artwork for Explore's Sports tile: the first game Live Sports shows.
    @State private var sportsArt: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The featured title's trailer, playing muted behind the banner.
    @State private var heroTrailer = TrailerState()
    @State private var onScreen = false
    @Environment(\.watcherTabVisible) private var tabVisible
    @Environment(\.scenePhase) private var phase

    private var picks: [MetaItem] {
        // Titles this profile marked Not Interested never come back here, including through the catalog
        // fallback. Reading `dismissals` redraws the banner when one is dismissed.
        _ = recs.dismissals
        var seen = NotInterested.ids(profile: model.activeProfileId)
        let pool = recs.heroCandidates + home.rows.prefix(2).flatMap { $0.items.prefix(6) }
        return Array(pool.filter {
            ($0.backdrop != nil || $0.poster != nil) && !$0.isLive && seen.insert($0.id).inserted
        }.prefix(6))
    }

    /// My List and Continue Watching shows whose episode lists Home looks up, plus the title-details
    /// generation, so a provider or profile change looks them up again. (Typed apart to keep the body quick
    /// to compile.)
    private var episodeLookupKey: [String] {
        let saved: [String] = model.savedLibrary.prefix(30).map(\.id)
        let watching: [String] = model.continueWatching.prefix(20).map(\.id)
        return saved + watching + [TitleDetails.shared.generation.uuidString]
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                featured
                if !model.continueWatching.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: "Continue Watching").padding(.horizontal, sizing.hPad)
                        continueRow
                    }
                }

                WatcherExplore(pool: recs.charts.flatMap(\.items) + recs.leadingRows.flatMap(\.items)
                                   + home.rows.flatMap(\.items),
                               sportsArt: sportsArt)

                if !model.savedLibrary.isEmpty {
                    section("My List", items: model.savedLibrary.prefix(30).map(\.asMeta))
                }

                ForEach(recs.leadingRows) { row in
                    section(row.title, items: row.items, recommended: true)
                }

                if !model.sportsCatalogs.isEmpty {
                    LiveSportsRow { sportsArt = $0 }
                }

                ForEach(recs.charts) { row in
                    section(row.title, items: row.items, recommended: true)
                }

                ForEach(home.shownRows(all: allRows)) { row in
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: row.title,
                                  destination: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type,
                                                        id: row.catalog.id, title: row.title))
                            .padding(.horizontal, sizing.hPad)
                        PosterRow(items: row.items)
                    }
                }

                ForEach(recs.trailingRows(trendingToo: allRows || (home.rows.isEmpty && !home.loading))) { row in
                    section(row.title, items: row.items, recommended: true)
                }

                if home.loading || recs.loading {
                    WatcherPlaceholders(width: sizing.posterWidth).padding(.leading, sizing.hPad)
                } else if home.rows.isEmpty && model.continueWatching.isEmpty && recs.leadingRows.isEmpty && recs.trailingRows(trendingToo: true).isEmpty && recs.charts.isEmpty && model.savedLibrary.isEmpty && model.sportsCatalogs.isEmpty {
                    if Connectivity.shared.offline {
                        NavigationLink(value: Route.downloads) {
                            EmptyStateView(symbol: "wifi.slash", title: "You're offline",
                                           message: "Watcher will load as soon as you're connected. Your downloads play without internet.")
                        }
                        .buttonStyle(.plain)
                    } else if let error = model.errorMessage {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load", message: error,
                                       actionTitle: "Try Again") { Task { await reload() } }
                    } else if home.failures > 0 || recs.unanswered {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load",
                                       message: "Check your connection and try again.",
                                       actionTitle: "Try Again") { Task { await reload() } }
                    } else if !model.addons.isEmpty {
                        EmptyStateView(symbol: "square.stack.3d.up.slash", title: "No catalogs",
                                       message: "Add a catalog in Profile → Advanced → Add-ons to see more titles.")
                    } else {
                        EmptyStateView(symbol: "film", title: "Welcome to Watcher",
                                       message: "Explore movies and shows above or add a catalog in Profile → Advanced → Add-ons.")
                    }
                }
            }
            .padding(.bottom, 24 + Theme.lastRowRoom)
        }
        .refreshable { await reload() }
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .task(id: episodeLookupKey) {
            // Shows in My List and Continue Watching get their episode lists, for New Episode ribbons. After
            // Home's own rows have had a head start.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let shows = (model.savedLibrary.prefix(30) + model.continueWatching.prefix(20)).map(\.asMeta)
            await TitleDetails.shared.prefetchEpisodes(shows, addons: model.addons)
        }
        .scrollsToTopOnReselect()
        .background(Theme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task(id: chartsKey) {
            await untilAnswered { await recs.loadCharts(profile: model.activeProfileId) }
        }
        .task(id: boardsKey) {
            await untilAnswered { await home.load(model.boardCatalogs) }
        }
        .task(id: suggestionsKey) {
            await untilAnswered {
                await recs.load(library: model.library, profileId: model.activeProfileId, allRows: allRows)
            }
        }
    }

    // What each part of Home was loaded for. Coming back online is part of it, so whatever couldn't be loaded
    // is asked for again at once.
    private var chartsKey: String { "\(model.activeProfileId ?? "")|\(Connectivity.shared.offline)" }
    private var boardsKey: [String] { model.addons.map(\.transportUrl) + ["\(Connectivity.shared.offline)"] }
    private var suggestionsKey: String { "\(chartsKey)|\(model.library.count)|\(allRows)" }

    private func reload() async {
        await model.refresh()
        async let a = home.load(model.boardCatalogs, force: true)
        async let b = recs.load(library: model.library, profileId: model.activeProfileId, allRows: allRows, force: true)
        async let c = recs.loadCharts(profile: model.activeProfileId)
        _ = await (a, b, c)
    }

    /// The banner's trailer plays while Home is on screen with nothing over it.
    private func heroTrailerKey(_ meta: MetaItem?) -> String? {
        guard let meta, onScreen, tabVisible, phase == .active, !PlaybackActivity.shared.playing else { return nil }
        return meta.id
    }

    private var featured: some View {
        let items = picks
        let index = items.firstIndex(where: { $0.id == featuredID }) ?? 0
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                WatcherMark(size: 19, glow: false)
                Text("Watcher").font(.watcher(size: 23, .semibold)).tracking(-0.5)
                Spacer()
                ProfileButton(size: 44)
            }
            .font(.title2.bold()).foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 6)
            .padding(.horizontal, sizing.hPad).padding(.top, 4)

            if !items.isEmpty {
                HeroBanner(meta: items[index])
                if items.count > 1 {
                    HStack(spacing: 0) {
                        ForEach(items.indices, id: \.self) { i in
                            Button {
                                featuredID = items[i].id
                            } label: {
                                Capsule().fill(i == index ? Color.white : Color.white.opacity(0.35))
                                    .frame(width: i == index ? 17 : 5, height: 5)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Feature \(i + 1) of \(items.count), \(items[i].name)")
                            .accessibilityAddTraits(i == index ? .isSelected : [])
                        }
                    }
                }
            } else if home.loading || recs.loading {
                Shimmer()
                    .frame(height: 225)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(sizing.hPad)
                    .accessibilityLabel("Loading featured titles")
            }
        }
        .background {
            if !items.isEmpty {
                WatcherBackdrop(meta: items[index], drifts: true, trailer: AnyView(TrailerLayer(state: heroTrailer)))
                    .ignoresSafeArea(edges: .top)
                    .id(items[index].id).transition(.opacity)
            }
        }
        .task(id: heroTrailerKey(items.isEmpty ? nil : items[index])) {
            guard !items.isEmpty, heroTrailerKey(items[index]) != nil else { heroTrailer.reset(); return }
            await heroTrailer.start(for: TitleDetails.shared.enriched(items[index]), after: 3.5)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 28).onEnded { swipe in
            let delta = swipe.translation
            guard items.count > 1, abs(delta.width) > abs(delta.height) * 1.5 else { return }
            let next = (index + (delta.width < 0 ? 1 : -1) + items.count) % items.count
            featuredID = items[next].id
        })
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: featuredID)
    }

    private func section(_ title: String, items: [MetaItem], recommended: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            RowHeader(title: title).padding(.horizontal, sizing.hPad)
            PosterRow(items: items, ranked: title.hasPrefix("Top 10"), onNotInterested: recommended
                      ? { recs.notInterested($0, profileId: model.activeProfileId) } : nil)
        }
    }

    private var continueRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(model.continueWatching) { entry in
                    NavigationLink(value: Route.meta(entry.asMeta, autoplayVideoId: entry.watcherVideoID)) {
                        // The latest one is outlined: it's what Resume up top would start.
                        ResumeCard(entry: entry, width: sizing.landscapeWidth,
                                   highlighted: entry.id == model.continueWatching.first?.id)
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(entry.asMeta, model: model) {
                        NavigationLink(value: Route.restart(entry.asMeta, videoId: entry.watcherVideoID)) {
                            Label("Start Over", systemImage: "arrow.counterclockwise")
                        }
                        Button("Mark as Watched") { model.markFinished(entry) }
                        Button(role: .destructive) {
                            model.dismissFromContinueWatching(entry)
                        } label: {
                            Label("Remove from Continue Watching", systemImage: "eye.slash")
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, sizing.hPad)
        }
        .scrollPosition(id: $leadingResume, anchor: .leading)
        .scrollClipDisabled()
    }
}

extension View {
    func watcherGlass() -> some View {
        self.font(.title3.weight(.semibold)).foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .background(.thinMaterial, in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1) }
    }
}

struct HeroBanner: View {
    let meta: MetaItem
    @Environment(AppModel.self) private var model
    /// Read here so the Play/Resume label follows the setting.
    @AppStorage(Pref.resumeAutomatically) private var resumeOn = true
    @Environment(\.sizing) private var sizing
    @Environment(\.verticalSizeClass) private var vertical

    var body: some View {
        let item = TitleDetails.shared.enriched(meta)
        let wide = sizing.regular || vertical == .compact
        let parts = [item.year, item.genres.first, item.runtime].compactMap { $0 }.filter { !$0.isEmpty }
        let rating = ContentRatings.shared.rating(for: item)
        VStack(alignment: wide ? .leading : .center, spacing: 10) {
            Spacer(minLength: wide ? 70 : 150)
            WatcherTitle(meta: item, size: wide ? 44 : 34, logoHeight: wide ? 94 : 68, centered: !wide)
                .frame(maxWidth: wide ? 410 : 290, alignment: wide ? .leading : .center)
            if !parts.isEmpty || rating != nil {
                HStack(spacing: 8) {
                    if let rating { RatingBadge(rating: rating) }
                    Text(parts.joined(separator: "  •  "))
                        .font(.subheadline.weight(.medium)).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.88))
                }
            }
            buttons.frame(maxWidth: 354)
        }
        .frame(maxWidth: .infinity, minHeight: vertical == .compact ? 198 : (sizing.regular ? 400 : 330),
               alignment: wide ? .bottomLeading : .bottom)
        .padding(.horizontal, sizing.hPad + 6)
        .padding(.bottom, 4)
        // A series also needs its episode list, to know which episode Play starts.
        .task(id: "\(meta.id)|\(TitleDetails.shared.generation)") {
            await TitleDetails.shared.ensure(meta, addons: model.addons, episodes: true)
        }
        .task(id: meta.id) { await ContentRatings.shared.load(meta) }
    }

    private var buttons: some View {
        let entry = model.entry(for: meta.id)
        let saved = entry?.isInLibrary == true
        // The same rules the details page uses after the tap (shared with Apple TV): Resume only when
        // playback starts partway, Choose Episode when several episodes match, View Details for a game
        // that hasn't started or isn't confirmed.
        let main = TitleDetails.shared.mainAction(for: meta, entry: entry) {
            resumeOn && model.startPosition(for: $0) > 0
        }
        return HStack(spacing: 12) {
            NavigationLink(value: Route.meta(meta, autoplayVideoId: main.action.autoplays ? main.requested : nil)) {
                Label(main.action.title, systemImage: main.action.symbol)
                    .font(.headline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(.black).background(.white, in: Capsule())
            }
            .simultaneousGesture(TapGesture().onEnded { main.action.autoplays ? Haptics.play() : Haptics.tap() })
            .accessibilityHint(meta.name)
            Button { model.toggleLibrary(LibrarySeed(meta)) } label: {
                Image(systemName: saved ? "checkmark" : "plus").watcherGlass()
            }
            .accessibilityLabel(saved ? "Remove from My List" : "Add to My List")
            .sensoryFeedback(.selection, trigger: saved)
            .id(meta.id)
            NavigationLink(value: Route.meta(meta)) {
                Image(systemName: "info.circle").watcherGlass()
            }.accessibilityLabel("More information about \(meta.name)")
        }.buttonStyle(.plain)
    }
}

/// Explore: Movies, TV Shows and Sports, each over artwork from that kind of title.
private struct WatcherExplore: View {
    /// Titles already loaded on Home, to borrow artwork from.
    let pool: [MetaItem]
    let sportsArt: URL?
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing

    var body: some View {
        let movies = model.canDiscover("movie"), shows = model.canDiscover("series")
        let sports = !model.sportsCatalogs.isEmpty
        if movies || shows || sports {
            VStack(alignment: .leading, spacing: 10) {
                RowHeader(title: "Explore").padding(.horizontal, sizing.hPad)
                HStack(spacing: 12) {
                    // Only kinds an addon can actually list, so no tile opens a blank page.
                    if movies {
                        NavigationLink(value: Route.discover(type: "movie")) {
                            tile("Movies", art: art(for: "movie"), symbol: "film.fill", tint: .indigo)
                        }
                    }
                    if shows {
                        NavigationLink(value: Route.discover(type: "series")) {
                            tile("TV Shows", art: art(for: "series"), symbol: "tv.fill", tint: .orange)
                        }
                    }
                    if sports {
                        NavigationLink(value: Route.liveSports) {
                            tile("Sports", art: sportsArt, symbol: "sportscourt.fill", tint: .teal)
                        }
                    }
                }
                .frame(maxWidth: sizing.regular ? 640 : .infinity, alignment: .leading)
                .padding(.horizontal, sizing.hPad)
                .buttonStyle(.plain)
            }
        }
    }

    /// The first loaded title of that type with wide artwork.
    private func art(for type: String) -> URL? {
        pool.first { $0.type == type && $0.background != nil }?.background
    }

    private func tile(_ name: String, art: URL?, symbol: String, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Color.clear
            .aspectRatio(1.14, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background {
                LinearGradient(colors: [tint.opacity(0.8), Theme.card], startPoint: .topTrailing, endPoint: .bottomLeading)
                if art == nil {
                    Image(systemName: symbol).font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white.opacity(0.5)).offset(y: -10).accessibilityHidden(true)
                }
            }
            .overlay { if let art { RemoteImage(url: art) } }
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
            }
            .overlay(alignment: .bottom) {
                Text(name).font(.headline).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.7).padding(.bottom, 10).padding(.horizontal, 6)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.1)) }
            .accessibilityElement(children: .combine)
    }
}

/// Short info line for a title preview.
enum HeroArt {
    static func metaLine(_ meta: MetaItem) -> String {
        var parts: [String] = []
        if let r = meta.releaseInfo, !r.isEmpty { parts.append(r) }
        parts.append(Format.typeName(meta.type))
        if !meta.genres.isEmpty { parts.append(meta.genres.prefix(2).joined(separator: " · ")) }
        if let rating = meta.imdbRating, !rating.isEmpty { parts.append("★ \(rating)") }
        return parts.joined(separator: "  •  ")
    }
}
