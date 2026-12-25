import Foundation

// Stand-ins for app pieces the model files mention but the checks don't exercise.
enum BadStreams { static func isBad(_ url: URL) -> Bool { false } }
enum Pref {
    static let quality = "watcher.checks.quality"
    static let audioLanguages = "watcher.checks.alang"
}
