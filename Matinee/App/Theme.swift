import SwiftUI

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
