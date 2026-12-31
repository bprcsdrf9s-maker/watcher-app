import SwiftUI

/// Sizes for a 1920×1080 screen viewed from the couch.
enum TVSize {
    static let posterWidth: CGFloat = 230
    static let landscapeWidth: CGFloat = 420
    static let itemSpacing: CGFloat = 44
    static let rowSpacing: CGFloat = 36

    static func width(for meta: MetaItem) -> CGFloat {
        meta.posterShape == "landscape" ? landscapeWidth : posterWidth
    }
}

// MARK: - Posters

/// Poster art for a focusable card. Calls `onFocus` when its card gains focus.
struct TVPosterArt: View {
    let meta: MetaItem
    var width: CGFloat? = nil
    var progress: Double? = nil
    var onFocus: ((MetaItem) -> Void)? = nil

    @Environment(AppModel.self) private var model
    @Environment(\.isFocused) private var focused

    var body: some View {
        let watched = model.entry(for: meta.id)?.isWatched == true
        let fresh = TitleDetails.shared.freshEpisodeLabel(for: meta)
        Color.clear
            .aspectRatio(1 / meta.posterAspect, contentMode: .fit)
            .frame(width: width)
            .overlay { RemoteImage(url: meta.poster, placeholderText: meta.shownName) }
            .clipped()
            .watcherFocusRing(focused)
            .overlay(alignment: .topLeading) {
                if watched { WatchedBadge().scaleEffect(1.4).padding(14) }
            }
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 {
                    ProgressLine(value: progress).padding(10)
                } else if let fresh {
                    NewEpisodeRibbon(text: fresh).padding(.bottom, 12).padding(.horizontal, 8)
                }
            }
            .onChange(of: focused) { _, isFocused in
                if isFocused {
                    TVFocus.shared.meta = meta
                    onFocus?(meta)
                }
            }
            .accessibilityLabel(fresh.map { "\(meta.shownName), \($0)" } ?? meta.shownName)
    }
}

/// A poster that opens the title's page.
struct TVPosterLink: View {
    @Environment(AppModel.self) private var model
    let meta: MetaItem
    var route: TVRoute? = nil
    var width: CGFloat? = nil
    var progress: Double? = nil
    var onFocus: ((MetaItem) -> Void)? = nil
    var sports = false
    var memory: WatcherTVMemory? = nil
    private func remember(_ item: MetaItem) {
        memory?.remember(item)
        onFocus?(item)
    }

    /// Recommendation rows pass this: press and hold Select for "Not Interested".
    var onNotInterested: ((MetaItem) -> Void)? = nil

    var body: some View {
        let link = NavigationLink(value: route ?? .poster(meta)) {
            if sports {
                WatcherTVEvent(meta: meta, onFocus: remember)
            } else {
                TVPosterArt(meta: meta, width: width, progress: progress, onFocus: remember)
            }
        }
        .buttonStyle(.card)
        link.watcherPreferred(memory, item: meta).onPlayPauseCommand { model.remotePlay = meta }
            .contextMenu {
                NavigationLink(value: TVRoute.meta(meta)) { Label("Details", systemImage: "info.circle") }
                Button { model.toggleLibrary(LibrarySeed(meta)) } label: {
                    Label(model.entry(for: meta.id)?.isInLibrary == true ? "Remove from My List" : "Add to My List", systemImage: "list.star")
                }
                if let onNotInterested {
                    Button { onNotInterested(meta) } label: { Label("Not Interested", systemImage: "hand.thumbsdown") }
                }
            }
    }
}

/// The last card in a row, opening the full catalog.
struct TVSeeAllCard: View {
    let route: TVRoute
    let width: CGFloat
    let aspect: CGFloat

    var body: some View {
        NavigationLink(value: route) {
            Color.clear
                .aspectRatio(aspect, contentMode: .fit)
                .frame(width: width)
                .overlay {
                    VStack(spacing: 14) {
                        Image(systemName: "square.grid.2x2").font(.system(size: 44, weight: .semibold))
                        Text("See All").font(.headline)
                    }
                    .foregroundStyle(.secondary)
                }
                .background(Color(white: 0.16))
        }
        .buttonStyle(.card)
    }
}

/// A titled row of posters that scrolls sideways.
struct TVPosterRow: View {
    let title: String
    let items: [MetaItem]
    var seeAll: TVRoute? = nil
    var sports = false
    var memory: WatcherTVMemory? = nil
    var onFocus: ((MetaItem) -> Void)? = nil
    var onNotInterested: ((MetaItem) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.watcher(.title3, .semibold))
                .lineLimit(1)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: TVSize.itemSpacing) {
                    ForEach(items) { meta in
                        // One view per title (rank, poster and name), so the row takes the poster's height.
                        HStack(alignment: .top, spacing: TVSize.itemSpacing) {
                            if title.hasPrefix("Top 10"), let rank = items.firstIndex(where: { $0.id == meta.id }) {
                                RankNumber(number: rank + 1)
                            }
                            VStack(alignment: .leading, spacing: 24) {
                                TVPosterLink(meta: meta, width: TVSize.width(for: meta), onFocus: onFocus,
                                             sports: sports, memory: memory, onNotInterested: onNotInterested)
                                // Every row names each title under its poster; sports art already shows the teams.
                                if !sports { TVPosterName(meta: meta, width: TVSize.width(for: meta)) }
                            }
                        }
                    }
                    if let seeAll, let first = items.first {
                        TVSeeAllCard(route: seeAll, width: sports ? TVSize.landscapeWidth : TVSize.width(for: first),
                                     aspect: sports ? 16.0 / 9.0 : 1 / first.posterAspect)
                    }
                }
                .padding(.vertical, 36)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

