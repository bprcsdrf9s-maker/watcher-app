import Foundation
import Security

enum PlayerEngine: String, CaseIterable, Identifiable {
    case automatic, apple, mpv
    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .apple: return "Apple Engine"
        case .mpv: return "Universal Engine"
        }
    }

    var detail: String {
        switch self {
        case .automatic: return "Watcher checks each file and picks the engine that plays it best."
        case .apple: return "Apple's engine first, for AirPlay and Dolby Vision on Apple screens. Switches to the Universal Engine if a file won't play."
        case .mpv: return "Plays nearly every file type, with addon subtitles."
        }
    }
}

/// Keys for @AppStorage, with their defaults registered at launch.
enum Pref {
    static let playMode = "watcher.mode"
    static let autoplayNext = "watcher.next"
    static let quality = "watcher.quality"
    static let recover = "watcher.recover"
    /// On by default: a clearly better stream found while watching takes over at the same spot.
    static let upgrade = "watcher.upgrade"
    static let remember = "watcher.remember"
    /// Off by default: tapping a poster opens its page, and only Play starts a stream.
    static let posterPlays = "watcher.posterPlays"
    /// Off by default: Home shows its short list of rows. On: every suggestion row and every addon list.
    static let homeAllRows = "watcher.homeAllRows"
    static var manual: Bool { UserDefaults.standard.string(forKey: playMode) == "manual" }
    static func playID(_ meta: MetaItem) -> String? {
        // A game with a future start time isn't live yet: open its details instead of looking for streams.
        (meta.type == "movie" || meta.isLive) && !meta.startsLater && UserDefaults.standard.bool(forKey: posterPlays)
            ? meta.playableVideoId : nil
    }
    static let engine = "player.engine"
    static let hardwareDecoding = "player.hwdec"
    static let hdrOutput = "player.hdr"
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
            playMode: "instant", posterPlays: false, homeAllRows: false, autoplayNext: true, recover: true, upgrade: true, quality: 0,
            engine: PlayerEngine.automatic.rawValue,
            hardwareDecoding: true,
            hdrOutput: true,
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

    static func has(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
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

    /// Read once, then kept in memory: stream ranking asks about every stream several times.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var memory: [String: Date]?

    private static func load() -> [String: Date] {
        lock.lock()
        defer { lock.unlock() }
        if let memory { return memory }
        let now = Date()
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Date] ?? [:]
        let fresh = raw.filter { now.timeIntervalSince($0.value) < lifetime }
        memory = fresh
        return fresh
    }

