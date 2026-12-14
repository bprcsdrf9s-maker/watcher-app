import SwiftUI

/// Home: the focused title's art fills the screen behind Continue Watching and a row per addon catalog.
struct TVHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var home = HomeModel()
    @State private var live = HomeModel()
    @State private var recs = RecommendationsModel()
    @State private var focused: MetaItem?
    @State private var hero: MetaItem?
    @Namespace private var homeScope
    @State private var lastCard: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The first title this profile hasn't marked Not Interested.
    private func firstShown(_ items: [MetaItem]) -> MetaItem? {
        let hidden = NotInterested.ids(profile: model.activeProfileId)
        return items.first { !hidden.contains($0.id) }
    }

    private func memory(_ row: String) -> WatcherTVMemory {
        WatcherTVMemory(scope: homeScope, key: $lastCard, row: row)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TVSize.rowSpacing) {
                heroInfo

                if !model.continueWatching.isEmpty {
                    continueRow
                }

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
                if !model.savedLibrary.isEmpty {
                    TVPosterRow(title: "My List", items: model.savedLibrary.prefix(30).map(\.asMeta), memory: memory("saved"), onFocus: { focused = $0 })
                }

                ForEach(recs.trailingRows) { row in
                    TVPosterRow(title: row.title, items: row.items, memory: memory(row.id), onFocus: { focused = $0 },
                                onNotInterested: { recs.notInterested($0, profileId: model.activeProfileId) })
                }

                ForEach(home.rows) { row in
                    TVPosterRow(
                        title: row.title,
                        items: row.items,
                        seeAll: .catalog(addonUrl: row.addon.transportUrl, type: row.catalog.type,
                                         id: row.catalog.id, title: row.title),
                        memory: memory(row.id), onFocus: { focused = $0 }
                    )
                }

                if home.loading || recs.loading {
                    WatcherPlaceholders(width: TVSize.posterWidth)
                } else if home.rows.isEmpty && model.continueWatching.isEmpty && recs.leadingRows.isEmpty && recs.trailingRows.isEmpty && recs.charts.isEmpty && model.savedLibrary.isEmpty && model.sportsCatalogs.isEmpty {
                    if let error = model.errorMessage {
                        EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load", message: error)
                    } else if !model.addons.isEmpty {
                        EmptyStateView(symbol: "square.stack.3d.up.slash", title: "No catalogs",
                                       message: "None of your addons have catalogs. Add Cinemeta from Watcher on your phone (Profile → Add-ons).")
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .focusScope(homeScope)
        .background { TVBackdrop(meta: hero) }
        .task(id: model.activeProfileId) { await recs.loadCharts(profile: model.activeProfileId) }
        .task(id: model.sportsCatalogs.map { $0.addon.transportUrl + $0.catalog.id }.joined()) {
            // "Live Now" from your sports addons, refreshed every two minutes. Empty or offline lists fall
            // through to the next one that has games, a few at a time, however many there are.
            let catalogs = model.sportsCatalogs
            guard !catalogs.isEmpty else { return }
            while !Task.isCancelled {
                await live.loadFirstWithItems(catalogs)
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
            }
        }
        .task(id: model.addons.map(\.transportUrl)) {
            await home.load(model.boardCatalogs)
            if hero == nil { hero = firstShown(home.rows.first?.items ?? []) }
        }
        .task(id: "\(model.activeProfileId ?? "")|\(model.library.count)") {
            await recs.load(library: model.library, profileId: model.activeProfileId)
            if focused == nil, let pick = recs.heroCandidates.randomElement() { hero = pick }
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

    // MARK: Focused title

    private var heroInfo: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let hero = hero.map({ TitleDetails.shared.enriched($0) }) {
                WatcherTitle(meta: hero, size: 62, logoHeight: 142)
                    .frame(maxWidth: 590, alignment: .leading)
                let line = TVText.metaLine(hero)
                if !line.isEmpty {
                    Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary)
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
            }
        }
        .frame(maxWidth: .infinity, minHeight: 330, alignment: .bottomLeading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.27), value: hero?.id)
        .task(id: hero?.id) {
            if let hero { await TitleDetails.shared.ensure(hero, addons: model.addons) }
        }
    }

    // MARK: Continue Watching

    private var continueRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Continue Watching").font(.title3.weight(.semibold))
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
                Text(meta.name).font(.caption.weight(.semibold)).lineLimit(1)
                HStack(spacing: 12) {
                    if let ep = entry.episodeLabel { Text(ep) }
                    Text(entry.watcherTimeLabel)
                }.font(.caption2).foregroundStyle(.secondary)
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
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 12) {
                        Image(systemName: "play.fill").font(.callout)
                        if entry.timeOffset > 1 && entry.progress > 0 { ProgressLine(value: entry.progress) }
                    }
                    .padding(16)
                }
                .watcherFocusRing(focused)
                .accessibilityLabel(entry.name)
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
            Text("Live Sports").font(.title3.weight(.semibold))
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
