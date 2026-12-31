import SwiftUI

/// Home: the focused title's art fills the screen behind Continue Watching and a row per addon catalog.
struct TVHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var home = HomeModel()
    @State private var live = HomeModel()
    @State private var recs = RecommendationsModel()
    /// Show Every Row on Home. Off, it's the same short Home as on iPhone.
    @AppStorage(Pref.homeAllRows) private var allRows = false
    @State private var focused: MetaItem?
    @State private var hero: MetaItem?
    @Namespace private var homeScope
    @State private var lastCard: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.watcherTabVisible) private var tabVisible
    @Environment(\.scenePhase) private var phase

    /// Live Sports refreshes while Home is the tab in front, in the foreground, with no video over it.
    private var liveRefresh: Bool { tabVisible && phase == .active && !PlaybackActivity.shared.playing }

    /// The first title this profile hasn't marked Not Interested.
    private func firstShown(_ items: [MetaItem]) -> MetaItem? {
        let hidden = NotInterested.ids(profile: model.activeProfileId)
        return items.first { !hidden.contains($0.id) }
    }

    private func memory(_ row: String) -> WatcherTVMemory {
        WatcherTVMemory(scope: homeScope, key: $lastCard, row: row)
    }

    /// My List and Continue Watching shows whose episode lists Home looks up, plus the title-details
    /// generation, so a provider or profile change looks them up again. (Typed apart to keep the body quick
    /// to compile.)
    private var episodeLookupKey: [String] {
        let saved: [String] = model.savedLibrary.prefix(30).map(\.id)
        let watching: [String] = model.continueWatching.prefix(20).map(\.id)
        return saved + watching + [TitleDetails.shared.generation.uuidString]
    }

    private var heroLookupKey: String {
        let id: String = hero?.id ?? ""
        return id + "|" + TitleDetails.shared.generation.uuidString
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TVSize.rowSpacing) {
                heroInfo

                if !model.continueWatching.isEmpty {
                    continueRow
                }

                if !model.savedLibrary.isEmpty {
                    TVPosterRow(title: "My List", items: model.savedLibrary.prefix(30).map(\.asMeta), memory: memory("saved"), onFocus: { focused = $0 })
                }

                TVExploreRow(pool: recs.charts.flatMap(\.items) + recs.leadingRows.flatMap(\.items)
                                 + home.rows.flatMap(\.items),
                             sportsArt: live.rows.first?.items.first.flatMap { $0.background ?? $0.poster })

                ForEach(recs.leadingRows) { row in
                    TVPosterRow(title: row.title, items: row.items, memory: memory(row.id), onFocus: { focused = $0 },
                                onNotInterested: { recs.notInterested($0, profileId: model.activeProfileId) })
                }

                if !model.sportsCatalogs.isEmpty {
                    if let row = live.rows.first, !row.items.isEmpty {
                        TVPosterRow(title: "Live Sports", items: Array(row.items.prefix(20)), seeAll: .liveSports,
                                    sports: true, memory: memory("sports"),
                                    onFocus: { focused = $0 })
                    } else if live.answered {
                        // No games listed (or some lists didn't answer): keep Live Sports reachable.
                        TVLiveSportsLink(failed: live.failures > 0) {
                            Task { await live.loadFirstWithItems(model.sportsCatalogs) }
                        }
                    }
                }

                ForEach(recs.charts) { row in
                    TVPosterRow(title: row.title, items: row.items, memory: memory(row.id), onFocus: { focused = $0 },
                                onNotInterested: { recs.notInterested($0, profileId: model.activeProfileId) })
                }

                ForEach(home.shownRows(all: allRows)) { row in
                    TVPosterRow(
                        title: row.title,
                        items: row.items,
                        seeAll: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type,
                                         id: row.catalog.id, title: row.title),
                        memory: memory(row.id), onFocus: { focused = $0 }
                    )
                }

                ForEach(recs.trailingRows(trendingToo: allRows || (home.rows.isEmpty && !home.loading))) { row in
                    TVPosterRow(title: row.title, items: row.items, memory: memory(row.id), onFocus: { focused = $0 },
                                onNotInterested: { recs.notInterested($0, profileId: model.activeProfileId) })
                }

                if home.loading || recs.loading {
                    WatcherPlaceholders(width: TVSize.posterWidth)
                } else if home.rows.isEmpty && model.continueWatching.isEmpty && recs.leadingRows.isEmpty && recs.trailingRows(trendingToo: true).isEmpty && recs.charts.isEmpty && model.savedLibrary.isEmpty && model.sportsCatalogs.isEmpty {
                    if Connectivity.shared.offline || model.errorMessage != nil || home.failures > 0 || recs.unanswered {
                        let offline = Connectivity.shared.offline
                        EmptyStateView(symbol: offline ? "wifi.slash" : "wifi.exclamationmark",
                                       title: offline ? "You're offline" : "Couldn't load",
                                       message: offline ? "Watcher will load as soon as you're connected."
                                           : model.errorMessage ?? "Check your connection and try again.",
                                       actionTitle: "Try Again") { Task { await reload() } }
                            .frame(maxWidth: .infinity)
                            .focusSection()
                    } else if !model.addons.isEmpty {
                        EmptyStateView(symbol: "square.stack.3d.up.slash", title: "No catalogs",
                                       message: "None of your addons have catalogs. Add Cinemeta from Watcher on your phone (Profile → Advanced → Add-ons).")
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .focusScope(homeScope)
        .background { TVBackdrop(meta: hero, drifts: true) }
        .task(id: chartsKey) {
            await untilAnswered { await recs.loadCharts(profile: model.activeProfileId) }
        }
        .task(id: model.sportsCatalogs.map { $0.addon.transportUrl + $0.catalog.id }.joined() + "\(liveRefresh)") {
            // "Live Now" from your sports addons, refreshed every two minutes while Home can be seen. Empty
            // or offline lists fall through to the next one that has games, a few at a time.
            let catalogs = model.sportsCatalogs
            guard !catalogs.isEmpty, liveRefresh else { return }
            while !Task.isCancelled {
                await live.loadFirstWithItems(catalogs)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
        .task(id: boardsKey) {
            await untilAnswered {
                let done = await home.load(model.boardCatalogs)
                if hero == nil { hero = firstShown(home.rows.first?.items ?? []) }
                return done
            }
        }
        .task(id: suggestionsKey) {
            await untilAnswered {
                let done = await recs.load(library: model.library, profileId: model.activeProfileId, allRows: allRows)
                if focused == nil, let pick = recs.heroCandidates.randomElement() { hero = pick }
                return done
            }
        }
        .task(id: hero?.id) {
            if let hero { await ContentRatings.shared.load(hero) }
        }
        .task(id: episodeLookupKey) {
            // Shows in My List and Continue Watching get their episode lists, for New Episode ribbons. After
            // Home's own rows have had a head start.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let shows = (model.savedLibrary.prefix(30) + model.continueWatching.prefix(20)).map(\.asMeta)
            await TitleDetails.shared.prefetchEpisodes(shows, addons: model.addons)
        }
        .task(id: focused?.id) {
            // Wait for focus to settle so quick scrolling doesn't flash every backdrop.
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let focused else { return }
            hero = focused
        }
        .onAppear {
            if hero == nil {
                hero = recs.heroCandidates.first ?? model.continueWatching.first?.asMeta ?? firstShown(home.rows.first?.items ?? [])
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

    // MARK: Focused title

    private var heroInfo: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let hero = hero.map({ TitleDetails.shared.enriched($0) }) {
                WatcherTitle(meta: hero, size: 62, logoHeight: 142)
                    .frame(maxWidth: 590, alignment: .leading)
                let line = TVText.metaLine(hero)
                let rating = ContentRatings.shared.rating(for: hero)
                if !line.isEmpty || rating != nil {
                    HStack(spacing: 16) {
                        if let rating { RatingBadge(rating: rating) }
                        Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                if let active = model.entry(for: hero.id), active.isInContinueWatching {
                    let details = [active.episodeLabel, Optional(active.watcherTimeLabel)].compactMap { $0 }
                    Label(details.joined(separator: "  ·  "), systemImage: "play.fill")
                        .font(.callout.bold()).foregroundStyle(.white)
                } else if let d = TitleDetails.shared.summary(for: hero) {
                    Text(d)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: 1000, alignment: .leading)
                }
                TVHeroButtons(meta: hero).padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 330, alignment: .bottomLeading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.27), value: hero?.id)
        .task(id: heroLookupKey) {
            // A series also needs its episode list, so the button knows what Select will start.
            if let hero { await TitleDetails.shared.ensure(hero, addons: model.addons, episodes: true) }
        }
    }

    // MARK: Continue Watching

    private var continueRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Continue Watching").font(.watcher(.title3, .semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: TVSize.itemSpacing) {
                    ForEach(model.continueWatching) { entry in
                        TVContinueCard(entry: entry, onFocus: { focused = $0 }, memory: memory("continue"))
                    }
                }
                .padding(.vertical, 36)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

/// Resume (or Play), My List and More Info for the title shown up top, like the iPhone banner.
private struct TVHeroButtons: View {
    let meta: MetaItem
    @Environment(AppModel.self) private var model
    /// Read here so the Play/Resume label follows the setting.
    @AppStorage(Pref.resumeAutomatically) private var resumeOn = true

    var body: some View {
        let entry = model.entry(for: meta.id)
        let saved = entry?.isInLibrary == true
        // The iPhone's rules, judged as the details page will after Select: Resume only when playback
        // starts partway, Choose Episode when several episodes match, View Details for a game that
        // hasn't started or isn't confirmed (that opens the page without starting anything).
        let main = TitleDetails.shared.mainAction(for: meta, entry: entry) {
            resumeOn && model.startPosition(for: $0) > 0
        }
        HStack(spacing: 30) {
            NavigationLink(value: TVRoute.meta(meta, autoplayVideoId: main.action.autoplays ? main.requested : nil)) {
                Label(main.action.title, systemImage: main.action.symbol).padding(.horizontal, 20)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
            Button { model.toggleLibrary(LibrarySeed(meta)) } label: {
                Label(saved ? "In My List" : "My List", systemImage: saved ? "checkmark" : "plus").labelStyle(.iconOnly)
            }
            .accessibilityLabel(saved ? "Remove from My List" : "Add to My List")
            NavigationLink(value: TVRoute.meta(meta)) {
                Label("More Info", systemImage: "info.circle").labelStyle(.iconOnly)
            }
            .accessibilityLabel("More information about \(meta.name)")
        }
        .focusSection()
    }
}

/// Explore on Apple TV: Movies, TV Shows and Sports over artwork from your catalogs.
private struct TVExploreRow: View {
    let pool: [MetaItem]
    let sportsArt: URL?
    @Environment(AppModel.self) private var model

    var body: some View {
        let movies = model.canDiscover("movie"), shows = model.canDiscover("series")
        let sports = !model.sportsCatalogs.isEmpty
        if movies || shows || sports {
            VStack(alignment: .leading, spacing: 4) {
                Text("Explore").font(.watcher(.title3, .semibold))
                HStack(spacing: TVSize.itemSpacing) {
                    if movies {
                        NavigationLink(value: TVRoute.discover(type: "movie")) {
                            tile("Movies", art: art(for: "movie"), symbol: "film.fill", tint: .indigo)
                        }.buttonStyle(.card)
                    }
                    if shows {
                        NavigationLink(value: TVRoute.discover(type: "series")) {
                            tile("TV Shows", art: art(for: "series"), symbol: "tv.fill", tint: .orange)
                        }.buttonStyle(.card)
                    }
                    if sports {
                        NavigationLink(value: TVRoute.liveSports) {
                            tile("Sports", art: sportsArt, symbol: "sportscourt.fill", tint: .teal)
                        }.buttonStyle(.card)
                    }
                }
                .padding(.vertical, 36)
            }
            .focusSection()
        }
    }

    private func art(for type: String) -> URL? {
        pool.first { $0.type == type && $0.background != nil }?.background
    }

    private func tile(_ name: String, art: URL?, symbol: String, tint: Color) -> some View {
        Color.clear
            .frame(width: 360, height: 240)
            .background {
                LinearGradient(colors: [tint.opacity(0.8), Theme.card], startPoint: .topTrailing, endPoint: .bottomLeading)
                if art == nil {
                    Image(systemName: symbol).font(.system(size: 64, weight: .bold))
                        .foregroundStyle(.white.opacity(0.5)).offset(y: -18)
                }
            }
            .overlay { if let art { RemoteImage(url: art) } }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .bottom) {
                Text(name).font(.headline).foregroundStyle(.white).padding(.bottom, 18)
            }
            .clipped()
            .accessibilityElement(children: .combine)
    }
}

/// A wide card for Continue Watching: the title's art with a progress bar, the episode underneath.
struct TVContinueCard: View {
    let entry: LibraryEntry
    var onFocus: (MetaItem) -> Void
    var memory: WatcherTVMemory? = nil

    @Environment(AppModel.self) private var model

    var body: some View {
        let meta = entry.asMeta
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink(value: TVRoute.meta(meta, autoplayVideoId: entry.watcherVideoID)) {
                ContinueArt(entry: entry) { item in
                    memory?.remember(item)
                    onFocus(item)
                }
            }
            .buttonStyle(.card)
            .watcherPreferred(memory, item: meta)
            .onPlayPauseCommand { model.remotePlay = meta }
            .contextMenu {
                NavigationLink(value: TVRoute.restart(meta, videoId: entry.watcherVideoID)) {
                    Label("Start Over", systemImage: "arrow.counterclockwise")
                }
                Button("Mark as Watched") { model.markFinished(entry) }
                NavigationLink(value: TVRoute.meta(meta)) {
                    Label(entry.type == "series" ? "View Episodes" : "Details", systemImage: "info.circle")
                }
                Button(role: .destructive) {
                    model.dismissFromContinueWatching(entry)
                } label: {
                    Label("Remove from Continue Watching", systemImage: "eye.slash")
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(meta.shownName).font(.caption.weight(.semibold)).lineLimit(1)
                    .task(id: meta.id) { await OfficialNames.shared.load(meta) }
                Text([entry.episodeLabel, entry.watcherTimeLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: TVSize.landscapeWidth, alignment: .leading)
        }
    }

    private struct ContinueArt: View {
        let entry: LibraryEntry
        let onFocus: (MetaItem) -> Void
        @Environment(\.isFocused) private var focused

        var body: some View {
            Color.clear
                .frame(width: TVSize.landscapeWidth, height: TVSize.landscapeWidth * 9 / 16)
                .overlay { WatcherStill(entry: entry) }
                .clipped()
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if entry.timeOffset > 1 && entry.progress > 0 {
                        ProgressLine(value: entry.progress).padding(.horizontal, 18).padding(.bottom, 16)
                    }
                }
                .watcherFocusRing(focused)
                .accessibilityLabel(entry.asMeta.shownName)
                .onChange(of: focused) { _, isFocused in
                    if isFocused { onFocus(entry.asMeta) }
                }
        }
    }
}

/// Live Sports on Home when no list has games right now (or some didn't answer), so the section stays
/// reachable with the remote.
struct TVLiveSportsLink: View {
    /// Some sports lists didn't answer: say so and offer Try Again rather than "no games".
    var failed = false
    var retry: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Live Sports").font(.watcher(.title3, .semibold))
            HStack(spacing: TVSize.itemSpacing) {
                NavigationLink(value: TVRoute.liveSports) {
                    HStack(spacing: 20) {
                        Image(systemName: failed ? "wifi.exclamationmark" : "sportscourt.fill")
                            .font(.system(size: 40, weight: .semibold))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(failed ? "Couldn't reach your sports add-ons" : "No games listed right now").font(.headline)
                            Text("Open Live Sports").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 36)
                    .frame(width: TVSize.landscapeWidth * 1.6, height: TVSize.landscapeWidth * 9 / 16, alignment: .leading)
                    .background(Color(white: 0.16))
                }
                .buttonStyle(.card)
                if failed {
                    Button("Try Again", action: retry)
                }
            }
            .padding(.vertical, 36)
        }
        .focusSection()
    }
}
