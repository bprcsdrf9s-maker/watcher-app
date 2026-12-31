import Foundation

var failures = 0
var passes = 0
func check(_ ok: Bool, _ name: String, file: StaticString = #file, line: UInt = #line) {
    if ok { passes += 1 } else { failures += 1; print("FAIL [\(line)] \(name)") }
}

func meta(_ json: [String: Any]) -> MetaItem {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(MetaItem.self, from: data)
}
func event(_ json: [String: Any]) -> WatcherEvent {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(WatcherEvent.self, from: data)
}
func iso(_ d: Date) -> String { ISODate.string(d) }

// MARK: 01 Episodes without seasons

do {
    // Two episodes, no season numbers.
    let m = meta(["id": "tt9", "type": "series", "name": "Show",
                  "videos": [["id": "tt9:a", "title": "Pilot", "episode": 1],
                             ["id": "tt9:b", "title": "Second", "episode": 2]]])
    check(m.hasEpisodes, "two unnumbered videos count as episodes")
    check(m.seasons == [MetaItem.unnumberedSeason], "one group for unnumbered episodes, got \(m.seasons)")
    check(m.seasonName(m.seasons[0]) == "Episodes", "named Episodes")
    let resume = m.continueEpisode(entry: nil)
    let opening = m.openingSeason(resume: resume, unclear: [])
    check(opening == MetaItem.unnumberedSeason, "page opens on the Episodes group, got \(opening)")
    check(m.videos(inSeason: opening).map(\.id) == ["tt9:a", "tt9:b"], "both listed in order")
    check(m.shownSeason(1) == MetaItem.unnumberedSeason, "the default Season 1 falls back to a real group")
    check(m.videos(inSeason: m.shownSeason(1)).count == 2, "both visible even before the choice is made")
    check(m.playTarget(for: "first", entry: nil)?.video?.id == "tt9:a", "Play starts the first one")
    check(m.video(after: "tt9:a")?.id == "tt9:b", "Next Episode works inside the group")
}

do {
    // Mixed: numbered season, an unnumbered entry, and a special.
    let m = meta(["id": "tt8", "type": "series", "name": "Mixed",
                  "videos": [["id": "s1e2", "title": "Two", "season": 1, "episode": 2],
                             ["id": "loose", "title": "Behind the scenes"],
                             ["id": "s1e1", "title": "One", "season": 1, "episode": 1],
                             ["id": "sp1", "title": "Holiday", "season": 0, "episode": 1],
                             ["id": "s2e1", "title": "Three", "season": 2, "episode": 1]]])
    check(m.seasons == [1, 2, MetaItem.unnumberedSeason, 0], "menu order, got \(m.seasons)")
    check(m.seasons.map(m.seasonName) == ["Season 1", "Season 2", "More Episodes", "Specials"], "menu names \(m.seasons.map(m.seasonName))")
    var seen: [String] = []
    for s in m.seasons { seen += m.videos(inSeason: s).map(\.id) }
    check(seen.sorted() == m.videos.map(\.id).sorted() && Set(seen).count == seen.count, "every episode exactly once: \(seen)")
    check(m.videos(inSeason: 1).map(\.id) == ["s1e1", "s1e2"], "season 1 in order")
    check(m.videos(inSeason: 0).map(\.id) == ["sp1"], "explicit season 0 stays Specials")
    check(m.videos(inSeason: MetaItem.unnumberedSeason).map(\.id) == ["loose"], "unnumbered entry selectable")
    check(m.openingSeason(resume: m.continueEpisode(entry: nil), unclear: []) == 1, "opens on Season 1")
    check(m.video(after: "s1e2")?.id == "s2e1", "season to season")
    check(m.video(after: "s2e1") == nil, "never rolls from the seasons into extras")
    check(m.continueEpisode(entry: nil)?.id == "s1e1", "first regular episode")
    check(m.shownSeason(7) == 1, "an unknown choice shows the first group")
}

do {
    let one = meta(["id": "tt7", "type": "series", "name": "One",
                    "videos": [["id": "tt7:x", "title": "Only"]]])
    check(one.hasEpisodes, "a series with one unnumbered episode lists it")
    check(one.playTarget(for: "first", entry: nil)?.video?.id == "tt7:x", "and can play it")
    let movie = meta(["id": "tt6", "type": "movie", "name": "Film", "videos": [["id": "tt6", "title": "Film"]]])
    check(!movie.hasEpisodes, "a movie with one video is still a movie")
    let specialsOnly = meta(["id": "tt5", "type": "series", "name": "S",
                             "videos": [["id": "a", "season": 0, "episode": 1], ["id": "b", "season": 0, "episode": 2]]])
    check(specialsOnly.seasons == [0] && specialsOnly.seasonName(0) == "Specials", "specials only")
    check(specialsOnly.videos(inSeason: specialsOnly.shownSeason(1)).count == 2, "specials-only show both")
}

// MARK: 02 Postponed games

do {
    let now = Date()
    let tenAgo = now.addingTimeInterval(-600)
    let almostTenAgo = now.addingTimeInterval(-599)
    let later = now.addingTimeInterval(7200)
    let card = event(["status": "live", "startTime": iso(tenAgo)])
    check(card.live && card.readyToPlay, "card says live")

    // First details: Postponed.
    let first = WatcherEvent.merged(event(["status": "Postponed", "startTime": iso(tenAgo)]), card)!
    check(first.off && !first.readyToPlay && first.offStatus == "Postponed", "postponed stands over the card")
    // What the page reads (details merged over the card again).
    check(WatcherEvent.merged(first, card)?.readyToPlay == false, "page view stays blocked")

    // Check Again: TBD with a slightly different, already passed time.
    let tbd = WatcherEvent.merged(event(["status": "TBD", "startTime": iso(almostTenAgo)]), first)!
    check(tbd.off && !tbd.readyToPlay, "TBD + edited past time keeps Postponed")
    check(WatcherEvent.merged(tbd, card)?.readyToPlay == false, "and the page stays blocked")
    // No status, slightly different past time.
    let bare = WatcherEvent.merged(event(["startTime": iso(now.addingTimeInterval(-1))]), first)!
    check(bare.off && !bare.readyToPlay, "a bare past time keeps Postponed")
    // TBD and no time.
    let none = WatcherEvent.merged(event(["status": "TBD"]), first)!
    check(none.off && !none.readyToPlay, "TBD with no time keeps Postponed")
    // "Not live" flag with a past time.
    let flagged = WatcherEvent.merged(event(["isLive": false, "startTime": iso(almostTenAgo)]), first)!
    check(flagged.off, "a not-live flag isn't a restart")
    // The same old future time again isn't a reschedule.
    let offFuture = WatcherEvent.merged(event(["status": "postponed", "startTime": iso(later)]), card)!
    let sameFuture = WatcherEvent.merged(event(["status": "TBD", "startTime": iso(later)]), offFuture)!
    check(sameFuture.off, "same time again keeps Postponed")

    // A confirmed future reschedule: countdown.
    let moved = WatcherEvent.merged(event(["status": "scheduled", "startTime": iso(later)]), first)!
    check(!moved.off && moved.startsLater && !moved.readyToPlay, "future reschedule shows a countdown")
    check(WatcherEvent.merged(moved, card)?.startsLater == true, "page view counts down too")
    // Explicit live.
    let live = WatcherEvent.merged(event(["status": "live"]), first)!
    check(live.live && live.readyToPlay, "explicit live can launch")
    // Another stop status.
    let canceled = WatcherEvent.merged(event(["status": "Canceled", "startTime": iso(almostTenAgo)]), first)!
    check(canceled.off && canceled.offStatus == "Canceled", "a new stop status replaces the old one")
    // Not stopped before: the normal fill-in rule still works.
    let filled = WatcherEvent.merged(event(["title": "x"]), WatcherEvent.merged(nil, card))!
    check(filled.live, "a details answer with nothing in it keeps the card's live")
}

// MARK: 03 Restart rule

do {
    for (position, clears) in [(0.0, true), (2.0, true), (4.9, true), (5.0, false), (61.0, false)] {
        let local = ProgressRules.localResume(position: position, duration: 3000)
        let reset = ProgressRules.clearsOnClose(established: true, position: position)
        check(reset == clears, "close at \(position): clears \(clears)")
        check((local == nil) == clears, "close at \(position): device copy cleared \(clears)")
        // The upload: a periodic save happened at 3 s first, then the close.
        let server: [String: Any] = ["_id": "tt1", "type": "movie", "name": "M",
                                     "state": ["video_id": "tt1", "timeOffset": 1_800_000, "duration": 3_000_000]]
        let periodic = ProgressRules.apply(to: server, videoId: "tt1", positionMs: 3000, durationMs: 3_000_000,
                                           watchedMs: 3000, closing: false, nextVideoId: nil)
        let closed = ProgressRules.apply(to: periodic, videoId: "tt1", positionMs: UInt64(position * 1000),
                                         durationMs: 3_000_000, watchedMs: 0, closing: true, nextVideoId: nil,
                                         resetToStart: reset)
        let entry = LibraryEntry(closed)!
        check((entry.timeOffset == 0) == clears, "close at \(position): Stremio cleared \(clears) (got \(entry.timeOffset))")
        check(entry.isInContinueWatching == !clears, "close at \(position): Continue Watching \(!clears)")
        let resumes = ProgressRules.resumable(milliseconds: entry.timeOffset)
        check(resumes == !clears, "close at \(position): other device offers Resume \(!clears)")
        // The device's own copy and Stremio agree.
        check((local.map(ProgressRules.resumable(seconds:)) ?? false) == resumes, "close at \(position): both devices agree")
    }
    // A failed startup (never played, no confirmed seek) clears nothing.
    check(!ProgressRules.clearsOnClose(established: false, position: 0), "failed startup keeps the old point")
    check(!ProgressRules.clearsOnClose(established: false, position: 2), "failed startup keeps the old point (2 s)")
    // Past the credits still clears.
    check(ProgressRules.localResume(position: 2900, duration: 3000) == nil, "credits clear the device copy")
    // Old 2-second saves from before this build aren't offered as Resume.
    check(!ProgressRules.resumable(milliseconds: 2000), "2,000 ms isn't Resume")
    check(ProgressRules.resumable(milliseconds: 5000), "5,000 ms is Resume")
}

// MARK: 05 Main button

do {
    let now = Date()
    let partway: (StreamTarget) -> Bool = { _ in true }
    let fromStart: (StreamTarget) -> Bool = { _ in false }

    // A future game.
    let game = meta(["id": "ev1", "type": "sports", "name": "A vs B", "startTime": iso(now.addingTimeInterval(3600))])
    let g = game.mainAction(requested: game.mainRequest(entry: nil), entry: nil, event: game.event,
                            episodesPending: false, detailsFailed: false, startsPartway: fromStart)
    check(g == .viewDetails && !g.autoplays, "future game shows View Details and doesn't autoplay")
    let postponed = meta(["id": "ev2", "type": "sports", "name": "C vs D", "status": "Postponed"])
    check(postponed.mainAction(requested: "ev2", entry: nil, event: postponed.event, episodesPending: false,
                               detailsFailed: false, startsPartway: fromStart) == .viewDetails, "postponed: View Details")
    let unknown = meta(["id": "ev3", "type": "sports", "name": "E vs F"])
    check(unknown.mainAction(requested: "ev3", entry: nil, event: unknown.event, episodesPending: false,
                             detailsFailed: false, startsPartway: fromStart) == .viewDetails, "no status: View Details")
    let live = meta(["id": "ev4", "type": "sports", "name": "G vs H", "status": "live"])
    check(live.mainAction(requested: "ev4", entry: nil, event: live.event, episodesPending: false,
                          detailsFailed: false, startsPartway: fromStart) == .watchLive, "live: Watch Live")
    // Details newer than the card: the card said live, the details say postponed.
    let merged = WatcherEvent.merged(event(["status": "postponed"]), live.event)
    check(live.mainAction(requested: "ev4", entry: nil, event: merged, episodesPending: false,
                          detailsFailed: false, startsPartway: fromStart) == .viewDetails, "details postpone a live card")

    // A partially watched series whose episodes haven't loaded.
    let raw: [String: Any] = ["_id": "tt3", "type": "series", "name": "Series", "removed": false, "temp": false,
                              "state": ["video_id": "tt3:1:4", "timeOffset": 1_200_000, "duration": 2_600_000,
                                        "lastWatched": iso(now)]]
    let entry = LibraryEntry(raw)!
    // Watching a title again after taking it out of My List: back in Continue Watching, still not in My List.
    let gone = ProgressRules.setInLibrary(raw, false)
    let again = LibraryEntry(ProgressRules.apply(to: gone, videoId: "tt3:1:4", positionMs: 600_000, durationMs: 2_600_000,
                                                 watchedMs: 15_000, closing: false, nextVideoId: nil))!
    check(!LibraryEntry(gone)!.isInContinueWatching && again.isInContinueWatching && !again.isInLibrary,
          "removed from My List, then watched: in Continue Watching")
    let saved = LibraryEntry(ProgressRules.apply(to: raw, videoId: "tt3:1:4", positionMs: 600_000, durationMs: 2_600_000,
                                                 watchedMs: 15_000, closing: false, nextVideoId: nil))!
    check(saved.isInContinueWatching && saved.isInLibrary, "a saved title stays in My List while it's watched")
    // Numbers no season or episode can have: the video keeps its place in the list, without them.
    let wild = meta(["id": "tt9", "type": "series", "name": "Wild",
                     "videos": [["id": "a", "season": 1e300, "episode": -1e30], ["id": "b", "season": 2.0, "episode": "3"]]])
    check(wild.videos.count == 2 && wild.videos.last?.season == 2 && wild.videos.last?.episode == 3,
          "a number too big for the app is left out")
    let bare = meta(["id": "tt3", "type": "series", "name": "Series", "description": "Has a summary"])
    let requested = bare.mainRequest(entry: entry)
    check(requested == "tt3:1:4", "asks for the saved episode")
    let pending = bare.mainAction(requested: requested, entry: entry, event: nil, episodesPending: true,
                                  detailsFailed: false, startsPartway: { $0.resumeLookupIds.contains("tt3:1:4") })
    check(pending == .resume, "loading: Resume by the saved episode, got \(pending)")
    let failed = bare.mainAction(requested: requested, entry: entry, event: nil, episodesPending: false,
                                 detailsFailed: true, startsPartway: partway)
    check(failed == .viewDetails, "lookup failed: View Details")
    // Loaded: the saved episode is there.
    let loaded = meta(["id": "tt3", "type": "series", "name": "Series",
                       "videos": [["id": "tt3:1:3", "season": 1, "episode": 3], ["id": "tt3:1:4", "season": 1, "episode": 4]]])
    let l = loaded.mainAction(requested: requested, entry: entry, event: nil, episodesPending: false,
                              detailsFailed: false, startsPartway: { $0.video?.id == "tt3:1:4" })
    check(l == .resume, "loaded: Resume S1 E4")
    // Two possible matches (the addon renamed the episodes and two share S1 E4).
    let renamed = meta(["id": "tt3", "type": "series", "name": "Series",
                        "videos": [["id": "new-a", "season": 1, "episode": 4], ["id": "new-b", "season": 1, "episode": 4]]])
    let r = renamed.mainAction(requested: requested, entry: entry, event: nil, episodesPending: false,
                               detailsFailed: false, startsPartway: partway)
    check(r == .chooseEpisode && r.autoplays, "two matches: Choose Episode (the page asks which)")
    check(renamed.playTarget(for: requested, entry: entry) == nil && renamed.episodeMatches(savedAs: requested).count == 2,
          "and Select finds no single episode, so it asks")
    // A new series, nothing saved.
    let fresh = loaded.mainAction(requested: loaded.mainRequest(entry: nil), entry: nil, event: nil,
                                  episodesPending: false, detailsFailed: false, startsPartway: fromStart)
    check(fresh == .play, "new series: Play")
    // A movie.
    let movie = meta(["id": "tt4", "type": "movie", "name": "Film"])
    check(movie.mainAction(requested: "tt4", entry: nil, event: nil, episodesPending: false, detailsFailed: false,
                           startsPartway: partway) == .resume, "movie with a saved point: Resume")
}

// MARK: Rescheduled games keep their new time

