import Foundation

/// The app's version, and the What's New notes shown once after each update.
enum AppInfo {
    /// "1.2" from the bundle's "1.2.190".
    static var version: String {
        let full = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let parts = full.split(separator: ".")
        return parts.count > 2 ? parts.prefix(2).joined(separator: ".") : full
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    /// "Version 1.1 (137)".
    static var versionLine: String { "Version \(version) (\(build))" }

    // MARK: What's New

    struct Note: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    /// The release these notes describe; What's New shows once for it.
    static let notesVersion = "1.2"

    #if os(tvOS)
    static let notes: [Note] = [
        Note(symbol: "paintpalette",
             title: "Pages that match the art",
             detail: "Each title page takes its color from the artwork, shows its age rating, and headings use Watcher's own typeface."),
        Note(symbol: "sparkles.tv",
             title: "New episodes stand out",
             detail: "Shows in My List and Continue Watching are marked New Episode for a week after one comes out."),
        Note(symbol: "bolt",
             title: "Faster browsing",
             detail: "Artwork is kept ready as you move around, so rows fill in at once and pages open faster."),
        Note(symbol: "wifi.exclamationmark",
             title: "Clear when you're offline",
             detail: "If the Apple TV loses its connection, Watcher says so at the top instead of showing empty rows."),
    ]
    #else
    static let notes: [Note] = [
        Note(symbol: "arrow.down.circle",
             title: "Downloads",
             detail: "Save a movie or episode on your iPhone or iPad and watch it without internet. On a title's page, open ••• and choose Download."),
        Note(symbol: "play.rectangle.on.rectangle",
             title: "Trailer previews",
             detail: "Title pages and the Home banner play the trailer silently after a moment. Tap the speaker for sound, or turn previews off in Profile."),
        Note(symbol: "bell.badge",
             title: "New episode alerts",
             detail: "Turn them on in Profile to hear when a show in My List has a new episode. Posters show New Episode for a week."),
        Note(symbol: "paintpalette",
             title: "Pages that match the art",
             detail: "Each title page takes its color from the artwork, shows its age rating, and headings use Watcher's own typeface."),
        Note(symbol: "forward.frame",
             title: "See where you're going",
             detail: "Scrubbing on iPhone and iPad now shows a preview of the frame, like on Apple TV."),
    ]
    #endif

    private static let seenKey = "watcher.whatsNewSeen"

    /// After an update, once: someone who has used the app before and hasn't seen these notes.
    static var shouldShowWhatsNew: Bool {
        UserDefaults.standard.string(forKey: seenKey) != notesVersion
    }

    static func markWhatsNewSeen() {
        UserDefaults.standard.set(notesVersion, forKey: seenKey)
    }

    // MARK: About

    static let credits: [(title: String, detail: String)] = {
        let shared: [(title: String, detail: String)] = [
            ("Your add-ons", "Catalogs, streams and subtitles come from the Stremio add-ons on your account."),
            ("TMDB", "Movie and TV details, artwork and recommendations."),
            ("mpv and FFmpeg", "The Universal Engine plays files with mpv and FFmpeg, used under the LGPL."),
            ("TheIntroDB", "Community-submitted intro and recap times for Skip Intro."),
            ("Inter", "Watcher's typeface is Inter Display by Rasmus Andersson, used under the SIL Open Font License."),
        ]
        #if os(iOS)
        // Trailer previews are on iPhone and iPad only.
        return shared + [(title: "YouTube", detail: "Trailer previews play from YouTube.")]
        #else
        return shared
        #endif
    }()

    static let privacy = "Watcher has no ads and no tracking. Your library, Continue Watching and progress sync through your Stremio or Watcher account; your profiles stay on this device."
}