    private static func store(_ all: [String: Date]?) {
        lock.lock()
        memory = all
        lock.unlock()
        if let all { UserDefaults.standard.set(all, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }

    static func isBad(_ url: URL) -> Bool {
        guard let at = load()[url.absoluteString] else { return false }
        return Date().timeIntervalSince(at) < lifetime
    }

    static func mark(_ url: URL) {
        guard !url.isFileURL else { return }
        let now = Date()
        var all = load().filter { now.timeIntervalSince($0.value) < lifetime }
        all[url.absoluteString] = now
        store(all)
    }

    static var count: Int {
        let now = Date()
        return load().filter { now.timeIntervalSince($0.value) < lifetime }.count
    }

    static func clear() { store(nil) }
}

/// Resume points kept on this device: for local files, when progress sync is off, and for a close
/// Stremio hasn't confirmed yet. Kept per profile, so one profile never resumes at another's spot.
///
/// Each save records when it happened (a finished video is a save with no position, so an older spot
/// can't come back) and, until Stremio confirms it, the revision of the upload carrying it.
enum LocalResume {
    struct Save {
        /// Seconds; nil when the video was finished or closed near the start.
        let position: Double?
        /// When it was saved; nil for saves from older versions.
        let savedAt: Date?
        /// The upload carrying this save, until Stremio confirms it (or a newer one).
        let pendingRevision: Int?
        var isPending: Bool { pendingRevision != nil }
    }

    private static let storeKey = "resume.v3"
    private static let revisionKey = "resume.revision"
    private static let legacyKey = "resume.positions.v2"
    private static let legacyUnsyncedKey = "resume.unsynced.v2"
    private static let limit = 400

    private static func k(_ id: String, _ profile: String?) -> String { (profile ?? "-") + "|" + id }

    /// Every save, keyed by profile and video. Saves from older versions are carried over once.
    private static func load() -> [String: [String: Double]] {
        let defaults = UserDefaults.standard
        if let store = defaults.dictionary(forKey: storeKey) as? [String: [String: Double]] { return store }
        var store: [String: [String: Double]] = [:]
        for (key, seconds) in defaults.dictionary(forKey: legacyKey) as? [String: Double] ?? [:] {
            store[key] = ["p": seconds]
        }
        for key in defaults.stringArray(forKey: legacyUnsyncedKey) ?? [] {
            store[key, default: [:]]["r"] = 0
        }
        defaults.set(store, forKey: storeKey)
        defaults.removeObject(forKey: legacyKey)
        defaults.removeObject(forKey: legacyUnsyncedKey)
        return store
    }

    private static func write(_ store: [String: [String: Double]]) {
        var store = store
        if store.count > limit {
            // Drop the oldest saves first; ones still waiting for Stremio are kept.
            let removable = store.filter { $0.value["r"] == nil }.sorted { ($0.value["t"] ?? 0) < ($1.value["t"] ?? 0) }
            for (key, _) in removable.prefix(store.count - limit) { store[key] = nil }
        }
        UserDefaults.standard.set(store, forKey: storeKey)
    }

    private static func decode(_ raw: [String: Double]) -> Save {
        Save(position: raw["p"], savedAt: raw["t"].map { Date(timeIntervalSince1970: $0) },
             pendingRevision: raw["r"].map { Int($0) })
    }

    /// A number for the next upload; newer uploads get higher numbers.
    static func nextRevision() -> Int {
        let next = UserDefaults.standard.integer(forKey: revisionKey) + 1
        UserDefaults.standard.set(next, forKey: revisionKey)
        return next
    }

    static func save(for id: String, profile: String?) -> Save? {
        load()[k(id, profile)].map(decode)
    }

    static func position(for id: String, profile: String?) -> Double? {
        save(for: id, profile: profile)?.position
    }

    /// Which of two saves is newer, one rule for looking up and for moving: dated saves by date; a dated
    /// save beats an undated one (undated saves come from older versions); two undated saves (or two with
    /// the same date) go to the only one still waiting for Stremio. Nil when it can't be told.
    private static func isNewer(_ a: [String: Double], than b: [String: Double]) -> Bool? {
        switch (a["t"], b["t"]) {
        case let (x?, y?) where x != y: return x > y
        case (.some, .none): return true
        case (.none, .some): return false
        default:
            let aPending = a["r"] != nil, bPending = b["r"] != nil
            return aPending == bPending ? nil : aPending
        }
    }

    /// The newest save among a video's names (an episode the addon renamed has two). When it can't be
    /// told, the first name (its current one) is used.
    static func newest(of ids: [String], profile: String?) -> (id: String, save: Save)? {
        let store = load()
        var best: (id: String, raw: [String: Double])?
        for id in ids {
            guard let raw = store[k(id, profile)] else { continue }
            if best == nil || isNewer(raw, than: best!.raw) == true { best = (id, raw) }
        }
        return best.map { ($0.id, decode($0.raw)) }
    }

    /// Saves a position (or, with nil, a finish) as this device's newest. With `pending`, it's marked as
    /// not yet in Stremio in the same step, before any upload is queued, and the returned revision is the
    /// one that upload must carry.
    @discardableResult
    static func record(_ seconds: Double?, for id: String, profile: String?, pending: Bool) -> Int {
        let revision = nextRevision()
        var raw: [String: Double] = ["t": Date().timeIntervalSince1970]
        if let seconds { raw["p"] = seconds }
        if pending { raw["r"] = Double(revision) }
        var store = load()
        store[k(id, profile)] = raw
        write(store)
        return revision
    }

    // MARK: Watched time still to be counted

    /// Watched time no upload has arrived with yet, by profile and video. It goes along with the next upload of
    /// the same video, so a movie watched to the end counts as watched even after a shaky connection.
    private static let owedKey = "resume.owed.v1"

    static func owed(for id: String, profile: String?) -> UInt64 {
        let store = UserDefaults.standard.dictionary(forKey: owedKey) as? [String: Double] ?? [:]
        return store[k(id, profile)].flatMap { UInt64(exactly: $0.rounded()) } ?? 0
    }

    static func owe(_ ms: UInt64, for id: String, profile: String?) {
        guard ms > 0 else { return }
        setOwed(owed(for: id, profile: profile) &+ ms, for: id, profile: profile)
    }

    /// An upload that carried this much reached the account.
    static func settle(_ ms: UInt64, for id: String, profile: String?) {
        let owed = owed(for: id, profile: profile)
        if ms > 0, owed > 0 { setOwed(owed > ms ? owed - ms : 0, for: id, profile: profile) }
    }

    private static func setOwed(_ ms: UInt64, for id: String, profile: String?) {
        var store = UserDefaults.standard.dictionary(forKey: owedKey) as? [String: Double] ?? [:]
        store[k(id, profile)] = ms > 0 ? Double(ms) : nil
        if store.count > limit { store = [k(id, profile): Double(ms)] }   // hundreds of titles never saved: start over
        UserDefaults.standard.set(store, forKey: owedKey)
    }

    /// Stremio confirmed an upload: the pending mark clears only if it was that revision or an older one.
    static func confirm(_ id: String, profile: String?, revision: Int) {
        var store = load()
        let key = k(id, profile)
        guard let pending = store[key]?["r"], Int(pending) <= revision else { return }
        store[key]?["r"] = nil
        write(store)
    }

    /// Videos whose newest save on this device isn't confirmed by Stremio yet.
    static func isUnsynced(_ id: String, profile: String?) -> Bool {
        save(for: id, profile: profile)?.isPending ?? false
    }

    /// Forgets every resume point, pending mark and uncounted minute for one profile.
    static func clear(profile: String?) {
        let prefix = (profile ?? "-") + "|"
        write(load().filter { !$0.key.hasPrefix(prefix) })
        let owed = UserDefaults.standard.dictionary(forKey: owedKey) ?? [:]
        if !owed.isEmpty { UserDefaults.standard.set(owed.filter { !$0.key.hasPrefix(prefix) }, forKey: owedKey) }
    }

    /// An episode renamed by its addon: the newer of its two saves (a finish counts) moves to the new
    /// id together with its pending mark, and the old id's is removed. Same rule as `newest`. When it
    /// can't be told which is newer, both are kept: this playback's own save (dated) settles it.
    static func move(from old: String, to new: String, profile: String?) {
        guard old != new else { return }
        var store = load()
        let oldKey = k(old, profile), newKey = k(new, profile)
        guard let moving = store[oldKey] else { return }
        if let existing = store[newKey] {
            switch isNewer(moving, than: existing) {
            case true?: store[newKey] = moving
            case false?: break
            case nil: return
            }
        } else {
            store[newKey] = moving
        }
        store[oldKey] = nil
        write(store)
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
