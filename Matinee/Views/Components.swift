import SwiftUI

// MARK: - Top bar

/// Logo plus a full-width search pill, shown at the top of Board, Discover and Library.
struct TopBar: View {
    @Environment(\.sizing) private var sizing

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Theme.pill)
                Image(systemName: "play.fill")
                    .font(.system(size: 15, weight: .black))
                    .foregroundStyle(
                        LinearGradient(colors: [Theme.accent, Color(red: 1, green: 0.90, blue: 0.65)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .offset(x: 1.5)
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            NavigationLink(value: Route.search) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Search")
                    Spacer(minLength: 0)
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .frame(height: 42)
                .background(Theme.pill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")

            ProfileButton(size: 40)
        }
        .padding(.horizontal, sizing.hPad)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }
}

// MARK: - Posters

/// A poster with no caption, like Stremio's boards. Shows a check when the title is watched.
/// With no width it fills the space it's given (grid cells) at the poster's own aspect ratio.
struct PosterCard: View {
    let meta: MetaItem
    var width: CGFloat? = nil
    var progress: Double? = nil

    @Environment(AppModel.self) private var model

    var body: some View {
        let watched = model.entry(for: meta.id)?.isWatched == true
        let fresh = TitleDetails.shared.freshEpisodeLabel(for: meta)
        Color.clear
            .aspectRatio(1 / meta.posterAspect, contentMode: .fit)
            .frame(width: width)
            .overlay { RemoteImage(url: meta.poster, placeholderText: meta.shownName) }
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(alignment: .topLeading) {
                if watched { WatchedBadge().padding(6) }
            }
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 {
                    ProgressLine(value: progress)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                } else if let fresh {
                    NewEpisodeRibbon(text: fresh).padding(.bottom, 6).padding(.horizontal, 4)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(fresh.map { "\(meta.shownName), \($0)" } ?? meta.shownName)
    }
}

/// The title's name under a poster: every poster row and grid shows it, two lines at most,
/// always taking two lines' room so posters in a row stay lined up.
struct PosterName: View {
    let meta: MetaItem
    var width: CGFloat? = nil

    var body: some View {
        Text(meta.shownName)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(2, reservesSpace: true)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: width ?? .infinity, alignment: .topLeading)
            .accessibilityHidden(true)   // PosterCard already reads the name out
            .task(id: meta.id) { await OfficialNames.shared.load(meta) }
    }
}

/// A poster with its name under it, for poster grids.
struct TitledPoster: View {
    let meta: MetaItem
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterCard(meta: meta, progress: progress)
            PosterName(meta: meta)
        }
    }
}

/// Grid columns for a set of posters: 3 across on iPhone (2 for wide channel art), more on iPad.
func posterColumns(for items: [MetaItem], sizing: Sizing) -> [GridItem] {
    let landscape = !items.isEmpty && items.prefix(6).allSatisfy { $0.posterShape == "landscape" }
    let count = landscape ? max(2, sizing.gridColumns - 1) : sizing.gridColumns
    return Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: count)
}

// MARK: - Rows

