import Foundation
import Observation

/// The genres on the Search tab, before anything is typed. The names are the ones Cinemeta files titles under.
enum BrowseGenre: String, CaseIterable, Identifiable, Hashable {
    case action = "Action", adventure = "Adventure", animation = "Animation", biography = "Biography"
    case comedy = "Comedy", crime = "Crime", documentary = "Documentary", drama = "Drama", family = "Family"
    case fantasy = "Fantasy", history = "History", horror = "Horror", mystery = "Mystery", romance = "Romance"
    case sciFi = "Sci-Fi", sport = "Sport", thriller = "Thriller", war = "War", western = "Western"
    case reality = "Reality-TV", talk = "Talk-Show", game = "Game-Show"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reality: return "Reality"
        case .talk: return "Talk Shows"
        case .game: return "Game Shows"
        default: return rawValue
        }
    }

    /// The last three hold next to no movies: shows only.
    var types: [String] {
        switch self {
        case .reality, .talk, .game: return ["series"]
        default: return ["movie", "series"]
        }
    }

    var symbol: String {
        switch self {
        case .action: return "bolt.fill"
        case .adventure: return "map.fill"
        case .animation: return "paintpalette.fill"
        case .biography: return "person.text.rectangle.fill"
        case .comedy: return "face.smiling"
        case .crime: return "lock.fill"
        case .documentary: return "video.fill"
        case .drama: return "theatermasks.fill"
        case .family: return "house.fill"
        case .fantasy: return "wand.and.stars"
        case .history: return "building.columns.fill"
        case .horror: return "moon.stars.fill"
        case .mystery: return "eye.fill"
        case .romance: return "heart.fill"
        case .sciFi: return "atom"
        case .sport: return "sportscourt.fill"
        case .thriller: return "exclamationmark.triangle.fill"
        case .war: return "shield.fill"
        case .western: return "sun.max.fill"
        case .reality: return "person.2.fill"
        case .talk: return "mic.fill"
        case .game: return "star.fill"
        }
    }
}

/// One genre's popular movies and shows, each its own list that grows as it's scrolled.
@MainActor
@Observable
final class GenreListModel {
    struct List {
        var items: [MetaItem] = []
        var loading = false
        var ended = false
        fileprivate var pager = CatalogPager()
    }

    let genre: BrowseGenre
    private var lists: [String: List] = [:]

    init(_ genre: BrowseGenre) { self.genre = genre }

    /// `type` is "movie" or "series".
    func list(_ type: String) -> List { lists[type] ?? List() }

    /// The first page, unless it's here already (coming back to the page keeps what's on screen).
    func start(_ type: String) async {
        if list(type).items.isEmpty { await load(type, again: true) }
    }

    func loadMore(_ type: String) async { await load(type, again: false) }

    private func load(_ type: String, again: Bool) async {
        var now = list(type)
        guard !now.loading else { return }
        if again { now = List() }
        guard !now.ended else { return }
        now.loading = true
        lists[type] = now
        // A page of nothing but repeats is passed over, a few at most.
        for _ in 0..<4 {
            let page = await Cinemeta.catalog(type: type, id: "top", genre: genre.rawValue, skip: now.pager.skip)
            // Left the page mid-load: not the end of the list. It loads when the page comes back.
            if Task.isCancelled { break }
            let next = now.pager.add(page)
            now.items += next.titles
            now.ended = next.ended
            if next.ended || !next.titles.isEmpty { break }
        }
        now.loading = false
        lists[type] = now
    }
}
