import SwiftUI

/// Home, laid out like the streaming apps: a featured title up top, then Continue Watching,
/// recommendations, My List, Trending, "Because You Watched", and a row per addon catalog.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing
    @State private var home = HomeModel()
    @State private var recs = RecommendationsModel()
    @State private var featuredID: String?
    @State private var leadingResume: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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

                WatcherExplore(charts: recs.charts.flatMap(\.items))

                ForEach(recs.leadingRows) { row in
                    section(row.title, items: row.items, recommended: true)
                }

                if !model.sportsCatalogs.isEmpty {
                    LiveSportsRow()
                }

                ForEach(recs.charts) { row in
                    section(row.title, items: row.items, recommended: true)
                }
                if !model.savedLibrary.isEmpty {
                    section("My List", items: model.savedLibrary.prefix(30).map(\.asMeta))
                }

                ForEach(recs.trailingRows) { row in
                    section(row.title, items: row.items, recommended: true)
                }

                ForEach(home.rows) { row in
                    VStack(alignment: .leading, spacing: 10) {
                        RowHeader(title: row.title,
                                  destination: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type,
                                                        id: row.catalog.id, title: row.title))
                            .padding(.horizontal, sizing.hPad)
                        PosterRow(items: row.items)
                    }
                }

                if home.loading || recs.loading {
                    WatcherPlaceholders(width: sizing.posterWidth).padding(.leading, sizing.hPad)
                } else if home.rows.isEmpty && model.continueWatching.isEmpty && recs.leadingRows.isEmpty && recs.trailingRows.isEmpty && recs.charts.isEmpty && model.savedLibrary.isEmpty && model.sportsCatalogs.isEmpty {
                    if let error = model.errorMessage {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load", message: error)
                    } else if !model.addons.isEmpty {
                        EmptyStateView(symbol: "square.stack.3d.up.slash", title: "No catalogs",
                                       message: "Add a catalog in Profile → Add-ons to see more titles.")
                    } else {
                        EmptyStateView(symbol: "film", title: "Welcome to Watcher",
                                       message: "Explore movies and shows above or add a catalog in Profile → Add-ons.")
                    }
                }
            }
            .padding(.bottom, 24)
        }
        .refreshable {
            await model.refresh()
            async let a: Void = home.load(model.boardCatalogs, force: true)
            async let b: Void = recs.load(library: model.library, profileId: model.activeProfileId, force: true)
            _ = await (a, b)
        }
        .scrollsToTopOnReselect()
        .background(Theme.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task(id: model.activeProfileId) { await recs.loadCharts(profile: model.activeProfileId) }
        .task(id: model.addons.map(\.transportUrl)) {
            await home.load(model.boardCatalogs)
        }
        .task(id: "\(model.activeProfileId ?? "")|\(model.library.count)") {
            await recs.load(library: model.library, profileId: model.activeProfileId)
        }
    }

    private var featured: some View {
        let items = picks
        let index = items.firstIndex(where: { $0.id == featuredID }) ?? 0
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "play.fill").foregroundStyle(Theme.accent)
                Text("Watcher").font(.title2.bold()).tracking(-0.7)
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
                RoundedRectangle(cornerRadius: 18).fill(Theme.card)
                    .frame(height: 225).padding(sizing.hPad)
                    .accessibilityLabel("Loading featured titles")
            }
        }
        .background {
            if !items.isEmpty {
                WatcherBackdrop(meta: items[index])
                    .ignoresSafeArea(edges: .top)
                    .id(items[index].id).transition(.opacity)
            }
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
                        ResumeCard(entry: entry, width: sizing.landscapeWidth)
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
        VStack(alignment: wide ? .leading : .center, spacing: 10) {
            Spacer(minLength: wide ? 50 : 66)
            WatcherTitle(meta: item, size: wide ? 44 : 34, logoHeight: wide ? 94 : 68, centered: !wide)
                .frame(maxWidth: wide ? 410 : 290, alignment: wide ? .leading : .center)
            if !parts.isEmpty {
                Text(parts.joined(separator: "  ·  "))
                    .font(.subheadline.weight(.medium)).lineLimit(1)
                    .foregroundStyle(.white.opacity(0.88))
            }
            buttons.frame(maxWidth: 354)
        }
        .frame(maxWidth: .infinity, minHeight: vertical == .compact ? 198 : (sizing.regular ? 352 : 238),
               alignment: wide ? .bottomLeading : .bottom)
        .padding(.horizontal, sizing.hPad + 6)
        .padding(.bottom, 4)
        // A series also needs its episode list, to know which episode Play starts.
        .task(id: meta.id) { await TitleDetails.shared.ensure(meta, addons: model.addons, episodes: true) }
    }

    private var buttons: some View {
        let entry = model.entry(for: meta.id)
        let saved = entry?.isInLibrary == true
        let next = meta.type == "series" ? "first" : meta.playableVideoId
        let resume = entry?.isInContinueWatching == true ? (entry?.videoId ?? next) : next
        // The same movie or episode the details page starts, and the same start point the player uses
        // (this device's own save counts too).
        let action = playAction(TitleDetails.shared.enriched(meta), requested: resume, entry: entry)
        return HStack(spacing: 12) {
            NavigationLink(value: Route.meta(meta, autoplayVideoId: resume)) {
                Label(action.title, systemImage: action.symbol)
                    .font(.headline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(.black).background(.white, in: Capsule())
            }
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

    /// What the main button does, judged exactly as the details page and the player will: Resume when
    /// playback starts partway, Play from the start, Choose Episode when several episodes match the saved
    /// one (the details page asks which), or Episodes when none does (the details page shows the list).
    private func playAction(_ item: MetaItem, requested: String, entry: LibraryEntry?) -> (title: String, symbol: String) {
        let resume = ("Resume", "play.fill"), play = ("Play", "play.fill")
        if let target = item.playTarget(for: requested, entry: entry) {
            return resumeOn && model.startPosition(for: target) > 0 ? resume : play
        }
        if item.hasEpisodes {
            let saved = requested == "first" ? entry?.videoId : requested
            return item.episodeMatches(savedAs: saved).count > 1
                ? ("Choose Episode", "list.bullet") : ("Episodes", "list.bullet")
        }
        // The episode list hasn't arrived yet: look the saved episode up by the id Play will ask for.
        guard requested != "first" else { return play }
        var probe = StreamTarget(meta: item, video: nil)
        probe.savedVideoId = requested
        return resumeOn && model.startPosition(for: probe) > 0 ? resume : play
    }
}

private struct WatcherExplore: View {
    let charts: [MetaItem]
    @Environment(AppModel.self) private var model
    @Environment(\.sizing) private var sizing

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Explore").font(.title3.bold()).padding(.horizontal, sizing.hPad).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    // Only types an addon can actually list, so neither tile opens a blank page.
                    if model.canDiscover("movie") {
                        NavigationLink { DiscoverView(initialType: "movie") } label: {
                            tile("Movies", symbol: "film.fill", tint: .indigo)
                        }
                    }
                    if model.canDiscover("series") {
                        NavigationLink { DiscoverView(initialType: "series") } label: {
                            tile("TV Shows", symbol: "tv.fill", tint: .blue)
                        }
                    }
                    if !model.sportsCatalogs.isEmpty {
                        NavigationLink(value: Route.liveSports) {
                            tile("Live Sports", symbol: "sportscourt.fill", tint: .teal)
                        }
                    }
                    NavigationLink { GenreGrid(title: "New Releases", genre: "") } label: {
                        tile("New Releases", symbol: "sparkles", tint: .orange)
                    }
                    if !charts.isEmpty {
                        NavigationLink { CollectionGrid(title: "Top 10", items: charts) } label: {
                            tile("Top 10", symbol: "trophy.fill", tint: .pink)
                        }
                    }
                    NavigationLink { GenreGrid(title: "Anime", genre: "Anime") } label: {
                        tile("Anime", symbol: "bolt.fill", tint: .purple)
                    }
                    NavigationLink { GenreGrid(title: "Family", genre: "Family") } label: {
                        tile("Family", symbol: "moon.stars.fill", tint: .cyan)
                    }
                }.padding(.horizontal, sizing.hPad).buttonStyle(.plain)
            }
        }
    }

    private func tile(_ name: String, symbol: String, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [tint.opacity(0.84), Theme.card], startPoint: .topTrailing, endPoint: .bottomLeading)
            Circle().stroke(.white.opacity(0.12), lineWidth: 12).offset(x: 44, y: -30)
            Image(systemName: symbol).font(.system(size: 46, weight: .bold))
                .rotationEffect(.degrees(-12)).foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(10).accessibilityHidden(true)
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
            Text(name).font(.subheadline.bold()).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.65).padding(12)
        }
        .frame(width: sizing.regular ? 182 : 140, height: sizing.regular ? 108 : 88)
        .clipShape(shape).overlay { shape.strokeBorder(.white.opacity(0.12)) }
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
