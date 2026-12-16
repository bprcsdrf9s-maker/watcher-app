import Foundation

/// The app's version, and the What's New notes shown once after each update.
enum AppInfo {
    /// "1.1" from the bundle's "1.1.137".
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
    static let notesVersion = "1.1"

    static let notes: [Note] = [
        Note(symbol: "sparkles.tv",
             title: "A new look",
             detail: "Navy and gold throughout, a new icon, Explore and Live Sports on Home, and art that gently moves."),
        Note(symbol: "checkmark.seal",
             title: "Smarter Play",
             detail: "Watcher now opens the actual files before it plays, so it picks the real best version and skips broken links and downloads that aren't ready."),
        Note(symbol: "4k.tv",
             title: "Quality you can trust",
             detail: "4K, Dolby Vision, HDR and Dolby Atmos badges come from the file itself, not its description."),
        Note(symbol: "play.rectangle",
             title: "One player",
             detail: "The same Watcher controls whichever engine plays a file, with Picture in Picture and AirPlay."),
        Note(symbol: "bolt.heart",
             title: "Steadier playback",
             detail: "Faster switching when a file won't show its picture, and fixes for closing the player early."),
    ]

    private static let seenKey = "watcher.whatsNewSeen"

    /// After an update, once: someone who has used the app before and hasn't seen these notes.
    static var shouldShowWhatsNew: Bool {
        UserDefaults.standard.string(forKey: seenKey) != notesVersion
    }

    static func markWhatsNewSeen() {
        UserDefaults.standard.set(notesVersion, forKey: seenKey)
    }

    // MARK: About

    static let credits: [(title: String, detail: String)] = [
        ("Your add-ons", "Catalogs, streams and subtitles come from the Stremio add-ons on your account."),
        ("TMDB", "Movie and TV details, artwork and recommendations."),
        ("mpv and FFmpeg", "The Universal Engine plays files with mpv and FFmpeg, used under the LGPL."),
        ("TheIntroDB", "Community-submitted intro and recap times for Skip Intro."),
    ]

    static let privacy = "Watcher has no ads and no tracking. Your library, Continue Watching and progress sync through your Stremio or Watcher account; your profiles stay on this device."
}