struct RowHeader: View {
    let title: String
    var destination: Route? = nil

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.watcher(.title3))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let destination {
                NavigationLink(value: destination) {
                    Text("See All")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Theme.pill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct PosterRow: View {
    @Namespace private var artwork
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var leadingItem: String?
    let items: [MetaItem]
    var ranked = false
    /// Recommendation rows pass this to offer "Not Interested" in the long-press menu.
    var onNotInterested: ((MetaItem) -> Void)? = nil
    @Environment(\.sizing) private var sizing
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(items) { meta in
                    // One view per title: the rank and the poster together, so the row takes the poster's
                    // height. (As two views, the row took the rank number's and the posters spilled over.)
                    HStack(alignment: .top, spacing: 10) {
                        if ranked, let index = items.firstIndex(where: { $0.id == meta.id }) {
                            RankNumber(number: index + 1)
                        }
                        card(meta)
                    }
                }
            }
            .scrollTargetLayout(isEnabled: !ranked)
            .padding(.horizontal, sizing.hPad)
        }
        .scrollPosition(id: $leadingItem, anchor: .leading)
        .scrollClipDisabled()
    }

    private func card(_ meta: MetaItem) -> some View {
        let destination = reduceMotion ? Route.poster(meta) : Route.zoomPoster(meta, artwork)
        let width = meta.posterShape == "landscape" ? sizing.landscapeWidth : sizing.posterWidth
        return NavigationLink(value: destination) {
            VStack(alignment: .leading, spacing: 6) {
                // A set height from the width, so the whole poster shows even with a title under it.
                PosterCard(meta: meta, width: width)
                    .frame(width: width, height: (width * meta.posterAspect).rounded())
                    .matchedTransitionSource(id: meta.id, in: artwork)
                // Every row names each title under its poster (artwork is often textless).
                PosterName(meta: meta, width: width)
            }
        }
        .buttonStyle(.plain)
        .titlePreviewMenu(meta, model: model) {
            if let onNotInterested {
                Button { withAnimation { onNotInterested(meta) } } label: {
                    Label("Not Interested", systemImage: "hand.thumbsdown")
                }
            }
        }
    }
}

// MARK: - Dropdown pills

/// A rounded dropdown pill like the Discover filters; tapping opens a sheet of options.
struct FilterPill: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: .infinity)
            .background(Theme.pill, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Bottom sheet listing options with a check on the current one.
struct OptionSheet: View {
    let title: String
    let options: [String]
    let selected: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.watcher(.title3, .semibold))
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(options, id: \.self) { option in
                        Button {
                            onSelect(option)
                            dismiss()
                        } label: {
                            HStack {
                                Text(option)
                                    .foregroundStyle(option == selected ? Theme.accent : .primary)
                                Spacer()
                                if option == selected {
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                }
                            }
                            .font(.body)
                            .padding(.horizontal, 16)
                            .frame(height: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().overlay(Color.white.opacity(0.06))
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.11))
    }
}

// MARK: - Floating tab bar

enum MainTab: String, CaseIterable, Identifiable {
    case board, search, library, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .board: return "Home"
        case .search: return "Search"
        case .library: return "My List"
        case .settings: return "Profile"
        }
    }

    var symbol: String {
        switch self {
        case .board: return "house"
        case .search: return "magnifyingglass"
        case .library: return "plus"
        case .settings: return "person"
        }
    }

    /// The same outline icons: the gold color marks the selected tab.
    var selectedSymbol: String { symbol }
}

/// Counts taps on the tab that's already selected; each new value asks that tab's list to scroll back to the top.
private struct ScrollToTopRequestKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var scrollToTopRequest: Int {
        get { self[ScrollToTopRequestKey.self] }
        set { self[ScrollToTopRequestKey.self] = newValue }
    }
}

private struct ScrollsToTopOnReselect: ViewModifier {
    @Environment(\.scrollToTopRequest) private var request
    @State private var position = ScrollPosition(edge: .top)

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onChange(of: request) { _, _ in
                withAnimation(.snappy(duration: 0.35)) { position.scrollTo(edge: .top) }
            }
    }
}

extension View {
    /// Put on a tab's main ScrollView: tapping that tab again scrolls it back to the top.
    func scrollsToTopOnReselect() -> some View { modifier(ScrollsToTopOnReselect()) }
}

struct FloatingTabBar: View {
    @Binding var selection: MainTab
    /// Tapping the current tab again: back to its first screen, or to the top if already there.
    var onReselect: (MainTab) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        HStack(spacing: 0) {
            ForEach(MainTab.allCases) { tab in
                let selected = tab == selection
                Button {
                    if selected { onReselect(tab) }
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { selection = tab }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: selected ? tab.selectedSymbol : tab.symbol)
                            .font(.system(size: 20, weight: .regular))
                            .frame(height: 24)
                        Text(tab.title)
                            .font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(selected ? Theme.accent : Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 60)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6)
        .background {
            shape.fill(.ultraThinMaterial)
            shape.fill(Theme.card.opacity(0.82))
        }
        .overlay(shape.strokeBorder(Color.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
        .frame(maxWidth: 440)
        .padding(.horizontal, 20)
    }
}