do {
    // The details arrived three hours ago; the new start time was an hour after that, so it has now passed.
    let t0 = Date().addingTimeInterval(-10800)
    let oldTime = t0.addingTimeInterval(-600)
    let newTime = t0.addingTimeInterval(3600)
    let card = event(["status": "Postponed", "startTime": iso(oldTime)])
    // Details arrive while the new time is still ahead: accepted.
    let moved = WatcherEvent.merged(event(["status": "scheduled", "startTime": iso(newTime)]), card, now: t0)!
    check(!moved.off && moved.confirmedKickoff, "reschedule accepted and marked")
    // Now the page (or Home) merges the stored status with the old card again.
    let later = Date()
    let again = WatcherEvent.merged(moved, card, now: later)!
    check(!again.off && again.kickoff == moved.kickoff, "still rescheduled after its time arrives, not Postponed again")
    check(again.kickoff! <= later && again.readyToPlay, "and ready to play once its time has come")
    // Check Again then repeats the new time with an unknown status: still rescheduled, even merged with the card.
    let repeatAnswer = WatcherEvent.merged(event(["status": "TBD", "startTime": iso(newTime)]), again, now: later)!
    check(!repeatAnswer.off && repeatAnswer.confirmedKickoff, "a repeat of the new time keeps it")
    check(WatcherEvent.merged(repeatAnswer, card, now: later)?.off == false, "and the old card can't bring Postponed back")
    // An answer without a time keeps it too.
    let noTime = WatcherEvent.merged(event(["status": "TBD"]), again, now: later)!
    check(!noTime.off && WatcherEvent.merged(noTime, card, now: later)?.off == false, "an answer without a time keeps it")
    // It can still be postponed again.
    let postponedAgain = WatcherEvent.merged(event(["status": "Postponed"]), again, now: later)!
    check(postponedAgain.off && !postponedAgain.confirmedKickoff, "a new Postponed stands")
    // The old one-second edit is still refused, at any later merge.
    let edit = WatcherEvent.merged(event(["status": "TBD", "startTime": iso(oldTime.addingTimeInterval(1))]), card, now: t0)!
    check(edit.off && !edit.confirmedKickoff, "a past one-second edit isn't a reschedule")
    check(WatcherEvent.merged(edit, card, now: later)?.off == true, "and stays blocked later")
}

// MARK: Series with no episodes after loading

do {
    let bare = meta(["id": "tt11", "type": "series", "name": "Empty"])
    let a = bare.mainAction(requested: "first", entry: nil, event: nil, episodesPending: false,
                            detailsFailed: false, startsPartway: { _ in false })
    check(a == .viewDetails, "loaded with no episodes: View Details, not a stuck Play")
    let p = bare.mainAction(requested: "first", entry: nil, event: nil, episodesPending: true,
                            detailsFailed: false, startsPartway: { _ in false })
    check(p == .play, "while loading: Play (checked again when the list arrives)")
}

// MARK: My List

do {
    func item(_ id: String, _ type: String, _ name: String, added: Double, watched: Double?) -> LibraryEntry {
        var state: [String: Any] = ["timeOffset": 0]
        if let watched { state["lastWatched"] = iso(Date(timeIntervalSince1970: watched)) }
        return LibraryEntry(["_id": id, "type": type, "name": name, "removed": false, "temp": false,
                             "_mtime": iso(Date(timeIntervalSince1970: added)), "state": state])!
    }
    // Newest added first, as AppModel keeps it.
    let saved = [item("s1", "series", "Zebra Show", added: 300, watched: 100),
                 item("m1", "movie", "apple Film", added: 200, watched: 400),
                 item("m2", "movie", "Banana Film", added: 100, watched: nil)]
    check(MyListRules.activeFilter("movie", types: ["series", "movie"]) == "movie", "a present type stays")
    check(MyListRules.activeFilter("movie", types: ["series"]) == "all", "a removed type falls back to All")
    check(MyListRules.items(saved, filter: "movie", sort: "A–Z").map(\.id) == ["m1", "m2"], "filter and A–Z")
    check(MyListRules.items(saved, filter: "all", sort: "Recently Added").map(\.id) == ["s1", "m1", "m2"], "recently added keeps order")
    check(MyListRules.items(saved, filter: "all", sort: "Recently added").map(\.id) == ["s1", "m1", "m2"], "either spelling")
    check(MyListRules.items(saved, filter: "all", sort: "Last watched").map(\.id).first == "m1", "last watched first")
    // Removing the last movie while filtering by movies: the show is still reachable.
    let afterRemove = [saved[0]]
    var seen = Set<String>()
    let types = afterRemove.compactMap { seen.insert($0.type).inserted ? $0.type : nil }
    let active = MyListRules.activeFilter("movie", types: types)
    check(active == "all" && MyListRules.items(afterRemove, filter: active, sort: "A–Z").map(\.id) == ["s1"],
          "last movie removed: the saved show shows under All")
}

// MARK: Debrid "not cached yet" clips

do {
    check(ProgressRules.isPlaceholderClip(duration: 29, isLive: false, isTitle: true), "a 29-second clip for a movie is the placeholder")
    check(!ProgressRules.isPlaceholderClip(duration: 5400, isLive: false, isTitle: true), "a real movie isn't")
    check(!ProgressRules.isPlaceholderClip(duration: 29, isLive: true, isTitle: true), "live games are never judged by length")
    check(!ProgressRules.isPlaceholderClip(duration: 29, isLive: false, isTitle: false), "local files are never judged by length")
    check(!ProgressRules.isPlaceholderClip(duration: 0, isLive: false, isTitle: true), "an unknown length isn't a placeholder")
}

// MARK: Picking streams by the real file

