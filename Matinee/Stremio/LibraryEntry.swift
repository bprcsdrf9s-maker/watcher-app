import Foundation

/// One item from the Stremio library datastore. The raw JSON is kept so writes send every field back
/// unchanged (including the compressed "watched" field other Stremio apps rely on).
struct LibraryEntry: Identifiable {
    let raw: [String: Any]

    let id: String
    let type: String
    let name: String
    let poster: URL?
    let removed: Bool
    let temp: Bool
    let mtime: Date?
    let lastWatched: Date?
    /// Milliseconds, like Stremio stores them.
    let timeOffset: Double
    let duration: Double
    let videoId: String?
    let posterShape: String?
    /// Stremio marks a title watched once 70% of a video has played, or when the user marks it.
    let isWatched: Bool
    /// A saved game's scheduled start, kept so My List never plays it before kickoff.
    let kickoff: Date?

    /// Where a saved game's start time is kept in the library item.
    static let kickoffKey = "watcherKickoff"
    /// When the viewer last removed this title from Continue Watching (an older offline close can't undo it).
    static let dismissedKey = "watcherDismissed"

    init?(_ raw: [String: Any]) {
        guard let id = raw["_id"] as? String else { return nil }
        self.raw = raw
        self.id = id
        type = raw["type"] as? String ?? "movie"
        name = raw["name"] as? String ?? ""
        poster = (raw["poster"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        removed = (raw["removed"] as? Bool) ?? false
        temp = (raw["temp"] as? Bool) ?? false
        mtime = (raw["_mtime"] as? String).flatMap(ISODate.parse)
        let state = raw["state"] as? [String: Any] ?? [:]
        lastWatched = (state["lastWatched"] as? String).flatMap(ISODate.parse)
        timeOffset = (state["timeOffset"] as? NSNumber)?.doubleValue ?? 0
        duration = (state["duration"] as? NSNumber)?.doubleValue ?? 0
        let vid = state["video_id"] as? String
        videoId = (vid?.isEmpty ?? true) ? nil : vid
        posterShape = raw["posterShape"] as? String
        let times = (state["timesWatched"] as? NSNumber)?.intValue ?? 0
        let flagged = (state["flaggedWatched"] as? NSNumber)?.intValue ?? 0
        isWatched = times > 0 || flagged > 0
        kickoff = (raw[Self.kickoffKey] as? String).flatMap(ISODate.parse)
    }

    /// stremio-core LibraryItem::is_in_library-style check: saved by the user.
    var isInLibrary: Bool { !removed && !temp }

    /// stremio-core LibraryItem::is_in_continue_watching.
    var isInContinueWatching: Bool { type != "other" && (!removed || temp) && timeOffset > 0 }

    var progress: Double {
        guard timeOffset > 0, duration > 0 else { return 0 }
        return min(1, timeOffset / duration)
    }

    var sortDate: Date { lastWatched ?? mtime ?? .distantPast }

    /// "S2 · E5" parsed from a video id like tt0903747:2:5.
    var episodeLabel: String? {
        guard let videoId, videoId != id else { return nil }
        let parts = videoId.split(separator: ":")
        guard parts.count >= 3, let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]) else { return nil }
        return "S\(s) · E\(e)"
    }

    var resumeSeconds: Double { timeOffset / 1000 }

    var asMeta: MetaItem {
        var meta = MetaItem(id: id, type: type, name: name, poster: poster, posterShape: posterShape)
        if type == "movie", isInContinueWatching { meta.defaultVideoId = videoId }
        if let kickoff { meta.event = WatcherEvent(live: false, kickoff: kickoff) }
        return meta
    }

    // MARK: Building writes

    /// A brand-new entry, shaped like stremio-core's LibraryItem::from(MetaItemPreview): removed + temp,
    /// so it shows in Continue Watching without being added to the saved library.
    static func newRaw(id: String, type: String, name: String, poster: URL?, now: Date = Date()) -> [String: Any] {
        let stamp = ISODate.string(now)
        var item: [String: Any] = [
            "_id": id,
            "name": name,
            "type": type,
            "posterShape": "poster",
            "removed": true,
            "temp": true,
            "_ctime": stamp,
            "_mtime": stamp,
            "state": [
                "lastWatched": NSNull(),
                "timeWatched": 0,
                "timeOffset": 0,
                "overallTimeWatched": 0,
                "timesWatched": 0,
                "flaggedWatched": 0,
                "duration": 0,
                "video_id": NSNull(),
                "watched": NSNull(),
                "noNotif": false,
            ] as [String: Any],
            "behaviorHints": [
                "defaultVideoId": NSNull(),
                "featuredVideoId": NSNull(),
                "hasScheduledVideos": false,
            ] as [String: Any],
        ]
        if let poster { item["poster"] = poster.absoluteString }
        return item
    }
}

