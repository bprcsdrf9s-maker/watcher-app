import Foundation

/// The genres in the Search tab's drop-down. The names are the ones Cinemeta files titles under.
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
final class GenreListModel {
    let genre: BrowseGenre
    private let lists: [String: PagedList]

    init(_ genre: BrowseGenre) {
        self.genre = genre
        lists = Dictionary(uniqueKeysWithValues: genre.types.map { ($0, PagedList()) })
    }

    /// `type` is "movie" or "series".
    func list(_ type: String) -> PagedList { lists[type] ?? PagedList() }

    /// The first page, unless it's here already (coming back to the page keeps what's on screen).
    func start(_ type: String) async {
        let name = genre.rawValue
        await list(type).show(type) { try await Cinemeta.page(type: type, id: "top", genre: name, skip: $0) }
    }
}
