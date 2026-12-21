import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Small taps under the finger for the moments that matter (iPhone and iPad; nothing on Apple TV).
@MainActor
enum Haptics {
    /// Starting playback.
    static func play() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.8)
        #endif
    }

    /// A light confirmation: player buttons, skipping, Next Episode.
    static func tap() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    /// Moving between choices: seasons, menus.
    static func select() {
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }
}

/// A slow, steady drift on featured artwork: a gentle zoom and pan over about 24 seconds and back, like the
/// banners in Apple's and Netflix's apps. Off with Reduce Motion.
struct SlowDrift: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var forward = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(forward ? 1.09 : 1.0, anchor: UnitPoint(x: 0.38, y: 0.42))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 24).repeatForever(autoreverses: true)) { forward = true }
            }
    }
}

extension View {
    func slowDrift(_ on: Bool = true) -> some View {
        Group { if on { self.modifier(SlowDrift()) } else { self } }
    }
}

/// Inter Display, Watcher's own typeface, for titles and headings. Body text stays in the system font.
enum WatcherFont {
    static let semibold = "InterDisplay-SemiBold"
    static let bold = "InterDisplay-Bold"
    static let heavy = "InterDisplay-ExtraBold"

    /// The system size of each text style, which the brand face matches (and scales from with Dynamic Type).
    static func size(_ style: Font.TextStyle) -> CGFloat {
        #if os(tvOS)
        switch style {
        case .largeTitle, .title: return 76
        case .title2: return 57
        case .title3: return 48
        case .headline: return 38
        default: return 29
        }
        #else
        switch style {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        default: return 17
        }
        #endif
    }

    static func name(_ weight: Font.Weight) -> String {
        if weight == .semibold { return semibold }
        if weight == .heavy || weight == .black { return heavy }
        return bold
    }
}

extension Font {
    /// A heading in Watcher's typeface, sized like the system text style and scaling with it.
    static func watcher(_ style: Font.TextStyle, _ weight: Font.Weight = .bold) -> Font {
        .custom(WatcherFont.name(weight), size: WatcherFont.size(style), relativeTo: style)
    }

    /// Watcher's typeface at a fixed size (artwork-like text: title cards, the launch logo).
    static func watcher(size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .custom(WatcherFont.name(weight), fixedSize: size)
    }
}

enum Theme {
    /// Warm highlight against midnight blue.
    static let accent = Color(red: 0.961, green: 0.722, blue: 0.259)
    /// Text/icons drawn on top of the accent.
    static let onAccent = Color.black
    static let background = Color(red: 0.027, green: 0.039, blue: 0.071)
    static let card = Color(red: 0.094, green: 0.122, blue: 0.188)
    static let pill = Color(white: 1, opacity: 0.09)
    static let cardRadius: CGFloat = 12
    /// Room left at the bottom of every screen for the floating tab bar.
    static let tabBarClearance: CGFloat = 84
    /// More room at the end of a tab's main screen, so the names under the last row of posters
    /// sit above the floating tab bar when scrolled all the way down.
    static let lastRowRoom: CGFloat = 60
}

/// Places the app navigates to from any tab.
enum Route: Hashable {
    case poster(MetaItem)
    #if os(iOS)
    case zoomPoster(MetaItem, Namespace.ID)
    #endif
    case restart(MetaItem, videoId: String)
    case meta(MetaItem, autoplayVideoId: String? = nil)
    case catalog(addonUrl: String, type: String, id: String, title: String)
    case search
    case person(Person)
    case liveSports
    /// Discover, opened on a type ("movie", "series") or on the first one (nil). Pushed by value like every
    /// other page, so it keeps its grid when Home redraws or a player closes over it.
    case discover(type: String?)
    /// One genre's movies and shows, from the Search tab.
    case genre(BrowseGenre)
    /// Downloads, from Profile or the offline screen.
    case downloads
}

#if os(iOS)
extension View {
    func withMatineeDestinations() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case let .restart(meta, videoId):
                DetailView(preview: meta, autoplayVideoId: videoId, startAtBeginning: true)
            case let .zoomPoster(meta, scope):
                DetailView(preview: meta, autoplayVideoId: Pref.playID(meta))
                    .navigationTransition(.zoom(sourceID: meta.id, in: scope))
            case let .poster(meta):
                DetailView(preview: meta, autoplayVideoId: Pref.playID(meta))
            case let .meta(meta, videoId):
                DetailView(preview: meta, autoplayVideoId: videoId)
            case let .catalog(addonUrl, type, id, title):
                CatalogGridView(addonUrl: addonUrl, type: type, catalogId: id, title: title)
            case .search:
                SearchView()
            case let .person(person):
                PersonView(person: person)
            case .liveSports:
                LiveSportsView()
            case let .discover(type):
                DiscoverView(initialType: type)
            case let .genre(genre):
                GenreView(genre: genre)
            case .downloads:
                DownloadsView()
            }
        }
    }
}
#endif

#if os(iOS)
/// Poster widths that suit phone and tablet.
struct Sizing {
    let regular: Bool
    var posterWidth: CGFloat { regular ? 156 : 124 }
    var landscapeWidth: CGFloat { regular ? 300 : 214 }
    var gridColumns: Int { regular ? 5 : 3 }
    /// Search and My List: big posters, two across on iPhone.
    var bigGridColumns: Int { regular ? 4 : 2 }
    var hPad: CGFloat { regular ? 28 : 20 }
}

extension EnvironmentValues {
    var sizing: Sizing { Sizing(regular: horizontalSizeClass == .regular) }
}
#endif

enum Format {
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds.rounded(.down))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// Stremio's type labels: "Movie", "Series", "Channel", "Tv".
    static func typeName(_ type: String) -> String {
        switch type {
        case "movie": return "Movie"
        case "series": return "Series"
        case "tv": return "TV"
        default: return type.prefix(1).uppercased() + type.dropFirst()
        }
    }
}