/// What's needed to create or update a library entry for something being played.
struct LibrarySeed: Hashable, Codable {
    let id: String
    let type: String
    let name: String
    let poster: URL?
    /// A game's scheduled start, saved with it.
    var kickoff: Date? = nil

    init(id: String, type: String, name: String, poster: URL?) {
        self.id = id; self.type = type; self.name = name; self.poster = poster
    }

    init(_ meta: MetaItem) {
        self.init(id: meta.id, type: meta.type, name: meta.name, poster: meta.poster)
        kickoff = meta.event?.kickoff
    }
}

/// Progress rules ported from stremio-core's player model (models/player.rs):
/// time watched accumulates per video, 70% watched counts as watched, and closing past 90%
/// clears the resume point and moves a series on to its next episode.
enum ProgressRules {
    static let watchedThreshold = 0.7
    static let creditsThreshold = 0.9
    static func pastCredits(_ position: Double, duration: Double) -> Bool {
        duration > 0 && position > duration * creditsThreshold
    }
    /// The start of a video: a position under this many seconds. Closing there clears the resume point on
    /// this device and in Stremio, and a saved position under it is never offered as Resume. The player,
    /// the upload and both resume lookups use this one number, so every device agrees.
    static let restartSeconds = 5.0
    static func resumable(seconds: Double) -> Bool { seconds >= restartSeconds }
    static func resumable(milliseconds ms: Double) -> Bool { resumable(seconds: ms / 1000) }

    /// The resume point this device keeps when a player closes at `position` (nil clears it): nothing in
    /// the first `restartSeconds`, and nothing past the credits.
    static func localResume(position: Double, duration: Double) -> Double? {
        let nearEnd = pastCredits(position, duration: duration)
        return nearEnd || !resumable(seconds: position) ? nil : position
    }

    /// Debrid services answer an uncached file with a short clip that says it's downloading (about 30 seconds).
    /// A movie or episode shorter than this is that clip, not the title.
    static let placeholderClipSeconds = 60.0
    static func isPlaceholderClip(duration: Double, isLive: Bool, isTitle: Bool) -> Bool {
        isTitle && !isLive && duration > 0 && duration < placeholderClipSeconds
    }

    /// Whether closing at `position` clears the saved position in Stremio too (the same rule as
    /// `localResume`). Only for a playback that really started: a failed or unconfirmed startup never
    /// clears anything.
    static func clearsOnClose(established: Bool, position: Double) -> Bool {
        established && !resumable(seconds: position)
    }

    private static func u(_ v: Any?) -> UInt64 { (v as? NSNumber)?.uint64Value ?? 0 }

    /// When the item's progress was last watched, by its own state (not the item's change time).
    static func lastWatched(_ raw: [String: Any]) -> Date? {
        ((raw["state"] as? [String: Any])?["lastWatched"] as? String).flatMap(ISODate.parse)
    }

    /// When the viewer removed this title from Continue Watching, if they did.
    static func dismissedAt(_ raw: [String: Any]) -> Date? {
        (raw[LibraryEntry.dismissedKey] as? String).flatMap(ISODate.parse)
    }

    /// A time in whole milliseconds, the precision the server keeps.
    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// Whether the server copy holds exactly the playback state a write was going to save (episode, position,
    /// watch totals and watch time): how a retry tells that an earlier try landed. A My List change made
    /// elsewhere doesn't touch these.
    static func sameProgress(_ server: [String: Any], as expected: [String: Any]) -> Bool {
        guard let a = server["state"] as? [String: Any], let b = expected["state"] as? [String: Any] else { return false }
        let watchedA = (a["lastWatched"] as? String).flatMap(ISODate.parse).map(milliseconds)
        let watchedB = (b["lastWatched"] as? String).flatMap(ISODate.parse).map(milliseconds)
        return (a["video_id"] as? String) == (b["video_id"] as? String)
            && u(a["timeOffset"]) == u(b["timeOffset"])
            && u(a["timeWatched"]) == u(b["timeWatched"])
            && u(a["timesWatched"]) == u(b["timesWatched"])
            && watchedA != nil && watchedA == watchedB
    }