// MARK: - Backdrop

/// Full-screen art behind a page, faded toward the bottom and left so text stays readable.
struct TVBackdrop: View {
    let meta: MetaItem?
    var dim: Double = 0.55
    /// The Home banner's art drifts slowly; other pages' stays still.
    var drifts = false
    /// What the art fades into: a title page's artwork color, or Watcher's background.
    var base: Color = Theme.background
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            base
            if let meta {
                RemoteImage(url: meta.backdrop ?? meta.poster, fallback: meta.poster)
                    .slowDrift(drifts)
                    .clipped()
                    .id(meta.id)
                    .transition(.opacity)
                    .overlay {
                        LinearGradient(colors: [.black.opacity(dim + 0.3), .black.opacity(dim * 0.6), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                    }
                    .overlay {
                        LinearGradient(colors: [.clear, base.opacity(0.75), base],
                                       startPoint: .center, endPoint: .bottom)
                    }
            }
        }
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: meta?.id)
        .animation(.easeInOut(duration: 0.6), value: base)
    }
}

// MARK: - Filters

/// The label for a dropdown Menu: current choice and a chevron.
struct TVMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption.weight(.bold))
        }
        .padding(.horizontal, 8)
    }
}

/// Grid columns for posters: 6 across, 4 for wide channel art.
func tvPosterColumns(for items: [MetaItem]) -> [GridItem] {
    let landscape = !items.isEmpty && items.prefix(6).allSatisfy { $0.posterShape == "landscape" }
    return Array(repeating: GridItem(.flexible(), spacing: TVSize.itemSpacing, alignment: .top),
                 count: landscape ? 4 : 6)
}

// MARK: - Text helpers

enum TVText {
    /// "2019 • Drama • 2h 10m • ★ 7.8"
    static func metaLine(_ meta: MetaItem) -> String {
        var parts: [String] = []
        if let year = meta.year { parts.append(year) }
        if let genre = meta.genres.first { parts.append(genre) }
        if let runtime = meta.runtime, !runtime.isEmpty, !meta.hasEpisodes { parts.append(runtime) }
        if let rating = meta.imdbRating, !rating.isEmpty { parts.append("★ \(rating)") }
        if meta.hasEpisodes {
            let count = meta.seasons.filter { $0 > 0 }.count
            if count > 0 { parts.append(count == 1 ? "1 Season" : "\(count) Seasons") }
        }
        return parts.joined(separator: "  •  ")
    }

    /// "S2 E5" from a Stremio video id like "tt0903747:2:5".
    static func episodeLabel(videoId: String?) -> String? {
        guard let parts = videoId?.split(separator: ":"), parts.count >= 3,
              let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]) else { return nil }
        return "S\(s) E\(e)"
    }
}

/// Prefer the same shelf and item on return, leaving actual navigation to the tvOS focus engine.
struct WatcherTVMemory {
    let scope: Namespace.ID
    @Binding var key: String?
    let row: String

    func token(_ item: MetaItem) -> String { "\(row)|\(item.type)|\(item.id)" }
    func remember(_ item: MetaItem) { key = token(item) }
}

extension View {
    @ViewBuilder
    func watcherPreferred(_ memory: WatcherTVMemory?, item: MetaItem) -> some View {
        if let memory {
            self.prefersDefaultFocus(memory.key == memory.token(item), in: memory.scope)
        } else { self }
    }

    // The native card supplies the lift. Draw the outline inside so the scroll view never clips it.
    func watcherFocusRing(_ active: Bool) -> some View {
        self.overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(active ? 0.92 : 0), lineWidth: 4)
                .allowsHitTesting(false)
        }
    }
}

private struct WatcherTVEvent: View {
    let meta: MetaItem
    let onFocus: (MetaItem) -> Void
    @Environment(\.isFocused) private var focused
    var body: some View {
        WatcherEventArt(meta: meta, width: TVSize.landscapeWidth)
            .watcherFocusRing(focused)
            .onChange(of: focused) { _, active in
                if active {
                    TVFocus.shared.meta = meta
                    onFocus(meta)
                }
            }
    }
}

/// A title's name under its poster, as every poster row and grid shows it: two lines at most, always
/// taking two lines' room so posters stay lined up.
struct TVPosterName: View {
    let meta: MetaItem
    var width: CGFloat? = nil

    var body: some View {
        Text(meta.shownName)
            .font(.callout.weight(.semibold))
            .lineLimit(2, reservesSpace: true)
            .frame(maxWidth: width ?? .infinity, alignment: .leading)
            .accessibilityHidden(true)
            .task(id: meta.id) { await OfficialNames.shared.load(meta) }
    }
}