do {
    func stream(_ name: String, _ url: String, file: String? = nil) -> StreamItem {
        var json: [String: Any] = ["name": name, "description": name, "url": url]
        if let file { json["behaviorHints"] = ["filename": file] }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(StreamItem.self, from: data)
    }
    func video(_ codec: String, _ tag: String = "", w: Int, h: Int, _ transfer: ProbedFile.Transfer = .sdr,
               dv: Int? = nil, compat: Int? = nil) -> ProbedFile.Video {
        ProbedFile.Video(codec: codec, tag: tag, width: w, height: h, transfer: transfer, dvProfile: dv, dvCompatibility: compat)
    }
    let mkv = "matroska,webm", mp4 = "mov,mp4,m4a,3gp,3g2,mj2"
    let eac3 = ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil)
    let truehd = ProbedFile.Audio(codec: "truehd", channels: 8, profile: nil)
    let aac = ProbedFile.Audio(codec: "aac", channels: 2, profile: nil)

    // Which player can show it.
    let hvc1 = ProbedFile(container: mp4, duration: 7200, size: 9_000_000_000, video: video("hevc", "hvc1", w: 3840, h: 2160, .pq), audio: [eac3])
    let hev1 = ProbedFile(container: mp4, duration: 7200, size: 9_000_000_000, video: video("hevc", "hev1", w: 3840, h: 2160, .pq), audio: [eac3])
    check(hvc1.appleCanPlay(hardwareAV1: false), "HEVC stored as hvc1 in MP4: Apple's player")
    check(!hev1.appleCanPlay(hardwareAV1: false) && hev1.showsPicture(hardwareAV1: false), "hev1 in MP4: mpv, picture shows")
    let mkvFile = ProbedFile(container: mkv, duration: 7200, size: 1, video: video("h264", w: 1920, h: 1080), audio: [aac])
    check(!mkvFile.appleCanPlay(hardwareAV1: true), "MKV always goes to mpv")
    let mp4TrueHD = ProbedFile(container: mp4, duration: 7200, size: 1, video: video("h264", "avc1", w: 1920, h: 1080), audio: [truehd])
    check(!mp4TrueHD.appleCanPlay(hardwareAV1: true), "MP4 with only TrueHD sound: mpv (Apple would be silent)")
    let av1 = ProbedFile(container: mp4, duration: 7200, size: 1, video: video("av1", "av01", w: 3840, h: 2160), audio: [aac])
    check(!av1.appleCanPlay(hardwareAV1: false) && !av1.showsPicture(hardwareAV1: false), "AV1 without a hardware decoder")
    check(av1.appleCanPlay(hardwareAV1: true), "AV1 with a hardware decoder: Apple's player")

    // Dolby Vision, from the real profile.
    let p7 = ProbedFile(container: mkv, duration: 7200, size: 1, video: video("hevc", w: 3840, h: 2160, .pq, dv: 7, compat: 6), audio: [truehd])
    check(p7.showsPicture(hardwareAV1: true) && p7.hdrRank(saysHDR10Plus: false) == 3, "a Blu-ray's DV (profile 7) plays as its HDR10 picture")
    let p8 = ProbedFile(container: mkv, duration: 7200, size: 1, video: video("hevc", w: 3840, h: 2160, .pq, dv: 8, compat: 1), audio: [eac3])
    check(p8.showsPicture(hardwareAV1: true) && p8.hdrRank(saysHDR10Plus: false) == 5, "DV profile 8 with HDR10 base: shows, top HDR")
    let p5mkv = ProbedFile(container: mkv, duration: 7200, size: 1, video: video("hevc", w: 3840, h: 2160, .unknown, dv: 5, compat: 0), audio: [eac3])
    check(!p5mkv.showsPicture(hardwareAV1: true) && p5mkv.hdrRank(saysHDR10Plus: false) == 2, "DV profile 5 in MKV: wrong colors in mpv")
    let p5mp4 = ProbedFile(container: mp4, duration: 7200, size: 1, video: video("hevc", "dvh1", w: 3840, h: 2160, .unknown, dv: 5, compat: 0), audio: [eac3])
    check(p5mp4.showsPicture(hardwareAV1: true), "DV profile 5 in MP4 (dvh1): Apple's player shows it")
    check(hvc1.hdrRank(saysHDR10Plus: true) == 4 && hvc1.hdrRank(saysHDR10Plus: false) == 3, "HDR10, lifted to HDR10+ only by the description")
    check(mkvFile.hdrRank(saysHDR10Plus: true) == 1, "an SDR file stays SDR whatever it says")
    let unknownHDR = ProbedFile(container: mp4, duration: 7200, size: 1, video: video("hevc", "hvc1", w: 3840, h: 2160, .unknown), audio: [eac3])
    check(unknownHDR.hdrRank(saysHDR10Plus: false) == nil, "a header that doesn't say leaves HDR to the description")

    // Sound.
    check(ProbedFile(container: mkv, duration: 1, size: 1, video: nil, audio: [truehd]).audioRank(labelRank: 6) == 10, "TrueHD + \"Atmos\" = TrueHD Atmos")
    let dts = ProbedFile.Audio(codec: "dts", channels: 6, profile: nil)
    check(ProbedFile(container: mkv, duration: 1, size: 1, video: nil, audio: [dts]).audioRank(labelRank: 7) == 7, "DTS + \"DTS-HD MA\" = DTS-HD MA")
    check(ProbedFile(container: mkv, duration: 1, size: 1, video: nil, audio: [eac3]).audioRank(labelRank: 10) == 4, "a TrueHD claim on a DD+ file is ignored")
    check(ProbedFile(container: mkv, duration: 1, size: 1, video: nil, audio: [aac, truehd]).channelsRank() == 3, "tracks that name no language: the best one plays")

    // Size, frame and placeholder.
    let cropped = ProbedFile(container: mkv, duration: 7200, size: 1, video: video("hevc", w: 3840, h: 1600), audio: [])
    check(cropped.heightClass == 2160, "a cropped 3840x1600 film is 4K")
    let clip = ProbedFile(container: mp4, duration: 29, size: 2_000_000, video: video("h264", "avc1", w: 1280, h: 720), audio: [aac])
    check(clip.isPlaceholderClip(isTitle: true, isLive: false), "a 29-second clip is the debrid placeholder")

    // A stream that wasn't ready is asked again a few minutes later; a file that was read stays known.
    check(ProbeOutcome.file(hvc1).goodFor == .infinity && ProbeOutcome.file(clip).goodFor < 600
          && ProbeOutcome.unplayable.goodFor < 600 && ProbeOutcome.busy.goodFor < 600, "only a real file is remembered for good")

    // Subtitles on: Apple's player only keeps a file that has them itself, or that only it can show.
    var spanish = hvc1, english = hvc1, alone = p5mp4
    spanish.subtitles = ["spa"]; english.subtitles = ["spa", "eng"]; alone.subtitles = []
    check(!hvc1.appleSuitsSubtitles(languages: "en,eng", hardwareAV1: true)
          && !spanish.appleSuitsSubtitles(languages: "en,eng", hardwareAV1: true), "subtitles from an addon: the Universal Engine")
    check(english.appleSuitsSubtitles(languages: "en,eng", hardwareAV1: true)
          && spanish.appleSuitsSubtitles(languages: "es", hardwareAV1: true), "the file's own subtitles: Apple's player")
    check(alone.appleSuitsSubtitles(languages: "en,eng", hardwareAV1: true), "a picture only Apple's player shows stays there")

    // Ranking: what the file is beats what it says.
    let claims4K = stream("Torrentio\n4K HDR10 Remux TrueHD Atmos 7.1", "https://a.example/1.mkv", file: "Movie.2160p.Remux.mkv")
    let modest = stream("Comet\n1080p WEB-DL DDP5.1", "https://b.example/2.mkv", file: "Movie.1080p.WEB-DL.mkv")
    let really1080 = ProbedFile(container: mkv, duration: 7200, size: 3_000_000_000, video: video("h264", w: 1920, h: 1080), audio: [eac3])
    let really4K = ProbedFile(container: mkv, duration: 7200, size: 20_000_000_000, video: video("hevc", w: 3840, h: 2160, .pq, dv: 8, compat: 1), audio: [eac3])
    check(BestStream.pick([claims4K, modest]) == claims4K, "by descriptions alone the 4K claim wins")
    let audioOnly = ProbedFile(container: mkv, duration: 7200, size: 20_000_000, video: nil, audio: [aac])
    let playlist = ProbedFile(container: "hls", duration: 7200, size: 0, video: nil, audio: [aac])
    check(audioOnly.audioOnlyFile, "indexed audio-only file")
    check(!playlist.audioOnlyFile, "incomplete playlist is not conclusive")
    check(!really4K.audioOnlyFile, "real picture accepted")
    check(!BestStream.isStrong(claims4K, target: 2160, probe: audioOnly), "audio only cannot start video early")
    check(BestStream.pick([claims4K, modest], probe: { $0.url == claims4K.url ? audioOnly : nil }) == modest,
          "audio-only file loses to a likely picture")
    let swapped: (StreamItem) -> ProbedFile? = { $0.url == claims4K.url ? really1080 : really4K }
    check(BestStream.pick([claims4K, modest], probe: swapped) == modest, "when the files say otherwise, the real 4K file wins")
    let onlyB: (StreamItem) -> ProbedFile? = { $0.url == modest.url ? really1080 : nil }
    check(BestStream.pick([claims4K, modest], probe: onlyB) == modest, "a file that was opened and checked beats one that wasn't")
    let onlyP5: (StreamItem) -> ProbedFile? = { $0.url == claims4K.url ? p5mkv : nil }
    check(BestStream.pick([claims4K, modest], probe: onlyP5) == modest, "a known picture risk loses to a compatible label")
    check(BestStream.pick([claims4K], probe: onlyP5) == claims4K, "last remaining choice survives")
    let p5Claim: (StreamItem) -> ProbedFile? = { $0.url == claims4K.url ? p5mkv : really1080 }
    check(BestStream.pick([claims4K, modest], probe: p5Claim) == modest, "a real DV profile 5 MKV loses to one that shows its picture")
    let p7Claim: (StreamItem) -> ProbedFile? = { $0.url == claims4K.url ? p7 : really1080 }
    check(BestStream.pick([claims4K, modest], probe: p7Claim) == claims4K, "a 4K Blu-ray copy with DV profile 7 beats a 1080p file")
    check(BestStream.isStrong(modest, target: 2160, probe: really4K) == true, "strong by the real 4K frame")

    // Ranking for the best picture: HDR or not, then the source, then the HDR format, then size, then sound.
    let remuxHDR10 = stream("Torrentio\n4k HDR", "https://c.example/3.mkv", file: "Movie.2160p.UHD.BluRay.REMUX.HDR10.TrueHD.7.1.Atmos.mkv 62 GB")
    let webDV = stream("Torrentio\n4k DV | HDR", "https://d.example/4.mkv", file: "Movie.2160p.WEB-DL.DV.HDR.DDP5.1.H.265.mkv 16 GB")
    check(BestStream.pick([webDV, remuxHDR10]) == remuxHDR10, "a 4K HDR10 remux beats a 4K Dolby Vision web copy")
    let sdrRemux = stream("Torrentio\n4k", "https://e.example/5.mkv", file: "Movie.2160p.BluRay.REMUX.HEVC.TrueHD.7.1.mkv 55 GB")
    let hdrWeb = stream("Torrentio\n4k HDR", "https://f.example/6.mkv", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265.mkv 16 GB")
    check(BestStream.pick([sdrRemux, hdrWeb]) == hdrWeb, "any HDR beats SDR before the source counts")
    let bigWeb = stream("Torrentio\n4k HDR", "https://g.example/7.mkv", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265-A.mkv 28 GB")
    let atmosWeb = stream("Torrentio\n4k HDR", "https://h.example/8.mkv", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.Atmos.H.265-B.mkv 12 GB")
    check(BestStream.pick([atmosWeb, bigWeb]) == bigWeb, "a much bigger file (more bitrate) beats better sound")
    let nearWeb = stream("Torrentio\n4k HDR", "https://i.example/9.mkv", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265-A.mkv 21 GB")
    let nearAtmos = stream("Torrentio\n4k HDR", "https://j.example/10.mkv", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.Atmos.H.265-B.mkv 20 GB")
    check(BestStream.pick([nearWeb, nearAtmos]) == nearAtmos, "files within 25% count as the same bitrate; sound decides")
    let seam = stream("4k HDR", "https://files.example/one", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265.mkv 21.81 GB")
    let seamAtmos = stream("4k HDR", "https://files.example/two", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.Atmos.H.265.mkv 21.80 GB")
    check(BestStream.pick([seam, seamAtmos]) == seamAtmos && BestStream.pick([seamAtmos, seam]) == seamAtmos,
          "a logarithmic boundary must not defeat Atmos for nearly equal files")
    let exact = stream("4k HDR", "https://files.example/three", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265.mkv 25 GB")
    check(BestStream.pick([exact, nearAtmos]) == nearAtmos, "20 vs 25 includes the boundary")
    check(BestStream.pick([nearAtmos, exact, bigWeb]) == bigWeb && BestStream.pick([bigWeb, nearAtmos, exact]) == bigWeb,
          "a chain of near sizes cannot push a much smaller file into the final group")
    check(BestStream.pick([]) == nil, "no streams has no best match")
    // Inspect promising late arrivals, but require real evidence before replacing a checked file.
    check(BestStream.ranked([modest, claims4K], probe: onlyB, unread: { onlyB($0) == nil }).first == claims4K,
          "a checked 1080p file cannot keep a late 4K candidate out of the probe queue")
    let four = (1...4).map { stream("1080p WEB-DL", "https://later.example/\($0)") }
    let late = four + [remuxHDR10]
    let initially: (StreamItem) -> ProbedFile? = { $0.id == remuxHDR10.id ? nil : really1080 }
    check(BestStream.pick(late, probe: initially) == four.first &&
          BestStream.ranked(late, probe: initially, unread: { initially($0) == nil }).first == remuxHDR10,
          "four early confirmations leave room to inspect a better picture")
    var good = really4K
    good.audio = [truehd]
    check(BestStream.pick(late, probe: { $0.id == remuxHDR10.id ? good : really1080 }) == remuxHDR10,
          "the later remux wins after verification")
    check(!BestStream.canStartEarly(webDV, target: 2160, probe: really4K, after: 1.5) &&
          !BestStream.canStartEarly(remuxHDR10, target: 2160, probe: nil, after: 4.5) &&
          BestStream.canStartEarly(remuxHDR10, target: 2160, probe: good, after: 1.5),
          "a quick web response or unverified label waits for slower providers")
    var silent = good
    silent.audio = []
    check(silent.videoOnlyFile && !BestStream.isStrong(remuxHDR10, target: 2160, probe: silent),
          "a silent indexed file cannot advertise its way into a strong match")
    check(BestStream.pick([remuxHDR10, modest], probe: { $0.id == remuxHDR10.id ? silent : really1080 }) == modest,
          "real sound and picture beat a silent 4K file")
    var hls = silent
    hls.container = "hls"
    check(!hls.videoOnlyFile, "an incomplete playlist may have separate audio")
    var pqDV = p5mp4
    pqDV.video?.transfer = .pq
    check(pqDV.hdrRank(saysHDR10Plus: true) == 2, "DV-only PQ is not a DV plus HDR10 fallback")

    let enAAC = ProbedFile.Audio(codec: "aac", channels: 2, profile: nil, language: "eng")
    let enDDP = ProbedFile.Audio(codec: "eac3", channels: 6, profile: "Dolby Atmos", language: "en-US")
    let esHD = ProbedFile.Audio(codec: "truehd", channels: 8, profile: "Atmos", language: "spa", isDefault: true)
    let commentary = ProbedFile.Audio(codec: "truehd", channels: 8, profile: "Atmos", language: "en", isExtra: true)
    var mixed = really4K
    mixed.audio = [esHD, enAAC, commentary]
    let score = BestStream.Score(remuxHDR10, target: 2160, probe: mixed, languages: "en,eng")
    check(score.audio == 1 && score.channels == 1, "do not combine another language's Atmos and English stereo")
    check(!mixed.badges(description: "TrueHD Atmos", hardwareAV1: true, languages: "en").contains("Dolby Atmos"),
          "badges describe the selected soundtrack")
    check(mixed.playedAudio(languages: "es") == esHD && mixed.playedAudio(languages: "en") == enAAC,
          "choose the requested language and skip commentary")
    mixed.audio += [enDDP]
    let web = stream("Torrentio\n4k DV | HDR", "https://d.example/5.mkv", file: "Movie.2160p.WEB-DL.DV.HDR.DDP5.1.H.265.mkv 20 GB")
    check(BestStream.canStartEarly(web, target: 2160, probe: really4K, after: 3) &&
          !BestStream.canStartEarly(web, target: 2160, probe: nil, after: 3),
          "a strong file that was opened starts after three seconds, an unopened one waits")
    let two = stream("4k HDR", "https://two.example/1", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.H.265.mkv 20 GB")
    let twoAtmos = stream("4k HDR", "https://two.example/2", file: "Movie.2160p.WEB-DL.HDR10.DDP5.1.Atmos.H.265.mkv 20 GB")
    var inEs = really4K, inEn = really4K
    inEs.audio = [ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil, language: "spa")]
    inEn.audio = [ProbedFile.Audio(codec: "eac3", channels: 6, profile: "Dolby Atmos", language: "eng")]
    func both(_ s: StreamItem) -> ProbedFile? { s.id == two.id ? inEs : inEn }
    let inSpanish = BestStream.Score(two, target: 2160, probe: inEs, languages: "es,en")
    let inEnglish = BestStream.Score(twoAtmos, target: 2160, probe: inEn, languages: "es,en")
    let unlisted = BestStream.Score(twoAtmos, target: 2160, probe: inEn, languages: "fr,es")
    let secondChoice = BestStream.Score(two, target: 2160, probe: inEs, languages: "fr,es")
    check(secondChoice.languageFit > unlisted.languageFit &&
          unlisted.details.lexicographicallyPrecedes(secondChoice.details),
          "an unrequested original language cannot outrank the viewer's second choice on a picture tie")
    var unnamed = inEn
    unnamed.audio = unnamed.audio.map { .init(codec: $0.codec, channels: $0.channels, profile: $0.profile, language: "und") }
    check(BestStream.Score(twoAtmos, target: 2160, probe: unnamed, languages: "es,en").languageFit == inSpanish.languageFit,
          "sound that doesn't name its language isn't held back: it counts like the viewer's first")
    check(inSpanish.picture == inEnglish.picture && inEnglish.details.lexicographicallyPrecedes(inSpanish.details)
          && BestStream.pick([two, twoAtmos], probe: both) == twoAtmos,
          "between equal pictures the viewer's first language wins")
    var fallback = p5mp4
    fallback.audio = [ProbedFile.Audio(codec: "truehd", channels: 8, profile: nil, language: "eng"),
                      ProbedFile.Audio(codec: "aac", channels: 2, profile: nil, language: "eng")]
    check(fallback.appleLosesSound(languages: "en"), "an MP4 whose only track for Apple is stereo loses its TrueHD there")
    fallback.audio[1] = ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil, language: "eng")
    check(!fallback.appleLosesSound(languages: "en"), "Dolby Digital Plus 5.1 next to TrueHD is fine in Apple's player")
    fallback.audio[1].language = "ita"
    check(fallback.appleLosesSound(languages: "en"), "surround in another language isn't")
    let dubs = ProbedFile(container: mkv, duration: 7200, size: 1, video: nil, audio: [
        ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil, language: "eng"),
        ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil, language: "spa")])
    check(dubs.audioRank(labelRank: 6, languages: "en") == 6 && dubs.audioRank(labelRank: 6, languages: "es") == 4,
          "the description's Atmos is the first track's, not the dub's")
    check(mixed.playedAudio(languages: "en,es") == enDDP && mixed.playedAudio(languages: "es,en") == esHD,
          "the preferred language comes first, then the best real mix within it")
    var cleanAudio = really4K
    cleanAudio.audio = [enDDP]
    var competing = really4K
    competing.audio = [esHD, enAAC]
    let probeAudio: (StreamItem) -> ProbedFile? = { $0.id == nearWeb.id ? competing : cleanAudio }
    check(BestStream.pick([nearWeb, nearAtmos], probe: probeAudio) == nearAtmos &&
          BestStream.pick([nearAtmos, nearWeb], probe: probeAudio) == nearAtmos,
          "verified English Atmos beats a file with English stereo and foreign TrueHD")
    mixed.audio = [ProbedFile.Audio(codec: "truehd", channels: 2, profile: nil),
                   ProbedFile.Audio(codec: "aac", channels: 8, profile: nil)]
    let paired = BestStream.Score(nearWeb, target: 2160, probe: mixed)
    check(paired.audio == 1 && paired.channels == 3, "do not join a codec and layout from different tracks")
    var otherLanguage = really4K
    otherLanguage.audio = [esHD]
    check(BestStream.pick([nearWeb, nearAtmos], probe: { $0.id == nearWeb.id ? otherLanguage : cleanAudio }) == nearAtmos,
          "an available preferred language wins a picture tie")
    // tvOS can use the Apple engine to preserve HDR. The Universal engine currently
    // requests SDR on TV. Keep this preference scoped to actual, usable routes.
    let native = stream("4K WEB-DL HDR10 DDP5.1", "https://media.example/native.mp4", file: "Native.mp4")
    let tv = BestStream.Output(preferNativeHDR: true)
    let tvProbe: (StreamItem) -> ProbedFile? = { $0 == native ? hvc1 : good }
    let tvPair = [remuxHDR10, native]
    check(BestStream.ranked(tvPair, probe: tvProbe, output: tv).first == native &&
          BestStream.ranked([native, remuxHDR10], probe: tvProbe, output: tv).first == native,
          "native HDR wins at the same resolution on an HDR TV regardless of provider order")
    check(BestStream.ranked(tvPair, probe: tvProbe, output: .init()).first == remuxHDR10,
          "without an HDR route advantage keep the remux")
    var universal = tv
    universal.universalOnly = true
    check(BestStream.ranked(tvPair, probe: tvProbe, output: universal).first == remuxHDR10,
          "respect the selected engine")
    var failed = tv
    failed.appleFailures.insert("native.mp4")
    check(BestStream.ranked(tvPair, probe: tvProbe, output: failed).first == remuxHDR10,
          "no native bonus for a file Apple already failed to show")
    var subs = tv
    subs.subtitleLanguages = "en"
    check(BestStream.ranked(tvPair, probe: tvProbe, output: subs).first == remuxHDR10,
          "no native bonus when addon subtitles require a different route")
    var embedded = hvc1
    embedded.subtitles = ["eng"]
    check(BestStream.Score(native, target: 2160, probe: embedded, output: subs).nativeHDR == 1,
          "embedded subtitles retain native HDR")
    var mixedMP4 = hvc1
    mixedMP4.audio = [enAAC, .init(codec: "truehd", channels: 8, profile: "Atmos", language: "eng")]
    check(BestStream.Score(native, target: 2160, probe: mixedMP4, output: tv).nativeHDR == 0,
          "a stereo fallback cannot promise native HDR with the main TrueHD track")
    var dualMix = mixedMP4
    dualMix.audio[0] = .init(codec: "eac3", channels: 6, profile: nil, language: "eng")
    let nativeMix = BestStream.Score(native, target: 2160, probe: dualMix, output: tv)
    let universalMix = BestStream.Score(native, target: 2160, probe: dualMix, output: universal)
    check(nativeMix.nativeHDR == 1 && nativeMix.audio == 4 && nativeMix.channels == 2 &&
          universalMix.audio == 10 && universalMix.channels == 3,
          "an Apple-compatible DD+ track is scored separately from the Universal player's TrueHD Atmos track")
    check(dualMix.badges(description: "TrueHD Atmos", hardwareAV1: true, apple: true).last == "5.1" &&
          dualMix.badges(description: "TrueHD Atmos", hardwareAV1: true).last == "Dolby Atmos",
          "a TrueHD Atmos label never appears on the plain DD+ fallback")
    mixedMP4.video = p5mp4.video
    check(mixedMP4.playedAudio(languages: "en") == enAAC &&
          !mixedMP4.badges(description: "Atmos", hardwareAV1: true, languages: "en").contains("Dolby Atmos"),
          "DV-only MP4 counts the track available on its only picture-compatible engine")
    check(BestStream.Score(native, target: 2160, probe: mixedMP4, output: universal).showsPicture == 0,
          "forced Universal cannot use the DV-only MP4 path")
    check(BestStream.Score(native, target: 2160, probe: unknownHDR, output: tv).nativeHDR == 0,
          "a name alone cannot prove HDR")
    var commentaryOnly = good
    commentaryOnly.audio = [commentary]
    check(!BestStream.canStartEarly(remuxHDR10, target: 2160, probe: commentaryOnly, after: 4.5) &&
          BestStream.pick(tvPair, probe: { $0 == native ? really1080 : commentaryOnly }) == native,
          "commentary on its own loses to a main soundtrack")
    var titled = good
    titled.audio = [esHD, .init(codec: "eac3", channels: 6, profile: nil, language: "en", title: "English Atmos")]
    check(titled.audioRank(labelRank: 10, languages: "en") == 6 &&
          titled.badges(description: "", hardwareAV1: true, languages: "en").contains("Dolby Atmos"),
          "the selected track's title can identify Atmos even in a multilingual file")
    var invalidBase = p7
    invalidBase.video?.dvCompatibility = 0
    check(!invalidBase.showsPicture(hardwareAV1: true) && invalidBase.hdrRank(saysHDR10Plus: true) == 1,
          "do not promise an HDR10 fallback when the file explicitly rules it out")
    let dupA = stream("4K", "https://files.example/one", file: "video.mkv")
    let dupB = stream("1080p", "https://files.example/two", file: "video.mkv")
    let mirror = stream("1080p", "https://files.example/three", file: "MOVIE.1080P.WEB-DL.MKV")
    check(BestStream.distinct([dupA, dupB, dupA, modest, mirror, native], count: 4) == [dupA, dupB, modest, native],
          "generic filenames do not merge different files, duplicate links and named mirrors do")
    check(BestStream.distinct([dupA, dupB], count: 0).isEmpty, "zero inspection budget")
    let failedGeneric = BestStream.appleFailureKey(filename: "video.mp4", url: dupA.playURL)
    check(failedGeneric != BestStream.appleFailureKey(filename: "VIDEO.mp4", url: dupB.playURL) &&
          !failedGeneric.contains("files.example"), "one generic Apple failure cannot block an unrelated movie")
    check(BestStream.appleFailureKey(filename: "Native.mp4", url: dupB.playURL) == "native.mp4",
          "named releases still match existing failure entries")
    func routed(_ route: String) -> StreamItem {
        let json: [String: Any] = [
            "url": "https://routes.example/video.mkv",
            "behaviorHints": ["proxyHeaders": ["request": ["X-Route": route]]]
        ]
        return try! JSONDecoder().decode(StreamItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let firstRoute = routed("first"), secondRoute = routed("second")
    check(BestStream.distinct([firstRoute, routed("first"), secondRoute], count: 4) == [firstRoute, secondRoute],
          "the same URL with different request headers can lead to different files")
    let stillUnread = stream("1080p WEB-DL", "https://late.example/late.mp4")
    let expired = (1...4).map { stream("4K HDR REMUX", "https://timedout.example/\($0)") }
    check(BestStream.ranked(expired + [stillUnread], unread: { $0 == stillUnread }).first == stillUnread,
          "timed-out links cannot occupy all four inspection slots")
    let sdr4K = stream("Torrentio\n4k", "https://k.example/11.mkv", file: "Movie.2160p.WEB-DL.DDP5.1.H.265.mkv")
    check(!BestStream.isStrong(sdr4K, target: 2160), "4K SDR waits for slower sources that may have HDR")
    check(BestStream.isStrong(webDV, target: 2160), "4K Dolby Vision starts right away")
    check(BestStream.isStrong(stream("Comet\n1080p WEB-DL DDP5.1", "https://l.example/12.mkv"), target: 1080),
          "at a 1080p target, SDR still starts right away")
}

// MARK: The best picture and sound (found by the check of Dec 25)

do {
    func stream(_ file: String, _ gigabytes: Double? = nil, host: String = "a.example", text: String = "", minutes: Double? = nil,
                original: String? = nil, for titles: String...) -> StreamItem {
        var hints: [String: Any] = ["filename": file]
        if let gigabytes { hints["videoSize"] = Int(gigabytes * 1_073_741_824) }
        let json: [String: Any] = ["name": "Addon", "description": text, "url": "https://\(host)/\(file)", "behaviorHints": hints]
        var item = try! JSONDecoder().decode(StreamItem.self, from: JSONSerialization.data(withJSONObject: json))
        item.lookedUpFor = titles; item.minutes = minutes; item.originalLanguage = original
        return item
    }
    func track(_ codec: String, _ channels: Int, _ language: String? = nil, _ title: String? = nil, on: Bool = false, extra: Bool = false) -> ProbedFile.Audio {
        ProbedFile.Audio(codec: codec, channels: channels, profile: nil, language: language, title: title, isDefault: on, isExtra: extra)
    }
    func file(_ height: Int, _ gigabytes: Double, _ transfer: ProbedFile.Transfer = .sdr, _ audio: [ProbedFile.Audio], codec: String = "hevc") -> ProbedFile {
        ProbedFile(container: "matroska,webm", duration: 7200, size: Int64(gigabytes * 1_073_741_824),
                   video: .init(codec: codec, tag: "", width: height * 16 / 9, height: height, transfer: transfer, dvProfile: nil, dvCompatibility: nil), audio: audio)
    }
    func best(_ streams: StreamItem..., probe: (StreamItem) -> ProbedFile? = { _ in nil }) -> StreamItem? { BestStream.pick(streams, probe: probe) }

    // Size and source.
    let small = stream("Movie.2024.1080p.BluRay.x264.AAC5.1-YTS.mp4", 1.9), web = stream("Movie.2024.1080p.AMZN.WEB-DL.DDP5.1.H.264.mkv", 9.5)
    check(best(small, web) == web, "a 1.9 GB Blu-ray re-encode loses to a 9.5 GB web copy")
    let small4K = stream("Movie.2024.2160p.4K.BluRay.HDR.x265.AAC5.1-YTS.mkv", 6.5), web4K = stream("Movie.2024.2160p.WEB-DL.DV.HDR10.DDP5.1.H.265.mkv", 24)
    check(best(small4K, web4K) == web4K, "and in 4K")
    let disc = stream("Movie.2024.1080p.BluRay.x264.DTS.5.1.mkv", 14)
    check(best(web, disc) == disc, "a full-size Blu-ray encode beats the web copy")
    let hevc = stream("Movie.2024.1080p.BluRay.x265.DDP5.1.mkv", 8)
    check(best(web, hevc) == hevc, "HEVC needs fewer bits: 8 GB of it beats 9.5 GB of H.264")
    for (more, less) in [(24.0, 23.9), (20.1, 20.0), (18.7, 18.6), (15.0, 14.9), (12.1, 12.0), (10.0, 9.7)] {
        let dd = stream("Movie.2024.2160p.WEB-DL.HDR10.H.265.DD5.1.mkv", more), atmos = stream("Movie.2024.2160p.WEB-DL.HDR10.H.265.TrueHD.7.1.Atmos.mkv", less)
        check(best(dd, atmos) == atmos && best(atmos, dd) == atmos, "\(less) GB with better sound beats \(more) GB")
    }
    let remux = stream("Movie.2024.1080p.BluRay.REMUX.AVC.DTS-HD.MA.5.1.mkv", 27), big = stream("Movie.2024.1080p.BluRay.x265.DDP5.1.mkv", 26)
    check(best(big, remux) == remux, "a remux beats any encode of it")
    check(best(stream("Movie.2024.1080p.REMUX.x264.mkv", 2), web) == web, "a 2 GB \"remux\" isn't one")
    let tiny4K = stream("Movie.2024.2160p.WEBRip.x265.AAC-PSA.mkv", 2.4)
    check(best(tiny4K, web) == web, "a 2.4 GB 4K file loses to a good 1080p one")
    check(best(stream("Movie.2024.2160p.WEB-DL.x265.mkv", 12), web)?.filename?.contains("2160p") == true, "a real 4K file still wins")
    check(!BestStream.isStrong(stream("Movie.2024.2160p.WEB-DL.HDR10.DDP5.1.mkv", 3), target: 2160), "too small for 4K: never started early")
    let short = stream("Show.S01E02.2160p.WEB-DL.HDR10.DDP5.1.H.265.mkv", 3, minutes: 24)
    check(BestStream.isStrong(short, target: 2160), "3 GB is plenty for a 24-minute episode")
    check(best(stream("Movie.2024.1080p.WEB-DL.DDP5.1.mkv"), small)?.filename?.contains("WEB-DL") == true, "no size given: counts as a usual one")
    check(BestStream.isTop(stream("Movie.2024.2160p.BluRay.REMUX.HDR10.TrueHD.7.1.mkv", 60), target: 2160)
          && !BestStream.isTop(stream("Movie.2024.2160p.WEB-DL.HDR10.DDP5.1.mkv", 9), target: 2160)
          && BestStream.isStrong(stream("Movie.2024.2160p.WEB-DL.HDR10.DDP5.1.mkv", 9), target: 2160),
          "a remux starts at once; a 9 GB web copy gives slower addons a moment")
    let dvRemux = stream("Movie.2024.2160p.UHD.BluRay.REMUX.DV.HDR10.TrueHD.7.1.Atmos.mkv", 70)
    check(best(web4K, dvRemux, web) == dvRemux, "a 4K Blu-ray remux with Dolby Vision is the best there is")

    // Files nobody has opened yet.
    let quick = (1...4).map { stream("Movie.2024.1080p.WEB-DL.DDP5.1.x264-\($0).mkv", 6, host: "quick.example") }
    let late = stream("Movie.2024.2160p.UHD.BluRay.REMUX.HDR10.TrueHD.7.1.mkv", 58, host: "slow.example")
    let read: (StreamItem) -> ProbedFile? = { $0.url?.host == "quick.example" ? file(1080, 6, .sdr, [track("eac3", 6)], codec: "h264") : nil }
    check(BestStream.ranked(quick + [late], probe: read, unread: { read($0) == nil }).first == late, "a better file from a slow addon is opened next")
    check(BestStream.ranked(quick + [late], probe: read, unread: { _ in false }).last == late, "one that didn't answer goes behind those that did")
    check(BestStream.pick(quick + [late], probe: { $0 == late ? file(2160, 58, .pq, [track("truehd", 8)]) : read($0) }) == late, "and then it wins")

    // The language.
    let italian = stream("Movie.2024.2160p.UHD.BluRay.REMUX.HDR10.iTA.DTS-HD.MA.5.1.mkv", 60), english = stream("Movie.2024.2160p.WEB-DL.HDR10.DDP5.1.mkv", 24)
    check(best(italian, english) == english, "an Italian dub loses to the film's own sound")
    check(best(stream("Movie.2024.2160p.BluRay.REMUX.HDR10.iTA.ENG.DTS-HD.MA.5.1.mkv", 60), english)?.filename?.contains("REMUX") == true, "Italian and English: fine")
    for (name, own) in [("Movie.2024.1080p.WEB-DL.MULTi.TRUEFRENCH.mkv", true), ("Movie.2024.TRUEFRENCH.1080p.WEB-DL.mkv", false), ("Movie.2024.German.DL.1080p.BluRay.mkv", true),
                        ("Movie.2024.German.1080p.WEB-DL.mkv", false), ("Movie.2024.1080p.WEB-DL.Hindi.DD5.1.mkv", false), ("Movie.2024.1080p.WEB-DL.ITA.SUB.mkv", true),
                        ("Movie.2024.1080p.WEB-DL.Sub.ITA.mkv", true), ("Movie.2024.1080p.WEB-DL.mkv", true), ("Movie.2024.1080p.Dual.Audio.Hindi.mkv", true)] {
        check((BestStream.Score(stream(name), target: 1080).speaks == 1) == own, "\(name): \(own ? "has" : "hasn't") the film's own sound")
    }
    check(BestStream.Score(stream("Movie.mkv", text: "👤 12 💾 4 GB\n🇮🇹"), target: 1080).speaks == 0
          && BestStream.Score(stream("Movie.mkv", text: "👤 12 💾 4 GB\n🇬🇧 / 🇮🇹"), target: 1080).speaks == 1, "addons that show flags")
    check(BestStream.Score(stream("The.Italian.Job.2003.1080p.mkv", for: "The Italian Job"), target: 1080).speaks == 1, "a title isn't a language")
    let korean = file(1080, 20, .sdr, [track("dts", 6, "kor")])
    check(BestStream.Score(stream("Parasite.2019.1080p.KOREAN.mkv", original: "ko"), target: 1080, probe: korean).speaks == 1
          && BestStream.Score(stream("Movie.mkv"), target: 1080, probe: korean).speaks == 0, "a Korean film's own Korean sound")
    check(SpokenLanguages.ofCountry("South Korea") == "ko" && SpokenLanguages.ofCountry("United States, Italy") == nil && SpokenLanguages.ofCountry(nil) == nil, "a country's language")
    check(SpokenLanguages.ofCountry("India") == SpokenLanguages.unclear && SpokenLanguages.ofCountry("Ireland, India") == nil && SpokenLanguages.ofCountry("N/A") == nil, "a country with many languages")
    let opened = stream("Film.2024.2160p.WEB-DL.HDR10.H.265.mkv", 20, original: SpokenLanguages.ofCountry("India"))
    let unopened = stream("Film.2024.480p.WEBRip.mkv", 0.5, original: SpokenLanguages.ofCountry("India"))
    check(best(unopened, opened, probe: { $0 == opened ? file(2160, 20, .pq, [track("eac3", 6, "hin")]) : nil }) == opened, "an Indian film's Hindi sound doesn't lose to a file nobody opened")

    // Things that aren't the film as it should look.
    let clean = stream("Movie.2024.720p.WEB-DL.x264.mkv", 2)
    for name in ["HDTC", "HQCAM", "PreDVDRip", "HDCAMRip", "TSRip", "HDTSRip", "V2.HDTS", "NEW.TS", "HDCAM", "TELESYNC", "3D.HSBS.BluRay", "3D.Half-OU.BluRay"] {
        check(best(stream("Movie.2024.1080p.\(name).x264.mkv", 5), clean) == clean, "\(name) loses to a clean 720p copy")
    }
    check(BestStream.Labels.of(stream("Step.Up.3D.2010.1080p.BluRay.mkv", for: "Step Up 3D")).notJunk == 1
          && BestStream.Labels.of(stream("Movie.1080p.BluRay.Auro-3D.DTS-HD.MA.mkv")).notJunk == 1, "a title or a sound format with \"3D\" in it")
    check(BestStream.Labels.of(stream("Show.E05.1080p.SBS.WEB-DL.H.264.mkv")).notJunk == 1 && BestStream.Labels.of(stream("Movie.1080p.Half-SBS.mkv")).notJunk == 0, "SBS the TV network isn't 3D")

    // Which sound track plays.
    func plays(_ tracks: [ProbedFile.Audio], _ languages: String = "en,eng") -> Int? { SoundChoice.best(tracks, languages: languages) }
    check(plays([track("ac3", 2, "eng", "Compatibility", on: true), track("truehd", 8, "eng"), track("eac3", 6, "rus")]) == 1, "the TrueHD track, not the small one marked default")
    check(plays([track("aac", 2, "eng", "Commentary by the director", on: true), track("eac3", 6, "eng", on: true)]) == 1, "never the commentary")
    check(plays([track("dts", 8, "ita", on: true), track("ac3", 6, "eng")]) == 1, "English before a better Italian one")
    check(plays([track("dts", 8, "ita", on: true), track("ac3", 6, "eng")], "it,ita") == 0, "Italian for an Italian viewer")
    check(plays([track("dts", 6, "kor", on: true), track("ac3", 6, "kor"), track("dts", 8, "fre")]) == 0, "a Korean film: its own sound, not the French one")
    check(plays([track("ac3", 6, "kor", on: true), track("dts", 6, "kor", "DTS-HD MA 5.1")]) == 1, "the better one in the film's own language")
    check(plays([track("eac3", 6, "eng"), track("dts", 6, "eng", "DTS-HD MA 5.1")]) == 1, "DTS-HD MA before Dolby Digital Plus")
    check(plays([track("flac", 2, "eng", on: true), track("ac3", 2, "eng")]) == 0 && plays([track("flac", 1, "eng", on: true), track("ac3", 2, "eng", "Commentary")]) == 0, "an old film's lossless mono")
    check(plays([track("ac3", 6, nil, on: true), track("truehd", 8, nil)]) == 0, "no languages named: the one track the file marks")
    check(plays([track("eac3", 6, "eng", extra: true), track("aac", 2, "eng")]) == 1 && plays([track("eac3", 6, "eng", extra: true)]) == 0, "a track for blind viewers only when it's the only one")
    check(plays([track("ac3", 6, "por", on: true), track("ac3", 6, "pob")], "pob,por") == 1, "Brazilian Portuguese when the setting names it")
    check(plays([]) == nil, "no sound at all")
    let dubbed = file(2160, 24, .pq, [track("ac3", 2, "eng"), track("truehd", 8, "rus")]), own = file(2160, 24, .pq, [track("eac3", 6, "eng")])
    check(dubbed.audioRank(labelRank: 0) == 2 && dubbed.channelsRank() == 1, "a file counts by the track that will play")
    let a = stream("A.2160p.mkv", 24), b = stream("B.2160p.mkv", 24)
    check(best(a, b, probe: { $0 == a ? dubbed : own }) == b, "a great Russian track doesn't make a file the best")

    // How long it runs.
    func runtime(_ text: String) -> Double? { meta(["id": "tt1", "type": "movie", "name": "M", "runtime": text]).minutes }
    check(runtime("132 min") == 132 && runtime("2h 12min") == 132 && runtime("2h") == 120 && runtime("45") == 45 && runtime("") == nil && runtime("N/A") == nil, "running times")
    check(meta(["id": "tt1", "type": "movie", "name": "M", "country": "South Korea"]).country == "South Korea", "where it was made")
}

// MARK: Editions (Theatrical, Unrated, Extended…)

do {
    func e(_ text: String) -> Edition { Edition.of(text: text) }
    check(e("Step.Brothers.2008.UNRATED.2160p.BluRay.REMUX.HEVC.mkv") == .unrated, "UNRATED in a file name")
    check(e("Step.Brothers.2008.2160p.BluRay.REMUX.HEVC.mkv") == .theatrical, "no tag is the theatrical cut")
    check(e("Step Brothers 2008 Theatrical 1080p") == .theatrical, "Theatrical named outright")
    check(e("The.Lord.of.the.Rings.2001.EXTENDED.2160p.mkv") == .extended, "EXTENDED")
    check(e("Kingdom.of.Heaven.2005.Directors.Cut.1080p.mkv") == .directorsCut, "Directors.Cut")
    check(e("Blade Runner 1982 Director's Cut") == .directorsCut, "Director's Cut")
    check(e("Blade.Runner.1982.The.Final.Cut.2160p.mkv") == .finalCut, "Final Cut")
    check(e("Movie.2009.Unrated.Extended.Cut.1080p") == .extended, "Unrated Extended reads as Extended")
    check(e("Dawn.of.the.Dead.UNCUT.1080p") == .uncut, "UNCUT")
    check(e("Oppenheimer.2023.IMAX.2160p.mkv") == .imax, "IMAX")
    check(e("Movie.2010.1080p.Extendedaudio.mkv") == .theatrical, "a word that only starts with \"extended\" isn't a cut")
    check(e("The.Uncutables.2020.1080p") == .theatrical, "a title containing \"uncut\" isn't a cut")
}

// MARK: Quality badges from the file

do {
    func v(_ codec: String, _ tag: String = "", w: Int, h: Int, _ t: ProbedFile.Transfer, dv: Int? = nil, compat: Int? = nil) -> ProbedFile.Video {
        ProbedFile.Video(codec: codec, tag: tag, width: w, height: h, transfer: t, dvProfile: dv, dvCompatibility: compat)
    }
    let mkv = "matroska,webm", mp4 = "mov,mp4,m4a,3gp,3g2,mj2"
    let truehd8 = ProbedFile.Audio(codec: "truehd", channels: 8, profile: nil)
    let eac3 = ProbedFile.Audio(codec: "eac3", channels: 6, profile: nil)
    let aac = ProbedFile.Audio(codec: "aac", channels: 2, profile: nil)
    let p8 = ProbedFile(container: mkv, duration: 7200, size: 1, video: v("hevc", w: 3840, h: 2160, .pq, dv: 8, compat: 1), audio: [truehd8])
    check(p8.badges(description: "TrueHD Atmos 7.1", hardwareAV1: true) == ["4K", "Dolby Vision", "Dolby Atmos"], "4K DV Atmos: \(p8.badges(description: "TrueHD Atmos 7.1", hardwareAV1: true))")
    check(p8.badges(description: "", hardwareAV1: true) == ["4K", "Dolby Vision", "7.1"], "no Atmos claim: 7.1")
    let p7 = ProbedFile(container: mkv, duration: 7200, size: 1, video: v("hevc", w: 3840, h: 2160, .pq, dv: 7, compat: 6), audio: [truehd8])
    check(p7.badges(description: "", hardwareAV1: true) == ["4K", "HDR10", "7.1"], "DV profile 7 played as its HDR10 picture: \(p7.badges(description: "", hardwareAV1: true))")
    let hdr10plus = ProbedFile(container: mkv, duration: 7200, size: 1, video: v("hevc", w: 3840, h: 1600, .pq), audio: [eac3])
    check(hdr10plus.badges(description: "2160p HDR10+ DDP5.1 Atmos", hardwareAV1: true) == ["4K", "HDR10+", "Dolby Atmos"], "HDR10+ and Atmos lifted by the description")
    let sdr = ProbedFile(container: mp4, duration: 7200, size: 1, video: v("h264", "avc1", w: 1920, h: 1080, .sdr), audio: [aac])
    check(sdr.badges(description: "4K HDR Atmos", hardwareAV1: true) == ["1080p"], "an SDR stereo 1080p file claims nothing extra")
    let p5mp4 = ProbedFile(container: mp4, duration: 7200, size: 1, video: v("hevc", "dvh1", w: 3840, h: 2160, .unknown, dv: 5, compat: 0), audio: [eac3])
    check(p5mp4.badges(description: "", hardwareAV1: true) == ["4K", "Dolby Vision", "5.1"], "DV profile 5 in MP4 shows as Dolby Vision")
    let hlg = ProbedFile(container: mkv, duration: 7200, size: 1, video: v("hevc", w: 1920, h: 1080, .hlg), audio: [])
    check(hlg.badges(description: "", hardwareAV1: true) == ["1080p", "HLG"], "HLG")
}

// MARK: New Episode ribbons, alerts and trailers

do {
    let now = Date()
    func day(_ n: Double) -> String { iso(now.addingTimeInterval(n * 86_400)) }
    let weekly = meta(["id": "tt50", "type": "series", "name": "Weekly",
                       "videos": [["id": "tt50:2:1", "season": 2, "episode": 1, "released": day(-30)],
                                  ["id": "tt50:2:5", "season": 2, "episode": 5, "released": day(-2)],
                                  ["id": "tt50:2:6", "season": 2, "episode": 6, "released": day(5)],
                                  ["id": "tt50:0:1", "season": 0, "episode": 1, "released": day(-1)]]])
    check(weekly.freshEpisodeLabel(now: now) == "New Episode", "an episode 2 days old: New Episode")
    check(weekly.newestReleasedEpisode(now: now)?.id == "tt50:2:5", "newest out: not the special, not next week's")
    let premiere = meta(["id": "tt51", "type": "series", "name": "Back",
                         "videos": [["id": "tt51:1:8", "season": 1, "episode": 8, "released": day(-400)],
                                    ["id": "tt51:3:1", "season": 3, "episode": 1, "released": day(-1)],
                                    ["id": "tt51:3:2", "season": 3, "episode": 2, "released": day(-1)]]])
    check(premiere.freshEpisodeLabel(now: now) == "New Season", "season 3 dropped yesterday: New Season")
    let brandNew = meta(["id": "tt52", "type": "series", "name": "Pilot",
                         "videos": [["id": "tt52:1:1", "season": 1, "episode": 1, "released": day(-1)]]])
    check(brandNew.freshEpisodeLabel(now: now) == "New Episode", "a new show's first episode isn't a new season")
    let old = meta(["id": "tt53", "type": "series", "name": "Old",
                    "videos": [["id": "tt53:1:1", "season": 1, "episode": 1, "released": day(-20)]]])
    check(old.freshEpisodeLabel(now: now) == nil, "nothing this week: no ribbon")
    let movie = meta(["id": "tt54", "type": "movie", "name": "Film", "released": day(-1)])
    check(movie.freshEpisodeLabel(now: now) == nil, "movies never get the ribbon")

    let trailers = meta(["id": "tt55", "type": "movie", "name": "T",
                         "trailerStreams": [["title": "Trailer", "ytId": "dQw4w9WgXcQ"]],
                         "trailers": [["source": "dQw4w9WgXcQ", "type": "Trailer"],
                                      ["source": "abcdefghijk", "type": "Clip"],
                                      ["source": "bad id", "type": "Trailer"]]])
    check(trailers.trailerIds == ["dQw4w9WgXcQ"], "trailer ids: deduped, clips and bad ids left out, got \(trailers.trailerIds)")
}

// Episode fallback, offline identity, size parsing, provider caches and alert rotation.
do {
    let series = meta(["id": "show", "type": "series", "name": "Series", "description": "Synopsis"])
    let movie = meta(["id": "film", "type": "movie", "name": "Film", "description": "Synopsis"])
    check(series.needsDetails && series.missingEpisodes, "keep looking after summary only")
    check(!movie.needsDetails && !movie.missingEpisodes, "movie does not need episodes")
    let extra = meta(["id": "show", "type": "series", "name": "Show",
                      "videos": [["id": "pilot", "title": "Pilot", "overview": "First episode"]]])
    let filled = series.filling(from: extra)
    check(filled.videos.first?.id == "pilot" && filled.summary == "Synopsis", "merge a later episode list")
    check(!filled.missingEpisodes && !filled.needsDetails, "complete episode stops fallback")
    check(series.filling(from: series).missingEpisodes, "empty retry remains retryable")
    let offline = StreamTarget.offline(meta: series, videoID: "pilot", season: nil, episode: nil, title: "Pilot")
    let cut = StreamTarget.offline(meta: movie, videoID: "director-cut", season: nil, episode: nil, title: nil)
    check(offline.videoId == "pilot" && offline.video != nil, "unnumbered episode offline")
    check(cut.videoId == "director-cut" && cut.video == nil, "alternate movie id offline")
    check(MediaRules.bytes(in: "2,5 GiB") == 2_684_354_560, "decimal comma")
    check(MediaRules.bytes(in: "File 512 mb") == 536_870_912, "lowercase units")
    check(MediaRules.bytes(in: "8589934592 GB") == nil, "Int64 overflow ignored")
    check(MediaRules.bytes(in: String(repeating: "9", count: 350) + " GB") == nil, "infinite size ignored")
    check(MediaRules.bytes(in: "0 MB") == nil, "zero is not a known size")
    let first = MediaRules.badgeKey(type: "movie", videoID: "a", height: 1080, providers: ["p", "q"])
    check(first != MediaRules.badgeKey(type: "movie", videoID: "a", height: 1080, providers: ["q", "p"]), "provider order")
    check(first != MediaRules.badgeKey(type: "series", videoID: "a", height: 1080, providers: ["p", "q"]), "media type")
    check(first != MediaRules.badgeKey(type: "movie", videoID: "a", height: 2160, providers: ["p", "q"]), "resolution")
    let shows = (0..<81).map { String($0) }
    let batches = [0, 40, 80].flatMap { MediaRules.alertBatch(shows, offset: $0) }
    check(Set(batches) == Set(shows), "all 81 shows covered across three passes")
    check(MediaRules.alertBatch([], offset: 1).isEmpty, "empty list")
    check(MediaRules.alertBatch(["a", "b"], offset: 3) == ["b", "a"], "changed library size")
}

do {
    for (point, finished) in [(899.0, false), (900.0, false), (901.0, true)] {
        check(ProgressRules.pastCredits(point, duration: 1000) == finished, "credits boundary")
        check((ProgressRules.localResume(position: point, duration: 1000) == nil) == finished, "local boundary")
    }
    let now = Date(timeIntervalSince1970: 1800000000)
    check(!MediaRules.shouldNotify(previous: nil, newest: "2", released: now, now: now), "baseline")
    check(MediaRules.shouldNotify(previous: "1", newest: "2", released: now, now: now), "retry unsent alert")
    check(!MediaRules.shouldNotify(previous: "2", newest: "2", released: now, now: now), "no duplicate alert")
    check(!MediaRules.shouldNotify(previous: "1", newest: "2", released: now.addingTimeInterval(-345600), now: now), "expired alert")
    check(!MediaRules.shouldNotify(previous: "1", newest: "2", released: now.addingTimeInterval(60), now: now), "future release")
    var show = MetaItem(id: "show", type: "series", name: "Test", poster: nil)
    let first = Video(id: "A", title: "One", season: 1, episode: 1)
    let second = Video(id: "B", title: "Two", season: 1, episode: 2)
    show.videos = [first, second]
    let target = StreamTarget.offline(meta: show, videoID: "A", season: 1, episode: 1, title: "One")
    check(target.nextVideoId == "B" && target.nextTarget?.videoId == "B", "downloaded successor")
    show.videos = [first, Video(id: "B", title: "Two", season: 1, episode: 2, released: "2999-01-01T00:00:00.000Z")]
    check(StreamTarget(meta: show, video: first).nextVideoId == nil, "unreleased successor")
}

// Two offline sessions of one title, applied in order in one upload (review 188 #05), and dismissal (#06).
do {
    let base = LibraryEntry.newRaw(id: "tt9", type: "movie", name: "Film", poster: nil)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let first = ProgressRules.apply(to: base, videoId: "tt9", positionMs: 2_400_000, durationMs: 3_600_000,
                                    watchedMs: 2_400_000, closing: true, nextVideoId: nil, watchedAt: t0, now: t0)
    let both = ProgressRules.apply(to: first, videoId: "tt9", positionMs: 3_000_000, durationMs: 3_600_000,
                                   watchedMs: 600_000, closing: true, nextVideoId: nil,
                                   watchedAt: t0.addingTimeInterval(900), now: t0.addingTimeInterval(900))
    let st = both["state"] as? [String: Any] ?? [:]
    check((st["timeOffset"] as? NSNumber)?.uint64Value == 3_000_000, "two offline sessions: 50-minute offset")
    check((st["timeWatched"] as? NSNumber)?.uint64Value == 3_000_000, "two offline sessions: 50 watched minutes")
    check((st["flaggedWatched"] as? NSNumber)?.uint64Value == 1 && (st["timesWatched"] as? NSNumber)?.uint64Value == 1,
          "two offline sessions: watched once")
    let gone = ProgressRules.dismissFromContinueWatching(both, now: t0.addingTimeInterval(2000))
    check(ProgressRules.dismissedAt(gone).map(ProgressRules.milliseconds) == ProgressRules.milliseconds(t0.addingTimeInterval(2000)),
          "dismissal time is recorded")
    check(ProgressRules.lastWatched(gone) == ProgressRules.lastWatched(both), "dismissal leaves the watch time alone")
}

// Catalog rows: each title once, and no doubled type in the title.
do {
    var a = MetaItem(id: "tt0838283", type: "movie", name: "Step Brothers", poster: nil)
    a.releaseInfo = "2008"
    var b = MetaItem(id: "tmdb:12133", type: "movie", name: "Step Brothers ", poster: nil)
    b.releaseInfo = "2008"
    var remake = MetaItem(id: "tt1", type: "movie", name: "Step Brothers", poster: nil)
    remake.releaseInfo = "2030"
    let other = MetaItem(id: "tt2", type: "movie", name: "Avengers", poster: nil)
    let list = MetaItem.unique([a, other, a, b, other, remake])
    check(list.map(\.id) == ["tt0838283", "tt2", "tt1"], "catalog: each title once, a remake kept")
    check(ManifestCatalog.rowTitle(name: "Trending Movies", type: "movie", typeName: "Movie") == "Trending Movies",
          "row title: no doubled type")
    check(ManifestCatalog.rowTitle(name: "Popular TV Shows", type: "series", typeName: "Series") == "Popular TV Shows",
          "row title: shows")
    check(ManifestCatalog.rowTitle(name: "Popular", type: "movie", typeName: "Movie") == "Popular – Movie",
          "row title: type added when the name doesn't say it")
    check(ManifestCatalog.rowTitle(name: "Moviemania", type: "movie", typeName: "Movie") == "Moviemania – Movie",
          "row title: whole words only")
}

// Addons that list files: one title per movie, named without the file details.
do {
    var a = MetaItem(id: "x:1", type: "movie", name: "Step.Brothers.2008.UNRATED.2160p.UHD.BluRay.REMUX", poster: nil)
    var b = MetaItem(id: "x:2", type: "movie", name: "Step.Brothers.2008.1080p.BluRay.x264", poster: nil)
    var c = MetaItem(id: "tt0838283", type: "movie", name: "Step Brothers", poster: nil)
    c.releaseInfo = "2008"
    let d = MetaItem(id: "x:3", type: "movie", name: "The.Descent.Part.2.2009.1080p.BluRay", poster: nil)
    a.releaseInfo = nil; b.releaseInfo = nil
    check(MetaItem.unique([a, b, c, d]).map(\.id) == ["x:1", "x:3"], "file names: one title per movie")
    check(a.displayName == "Step Brothers", "file names: shown as the title")
    check(d.displayName == "The Descent Part 2", "file names: sequel number kept")
    check(MetaItem.releaseTitle("Blade.Runner.2049.2017.2160p.WEB-DL")?.title == "Blade Runner 2049"
          && MetaItem.releaseTitle("Blade.Runner.2049.2017.2160p.WEB-DL")?.year == "2017", "file names: year in the title kept")
    check(MetaItem.releaseTitle("Blade Runner 2049") == nil && MetaItem.releaseTitle("Apollo 13") == nil
          && MetaItem.releaseTitle("Mr. & Mrs. Smith") == nil, "ordinary titles left alone")
    check(["S.W.A.T.", "S.W.A.T", "M.A.S.H", "E.T.", "R.I.P.D.", "If....", "Ph.D."].allSatisfy { MetaItem.releaseTitle($0) == nil },
          "names spelled with dots left alone")
    func title(_ file: String) -> String? { MetaItem.releaseTitle(file)?.title }
    check(title("S.W.A.T.2017.1080p.WEB-DL") == "S.W.A.T." && title("L.A.Confidential.1997.1080p.BluRay") == "L.A. Confidential"
          && title("The.Man.from.U.N.C.L.E.2015.2160p") == "The Man from U.N.C.L.E.", "file names: acronyms keep their dots")
    check(title("Am.I.A.Monster.2019.1080p") == "Am I A Monster" && title("Vitamin.C.2006.720p") == "Vitamin C"
          && title("Malcolm_X_1992_1080p") == "Malcolm X", "file names: single letters that are words")
    check(title("E.T. the Extra-Terrestrial 1982 1080p") == "E.T. the Extra-Terrestrial", "file names: with spaces too")
}

// One movie listed under several spellings, as in a Trending row made of files and titles.
do {
    func movie(_ id: String, _ name: String, _ year: String? = nil, poster: String? = nil, type: String = "movie") -> MetaItem {
        var m = MetaItem(id: id, type: type, name: name, poster: poster.flatMap { URL(string: $0) })
        m.releaseInfo = year
        return m
    }
    func kept(_ items: MetaItem...) -> [String] { MetaItem.unique(items).map(\.id) }
    check(kept(movie("a", "Guardians of the Galaxy vol. 3 2023 2160p"), movie("b", "Guardians of the Galaxy Vol 3", "2023"),
               movie("c", "Spider-Man Brand New Day"), movie("d", "Spider-Man: Brand New Day"),
               movie("e", "Avengers: Endgame", "2019")) == ["a", "c", "e"], "repeats: punctuation, capitals, spaces")
    check(kept(movie("a", "Spider-Man Brand New Day"), movie("b", "Spider-Man: Brand New Day", "2026")) == ["a"]
          && kept(movie("a", "Dune (2021)"), movie("b", "Dune", "2021"), movie("c", "Dune", "1984")) == ["a", "c"],
          "repeats: a missing year, a year in the name, a remake kept")
    check(kept(movie("a", "Fast & Furious"), movie("b", "Fast and Furious"), movie("c", "Rocky II"), movie("d", "Rocky 2"),
               movie("e", "Rocky III"), movie("f", "Amélie"), movie("g", "Amelie")) == ["a", "c", "e", "f"],
          "repeats: and, numerals, accents")
    check(kept(movie("tt0000001", "Pinocchio"), movie("tt0000002", "Pinocchio")) == ["tt0000001", "tt0000002"],
          "repeats: two undated movies IMDb tells apart are both kept")
    check(kept(movie("tt7711170", "Alone", "2020"), movie("tt10192566", "Alone", "2020"), movie("tmdb:1", "Alone", "2020"))
          == ["tt7711170", "tt10192566"], "repeats: two movies of one name and year are both kept, a third listing isn't")
    check(kept(movie("tmdb:1", "Alone", "2020"), movie("tt7711170", "Alone", "2020"), movie("tt10192566", "Alone", "2020"))
          == ["tmdb:1", "tt10192566"], "repeats: an entry learns its IMDb id from the listing it stood for")
    check(kept(movie("tt0133093", "The Matrix", "1999"),
               movie("x:9", "The Matrix", "1998", poster: "https://images.metahub.space/poster/small/tt0133093/img")) == ["tt0133093"],
          "repeats: one IMDb id is one movie, whatever year a list gives it")
    check(kept(movie("a", "Endgame IMAX", poster: "https://image.tmdb.org/t/p/w500/abcdef123456.jpg"),
               movie("b", "Avengers: Endgame", "2019", poster: "https://image.tmdb.org/t/p/w342/abcdef123456.jpg")) == ["a"]
          && kept(movie("a", "One", poster: "https://x.example/none.png"), movie("b", "Two", poster: "https://x.example/none.png")) == ["a", "b"],
          "repeats: the same database poster is one movie, a stand-in image isn't")
    check(kept(movie("a", "Lakers vs Celtics", type: "sports"), movie("b", "Lakers vs Celtics", type: "sports")) == ["a", "b"]
          && kept(movie("a", ""), movie("b", "")) == ["a", "b"] && kept(movie("a", "千と千尋"), movie("b", "君の名は")) == ["a", "b"],
          "repeats: games, nameless entries and other scripts left alone")
    check(movie("a", "Guardians of the Galaxy vol. 3 2023 2160p").displayName == "Guardians of the Galaxy vol 3", "file names: single spaces")

    var pager = CatalogPager()
    let one = pager.add([movie("a", "Dune", "2021"), movie("b", "DUNE", "2021"), movie("c", "Nope", "2022")])
    let two = pager.add([movie("d", "Dune!", "2021")])
    check(one.titles.map(\.id) == ["a", "c"] && !one.ended && two.titles.isEmpty && !two.ended && pager.skip == 4,
          "pages: repeats left out across pages, the next page asked for by what was sent")
    let overlap = pager.add([movie("a", "Dune", "2021")])
    check(!overlap.ended && overlap.titles.isEmpty, "a page of repeated IDs does not end the catalog")
    check(pager.add([movie("e", "Heat", "1995")]).titles.map(\.id) == ["e"] && pager.add([]).ended,
          "a later title is reachable, then an empty response ends the catalog")
    let raw = Data(#"{"metas":[{"id":"ok","name":"Valid"},{"bad":true},null]}"#.utf8)
    let decoded = try! JSONDecoder().decode(CatalogResponse.self, from: raw)
    var lossy = CatalogPager()
    let usable = lossy.add(decoded.metas, received: decoded.received)
    check(usable.titles.map(\.id) == ["ok"] && lossy.skip == 3, "skip counts malformed entries too")
    check(kept(movie("g1", "Red vs Blue", "2026-02-01", type: "sports"),
               movie("g2", "Red vs Blue", "2026-04-01", type: "sports"),
               movie("g1", "Red vs Blue", "2026-02-01", type: "sports")) == ["g1", "g2"],
          "same-year rematches stay distinct, duplicate event IDs do not")
    check(movie("br", "Blade.Runner.2049.2160p.WEB-DL", "2017").displayName == "Blade Runner 2049",
          "don't strip title digits that conflict with release metadata")
    let file1 = movie("x:1", "Ocean.2000.1080p.WEB-DL")
    let file2 = movie("x:2", "Ocean.2000.EXTENDED.2160p")
    let merged = MetaItem.unique([file1, file2, file2])
    let target = StreamTarget(meta: merged[0], video: nil)
    check(merged.count == 1 && target.streamVideoIds == ["x:1", "x:2"] && target.videoId == "x:1",
          "one movie poster keeps the other file available and progress stable")
    var files = CatalogPager()
    _ = files.add([file1])
    _ = files.add([file2])
    _ = files.add([movie("x:3", "Ocean.2025.1080p")])
    check(files.items.count == 2 && files.items[0].alternateVideoIds == ["x:2"],
          "later pages supply file IDs to the original poster, without merging a remake")
    let many = (0..<40).map { movie("f\($0)", "Test.2020.1080p") }
    check(MetaItem.unique(many).first?.alternateVideoIds.count == 7, "bounded lookups for repeated files")
}

// The simple Home: one list of movies and one of shows.
do {
    func picks(_ lists: [(type: String, id: String, name: String)]) -> [Int] {
        let json = lists.map { ["type": $0.type, "id": $0.id, "name": $0.name] }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return ManifestCatalog.homePicks(try! JSONDecoder().decode([ManifestCatalog].self, from: data))
    }
    check(picks([("movie", "top", "Popular"), ("series", "top", "Popular"), ("movie", "x", "Trending Movies"),
                 ("series", "imdbRating", "Featured")]) == [2, 1], "simple Home: trending first, else popular")
    check(picks([("series", "a", "New"), ("series", "b", "Laptop Reviews"), ("movie", "c", "Action")]) == [2, 0],
          "simple Home: the first list when none is popular, movies before shows")
    check(picks([("anime", "a", "A"), ("anime", "b", "B"), ("anime", "c", "C")]) == [0, 1] && picks([]).isEmpty,
          "simple Home: other kinds when there are no movies or shows")
}

// Lists picked by year, like Cinemeta's New: an account made in 2026 offers 2027 too, once it's there.
do {
    func list(_ options: [String], addon: String = "com.linvo.cinemeta", id: String = "year") -> ManifestCatalog {
        let genre: [String: Any] = ["name": "genre", "options": options, "isRequired": true]
        let manifest: [String: Any] = ["id": addon, "name": "A", "catalogs": [["type": "movie", "id": id, "extra": [genre, ["name": "skip"]]]]]
        return try! JSONDecoder().decode(Manifest.self, from: JSONSerialization.data(withJSONObject: manifest)).catalogs[0]
    }
    func day(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T12:00:00Z")! }
    let now = ReleaseYear.on(.now), old = [now - 2, now - 3].map(String.init)
    check(list(old).genres == [now, now - 1, now - 2, now - 3].map(String.init) && list([String(now)]).genres == [String(now)],
          "years: the ones since the account was made are offered")
    check(list(old, addon: "other").genres == old && list(old, id: "top").genres == old && list(["Action", "Drama"]).genres == ["Action", "Drama"],
          "years: other lists stay as they are")
    check(list([]).genres.isEmpty && list(["-9000000000000000000"]).genres.count == 1 && list(["99999"]).genres.count == 1, "years: a wild number adds nothing")
    let new = list(["2027", "2026", "2025"], addon: "other")
    check(["2026-12-31", "2027-01-01", "2027-01-30"].allSatisfy { new.openingGenre(on: day($0)) == "2026" }, "years: New opens on the old year in January")
    check(["2027-02-02", "2027-07-01", "2027-12-30"].allSatisfy { new.openingGenre(on: day($0)) == "2027" }, "years: and on the new one from February")
    check(list(["Action", "Drama"]).openingGenre() == "Action" && list(["2027"], addon: "other").openingGenre(on: day("2027-01-05")) == "2027"
          && list([]).openingGenre() == nil, "years: a list by genre, or with one year, opens on its first")
    check(new.emptyNote(for: "2027", on: day("2027-01-01")).contains("2027") && new.emptyNote(for: "2026", on: day("2027-01-01")) == new.emptyNote(for: nil)
          && new.emptyNote(for: "Action") == new.emptyNote(for: nil), "years: an empty new year says why")
}

// Version picks are kept per title: an IMDb episode under its show, every other id whole.
do {
    check(EditionChoice.titleId("tt0903747:1:2") == "tt0903747", "edition key: an episode counts as its show")
    check(EditionChoice.titleId("tt0838283") == "tt0838283", "edition key: a movie")
    check(EditionChoice.titleId("tmdb:603") == "tmdb:603" && EditionChoice.titleId("tmdb:155") != EditionChoice.titleId("tmdb:603"),
          "edition key: two TMDB movies keep their own picks")
    check(EditionChoice.titleId("kitsu:1376") == "kitsu:1376", "edition key: an anime id stays whole")
}

// End credits found in the frames: light, colorless text on black; the movie itself; a fade.
do {
    let w = 64, h = 36
    func frame(_ pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
        var p: [UInt8] = []
        for y in 0..<h { for x in 0..<w { let (r, g, b) = pixel(x, y); p += [r, g, b, 0] } }
        return p
    }
    // Two lines of white "text" (every other row 18–19 and 24–25, a third of the width) on black.
    let crawl = frame { x, y in ((y == 18 || y == 24) && x > 20 && x < 44) ? (235, 235, 235) : (6, 6, 6) }
    let movie = frame { x, y in (UInt8(40 + x * 3), UInt8(60 + y * 4), 120) }
    let black = frame { _, _ in (2, 2, 2) }
    let nightWindow = frame { x, y in (x < 24 && y < 18) ? (250, 200, 120) : (30, 30, 40) }
    check(CreditsFinder.classify(rgbx: crawl, width: w, height: h) == .credits, "credits frame: text on black")
    check(CreditsFinder.classify(rgbx: movie, width: w, height: h) == .picture, "credits frame: the movie")
    check(CreditsFinder.classify(rgbx: black, width: w, height: h) == .dark, "credits frame: a fade to black")
    check(CreditsFinder.classify(rgbx: nightWindow, width: w, height: h) == .picture, "credits frame: a lit window at night")
}

// Where the credits start, from judged frames along the end of a two-hour movie.
do {
    func run(_ timeline: @escaping (Double) -> CreditsFinder.Frame) -> Double? {
        let semaphore = DispatchSemaphore(value: 0)
        let box = LockedResult()
        // Detached, never on the main thread this waits on.
        Task.detached {
            box.value = await CreditsFinder.find(duration: 7200) { timeline($0) }
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }
    let plain = run { t in t >= 6812 ? .credits : (t >= 6806 ? .dark : .picture) }
    check(plain.map { $0 >= 6812 && $0 <= 6817 } == true, "credits found: within a few seconds of the start")
    let stinger = run { t in t >= 7020 ? .picture : (t >= 6630 ? .credits : .picture) }
    check(stinger.map { $0 >= 6630 && $0 <= 6635 } == true, "credits found: before a scene after the credits")
    check(run { t in t >= 7170 ? .credits : .picture } == nil, "credits found: not from a few frames at the very end")
    check(run { _ in .picture } == nil, "credits found: none in a movie without a crawl")
}

// A lost connection isn't the end of the video.
do {
    /// Plays from here to there, a frame's worth at a time.
    func play(_ w: inout DropWatch, _ from: Double, _ to: Double, of length: Double) {
        var t = from
        while t <= to { _ = w.moved(to: t, duration: length); t += 0.5 }
    }
    var movie = DropWatch(startAt: 0)
    play(&movie, 0, 840, of: 7200)
    check(!movie.isOver(duration: 7200, isLive: false) && movie.place == 840, "drop: 14 minutes into a movie is a lost connection")
    play(&movie, 840, 7190, of: 7200)
    check(movie.isOver(duration: 7200, isLive: false), "drop: 10 seconds before the end is the end")

    // Skipping ahead with no connection: mpv lands on the last second. The jump's own spot is kept.
    var jump = DropWatch(startAt: 0)
    play(&jump, 0, 600, of: 7200)
    jump.jumped(to: 630)
    check(!jump.moved(to: 600.04, duration: 7200), "drop: the old spot isn't shown during a jump")
    jump.landed()
    check(!jump.moved(to: 7200, duration: 7200), "drop: the last second nobody asked for isn't shown")
    check(jump.place == 630 && !jump.isOver(duration: 7200, isLive: false), "drop: a jump that couldn't load picks up where it was going")
    jump.jumped(to: 7195); jump.landed()
    check(jump.moved(to: 7199.9, duration: 7200) && jump.isOver(duration: 7200, isLive: false), "drop: jumping to the end really ends it")

    // A jump that lands a little before the asked spot (the nearest keyframe), or can't happen at all.
    var near = DropWatch(startAt: 0)
    play(&near, 0, 100, of: 3000)
    near.jumped(to: 110); near.landed()
    check(near.moved(to: 104, duration: 3000) && near.place == 104, "drop: a jump that lands early counts from there")
    near.jumped(to: 900)
    play(&near, 104, 107, of: 3000)
    check(near.place == 107, "drop: a stream that can't jump keeps its real spot")

    // Tries: spaced out, forgotten after 10 steady seconds or when the network returns, and limited.
    var tries = DropWatch(startAt: 100)
    check(tries.wait == 0, "drop: the first try is right away")
    var waits: [Double] = []
    while let wait = tries.wait, waits.count < 50 { waits.append(wait); tries.triedAgain() }
    check(waits.count == 8 && waits.reduce(0, +) > 60 && waits.reduce(0, +) < 180, "drop: gives up after a couple of minutes")
    tries.networkReturned()
    check(tries.wait == 0, "drop: starts over when the network is back")
    tries.triedAgain(); tries.landed()
    play(&tries, 100, 105, of: 7200)
    check(tries.tries == 1, "drop: five seconds of playback isn't settled yet")
    play(&tries, 105.5, 112, of: 7200)
    check(tries.tries == 0, "drop: ten steady seconds is")

    // A file that says it's longer than it is, a live channel, and an unknown length.
    var short = DropWatch(startAt: 0)
    play(&short, 0, 2500, of: 2650)
    check(!short.isOver(duration: 2650, isLive: false), "drop: two and a half minutes early is looked at again")
    short.triedAgain(); short.triedAgain()
    check(short.isOver(duration: 2650, isLive: false), "drop: a file that stops there every time is over")
    check(!movie.isOver(duration: 7200, isLive: true) && short.isOver(duration: 0, isLive: false), "drop: live never ends; an unknown length does")
}

// Languages: the codes in the settings, from add-ons and inside files.
do {
    check(LanguageCode.canonical("eng") == "en" && LanguageCode.canonical("en-US") == "en" && LanguageCode.canonical("PT_br") == "pt",
          "language: eng, en-US and PT_br")
    check(LanguageCode.canonical("fre") == "fr" && LanguageCode.canonical("fra") == "fr" && LanguageCode.canonical("pob") == "pt", "language: both three-letter kinds")
    check(LanguageCode.canonical("und") == nil && LanguageCode.canonical(nil) == nil && LanguageCode.canonical("") == nil, "language: none given")
    check(LanguageCode.canonical("xyz") == "xyz", "language: a code it doesn't know")
    check(LanguageCode.rank("eng", in: "en,eng") != nil && LanguageCode.rank("spa", in: "en,eng") == nil && LanguageCode.rank("spa", in: "es") != nil,
          "language: fits the setting")
    check(LanguageCode.order(["por", "eng", "pob", "spa"], for: "pob,por,en") == [2, 0, 1], "language: the setting's order, Brazilian first")
    check(LanguageCode.order(["spa", nil, "eng", "en"], for: "en,eng") == [3, 2],
          "language: only the ones asked for")
    check(LanguageCode.list("en,eng, es") == ["en", "es"], "language: the setting as a list")
}

// Addon links, pasted as they come: a key after "?" stays where it is.
do {
    func link(_ text: String) -> String? { AddonDescriptor.manifestURL(fromLink: text)?.absoluteString }
    let plain = "https://addon.example/abc/manifest.json"
    check([plain, "stremio://addon.example/abc/manifest.json", "addon.example/abc", " https://addon.example/abc/ ", "HTTPS://addon.example/abc/manifest.json",
           "https://addon.example/abc/manifest.json/", plain + "#top"].allSatisfy { link($0) == plain }, "addon link: every way to write it")
    check(link("https://addon.example/manifest.json?key=a1") == "https://addon.example/manifest.json?key=a1"
          && link("stremio://addon.example/abc?key=a1&b=c%2Fd") == "https://addon.example/abc/manifest.json?key=a1&b=c%2Fd", "addon link: with a key at the end")
    check(link("addon.example/manifest.json?from=https://x.example") == "https://addon.example/manifest.json?from=https://x.example"
          && link("https://addon.example/a%7Cb%2Fc/manifest.json") == "https://addon.example/a%7Cb%2Fc/manifest.json", "addon link: its own encoding kept")
    check(link("addon.example:7000") == "https://addon.example:7000/manifest.json", "addon link: with a port")
    check(["", "http://addon.example/manifest.json", "https://", "ftp://addon.example"].allSatisfy { link($0) == nil }, "addon link: not one")
}

// A title's own words aren't labels: "Uncut Gems" isn't an uncut version.
do {
    func stream(_ name: String, _ file: String, for titles: String...) -> StreamItem {
        let json = try! JSONSerialization.data(withJSONObject: ["name": name, "url": "https://x.example/\(file)", "behaviorHints": ["filename": file]])
        var item = try! JSONDecoder().decode(StreamItem.self, from: json)
        item.lookedUpFor = titles
        return item
    }
    func cuts(_ streams: StreamItem...) -> [Edition] { Edition.available(in: streams) }
    let short = stream("4K", "Test.2160p.mkv")
    let long = stream("1080p", "Test.Extended.1080p.mkv")
    let unrated = stream("720p", "Test.Unrated.720p.mkv")
    check(Edition.matching([short], preferred: .extended).isEmpty, "wait for a missing explicit cut")
    check(Edition.matching([short, long], preferred: .extended).map(\.id) == [long.id],
          "a selected cut overrides size, resolution and provider order")
    check(Edition.matching([long, short], preferred: nil).map(\.id) == [short.id],
          "an unselected title defaults to theatrical")
    check(Edition.matching([long, unrated], preferred: nil).map(\.id) == [unrated.id],
          "when theatrical is absent the picker and Play agree")
    let gems = "Uncut Gems"
    check(cuts(stream("4K", "Uncut.Gems.2019.2160p.mkv", for: gems), stream("1080p", "video.mkv", for: gems), stream("Uncut Gems (2019)", "UncutGems.mkv", for: gems)) == [.theatrical],
          "a title with \"uncut\" in it has one version")
    check(cuts(stream("4K", "Uncut.Gems.2019.EXTENDED.mkv", for: gems), stream("4K", "Uncut.Gems.2019.UNCUT.mkv", for: gems)) == [.extended, .uncut],
          "its real versions still count")
    check(cuts(stream("", "The.Final.Cut.2004.mkv", for: "The Final Cut"), stream("", "Final.Cut.2004.mkv", for: "The Final Cut"),
               stream("", "Directors.Cut.2016.mkv", for: "Director's Cut")) == [.theatrical], "Final Cut and Director's Cut as titles")
    check(cuts(stream("", "Show.S03E05.Uncut.1080p.mkv", for: "Show", "Uncut"), stream("", "Show.S03E05.1080p.mkv", for: "Show", "Uncut")) == [.theatrical],
          "an episode's title")
    check(cuts(stream("", "Dawn.of.the.Dead.UNCUT.mkv", for: "Dawn of the Dead"), stream("", "Dawn.of.the.Dead.mkv", for: "Dawn of the Dead")) == [.theatrical, .uncut],
          "other titles as before")
    let junk = { (s: StreamItem) in BestStream.Labels.of(s).notJunk == 0 }
    check(!junk(stream("", "Cam.2018.1080p.WEB-DL.mkv", for: "Cam")) && junk(stream("", "Cam.2018.HDCAM.mkv", for: "Cam")) && junk(stream("", "Movie.2018.CAM.mkv", for: "Movie")),
          "\"Cam\" the movie isn't a theater recording")
    let hdr = { (s: StreamItem) in BestStream.Labels.of(s).hdr > 1 }
    check(!hdr(stream("HDRezka 1080p", "movie.mp4")) && !hdr(stream("", "Movie.2023.HDRip.mkv")) && hdr(stream("HDRezka 4K HDR", "movie.mp4")) && hdr(stream("", "Movie.2023.HDR10.HDRezka.Studio.mkv")),
          "HDRezka is a site, not HDR")
}

do {
    let provider = "https://addon.example/a%2Fb/manifest.json?next=/manifest.json&token=a%2Bb"
    let resource = AddonDescriptor.resourceURL(transport: provider, encodedPath: "/stream/movie/abc.json")
    check(resource?.absoluteString == "https://addon.example/a%2Fb/stream/movie/abc.json?next=/manifest.json&token=a%2Bb",
          "a query containing a manifest path stays untouched")
    check(AddonDescriptor.resourceURL(transport: "https://addon.example/?next=/manifest.json", encodedPath: "/stream/movie/abc.json") == nil,
          "a manifest mentioned only in a query is not a manifest endpoint")

    var attempts = NextEpisodeAttempts()
    let now = Date(timeIntervalSince1970: 10)
    check(attempts.start(atEnd: false, now: now), "load Next Episode early")
    check(!attempts.start(atEnd: false, now: now.addingTimeInterval(1)), "no request per tick")
    check(attempts.start(atEnd: false, now: now.addingTimeInterval(15)), "a failed lookup may retry")
    check(attempts.start(atEnd: false, now: now.addingTimeInterval(45)), "second delayed retry")
    check(!attempts.start(atEnd: false, now: now.addingTimeInterval(100)), "cap early retries")
    check(attempts.start(atEnd: true) && !attempts.start(atEnd: true), "only one final attempt")
}

// Changing to a better stream while one is playing.
do {
    func stream(_ file: String, _ gigabytes: Double, host: String = "a.example") -> StreamItem {
        let json: [String: Any] = ["name": "Addon", "url": "https://\(host)/\(file)",
                                   "behaviorHints": ["filename": file, "videoSize": Int(gigabytes * 1_073_741_824)]]
        return try! JSONDecoder().decode(StreamItem.self, from: JSONSerialization.data(withJSONObject: json))
    }
    func file(_ width: Int, _ gigabytes: Double, _ transfer: ProbedFile.Transfer = .sdr, _ channels: Int = 6, _ language: String? = "eng",
              subtitles: [String] = []) -> ProbedFile {
        ProbedFile(container: "matroska,webm", duration: 7200, size: Int64(gigabytes * 1_073_741_824),
                   video: .init(codec: "hevc", tag: "", width: width, height: width * 9 / 16, transfer: transfer, dvProfile: nil, dvCompatibility: nil),
                   audio: [.init(codec: "eac3", channels: channels, profile: nil, language: language)], subtitles: subtitles)
    }
    let hd = stream("Movie.2024.1080p.WEB-DL.DDP5.1.mkv", 6), uhd = stream("Movie.2024.2160p.WEB-DL.DDP5.1.HDR10.mkv", 18, host: "b.example")
    let sdr4K = stream("Movie.2024.2160p.WEB-DL.DDP5.1.mkv", 16), remux = stream("Movie.2024.2160p.REMUX.DDP5.1.HDR10.mkv", 60)
    let big = stream("Movie.2024.2160p.BluRay.DDP5.1.HDR10.mkv", 32), cam = stream("Movie.2024.1080p.HDCAM.mkv", 4)
    var files: [UUID: ProbedFile] = [hd.id: file(1920, 6), uhd.id: file(3840, 18, .pq), sdr4K.id: file(3840, 16), remux.id: file(3840, 60, .pq),
                                     big.id: file(3840, 32, .pq), cam.id: file(1920, 4)]
    let probe = { (s: StreamItem) in files[s.id] }
    check(BetterStream.improves(uhd, on: hd, probe: probe) && !BetterStream.improves(hd, on: uhd, probe: probe), "4K takes over from 1080p, never back")
    check(BetterStream.improves(uhd, on: sdr4K, probe: probe), "HDR takes over from standard color")
    check(BetterStream.improves(remux, on: uhd, probe: probe), "a remux takes over from a web copy")
    check(!BetterStream.improves(big, on: uhd, probe: probe) && BetterStream.isRicher(big, than: uhd, probe: probe),
          "the same kind of picture with more bits is offered, not switched to")
    check(!BetterStream.isRicher(uhd, than: big, probe: probe) && !BetterStream.isRicher(hd, than: uhd, probe: probe), "never fewer")
    check(BetterStream.improves(hd, on: cam, probe: probe) && !BetterStream.improves(cam, on: hd, probe: probe), "a clean copy takes over from a theater recording")
    check(!BetterStream.improves(uhd, on: uhd, probe: probe), "never the one that's playing")
    let copy = stream("Movie.2024.1080p.WEB-DL.DDP5.1.mkv", 6, host: "c.example")
    check(BetterStream.isSame(copy, hd) && !BetterStream.isSame(uhd, hd), "the same release from another add-on is the same file")
    check(!BetterStream.isNewCandidate(copy, excluding: [hd, cam]) &&
          !BetterStream.isNewCandidate(hd, excluding: [hd, cam]) &&
          BetterStream.isNewCandidate(uhd, excluding: [hd, cam]),
          "a late backup may be new but cannot be a failed link or a mirror of one")
    files[uhd.id] = nil
    check(!BetterStream.improves(uhd, on: hd, probe: probe), "only a file that was opened")
    check(BetterStream.unverifiedImprovement(in: [hd, copy, cam, uhd], over: hd, probe: probe) == uhd,
          "an unverified 4K file outside the first three results makes a 1080p comparison inconclusive")
    check(BetterStream.unverifiedImprovement(in: [hd, copy], over: hd, probe: probe) == nil,
          "a mirror of the playing file does not prevent a comparison")
    let never = ["Movie.2024.2160p.AI.Upscaled.WEB.H265.mkv", "Movie.2024.2160p.HDTS.H265.mkv", "Movie.2024.2160p.WEB-DL.iTALiAN.DDP5.1.H265.mkv"]
        .map { stream($0, 18, host: "d.example") }
    check(BetterStream.unverifiedImprovement(in: never, over: hd, probe: probe) == nil
          && BetterStream.unverifiedImprovement(in: never + [uhd], over: hd, probe: probe) == uhd,
          "an upscale, a theater recording or a dub that says 4K doesn't make it inconclusive")
    let onlyDV = stream("Movie.2024.2160p.WEB-DL.DV.H265.mkv", 18, host: "d.example")
    check(BetterStream.unverifiedImprovement(in: [onlyDV], over: hd, probe: probe) == onlyDV, "Dolby Vision that hasn't been read might do")
    check(BetterStream.unverifiedImprovement(in: [copy], over: cam, probe: probe) == copy, "a clean copy that wasn't read, over a theater recording")
    var soundOnly = file(3840, 18)
    soundOnly.video = nil
    files[uhd.id] = soundOnly
    check(BetterStream.unverifiedImprovement(in: [uhd], over: hd, probe: probe) == nil, "a file that was read and has no picture isn't pending")
    files[uhd.id] = file(3840, 18, .pq, 6, nil)
    check(BetterStream.improves(uhd, on: hd, probe: probe), "a verified 4K file is offered when its sound doesn't name a language")
    var silent = file(3840, 18, .pq)
    silent.audio = []
    files[uhd.id] = silent
    check(!BetterStream.improves(uhd, on: cam, probe: probe),
          "a cleaner video without audio must never replace a playing movie")
    check(BetterStream.unverifiedImprovement(in: [uhd], over: hd, probe: probe) == nil,
          "an inspected file with known dimensions is no longer a pending result")
    files[uhd.id] = file(3840, 18, .pq, 2)
    check(!BetterStream.improves(uhd, on: hd, probe: probe), "not from surround to stereo")
    files[uhd.id] = file(3840, 18, .pq, 6, "ita")
    check(!BetterStream.improves(uhd, on: hd, probe: probe), "not to a dub")

    check(BetterStream.isTimedAlike(7200, 7201.5) && !BetterStream.isTimedAlike(7200, 7212) && !BetterStream.isTimedAlike(0, 0)
          && !BetterStream.isTimedAlike(7200, 6912), "the same scene at the same time")
    check(BetterStream.isWorthIt(position: 60, duration: 7200) && !BetterStream.isWorthIt(position: 6500, duration: 7200)
          && BetterStream.isWorthIt(position: 30, duration: 1320) && !BetterStream.isWorthIt(position: 5, duration: 0), "not near the end")
    let english = file(3840, 18, .pq, 6, "eng", subtitles: ["spa"])
    check(BetterStream.keepsTracks(english, audio: "en", subtitles: nil, addonSubtitles: false)
          && !BetterStream.keepsTracks(english, audio: "ja", subtitles: nil, addonSubtitles: true), "the sound stays in its language")
    check(BetterStream.keepsTracks(english, audio: nil, subtitles: "es", addonSubtitles: false)
          && !BetterStream.keepsTracks(english, audio: nil, subtitles: "fr", addonSubtitles: false)
          && BetterStream.keepsTracks(english, audio: nil, subtitles: "fr", addonSubtitles: true), "so do the subtitles")
    check(!BetterStream.keepsTracks(file(3840, 18, .pq, 6, nil), audio: "en", subtitles: nil, addonSubtitles: true), "a track with no language could be anything")
    check(BetterStream.keepsUp(gained: 8, in: 4, full: false) && !BetterStream.keepsUp(gained: 4, in: 4, full: false)
          && !BetterStream.keepsUp(gained: 1, in: 0.2, full: false) && BetterStream.keepsUp(gained: 0, in: 0, full: true), "it has to load faster than it plays")
    check(!BetterStream.keepsUp(gained: 8, in: 4, full: false, speed: 2) &&
          BetterStream.keepsUp(gained: 12, in: 4, full: false, speed: 2),
          "at double speed, require enough headroom for double the playback rate")
    check(BetterStream.isLoaded(10, full: false) && !BetterStream.isLoaded(5, full: false) && BetterStream.isLoaded(5, full: true)
          && !BetterStream.isLoaded(0, full: true), "and enough of it has to be there")
    let start = Date(timeIntervalSince1970: 0)
    var watch = BetterStream.StillWatch(at: 100, now: start)
    check((1...300).allSatisfy { !watch.isStill(at: 100 + Double($0) * 0.5, now: start + Double($0)) }, "a slow video that moves is waited for")
    check(!watch.isStill(at: 250, now: start + 304.9) && watch.isStill(at: 250, now: start + 305), "one that stands still for 5 seconds isn't")
    check(!watch.isStill(at: 240, now: start + 306), "going back counts as moving")
    check(BetterStream.lead(attempt: 0, speed: 1) == 12 && BetterStream.lead(attempt: 1, speed: 2) == 40 && BetterStream.lead(attempt: 9, speed: 0.5) == 60, "more time after each miss")
    check(BetterStream.label(remux, file: files[remux.id]) == "4K · HDR10 · 5.1", "what it's called")

    var facts = StreamFacts(engine: "Universal Engine", width: 3840, height: 1600, videoCodec: "hevc", transfer: "pq", bitrate: 24_300_000,
                            audioCodec: "truehd", audioProfile: "Dolby TrueHD + Dolby Atmos", audioChannels: 8, audioLanguage: "English", buffered: 42.7, size: 18_000_000_000)
    check(facts.rows.map(\.value) == ["4K (3840 × 1600)", "HDR10", "HEVC, 24.3 Mbps", "Dolby TrueHD Atmos 7.1, English", "18.0 GB", "42 seconds", "Universal Engine"],
          "what's playing, in words")
    for invalid in [Double.infinity, .nan, .greatestFiniteMagnitude] {
        facts.buffered = invalid
        check(!facts.rows.contains { $0.name == "Loaded ahead" }, "invalid buffer durations are omitted safely")
    }
    facts.showsHDR = false; facts.dolbyVision = true
    check(facts.rows[1].value == "Dolby Vision, shown in standard color", "says when the screen doesn't get HDR")
    facts.dolbyVision = false; facts.transfer = "bt.1886"
    check(facts.rows[1].value == "Standard" && StreamFacts().rows.isEmpty, "standard color, and nothing made up")
}

// A playlist saved as if it were a movie cannot play offline.
do {
    let plain = URL(string: "https://example.invalid/stream")!
    let playlist = URL(string: "https://example.invalid/show.M3U?part=1")!
    check(MediaRules.isPlaylist(url: playlist, filename: "episode.mkv", container: nil),
          "a filename hint cannot conceal a playlist URL")
    check(MediaRules.isPlaylist(url: plain, filename: "show.MPD", container: nil) &&
          MediaRules.isPlaylist(url: plain, filename: "show.m3u8", container: nil),
          "DASH and HLS in the filename are streaming-only")
    check(MediaRules.isPlaylist(url: plain, filename: nil, container: "hls") &&
          MediaRules.isPlaylist(url: plain, filename: nil, container: "dash"),
          "extensionless manifests are identified by their probed format")
    check(!MediaRules.isPlaylist(url: plain, filename: "show.m3u8.mp4", container: "mov,mp4"),
          "ordinary movies remain downloadable")
}

do {
    var writes = LibraryWriteState()
    let mine = LibraryWriteState.Key(session: "one", profile: "A", title: "movie")
    let other = LibraryWriteState.Key(session: "one", profile: "B", title: "movie")
    let signedInAgain = LibraryWriteState.Key(session: "two", profile: "A", title: "movie")
    writes.begin(mine)
    writes.begin(mine)
    writes.end(mine)
    check(writes.shouldKeep(mine, stamp: nil), "one of two queued saves is still pending")
    check(!writes.shouldKeep(other, stamp: "t") && !writes.shouldKeep(signedInAgain, stamp: "t"),
          "a pending write cannot protect a stale entry in a different profile or login")
    writes.end(mine)
    check(!writes.shouldKeep(mine, stamp: "t"), "a failed write is no longer protected")
    writes.confirm(mine, stamp: "t")
    check(writes.shouldKeep(mine, stamp: "t") && !writes.shouldKeep(other, stamp: "t")
          && !writes.shouldKeep(signedInAgain, stamp: "t"), "confirmation belongs to the original profile and login")
    writes.confirm(mine, stamp: "u")
    check(!writes.shouldKeep(mine, stamp: "t") && writes.shouldKeep(mine, stamp: "u"),
          "only the latest confirmed revision is protected")
}

do {
    let film = 1280.0 / 536
    func points(_ w: Double, _ h: Double, _ aspect: Double) -> Double {
        (MediaRules.subtitleSize(width: w, height: h, aspect: aspect) ?? 0) / 720 * min(h, w / aspect)
    }
    check(abs((MediaRules.subtitleSize(width: 1133, height: 744, aspect: 16.0 / 9) ?? 0) - 38) < 0.01, "subtitles on a wide iPad")
    check(abs(points(1133, 744, film) - points(1133, 744, 16.0 / 9)) < 0.01, "a widescreen film doesn't get smaller subtitles")
    check(abs(points(1133, 744, 4.0 / 3) - points(1133, 744, 16.0 / 9)) < 0.01, "an old show doesn't get bigger ones")
    check(abs(points(440, 956, 16.0 / 9) - 20) < 0.01, "they stay readable on an upright phone")
    check(MediaRules.subtitleSize(width: 0, height: 744, aspect: film) == nil
          && MediaRules.subtitleSize(width: 1133, height: 744, aspect: 0) == nil, "no size without a screen or a picture")
}

// Title art is only shown when it says the title's own name. (Readings are what the device really read in each logo.)
do {
    func says(_ name: String, _ readings: [(String, Double)]...) -> Bool {
        TitleNames.art(reads: readings.map { $0.map { TitleNames.Reading(text: $0.0, confidence: $0.1) } }, matches: name)
    }
    check(!says("The Invisible Guest", [("L'ACCUSE", 1)], [("L'ACCUSÉ", 1)]), "title art: a French logo on an English title")
    check(!says("God's Crooked Lines", [("LES LIGNES COURBES", 1), ("DE DIEU", 1)]), "title art: another French logo")
    check(!says("En nombre de otro", [("PROXIES", 1)]), "title art: an English logo under a Spanish name")
    check(says("Proxies", [("PROXIES", 1)]) && says("L'accusé", [("L'ACCUSE", 1)]), "title art: the same name, whatever its capitals and accents")
    check(says("Shutter Island", [("SHUTTER", 1), ("ISLAND", 1)]) && says("Pulp Fiction", [("PULP", 1), ("FICTION", 1)]),
          "title art: a name on two lines")
    check(says("Seven", [("SE7EN", 1)]) && says("Spider-Man: Brand New Day", [("SPIDER-MAN", 1)])
          && says("Dune", [("DUNE: PART ONE", 1)]), "title art: a stylized, shorter or longer form of the name is kept")
    check(says("Digger", [("PuRgo", 0.3)]) && says("Anything", []) && says("Anything", [], []),
          "title art: unsure or unreadable lettering is kept")
    check(says("Bugonia", [], [("OHIA", 1)]) && says("War", [("HBO ORIGINAL", 1), ("W", 1), ("R", 1)]),
          "title art: too few letters, or only the network's name, decide nothing")
    check(says("Crime 101", [("QRXVZ", 1)], [("CRIME 101", 0.5)]), "title art: one reading that matches is enough")
    check(says("千と千尋の神隠し", [("SPIRITED AWAY", 1)]), "title art: a name in another script isn't compared")

    // The page keeps the name on the poster that was picked.
    let card = MetaItem(id: "tt1", type: "movie", name: "Proxies", poster: nil)
    let page = MetaItem(id: "tt1", type: "movie", name: "En nombre de otro", poster: nil)
    check(page.named(like: card).name == "Proxies", "page name: the one on the poster")
    check(page.named(like: MetaItem(id: "tt1", type: "movie", name: "", poster: nil)).name == "En nombre de otro", "page name: a card without one changes nothing")
    let file = MetaItem(id: "x:1", type: "movie", name: "Step.Brothers.2008.UNRATED.2160p.UHD.BluRay", poster: nil)
    check(MetaItem(id: "x:1", type: "movie", name: "Step Brothers", poster: nil).named(like: file).name == "Step Brothers", "page name: never a file name")
    let game = MetaItem(id: "g", type: "sports", name: "TBD vs Reds", poster: nil)
    check(MetaItem(id: "g", type: "sports", name: "Blues vs Reds", poster: nil).named(like: game).name == "Blues vs Reds", "page name: a game's comes from its details")
}

// Cinemeta shortens long stories to 233 characters and "...": the whole one replaces it.
do {
    func movie(_ story: String?) -> MetaItem {
        var m = MetaItem(id: "tt1", type: "movie", name: "A", poster: nil)
        m.description = story
        return m
    }
    let cut = "A young businessman wakes up in a hotel room locked from the inside with the dead body of his lover next to him. He hires a prestigious lawyer, and over one night they work together to clarify what happened in a frenetic race agai..."
    let whole = "Barcelona, Spain. A young and successful businessman accused of murder meets one night with an expert lawyer to devise a defense strategy."
    check(movie(cut).summaryCutOff && movie(cut).needsSummary, "story: a shortened one is noticed")
    check(!movie(whole).needsSummary && !movie("And then there was one...").summaryCutOff, "story: a whole one, or a short one ending in dots, is left alone")
    check(movie(nil).needsSummary && movie("  ").needsSummary, "story: a missing one is asked for")
    check(movie(cut).filling(from: movie(whole)).summary == whole, "story: the whole one replaces a shortened one")
    check(movie(whole).filling(from: movie(cut)).summary == whole && movie(cut).filling(from: movie(cut + " ")).summary == cut
          && movie(cut).filling(from: movie(nil)).summary == cut && movie(cut).filling(from: movie("TBA")).summary == cut,
          "story: never replaced by a shortened, missing or empty-handed one")
    check(!movie(whole).needsDetails && !movie(cut).needsDetails, "story: a shortened one doesn't send the page to more add-ons")
}

// Play goes by what a file is named after: never another film, a sequel or another episode while the right one is there.
do {
    func fit(_ file: String, _ names: [String], year: Int? = nil, official: Int? = nil, _ season: Int? = nil, _ episode: Int? = nil) -> TitleNames.Fit {
        TitleNames.fit(file: file, names: names, years: [year, official].compactMap { $0 }, season: season, episode: episode)
    }
    let right: [(String, [String], Int)] = [
        ("The.Invisible.Guest.2016.1080p.BluRay.x264.mkv", ["The Invisible Guest", "Contratiempo"], 2017),
        ("Contratiempo.2016.2160p.WEB-DL.mkv", ["The Invisible Guest", "Contratiempo"], 2017),
        ("Spiderman.No.Way.Home.2021.2160p.WEB-DL.mkv", ["Spider-Man: No Way Home"], 2021),
        ("Leon.1994.REMASTERED.1080p.BluRay.mkv", ["Léon: The Professional"], 1994),
        ("Marvels.The.Avengers.2012.2160p.UHD.mkv", ["The Avengers"], 2012), ("1917.2019.2160p.BluRay.mkv", ["1917"], 2019),
        ("Blade.Runner.2049.2017.2160p.mkv", ["Blade Runner 2049"], 2017), ("Wonder.Woman.1984.2020.1080p.mkv", ["Wonder Woman 1984"], 2020),
        ("Se7en.1995.2160p.UHD.BluRay.mkv", ["Seven", "Se7en"], 1995), ("Rocky.4.1985.1080p.mkv", ["Rocky IV"], 1985),
        ("Kill.Bill.Vol.2.2004.1080p.mkv", ["Kill Bill: Vol. 2"], 2004), ("[Group] Pulp Fiction (1994) [1080p].mkv", ["Pulp Fiction"], 1994),
        ("Shutter.Island.1080p.BluRay.mkv", ["Shutter Island"], 2010), ("Movies/Alien (1979)/Alien.1979.Directors.Cut.2003.2160p.mkv", ["Alien"], 1979),
    ]
    for (file, names, year) in right { check(fit(file, names, year: year) == .right, "file name: \(file)") }
    let other: [(String, [String], Int)] = [
        ("The.Matrix.Reloaded.2003.2160p.mkv", ["The Matrix"], 1999), ("The.Matrix.Revolutions.2003.2160p.mkv", ["The Matrix Reloaded"], 2003),
        ("The.Lord.of.the.Rings.The.Two.Towers.2002.2160p.mkv", ["The Lord of the Rings: The Fellowship of the Ring"], 2001),
        ("Kill.Bill.Vol.1.2003.1080p.mkv", ["Kill Bill: Vol. 2"], 2004), ("Dune.1984.1080p.BluRay.mkv", ["Dune"], 2021),
        ("Harry.Potter.and.the.Deathly.Hallows.Part.1.2010.1080p.mkv", ["Harry Potter and the Deathly Hallows: Part 2"], 2011),
        ("Deadpool.2.2018.2160p.mkv", ["Deadpool"], 2016), ("Gone.Girl.2014.1080p.mkv", ["The Invisible Guest", "Contratiempo"], 2016),
        ("Fargo.S01E02.1080p.mkv", ["Fargo"], 1996),
    ]
    for (file, names, year) in other { check(fit(file, names, year: year) == .other, "another title's file: \(file)") }
    check(fit("a8f3e1.mkv", ["Dune"], year: 2021) == .unsure && fit("", ["Dune"], year: 2021) == .unsure && fit("Dune.2021.1080p.mkv", [], year: 2021) == .unsure,
          "file name: one that says nothing decides nothing")
    check(fit("Star.Wars.1977.1080p.mkv", ["Star Wars: Episode IV - A New Hope"], year: 1977) != .other, "file name: a short form isn't another film")

    check(fit("Spirited.Away.2001.1080p.BluRay.mkv", ["Spirited Away"], year: 2003, official: 2001) == .right
          && fit("Mirage.2015.1080p.mkv", ["Mirage"], year: 2019, official: 2018) == .other, "file name: the year it came out at home, or here")

    let heist = ["Money Heist", "La casa de papel"]
    check(fit("Money.Heist.S02E03.1080p.NF.WEB-DL.mkv", heist, 2, 3) == .right && fit("La.Casa.de.Papel.2x03.720p.mkv", heist, 2, 3) == .right
          && fit("Money Heist - S02E02-E03 - Title.mkv", heist, 2, 3) == .right, "file name: the right episode")
    check(fit("Money.Heist.S02E04.1080p.mkv", heist, 2, 3) == .other && fit("Money.Heist.S01E03.1080p.mkv", heist, 2, 3) == .other
          && fit("Dark.S02E03.1080p.mkv", heist, 2, 3) == .other, "file name: another episode, season or show")
    check(fit("Money.Heist.S02E01-1080p.mkv", heist, 2, 3) == .other && fit("Money.Heist.S02E01-05.1080p.mkv", heist, 2, 3) == .right, "file name: a range of episodes, not its picture size")
    check(fit("S02E03.mkv", heist, 2, 3) == .unsure && fit("03 - Episodio.mkv", heist, 2, 3) == .unsure
          && fit("Money.Heist.S01E03.mkv", heist, 0, 3) == .unsure, "file name: no show's name, or a special's numbers, decide nothing")

    typealias Fit = TitleNames.Fit
    func kept(_ fits: Fit...) -> [Int] { TitleNames.fitting(Array(fits.enumerated())) { $0.element }.map(\.offset) }
    check(kept(.other, .right, .unsure) == [1, 2], "Play leaves out another title's file")
    check(kept(.other, .unsure) == [0, 1] && kept(.other, .other) == [0, 1] && kept() == [], "but not when nothing says it's the right one (it may be a name we don't know)")
}

// The official English name, when the catalog's is another one altogether.
do {
    check(TitleNames.better("Proxies", than: "En nombre de otro") == "Proxies" && TitleNames.better("Silent Night", than: "Wsrod nocnej ciszy") == "Silent Night"
          && TitleNames.better("The Drop: A Snowfall Saga", than: "Untitled Snowfall Spinoff") == "The Drop: A Snowfall Saga", "name: the one on the poster")
    check(TitleNames.better("Shutter Island", than: "Shutter Island") == nil && TitleNames.better("WALL·E", than: "WALL-E") == nil
          && TitleNames.better("Star Wars", than: "Star Wars: Episode IV - A New Hope") == nil && TitleNames.better(" ", than: "Dune") == nil
          && TitleNames.better(nil, than: "Dune") == nil, "name: kept when it's the same one, longer or shorter")
}

print("\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)

final class LockedResult: @unchecked Sendable { var value: Double? }