    /// `watchedAt` is when the progress was taken (Stremio's lastWatched); `now` is when this write is made
    /// (the item's _mtime). A retried or delayed upload keeps its own watch time.
    /// `resetToStart`: the viewer deliberately went back to the beginning and closed there, so the old
    /// position is cleared instead of kept (a zero position otherwise means "no new position").
    static func apply(to raw: [String: Any], videoId: String, positionMs: UInt64, durationMs: UInt64,
                      watchedMs: UInt64, closing: Bool, nextVideoId: String?, watchedAt: Date? = nil,
                      resetToStart: Bool = false, now: Date = Date()) -> [String: Any] {
        var item = raw
        var state = item["state"] as? [String: Any] ?? [:]

        var timeWatched = u(state["timeWatched"])
        var overall = u(state["overallTimeWatched"])
        var flagged = u(state["flaggedWatched"])
        var timesWatched = u(state["timesWatched"])
        var timeOffset = u(state["timeOffset"])
        var duration = u(state["duration"])

        state["lastWatched"] = ISODate.string(watchedAt ?? now)

        if (state["video_id"] as? String) != videoId {
            // overallTimeWatched already got this time as it was watched (below), so it isn't
            // added again here. (stremio-core adds it twice; that inflates the total.)
            state["video_id"] = videoId
            timeWatched = 0
            flagged = 0
        }
        timeWatched &+= watchedMs
        overall &+= watchedMs

        if resetToStart {
            // Decided before any position: a close inside the first few seconds (2 s, 4.9 s) clears the
            // resume point here just as it does on the device, instead of saving those seconds.
            timeOffset = 0
            if durationMs > 0 { duration = durationMs }
        } else if positionMs > 0 {
            timeOffset = positionMs
            if durationMs > 0 { duration = durationMs }
        }

        if flagged == 0, duration > 0, Double(timeWatched) > Double(duration) * watchedThreshold {
            flagged = 1
            timesWatched &+= 1
        }

        if closing, pastCredits(Double(timeOffset), duration: Double(duration)) {
            timeOffset = 0
            if let nextVideoId {
                // LibraryItem::advance_to_video
                state["video_id"] = nextVideoId
                timeWatched = 0
                flagged = 0
                timeOffset = 1
            }
        }

        state["timeWatched"] = timeWatched
        state["overallTimeWatched"] = overall
        state["flaggedWatched"] = flagged
        state["timesWatched"] = timesWatched
        state["timeOffset"] = timeOffset
        state["duration"] = duration
        item["state"] = state
        // A title taken out of My List is back in Continue Watching once it's watched again (as in stremio-core).
        if (item["removed"] as? Bool) == true { item["temp"] = true }
        item["_mtime"] = ISODate.string(now)
        return item
    }

    /// Saved-library toggle, like stremio-core's AddToLibrary / RemoveFromLibrary.
    /// A game's start time goes with it, so My List knows not to play it early.
    static func setInLibrary(_ raw: [String: Any], _ inLibrary: Bool, kickoff: Date? = nil,
                             now: Date = Date()) -> [String: Any] {
        var item = raw
        if let kickoff { item[LibraryEntry.kickoffKey] = ISODate.string(kickoff) }
        item["removed"] = !inLibrary
        item["temp"] = false
        item["_mtime"] = ISODate.string(now)
        return item
    }

    /// Removes a title from Continue Watching (stremio-core's RewindLibraryItem-style dismiss).
    static func dismissFromContinueWatching(_ raw: [String: Any], now: Date = Date()) -> [String: Any] {
        var item = raw
        var state = item["state"] as? [String: Any] ?? [:]
        state["timeOffset"] = 0
        item["state"] = state
        item[LibraryEntry.dismissedKey] = ISODate.string(now)
        item["_mtime"] = ISODate.string(now)
        return item
    }
}

/// What My List shows, shared by iPhone, iPad and Apple TV. The views work it out once per redraw from
/// AppModel's cached, sorted My List instead of filtering and sorting the whole library several times.
enum MyListRules {
    /// The type filter in effect: a type with no saved titles left (its last one was just removed) falls back
    /// to "all", so the menu always has a valid choice and the remaining titles stay on screen.
    static func activeFilter(_ filter: String, types: [String]) -> String {
        filter == "all" || types.contains(filter) ? filter : "all"
    }

    /// The titles to show. `saved` is already newest-added first, so "Recently Added" needs no sorting.
    static func items(_ saved: [LibraryEntry], filter: String, sort: String) -> [LibraryEntry] {
        let list = filter == "all" ? saved : saved.filter { $0.type == filter }
        switch sort.lowercased() {
        case "a–z": return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case "recently added": return list
        default: return list.sorted { $0.sortDate > $1.sortDate }
        }
    }
}

/// In-memory refresh protection. Only the latest confirmed edit per title matters.
/// A profile can sign in again while a save from its previous session is finishing.
struct LibraryWriteState {
    struct Key: Hashable {
        let session: String
        let profile: String?
        let title: String
    }

    private var pending: [Key: Int] = [:]
    private var confirmed: [Key: String] = [:]

    mutating func begin(_ key: Key) { pending[key, default: 0] += 1 }

    mutating func end(_ key: Key) {
        guard let count = pending[key] else { return }
        pending[key] = count > 1 ? count - 1 : nil
    }

    mutating func confirm(_ key: Key, stamp: String) { confirmed[key] = stamp }

    func shouldKeep(_ key: Key, stamp: String?) -> Bool {
        if pending[key] != nil { return true }
        guard let stamp else { return false }
        return confirmed[key] == stamp
    }
}
