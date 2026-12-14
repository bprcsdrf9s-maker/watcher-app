import Foundation
import Security

enum PlayerEngine: String, CaseIterable, Identifiable {
    case automatic, apple, mpv
    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .apple: return "Apple Player"
        case .mpv: return "mpv"
        }
    }

    var detail: String {
        switch self {
        case .automatic: return "Apple's player when the file supports it (AirPlay, Picture in Picture), mpv for MKV and everything else."
        case .apple: return "Always try Apple's player first. Falls back to mpv if the file won't open."
        case .mpv: return "Always use mpv. Plays nearly any format, with addon subtitles."
        }
    }
}

/// Keys for @AppStorage, with their defaults registered at launch.
enum Pref {
    static let playMode = "watcher.mode"
    static let autoplayNext = "watcher.next"
    static let quality = "watcher.quality"
    static let recover = "watcher.recover"
    static let remember = "watcher.remember"
    static var manual: Bool { UserDefaults.standard.string(forKey: playMode) == "manual" }
    static func playID(_ meta: MetaItem) -> String? {
        // A game with a future start time isn't live yet: open its details instead of looking for streams.
        (meta.type == "movie" || meta.isLive) && !meta.startsLater && UserDefaults.standard.string(forKey: playMode) != "details"
            ? meta.playableVideoId : nil
    }
    static let engine = "player.engine"
    static let hardwareDecoding = "player.hwdec"
    static let autoSkipIntros = "player.autoskip"
    static let skipSeconds = "player.skip"
    static let audioLanguages = "player.alang"
    static let subtitleLanguages = "player.slang"
    static let autoSubtitles = "player.autosubs"
    static let syncProgress = "sync.progress"
    static let resumeAutomatically = "player.resume"
    static let onlyWorkingStreams = "streams.onlyWorking"

    static func register() {
        UserDefaults.standard.register(defaults: [
            playMode: "instant", autoplayNext: true, recover: true, quality: 0,
            engine: PlayerEngine.automatic.rawValue,
            hardwareDecoding: true,
            autoSkipIntros: false,
            skipSeconds: 10,
            audioLanguages: "en,eng",
            subtitleLanguages: "en,eng",
            autoSubtitles: false,
            syncProgress: true,
            resumeAutomatically: true,
            onlyWorkingStreams: true,
        ])
    }

    static var currentEngine: PlayerEngine {
        PlayerEngine(rawValue: UserDefaults.standard.string(forKey: engine) ?? "") ?? .automatic
    }
}

/// The Stremio auth key lives in the Keychain, not UserDefaults.
enum Keychain {
    private static let service = "com.daniel.matinee"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// Small on-disk cache so Home and Library show instantly on launch while fresh data loads.
enum DiskCache {
    private static var folder: URL {
        #if os(tvOS)
        // Apple TV apps may only write to Caches.
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
        let dir = base.appendingPathComponent("Matinee", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func write(_ data: Data, name: String) {
        try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    static func read(_ name: String) -> Data? {
        try? Data(contentsOf: folder.appendingPathComponent(name))
    }

    static func remove(_ name: String) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }

    static func clear() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Streams that failed to play. They're hidden from the stream list for 7 days.
enum BadStreams {
    private static let key = "streams.bad"
    private static let lifetime: TimeInterval = 7 * 24 * 3600

    private static func load() -> [String: Date] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Date] ?? [:]
        let now = Date()
        return raw.filter { now.timeIntervalSince($0.value) < lifetime }
    }

    static func isBad(_ url: URL) -> Bool { load()[url.absoluteString] != nil }

    static func mark(_ url: URL) {
        guard !url.isFileURL else { return }
        var all = load()
        all[url.absoluteString] = Date()
        UserDefaults.standard.set(all, forKey: key)
    }

    static var count: Int { load().count }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// Resume points kept on this device: for local files, when progress sync is off, and for a close
/// that couldn't reach Stremio. Kept per profile, so one profile never resumes at another's spot.
enum LocalResume {
    private static let key = "resume.positions.v2"
    private static let unsyncedKey = "resume.unsynced.v2"

    private static func k(_ id: String, _ profile: String?) -> String { (profile ?? "-") + "|" + id }

    static func position(for id: String, profile: String?) -> Double? {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        return all[k(id, profile)]
    }

    static func save(_ seconds: Double?, for id: String, profile: String?) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        all[k(id, profile)] = seconds
        if all.count > 300 { all = Dictionary(uniqueKeysWithValues: all.suffix(200).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Videos whose last close couldn't be saved to Stremio, so this device's position is the newest one.
    static func isUnsynced(_ id: String, profile: String?) -> Bool {
        (UserDefaults.standard.stringArray(forKey: unsyncedKey) ?? []).contains(k(id, profile))
    }

    /// Forgets every resume point and unsynced mark for one profile.
    static func clear(profile: String?) {
        let prefix = (profile ?? "-") + "|"
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        all = all.filter { !$0.key.hasPrefix(prefix) }
        UserDefaults.standard.set(all, forKey: key)
        let list = (UserDefaults.standard.stringArray(forKey: unsyncedKey) ?? []).filter { !$0.hasPrefix(prefix) }
        UserDefaults.standard.set(list, forKey: unsyncedKey)
    }

    /// An episode renamed by its addon: its position and unsynced mark move to the new id together. A save
    /// already under the new id is newer (the new id only exists since the rename), so it's kept.
    static func move(from old: String, to new: String, profile: String?) {
        guard old != new else { return }
        if position(for: new, profile: profile) == nil, let seconds = position(for: old, profile: profile) {
            save(seconds, for: new, profile: profile)
            if isUnsynced(old, profile: profile) { setUnsynced(true, for: new, profile: profile) }
        }
        save(nil, for: old, profile: profile)
        setUnsynced(false, for: old, profile: profile)
    }

    static func setUnsynced(_ unsynced: Bool, for id: String, profile: String?) {
        let entry = k(id, profile)
        var list = UserDefaults.standard.stringArray(forKey: unsyncedKey) ?? []
        guard list.contains(entry) != unsynced else { return }
        if unsynced { list.append(entry) } else { list.removeAll { $0 == entry } }
        UserDefaults.standard.set(Array(list.suffix(100)), forKey: unsyncedKey)
    }
}


/// Titles a profile marked "Not Interested". Stremio's library has no place for these, so they're
/// kept on this device, per profile.
enum NotInterested {
    struct Entry {
        let id: String
        let type: String
    }

    private static func key(_ profile: String?) -> String { "notInterested." + (profile ?? "-") }

    /// Newest first.
    static func entries(profile: String?) -> [Entry] {
        (UserDefaults.standard.stringArray(forKey: key(profile)) ?? []).reversed().compactMap { s in
            let parts = s.split(separator: "|", maxSplits: 1).map(String.init)
            return parts.count == 2 ? Entry(id: parts[0], type: parts[1]) : nil
        }
    }

    static func ids(profile: String?) -> Set<String> { Set(entries(profile: profile).map(\.id)) }

    static func clear(profile: String?) { UserDefaults.standard.removeObject(forKey: key(profile)) }

    static func add(id: String, type: String, profile: String?) {
        var list = UserDefaults.standard.stringArray(forKey: key(profile)) ?? []
        list.removeAll { $0.hasPrefix(id + "|") }
        list.append(id + "|" + type)
        UserDefaults.standard.set(Array(list.suffix(500)), forKey: key(profile))
    }
}
