import AVKit
import Combine
import CryptoKit
import SwiftUI
import UIKit
import VideoToolbox

struct PlaybackRequest {
    var url: URL
    var headers: [String: String] = [:]
    var title: String
    var subtitle: String? = nil
    var filenameHint: String? = nil
    /// Seconds.
    var startAt: Double = 0
    /// Present for Stremio titles, so progress can sync; nil for local files.
    var seed: LibrarySeed? = nil
    var videoId: String? = nil
    /// Shared by one Instant Play launch and the backups that replace it, so late results from an
    /// earlier launch of the same title never land in a new one.
    var launchID: UUID? = nil
    var edition: Edition? = nil
    var nextVideoId: String? = nil
    /// The next episode, for the Next Episode countdown. Nil for movies and the last episode.
    var nextTarget: StreamTarget? = nil
    var subtitleLoader: (() async -> [AddonSubtitle])? = nil
    /// The Stremio account progress goes to. Next Episode passes the previous episode's along;
    /// otherwise it's the profile active when playback starts.
    var account: AppModel.SyncAccount? = nil

    // Only automatic playback builds a bounded list of independent fallback requests.
    var alternatives: [PlaybackRequest] = []

    /// A live channel or game: it never resumes, saves no resume point, and a backup opens at the live
    /// edge instead of the old stream's time (two providers can use different timelines).
    var isLive = false
    /// The id the library saved this episode under before its addon renamed it. When playback starts,
    /// this device's save moves from it to `videoId`.
    var renamedFrom: String? = nil
    /// A local file's own key (see `LocalFileKey`), so two files with the same name never share a spot.
    var localKey: String? = nil
    /// What the file really contains, when it was opened before playing (see `StreamProber`).
    var probe: ProbedFile? = nil
    /// The stream it is, what that was looked up for and all that was found, to compare it with others while it plays.
    var stream: StreamItem? = nil
    var target: StreamTarget? = nil
    var streams: StreamsModel? = nil
    /// Picked by Watcher, not by hand: a clearly better one may take over.
    var isAutomatic = false
    /// It took over from another stream of the same video. That happens by itself once.
    var isUpgrade = false
    /// Streams of this video that already failed: never the better one.
    var failed: [StreamItem] = []

    /// Let live and adaptive players keep the audio aligned with their rendition.
    var chooseFileAudio: Bool {
        !isLive && !MediaRules.isPlaylist(url: url, filename: filenameHint, container: probe?.container)
    }

    /// Key for the on-device resume point.
    var resumeKey: String { videoId ?? localKey ?? "file:" + url.lastPathComponent }

    /// Apple's player for formats it handles natively (AirPlay, PiP, Dolby audio passthrough);
    /// mpv for MKV and anything else it can't open, and when Subtitles is on and they come from addons.
    var automaticEngine: PlayerEngine {
        // A file Apple's player already showed with sound but no picture goes straight to mpv next time.
        if AppleCantShow.contains(self) { return .mpv }
        // (Addons have none for live channels and games.)
        let wantsSubtitles = subtitleLoader != nil && !isLive && UserDefaults.standard.bool(forKey: Pref.autoSubtitles)
        // The file was opened: its real container, video storage and sound decide, not its name.
        if let probe {
            let languages = UserDefaults.standard.string(forKey: Pref.subtitleLanguages) ?? "en,eng"
            return probe.prefersApple(hardwareAV1: BestStream.hardwareAV1, languages: BestStream.audioLanguages,
                                      subtitles: wantsSubtitles ? languages : nil) ? .apple : .mpv
        }
        let name = (filenameHint ?? url.lastPathComponent).lowercased()
        let ext = (name as NSString).pathExtension
        // Audio formats AVPlayer can't decode would play silently, so send those to mpv.
        if name.contains("truehd") || name.contains("dts") { return .mpv }
        let apple: Set<String> = ["mp4", "m4v", "mov", "m3u8", "mp3", "m4a", "aac", "wav", "caf"]
        let mpv: Set<String> = ["mkv", "mka", "avi", "webm", "flv", "wmv", "asf", "ts", "m2ts", "mts", "mpg",
                                "mpeg", "vob", "ogv", "ogg", "divx", "xvid", "rm", "rmvb", "3gp", "iso", "flac", "opus"]
        if apple.contains(ext) { return wantsSubtitles ? .mpv : .apple }
        if mpv.contains(ext) { return .mpv }
        // Unknown (many debrid links have no extension): mpv plays anything. Apple's player would
        // often show its audio-only screen (sound, no picture) for an MKV or HEVC file it can't show.
        return .mpv
    }
}

/// Files Apple's player opened but couldn't show (sound over its audio-only screen). Remembered on the device,
/// by file name (or link), so the next Play of the same file opens in mpv straight away.
enum AppleCantShow {
    private static let key = "watcher.appleCantShow"
    private static let limit = 300

    private static func name(_ request: PlaybackRequest) -> String {
        BestStream.appleFailureKey(filename: request.filenameHint, url: request.url)
    }

    static var known: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    static func contains(_ request: PlaybackRequest) -> Bool {
        known.contains(name(request))
    }

    static func remember(_ request: PlaybackRequest) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        let n = name(request)
        list.removeAll { $0 == n }
        list.append(n)
        UserDefaults.standard.set(Array(list.suffix(limit)), forKey: key)
    }
}

/// The Subtitles setting in Apple's player: with it on, the file's own subtitles in the viewer's language come
/// on. With it off, the device's own caption setting decides, as in any other app.
@MainActor
enum AppleSubtitles {
    /// The file's subtitle choices, for the player's menu.
    @discardableResult
    static func turnOn(for item: AVPlayerItem) async -> AVMediaSelectionGroup? {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return nil }
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Pref.autoSubtitles) else { return group }
        let options = group.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        let languages = options.map { $0.extendedLanguageTag ?? $0.locale?.identifier }
        if let best = LanguageCode.order(languages, for: defaults.string(forKey: Pref.subtitleLanguages) ?? "").first {
            item.select(options[best], in: group)
        }
        return group
    }
}

/// The sound Apple's player starts with: by the audio language setting and `SoundChoice`, like the Universal
/// Engine. (By itself it goes by the device's language and the file's "default" mark.)
@MainActor
enum AppleSound {
    @discardableResult
    static func turnOn(for item: AVPlayerItem, chooseFileAudio: Bool) async -> AVMediaSelectionGroup? {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return nil }
        let options = group.options.filter { $0.isPlayable }
        let initial = item.currentMediaSelection.selectedMediaOption(in: group)
        guard chooseFileAudio, options.count > 1,
              initial?.hasMediaCharacteristic(.describesVideoForAccessibility) != true else { return group }
        // Each track's codec, language and channel count (none for a playlist).
        var tracks: [(codec: FourCharCode, language: String?, channels: Int)] = []
        for track in (try? await item.asset.loadTracks(withMediaType: .audio)) ?? [] {
            guard let (formats, language) = try? await track.load(.formatDescriptions, .languageCode) else { continue }
            for format in formats {
                let channels = format.audioStreamBasicDescription.map { Int($0.mChannelsPerFrame) } ?? 0
                tracks.append((format.mediaSubType.rawValue, LanguageCode.canonical(language), channels))
            }
        }
        let sounds = options.map { option -> ProbedFile.Audio in
            // Several subtypes can be adaptive renditions of one option.
            guard option.mediaSubTypes.count == 1, let codec = option.mediaSubTypes.first?.uint32Value else {
                return ProbedFile.Audio(codec: "", channels: 0, profile: nil)
            }
            let language = option.extendedLanguageTag ?? option.locale?.identifier
            let same = tracks.filter { $0.codec == codec && $0.language == LanguageCode.canonical(language) }
            // Two tracks may have the same language and codec. Their order is not an identifier.
            let counts = Set(same.map(\.channels))
            let channels = counts.count == 1 ? counts.first ?? 0 : 0
            return ProbedFile.Audio(codec: name(codec), channels: channels, profile: nil, language: language,
                                    title: option.displayName, isDefault: option == (initial ?? group.defaultOption),
                                    isExtra: option.hasMediaCharacteristic(.describesVideoForAccessibility)
                                        || option.hasMediaCharacteristic(.isAuxiliaryContent))
        }
        // Leave adaptive choices and late track changes to the player or the viewer.
        if !Task.isCancelled, sounds.allSatisfy({ !$0.codec.isEmpty }),
           let best = SoundChoice.best(sounds, languages: BestStream.audioLanguages),
           item.currentMediaSelection.selectedMediaOption(in: group) == initial, initial != options[best] {
            item.select(options[best], in: group)
        }
        return group
    }

    private static func name(_ codec: FourCharCode) -> String {
        switch codec {
        case kAudioFormatEnhancedAC3: return "eac3"
        case kAudioFormatAC3: return "ac3"
        case kAudioFormatAppleLossless: return "alac"
        case kAudioFormatFLAC: return "flac"
        case kAudioFormatLinearPCM: return "pcm_s16le"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: return "aac"
        case kAudioFormatMPEGLayer3: return "mp3"
        default: return ""
        }
    }
}

/// Tracks one playback for resume and Stremio progress, whichever player is showing it.
@MainActor
final class PlaybackSession {
    let request: PlaybackRequest
    private weak var model: AppModel?
    private var unsyncedWatched: Double = 0
    private var lastPosition: Double?
    private var lastSync = Date()
    private(set) var finished = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0

    /// Movies get "More Like This" at the end; similar titles load in the background.
    let isMovie: Bool
    private var similarTask: Task<[MetaItem], Never>?
    /// Set by the player so the session can close it (movie ended, or More Like This tapped).
    var requestClose: (() -> Void)?
    private(set) var wantsPostPlay = false
    /// Fixed when playback starts, so a profile switch mid-video (say, during Picture in Picture)
    /// can't send this video's progress to the other profile's account.
    let account: AppModel.SyncAccount?

    var isCurrentProfile: Bool {
        guard let account, let model else { return false }
        return account.key == model.authKey && account.profileId == model.activeProfileId
    }

    init(request: PlaybackRequest, model: AppModel?) {
        self.request = request
        self.model = model
        account = request.account ?? model?.currentAccount
        self.position = request.startAt
        // An episode its addon renamed: this device's save moves to the new id now, for the profile this
        // playback belongs to (never whichever profile happens to be active later).
        if let old = request.renamedFrom, let videoId = request.videoId {
            let profile = account?.profileId ?? model?.activeProfileId
            LocalResume.move(from: old, to: videoId, profile: profile)
            model?.movePendingCloses(from: old, to: videoId, profile: profile)
        }
        isMovie = PostPlay.eligible(request)
        if isMovie, let seed = request.seed {
            let known = Set(model?.library.filter { $0.isWatched || $0.isInLibrary }.map(\.id) ?? [])
                .union(NotInterested.ids(profile: account?.profileId ?? model?.activeProfileId))
            let meta = MetaItem(id: seed.id, type: seed.type, name: seed.name, poster: seed.poster)
            similarTask = Task { await TasteRecommender.similar(to: meta, known: known) }
        }
    }

    /// When this movie's end credits start: the file's own chapters, then TheIntroDB, then what the frames show.
    /// Nil when none knows.
    private var knownCreditsStart: Double? {
        guard let credits = chapterCredits ?? introDBCredits ?? detectedCredits, duration > 300,
              credits > duration * 0.5, credits < duration - 5 else { return nil }
        return credits
    }
    var inCredits: Bool { PostPlay.inCredits(position: position, duration: duration, creditsStart: knownCreditsStart) }
    /// Closed (✕ or a swipe) to watch the credits: stays hidden for the rest of this movie.
    private(set) var moreLikeThisDismissed = false
    func dismissMoreLikeThis() { moreLikeThisDismissed = true }
    /// The credits, the next episode or the titles after the movie are showing.
    var isEnding: Bool { inCredits || upNext.visible || showcaseInPlayer || wantsPostPlay }
    /// Whether the player should show its "More Like This" button right now.
    var showsMoreLikeThisButton: Bool { isMovie && !finished && !moreLikeThisDismissed && !showcaseInPlayer && inCredits }
    /// Closing the player now goes to the More Like This screen: during the credits (unless the button was
    /// closed to watch them), at the very end, or when the button was tapped.
    var closesToPostPlay: Bool { wantsPostPlay || (inCredits && !moreLikeThisDismissed) }

    func similarTitles() async -> [MetaItem] { await similarTask?.value ?? [] }

    // MARK: Showcase in the player (iPhone and iPad)

    /// Set by a player that can show the showcase over itself, with the credits going on in a small
    /// window (creditsWindow true) or, once the movie is over, without it. False when it can't right
    /// now (in Picture in Picture), and then the player closes to the showcase as before.
    var showShowcase: ((_ creditsWindow: Bool) -> Bool)?
    /// Set by the player: the movie ended under the showcase, so its credits window goes away.
    var creditsWindowEnded: (() -> Void)?
    /// The player is showing the showcase over the movie: closing it doesn't show the showcase again.
    private(set) var showcaseInPlayer = false
    /// What was picked in the showcase in the player; PlayerPresenter does it once the player has closed.
    enum ShowcaseChoice { case play(MetaItem), info(MetaItem) }
    private(set) var showcaseChoice: ShowcaseChoice?

    /// Leaves the movie for "More Like This": the showcase over the player when it can show it there,
    /// else the player closes to it. movieOver: the movie reached its very end.
    func openMoreLikeThis(movieOver: Bool = false) {
        guard isMovie else { return }
        if showcaseInPlayer {
            if movieOver { creditsWindowEnded?() }
            return
        }
        guard !wantsPostPlay else { return }
        wantsPostPlay = true
        if showShowcase?(!movieOver) == true {
            showcaseInPlayer = true
        } else {
            requestClose?()
        }
    }

    /// The credits started: the showcase comes up by itself, with the credits rolling on in the small window.
    /// 5 seconds after their real start when the file's chapters, TheIntroDB or the frames themselves show it,
    /// else at the cautious guess near the end (see PostPlay.inCredits). Not again after the window was tapped
    /// or the button closed.
    private func showcaseAtCreditsIfNeeded(playing: Bool) {
        guard isMovie, playing, !finished, !moreLikeThisDismissed, !wantsPostPlay, inCredits,
              let showShowcase else { return }
        if let start = knownCreditsStart, position < start + Self.showcaseDelay { return }
        // Tried every second until the player can show it (it can't in Picture in Picture).
        if showShowcase(true) {
            wantsPostPlay = true
            showcaseInPlayer = true
        }
    }

    /// The credits window was tapped: back to the movie, full screen, for the rest of the credits.
    func backToMovie() {
        showcaseInPlayer = false
        wantsPostPlay = false
        moreLikeThisDismissed = true
    }

    /// Watch Now, More Info or ✕ in the showcase in the player: the player closes, then it's done.
    func closeShowcase(choosing choice: ShowcaseChoice?) {
        showcaseChoice = choice
        requestClose?()
    }

    // MARK: Next Episode

    /// What the Next Episode card shows; the players observe it.
    let upNext = UpNextState()
    /// Set by PlayerPresenter: close this player and start the next episode.
    var onPlayNext: ((PlaybackRequest) -> Void)?
    private var introDBCredits: Double?
    private var chapterCredits: Double?
    /// Movies: where the credits start, found in the file's own frames (CreditsDetector).
    private var detectedCredits: Double?
    /// The movie's TheIntroDB lookup has answered (with or without a time).
    private var introDBAnswered = false
    #if os(iOS)
    private var creditsDetector: CreditsDetector?
    private var creditsDetectionStarted = false
    #endif
    /// How long after the credits start the showcase comes up.
    static let showcaseDelay: Double = 5
    private(set) var recovering = false
    /// Backups from providers that answered after playback started (this playback only).
    private var lateBackups: [PlaybackRequest] = []

    /// Late results re-rank everything, so once they arrive lateBackups holds the whole order.
    private var rerankedBackups = false
    private var backups: [PlaybackRequest] { (rerankedBackups ? [] : request.alternatives) + lateBackups }

    /// Whether a failing stream can hand over to a backup right now.
    var canRecover: Bool {
        !finished && !recovering && onPlayNext != nil && !backups.isEmpty
            && UserDefaults.standard.bool(forKey: Pref.recover)
    }

    /// Set when this stream failed (or stalled) with no backup yet; the next backup to arrive takes over.
    private(set) var waitingForBackup = false
    /// The stalled stream, hidden for a week only if a backup actually replaces it.
    private var markWhenReplaced: URL?
    /// Set by the player: true while the picture is moving again, checked right before switching.
    var isPlayingFine: (() -> Bool)?

    /// `ranked` is the best-first list from every provider that has answered so far. It replaces
    /// the backup order, so a strong late result moves ahead of weaker earlier ones.
    func addLateBackups(_ ranked: [PlaybackRequest]) {
        guard !finished, !recovering else { return }
        var excluded = request.failed + [request.stream].compactMap { $0 }
        var merged: [PlaybackRequest] = []
        for item in ranked + backups where item.edition == request.edition {
            if merged.count >= 3 { break }
            guard !BadStreams.isBad(item.url) else { continue }
            if let stream = item.stream {
                guard BetterStream.isNewCandidate(stream, excluding: excluded) else { continue }
                excluded.append(stream)
            } else if item.url == request.url || merged.contains(where: { $0.url == item.url }) {
                continue
            }
            var copy = item
            copy.alternatives = []
            merged.append(copy)
        }
        rerankedBackups = true
        lateBackups = merged
        if waitingForBackup, !lateBackups.isEmpty {
            waitingForBackup = false
            let stalled = markWhenReplaced
            markWhenReplaced = nil
            if isPlayingFine?() == true { return }   // it recovered on its own: keep it
            recoverStream(stalled: stalled)
        }
    }

    /// The player gave up on this stream. One this device can't show is hidden from the stream list for a week.
    /// One that didn't open, or lost its connection, is looked at once more first: only a link its server
    /// really refuses is hidden, never one that failed because the internet did.
    func streamFailed(_ failure: StreamFailure) {
        let url = request.url, headers = request.headers
        if failure == .cantShow {
            BadStreams.mark(url)
        } else if !url.isFileURL {
            Task {
                guard await NetworkStatus.shared.reachesInternet() else { return }
                let outcome = await StreamProber.look(at: url, headers: headers)
                if outcome == .unplayable || (failure == .notVideo && outcome.file != nil) { BadStreams.mark(url) }
            }
        }
        recoverOrWait()
    }

    private var connectionCheck: Task<Void, Never>?

    /// Switches to the best backup now, or as soon as one arrives from a slower provider.
    /// `markWhenReplaced` is a stalled stream's URL, hidden only if a backup actually replaces it.
    /// While the internet can't be reached nothing is switched or hidden: no backup could play either.
    func recoverOrWait(markWhenReplaced url: URL? = nil) {
        connectionCheck?.cancel()
        connectionCheck = Task { [weak self] in
            var outage = false
            while !Task.isCancelled, await !NetworkStatus.shared.reachesInternet() {
                outage = true
                try? await Task.sleep(for: .seconds(3))
            }
            // It was the internet, not the stream: a stalled one gets a moment to go on by itself, and isn't hidden.
            if outage, url != nil { try? await Task.sleep(for: .seconds(10)) }
            guard let self, !Task.isCancelled else { return }
            if self.isPlayingFine?() == true { return }   // it went on by itself meanwhile
            self.switchOrWait(stalled: outage ? nil : url)
        }
    }

    private func switchOrWait(stalled url: URL?) {
        if backups.isEmpty {
            waitingForBackup = !finished && !recovering && UserDefaults.standard.bool(forKey: Pref.recover)
            markWhenReplaced = waitingForBackup ? url : nil
        } else {
            recoverStream(stalled: url)
        }
    }

    /// Playback recovered on its own (a stall cleared): stop waiting to switch.
    func stopWaitingForBackup() {
        connectionCheck?.cancel()
        waitingForBackup = false
        markWhenReplaced = nil
    }

    /// `stalled` is a stream that only stopped loading for a while: it's hidden for a week only here,
    /// once the retry setting, this playback's session and account, and a backup all allow the switch.
    /// With retries off (or nothing to switch to) it stays listed, since a stall can clear by itself.
    func recoverStream(stalled: URL? = nil) {
        let pool = backups
        guard !finished, !recovering, let launch = onPlayNext,
              UserDefaults.standard.bool(forKey: Pref.recover),
              let account, account.key == model?.currentAccount?.key,
              account.profileId == model?.activeProfileId,
              var replacement = pool.first else { return }
        if let stalled { BadStreams.mark(stalled) }
        recovering = true
        nextLookup?.cancel()
        upNext.hide()
        // A live backup opens at its own live edge; a movie or episode continues from the same scene.
        replacement.startAt = request.isLive ? 0 : (established ? position : request.startAt)
        replacement.alternatives = Array(pool.dropFirst())
        replacement.launchID = request.launchID
        replacement.failed = request.failed + [request.stream].compactMap { $0 }
        if request.isUpgrade { replacement.isAutomatic = false }
        launch(replacement)
    }

    /// A better stream has taken over from this one, in the same player.
    func replaced() {
        recovering = true
        nextLookup?.cancel()
        connectionCheck?.cancel()
        upNext.hide()
    }

    /// Closes the player and opens this stream at the same spot, when the change can't be made while it plays.
    func reopen(with other: PlaybackRequest) -> Bool {
        guard !finished, !recovering, let launch = onPlayNext else { return false }
        replaced()
        var other = other
        other.startAt = established ? position : request.startAt
        launch(other)
        return true
    }

    private var nextLookup: Task<Void, Never>?
    private var nextRequest: PlaybackRequest?
    private var nextAttempts = NextEpisodeAttempts()
    private var advancing = false
    private var upNextDismissed = false

    /// When the Next Episode card appears: when the end credits start, or 30 seconds before the end.
    private var upNextStart: Double? {
        guard request.nextTarget != nil, duration > 300 else { return nil }
        if let credits = chapterCredits ?? introDBCredits, credits > duration * 0.5, credits < duration - 5 { return credits }
        return duration - 30
    }

    private var startsNextEpisode: Bool {
        guard let account, let model else { return false }
        return UserDefaults.standard.bool(forKey: Pref.autoplayNext) && !Pref.manual && !recovering && !finished
            && !advancing && account.key == model.currentAccount?.key && account.profileId == model.activeProfileId
    }

    /// The episode was over before the next one's stream was found: it starts as soon as it is.
    private var endedBeforeNext = false

    private func findNextEpisode() {
        guard nextLookup == nil, nextRequest == nil, !upNextDismissed, startsNextEpisode,
              let target = request.nextTarget, target.video?.isUpcoming != true, let model,
              nextAttempts.start(atEnd: endedBeforeNext) else { return }
        nextLookup = Task { @MainActor [weak self] in
            let next = await UpNext.request(for: target, model: model)
            guard let self else { return }
            self.nextLookup = nil
            guard !Task.isCancelled, self.startsNextEpisode, !self.upNextDismissed else { return }
            self.nextRequest = next
            if self.endedBeforeNext {
                // The end event may have arrived while a failed prefetch was in flight.
                if next == nil { self.findNextEpisode() } else { self.playNext() }
            }
        }
    }

    /// The video reached its very end. The players say so themselves, since Apple's stops reporting the time there.
    func reachedEnd() {
        guard !finished, !recovering, !isPlaceholderClip else { return }
        if isMovie {
            // (Without a known length it may just be all there was before the connection dropped.)
            if duration > 0, !moreLikeThisDismissed { openMoreLikeThis(movieOver: true) }
        } else if startsNextEpisode, upNextStart != nil, !upNextDismissed {
            if nextRequest != nil {
                playNext()
            } else {
                endedBeforeNext = true
                findNextEpisode()
            }
        }
    }

    private func updateUpNext(position: Double, playing: Bool) {
        guard startsNextEpisode, let start = upNextStart else { return }
        // Find the next episode's stream a minute early, so it starts the moment it's needed.
        if position >= start - 60 { findNextEpisode() }
        if position < start - 1 {
            // Seeked back out of the credits: hide the card, and offer it again next time.
            upNext.hide()
            upNextDismissed = false
            return
        }
        guard !upNextDismissed, let next = nextRequest else { return }
        if !upNext.visible {
            // The episode starts by itself once the ring around the button fills: 15 seconds of playback,
            // or the end of this episode, whichever is first.
            upNext.show(title: next.subtitle ?? "Next Episode", episode: Self.shortEpisodeLabel(request.nextTarget?.video),
                        seconds: 15)
        } else if playing {
            upNext.countDown()
            if upNext.secondsLeft <= 0 { playNext() }
        }
    }

    /// Leaves this episode for the next one ("Next Episode" button, or the countdown running out).
    func playNext() {
        guard let next = nextRequest, startsNextEpisode, !upNextDismissed, let onPlayNext else { return }
        advancing = true
        nextRequest = nil
        upNext.hide()
        onPlayNext(next)
    }

    /// "S1 E2" (no dot, it sits right after "Next Episode"); "Special 3"; "E4"; empty when unknown.
    static func shortEpisodeLabel(_ video: Video?) -> String {
        switch (video?.season, video?.episode) {
        case let (s?, e?): return s == 0 ? "Special \(e)" : "S\(s) E\(e)"
        case let (nil, e?): return "E\(e)"
        default: return ""
        }
    }

    /// "Watch Credits": hide the card for the rest of this episode.
    func dismissUpNext() {
        upNextDismissed = true
        upNext.hide()
    }

    // MARK: Skip Intro / Recap

    private var introDBSegments: [SkipSegment] = []
    private var chapterSegments: [SkipSegment] = []
    private var introDBRequested = false
    private var autoSkipped: Set<SkipSegment> = []

    /// Intro and recap times: TheIntroDB first, the file's own chapters for anything it doesn't have.
    var skipSegments: [SkipSegment] {
        // The file's own chapters are timed to this exact release; the databases are timed to
        // one particular release and can be off by a few seconds on others.
        let kinds = Set(chapterSegments.map(\.kind))
        var list = chapterSegments + introDBSegments.filter { !kinds.contains($0.kind) }
        // Found by recognising the theme music in this very file: the most exact of all.
        if let detectedIntro { list = list.filter { $0.kind != .intro } + [detectedIntro] }
        return list.sorted { $0.start < $1.start }
    }

    /// The intro found by the theme-music detector, timed to this exact file.
    private(set) var detectedIntro: SkipSegment?
    /// What the player is really showing, and whether there's anything better.
    private(set) lazy var check = StreamCheck(session: self)

    func setDetectedIntro(_ segment: SkipSegment) { detectedIntro = segment }

    /// Movies: the credits chapter in the file, if it has one (its other chapters aren't skipped in a movie).
    func setChapterCredits(_ start: Double?) { chapterCredits = start }

    /// A movie whose credits time nobody knows: from about half an hour before the end, a second, silent
    /// player looks at its last frames for where the credits start. Once per playback.
    private func detectCreditsIfNeeded() {
        #if os(iOS)
        let askedIntroDB = request.seed?.id.hasPrefix("tt") == true
        guard isMovie, !creditsDetectionStarted, !finished, !request.isLive, duration > 600,
              chapterCredits == nil, introDBCredits == nil, introDBAnswered || !askedIntroDB,
              position >= max(duration * 0.6, duration - 35 * 60) else { return }
        creditsDetectionStarted = true
        let detector = CreditsDetector()
        creditsDetector = detector
        detector.start(url: request.url, headers: request.headers, duration: duration) { [weak self] start in
            self?.detectedCredits = start
            self?.creditsDetector = nil
        }
        #endif
    }

    func addChapterSegments(_ result: IntroDB.Result) {
        chapterSegments = result.segments
        chapterCredits = result.creditsStart
    }

    /// The intro or recap playing right now, until its last second.
    func activeSkip(at position: Double) -> SkipSegment? {
        skipSegments.first { position >= $0.start - 0.5 && position < $0.end - 1 }
    }

    /// With "Skip intros and recaps automatically" on: the segment to jump past right now.
    /// Each one once, and only when playback runs into it, so seeking back to watch an intro isn't undone.
    func autoSkip(at position: Double) -> SkipSegment? {
        guard UserDefaults.standard.bool(forKey: Pref.autoSkipIntros),
              let segment = activeSkip(at: position), !autoSkipped.contains(segment),
              position - segment.start < 5 else { return nil }
        autoSkipped.insert(segment)
        return segment
    }

    private func loadIntroDB() {
        guard !introDBRequested else { return }
        let durationMs = duration > 0 ? Int(duration * 1000) : nil
        if isMovie, let imdb = request.seed?.id, imdb.hasPrefix("tt") {
            // Movies: only the end credits matter (when More Like This appears).
            introDBRequested = true
            Task { [weak self] in
                let found = await IntroDB.movieCredits(imdb: imdb, durationMs: durationMs)
                await MainActor.run {
                    self?.introDBCredits = found
                    self?.introDBAnswered = true
                }
            }
            return
        }
        guard let ep = IntroDB.episode(from: request.videoId) else { return }
        introDBRequested = true
        Task { [weak self] in
            let found = await IntroDB.segments(imdb: ep.imdb, season: ep.season, episode: ep.episode, durationMs: durationMs)
            await MainActor.run {
                self?.introDBSegments = found.segments
                self?.introDBCredits = found.creditsStart
            }
        }
    }

    /// Called about once a second by the player.
    /// True once this playback has a real position: it actually played, or the player confirmed a seek
    /// (its opening seek to the resume point, or the viewer's own, even to zero). Until then, closing leaves
    /// the previous resume point (and its pending upload) as it was, and a switch to mpv uses the
    /// requested start instead of whatever the failed player reported.
    private(set) var established = false

    /// The stream turned out to be a debrid service's "not cached yet" clip (a short video saying the file is
    /// still downloading) instead of the movie or episode. It's replaced by the next stream when there is
    /// one, and it never saves progress, so it can't clear or move the real resume point.
    private(set) var isPlaceholderClip = false
    private var placeholderChecked = false

    private func checkForPlaceholderClip(duration: Double) {
        guard !placeholderChecked, duration.isFinite, duration > 0 else { return }
        placeholderChecked = true
        guard ProgressRules.isPlaceholderClip(duration: duration, isLive: request.isLive,
                                              isTitle: request.seed != nil) else { return }
        isPlaceholderClip = true
        unsyncedWatched = 0
        // Not hidden for a week: the file is downloading and will play properly in a few minutes.
        switchOrWait(stalled: nil)
    }

    func tick(position: Double, duration: Double, playing: Bool, keepAwake: Bool? = nil) {
        // Keep the screen from dimming and locking while the video is playing; a paused video can sleep as usual.
        let awake = !finished && (keepAwake ?? playing)
        if UIApplication.shared.isIdleTimerDisabled != awake { UIApplication.shared.isIdleTimerDisabled = awake }
        checkForPlaceholderClip(duration: duration)
        guard position.isFinite, !isPlaceholderClip else { return }
        if playing { established = true }
        // Before that, the player's time is only where it's opening (often zero, mid-seek): it isn't saved.
        guard established else { return }
        // System controls and PiP may seek without calling the overlay's seeked(to:).
        // A late response for the previous ending must not interrupt a replay.
        if endedBeforeNext, position + 2 < self.position {
            endedBeforeNext = false
            nextAttempts = NextEpisodeAttempts()
        }
        // Count only normal playback as watched time, never jumps from seeking.
        if playing, let last = lastPosition, position > last, position - last < 3 {
            unsyncedWatched += position - last
        }
        lastPosition = position
        self.position = position
        if duration.isFinite, duration > 0 { self.duration = duration }
        if self.duration > 0 {
            loadIntroDB()
            detectCreditsIfNeeded()
        }
        updateUpNext(position: position, playing: playing)
        if Date().timeIntervalSince(lastSync) > 60 { sync(closing: false) }
        // Both engines report EOF explicitly. A pause or a buffer stall can occur in the last frame.
        showcaseAtCreditsIfNeeded(playing: playing)
    }

    func seeked(to position: Double) {
        guard position.isFinite else { return }
        established = true
        lastPosition = position
        self.position = position
        if endedBeforeNext {
            endedBeforeNext = false
            nextAttempts = NextEpisodeAttempts()
        }
    }

    /// The Picture in Picture window was closed: iOS may quit the app before the player is, so this spot is
    /// saved now.
    func saveNow() {
        guard established, !finished, !request.isLive else { return }
        sync(closing: false)
    }

    func finish() {
        guard !finished else { return }
        finished = true
        #if os(iOS)
        creditsDetector?.stop()
        creditsDetector = nil
        #endif
        UIApplication.shared.isIdleTimerDisabled = false
        nextLookup?.cancel()
        connectionCheck?.cancel()
        // Another account's profile now: this one's progress isn't theirs. (When the session only ended, it's kept
        // for when the viewer signs in again.)
        if let account, model?.stillHas(account) != true { return }
        if recovering {
            if unsyncedWatched > 0 { sync(closing: false) }
            return
        }
        // Playback never started (a stream error before the first frame) and nothing was sought: keep the
        // last save. Live channels and games never save a resume point; local files still do.
        guard established, !request.isLive, !isPlaceholderClip else { return }
        // Saved on the device and, when it's going to Stremio, marked pending in the same step before the
        // upload is queued: reopening (or relaunching) before it lands resumes here, not at an older time.
        let revision = LocalResume.record(ProgressRules.localResume(position: position, duration: duration), for: request.resumeKey,
                                          profile: account?.profileId ?? model?.activeProfileId,
                                          pending: willSync)
        sync(closing: true, revision: revision)
    }

    /// The viewer is closing at the start (under `ProgressRules.restartSeconds`) of a playback that really
    /// started (it played, or a seek was confirmed; never the zero a player shows while opening or after a
    /// failed start): the old position is cleared on this device and in Stremio, not left in place.
    private var resetToStart: Bool { ProgressRules.clearsOnClose(established: established, position: position) }

    /// Whether `sync` would upload anything right now.
    private var willSync: Bool {
        UserDefaults.standard.bool(forKey: Pref.syncProgress) && request.seed != nil && request.videoId != nil
            && account != nil && (position > 0 || unsyncedWatched > 0 || resetToStart)
    }

    private var isSignedIn: Bool {
        guard let account, let model, case .signedIn = model.standing(of: account) else { return false }
        return true
    }

    private func sync(closing: Bool, revision: Int? = nil) {
        lastSync = Date()
        // Keep accruing watched seconds offline, and once the session has ended. The final close persists the
        // accumulated time.
        guard !isPlaceholderClip, closing || (NetworkStatus.shared.isOnline && isSignedIn) else { return }
        let reset = closing && resetToStart
        guard let seed = request.seed, let videoId = request.videoId, let account,
              position > 0 || unsyncedWatched > 0 || reset else { return }
        // Numbered when its data is taken, so an earlier upload finishing late can't clear a newer close.
        let revision = revision ?? LocalResume.nextRevision()
        model?.saveProgress(account: account, seed: seed, videoId: videoId,
                            positionMs: UInt64(max(0, position) * 1000),
                            durationMs: UInt64(max(0, duration) * 1000),
                            watchedMs: UInt64(unsyncedWatched * 1000),
                            closing: closing, nextVideoId: request.nextVideoId, revision: revision,
                            sampledAt: Date(), resetToStart: reset)
        unsyncedWatched = 0
    }
}

@MainActor
final class PlayerPresenter {
    static let shared = PlayerPresenter()
    weak var model: AppModel?

    private var session: PlaybackSession?

    /// Adds backups found after Instant Play started, if that playback is still the one showing.
    /// Only for the same launch (a backup that already took over still counts) and the same account.
    func addLateBackups(_ more: [PlaybackRequest], for first: PlaybackRequest) {
        guard let session, !session.finished, let launch = first.launchID,
              session.request.launchID == launch,
              session.request.account?.key == first.account?.key,
              session.request.account?.profileId == first.account?.profileId else { return }
        session.addLateBackups(more)
    }
    private var scopedURL: URL?
    private var pendingNext: PlaybackRequest?
    // A newer player may have opened and closed during the dismissal animation.
    private var playbackID = UUID()

    /// The player on screen.
    private weak var screen: UIViewController?

    func play(_ request: PlaybackRequest, engine: PlayerEngine? = nil) {
        let session = begin(request)
        if Self.usesMPV(request, engine: engine) {
            presentMPV(session, startAt: request.startAt, notice: nil)
        } else {
            presentApple(session)
        }
    }

    private static func usesMPV(_ request: PlaybackRequest, engine: PlayerEngine? = nil) -> Bool {
        switch engine ?? Pref.currentEngine {
        case .mpv: return true
        case .apple: return false
        case .automatic: return request.automaticEngine == .mpv
        }
    }

    private func begin(_ request: PlaybackRequest) -> PlaybackSession {
        playbackID = UUID()
        pendingNext = nil
        #if os(iOS)
        stopWaitingForFront()
        #endif
        PlaybackActivity.shared.playing = true
        if let session { session.finish() }
        let session = PlaybackSession(request: request, model: model)
        self.session = session
        connect(session)
        try? AVAudioSession.sharedInstance().setActive(true)
        watchForBetter(session)
        return session
    }

    private func connect(_ session: PlaybackSession) {
        session.onPlayNext = { [weak self, weak session] next in
            guard let self, let session, self.session === session, !session.finished else { return }
            // The next episode keeps saving to the same account as this one.
            var next = next
            next.account = session.account
            #if os(iOS)
            if self.carryOnInPip(next, after: session) { return }
            #endif
            // Close this player; end(_:) starts the next episode once it's gone.
            self.pendingNext = next
            if let close = session.requestClose { close() } else { self.pendingNext = nil; self.play(next) }
        }
    }

    // MARK: A better stream

    private var betterWatch: Task<Void, Never>?
    private var changing: StreamSwitch?

    /// Goes on with another stream of the same video. Without a stop when both can play in the Universal Engine
    /// (or it takes over from Apple's on iPhone and iPad); asked for by hand it otherwise closes and opens again.
    func change(_ session: PlaybackSession, to request: PlaybackRequest, byHand: Bool) async -> Bool {
        if byHand {
            // The viewer's choice comes before one that's being got ready by itself.
            changing?.stop()
            while changing != nil {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
        }
        guard self.session === session, session.isCurrentProfile, !session.finished, !session.recovering,
              changing == nil, byHand || Self.mayChange else { return false }
        guard Self.usesMPV(request), let old = screen as? any HandsOver, old.session === session, !old.isElsewhere else {
            return byHand && session.reopen(with: request)
        }
        let change = StreamSwitch(from: old, to: request, byHand: byHand, model: model)
        changing = change
        defer { changing = nil }
        // What's playing goes on while the other one loads, also when it was paused to look.
        if byHand, !old.isSteady, !old.isStarved { old.carryOn() }
        let label = request.stream.map { BetterStream.label($0, file: request.probe) } ?? ""
        return await change.run { [weak self] next, screen in
            guard let self else { return }
            if let intro = session.detectedIntro { next.setDetectedIntro(intro) }
            old.retire(for: screen)
            session.replaced()
            session.requestClose = nil
            session.showShowcase = nil
            session.creditsWindowEnded = nil
            session.finish()
            self.session = next
            self.screen = screen
            self.connect(next)
            screen.onClose = { [weak self] in self?.end(next) }
            screen.goLive(notice: label.isEmpty ? "Switched to a better stream" : "Switched to \(label)")
        }
    }

    /// While a stream Watcher picked plays: add-ons that answer late, or have the file ready a few minutes later, may
    /// have a clearly better one. It takes over at the same spot, once per video.
    private func watchForBetter(_ session: PlaybackSession) {
        betterWatch?.cancel()
        let request = session.request
        guard request.isAutomatic, !request.isUpgrade, !request.isLive, !request.url.isFileURL,
              let target = request.target, let current = request.stream, let model else { return }
        betterWatch = Task { [weak self, weak session] in
            var tried = request.failed
            if let streams = request.streams {
                var seen = -1, read = -1
                for _ in 0..<45 {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    if streams.responseCount != seen || ProbeCache.shared.revision != read {
                        seen = streams.responseCount
                        guard let self, let session,
                              await self.look(for: session, in: streams, upTo: 6, target: target, model: model, tried: &tried) else { return }
                        read = ProbeCache.shared.revision
                    } else if streams.allLoaded { break }
                }
            }
            // A few minutes on: files that a service was still fetching, and add-ons that failed the first time.
            try? await Task.sleep(for: .seconds(150))
            guard !Task.isCancelled, session?.isCurrentProfile == true, Self.mayChange,
                  !BestStream.isTop(current, target: BestStream.targetHeight, probe: StreamFinder.probe(for: request)(current)) else { return }
            let fresh = StreamsModel()
            await fresh.load(addons: model.addons, for: target)
            guard let self, let session else { return }
            _ = await self.look(for: session, in: fresh, upTo: 10, target: target, model: model, tried: &tried)
        }
    }

    /// Opens the leading files and changes to a better one. False when there's no more looking to do: it changed, or
    /// the video was closed.
    private func look(for session: PlaybackSession, in streams: StreamsModel, upTo seconds: Double, target: StreamTarget,
                      model: AppModel, tried: inout [StreamItem]) async -> Bool {
        guard session.isCurrentProfile else { return false }
        guard Self.mayChange else { return true }
        await UpNext.checkFiles(target, streams: streams, upTo: seconds, matching: session.request.edition)
        if let current = session.request.stream { await ProbeCache.shared.check([current], upTo: 6) }
        guard self.session === session, !Task.isCancelled else { return false }
        return await !changeIfBetter(session, streams: streams, model: model, tried: &tried)
    }

    /// Never on cellular data or in Low Data Mode, where a second download costs the viewer, or on a hot device.
    static var mayChange: Bool {
        UserDefaults.standard.bool(forKey: Pref.upgrade) && !Pref.manual && Pref.currentEngine != .apple
            && !NetworkStatus.shared.isCellular && !NetworkStatus.shared.isConstrained
            && ![.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
    }

    private func changeIfBetter(_ session: PlaybackSession, streams: StreamsModel, model: AppModel,
                                tried: inout [StreamItem]) async -> Bool {
        while tried.count < session.request.failed.count + 2 {
            let before = tried
            guard session.duration > 0 || session.position == session.request.startAt else { return false }
            // The length is known a moment after the video starts.
            for _ in 0..<20 where session.duration <= 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard let better = StreamFinder.better(than: session.request, in: streams, where: { stream, file in
                !before.contains { BetterStream.isSame($0, stream) } && BetterStream.isTimedAlike(file.duration, session.duration)
                    && StreamFinder.replacement(for: session.request, with: stream, model: model).map { Self.usesMPV($0) } == true
            }), let request = StreamFinder.replacement(for: session.request, with: better, model: model),
                let file = request.probe else { return false }
            // The right moment: playing undisturbed, with enough loaded to share the connection.
            var ready = false
            for _ in 0..<150 {
                guard !Task.isCancelled, self.session === session, session.isCurrentProfile, !session.finished, !session.recovering,
                      let old = screen as? any HandsOver else { return false }
                guard BetterStream.isWorthIt(position: session.position, duration: session.duration) else { return false }
                if Self.mayChange, changing == nil, old.isSteady, !old.isInUse, await old.hasPlenty() {
                    let tracks = await old.tracksOn()
                    ready = !tracks.isAside && BetterStream.keepsTracks(file, audio: tracks.audio,
                                                                        subtitles: tracks.subtitles ? tracks.subtitleLanguage : nil,
                                                                        addonSubtitles: request.subtitleLoader != nil)
                    break
                }
                try? await Task.sleep(for: .seconds(2))
            }
            tried.append(better)
            if ready, await change(session, to: request, byHand: false) { return true }
        }
        return false
    }

    #if os(iOS)
    // MARK: The next episode in Picture in Picture

    /// The next episode (or a backup for a stream that failed) while the video is in a Picture in Picture window:
    /// it goes on in that window. False when there's no window, or it needs the other player.
    private func carryOnInPip(_ next: PlaybackRequest, after session: PlaybackSession) -> Bool {
        guard self.session === session, belongsHere(next) else { return false }
        // iOS would stop the app in the silence between the two.
        let time = BackgroundTime()
        if let old = screen as? MPVPlayerViewController, Pref.currentEngine != .apple {
            return old.handOverPip { [weak self, weak old] window in
                guard let self, self.session === session else { window.stop(); return }
                self.end(session)
                guard window.isActive, self.belongsHere(next) else {
                    // The window was closed meanwhile.
                    window.stop()
                    old?.dismiss(animated: false)
                    self.playInFront(next)
                    return
                }
                let session = self.begin(next)
                let vc = MPVPlayerViewController(session: session, startAt: next.startAt, notice: nil, pip: window)
                vc.onClose = { [weak self] in self?.end(session) }
                self.swap(old, for: vc, session)
                time.end(after: 20)
            }
        }
        if let old = screen as? ApplePlayerViewController,
           Pref.currentEngine == .apple || (Pref.currentEngine == .automatic && next.automaticEngine == .apple),
           let window = old.handOverPip() {
            end(session)
            let session = begin(next)
            swap(old, for: appleScreen(session, pip: window), session)
            time.end(after: 20)
            return true
        }
        return false
    }

    /// Puts the next episode's player where this one was, behind the window.
    private func swap(_ old: UIViewController?, for new: UIViewController, _ session: PlaybackSession) {
        new.modalPresentationStyle = .fullScreen
        new.loadViewIfNeeded()   // starts it, and takes the window over
        let show = { [weak self] in
            guard let self, self.session === session else { return }
            if self.present(new, animated: false) { return }
            self.end(session)
        }
        if let old, old.presentingViewController != nil { old.dismiss(animated: false, completion: show) } else { show() }
    }

    /// Plays it now, or once the app is opened: outside the app, a video with no window can't show anything.
    private func playInFront(_ next: PlaybackRequest) {
        guard UIApplication.shared.applicationState == .background else {
            if session == nil, belongsHere(next) { play(next) }
            return
        }
        stopWaitingForFront()
        waitingForFront = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopWaitingForFront()
                if self.session == nil, self.belongsHere(next) { self.play(next) }
            }
        }
    }
    private var waitingForFront: NSObjectProtocol?
    private func stopWaitingForFront() {
        if let waitingForFront { NotificationCenter.default.removeObserver(waitingForFront) }
        waitingForFront = nil
    }

    /// Time to finish something after the sound stops outside the app. Given back when it's let go.
    @MainActor
    private final class BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid
        init() { id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() } }
        deinit { if id != .invalid { let id = id; Task { @MainActor in UIApplication.shared.endBackgroundTask(id) } } }
        func end(after seconds: Double) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { self.end() } }
        private func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
    #endif

    /// Still the account and profile this was started for.
    private func belongsHere(_ request: PlaybackRequest) -> Bool {
        guard let account = request.account else { return false }
        return model?.currentAccount?.key == account.key && model?.activeProfileId == account.profileId
    }

    func playLocalFile(_ url: URL) {
        stopScopedAccess()
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        var request = PlaybackRequest(url: url, title: url.deletingPathExtension().lastPathComponent)
        // Two files called intro.mov in different folders keep separate spots. Saves from older versions,
        // keyed by name only, aren't carried over: which file they belonged to isn't known.
        request.localKey = LocalFileKey.make(url)
        if UserDefaults.standard.bool(forKey: Pref.resumeAutomatically) {
            request.startAt = LocalResume.position(for: request.resumeKey, profile: model?.activeProfileId) ?? 0
        }
        play(request)
    }

    // MARK: Apple player

    private func presentApple(_ session: PlaybackSession) {
        let vc = appleScreen(session)
        // Nothing to show it on (no window yet): end the session, so nothing waits on a player that never opened.
        if !present(vc) { end(session) }
    }

    private func appleScreen(_ session: PlaybackSession, pip: ApplePipWindow? = nil) -> ApplePlayerViewController {
        let vc = ApplePlayerViewController(session: session, pip: pip)
        vc.onFailure = { [weak self, weak vc] _ in
            guard let self, self.session === session, !session.finished else { return }
            // Where the viewer really was (a rewind counts, even to zero) once playback was established;
            // the requested start if the Apple player failed before that. Live opens at the live edge.
            let resumeAt = session.request.isLive ? 0
                : session.established ? session.position : session.request.startAt
            if let vc, vc.presentingViewController != nil {
                vc.dismiss(animated: false) {
                    guard self.session === session, !session.finished else { return }
                    self.presentMPV(session, startAt: resumeAt, notice: nil)
                }
            } else {
                self.presentMPV(session, startAt: resumeAt, notice: nil)
            }
        }
        vc.onClose = { [weak self] in self?.end(session) }
        return vc
    }

    // MARK: mpv

    private func presentMPV(_ session: PlaybackSession, startAt: Double, notice: String?) {
        #if os(tvOS)
        // Ask for every channel HDMI offers, so mpv can send 5.1/7.1 to the TV or receiver.
        let audio = AVAudioSession.sharedInstance()
        try? audio.setPreferredOutputNumberOfChannels(audio.maximumOutputNumberOfChannels)
        #endif
        let vc = MPVPlayerViewController(session: session, startAt: startAt, notice: notice)
        vc.onClose = { [weak self] in self?.end(session) }
        if !present(vc) { end(session) }
    }

    // MARK: Helpers

    private func end(_ session: PlaybackSession) {
        // Closing during the credits, or at the very end, of a movie shows More Like This, unless the player
        // was already showing it.
        let shownInPlayer = session.showcaseInPlayer
        let postPlay = !shownInPlayer && !session.recovering && session.isMovie && session.closesToPostPlay
        session.requestClose = nil
        session.showShowcase = nil
        session.creditsWindowEnded = nil
        session.finish()
        guard self.session === session else { return }
        self.session = nil
        betterWatch?.cancel()
        betterWatch = nil
        stopScopedAccess()
        PlaybackActivity.shared.playing = false
        let owner = playbackID
        if postPlay { presentPostPlay(for: session, owner: owner) }
        if shownInPlayer, let choice = session.showcaseChoice {
            let account = session.account
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self, self.canShowPostPlay(owner, account) else { return }
                switch choice {
                case .play(let item): self.model?.openDetail(item, play: true)
                case .info(let item): self.model?.openDetail(item)
                }
            }
        }
        if let next = pendingNext {
            pendingNext = nil
            // Wait for the player to finish closing, then start the next episode.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self, self.playbackID == owner, self.session == nil, self.belongsHere(next) else { return }
                #if os(iOS)
                self.playInFront(next)
                #else
                self.play(next)
                #endif
            }
        }
    }

    private func canShowPostPlay(_ owner: UUID, _ account: AppModel.SyncAccount?) -> Bool {
        guard playbackID == owner, session == nil, let account, let model else { return false }
        return model.currentAccount?.key == account.key && model.activeProfileId == account.profileId
    }

    private func presentPostPlay(for session: PlaybackSession, owner: UUID) {
        let account = session.account
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.canShowPostPlay(owner, account) else { return }
            // Weak, so the screen's own buttons don't keep it alive after it closes.
            weak var host: UIViewController?
            let view = PostPlayView(
                finishedTitle: session.request.title,
                backdrop: nil,
                load: { await session.similarTitles() },
                onPlay: { [weak self] item in
                    host?.dismiss(animated: true) {
                        guard let self, self.canShowPostPlay(owner, account) else { return }
                        self.model?.openDetail(item, play: true)
                    }
                },
                onPick: { [weak self] item in
                    host?.dismiss(animated: true) {
                        guard let self, self.canShowPostPlay(owner, account) else { return }
                        self.model?.openDetail(item)
                    }
                },
                onClose: { host?.dismiss(animated: true) }
            )
            let vc = UIHostingController(rootView: view)
            vc.view.backgroundColor = .black
            host = vc
            self.present(vc)
        }
    }

    private func stopScopedAccess() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }

    /// False when there's no screen to show it on.
    @discardableResult
    private func present(_ vc: UIViewController, animated: Bool = true) -> Bool {
        vc.modalPresentationStyle = .fullScreen
        guard let top = Self.topViewController() else { return false }
        if vc is MPVPlayerViewController || vc is ApplePlayerViewController { screen = vc }
        top.present(vc, animated: animated)
        return true
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

#if os(iOS)
typealias ApplePlayerBase = UIViewController
#else
typealias ApplePlayerBase = AVPlayerViewController
#endif

/// Apple's Picture in Picture window and the view it plays from, kept up from one episode to the next.
struct ApplePipWindow {
    #if os(iOS)
    let view: PlayerLayerView
    let controller: AVPictureInPictureController
    #endif
}

/// The Apple Engine (AVPlayer). On iPhone and iPad it wears the same Watcher controls as the
/// Universal Engine, with Picture in Picture and AirPlay; on Apple TV it's Apple's own player.
final class ApplePlayerViewController: ApplePlayerBase {
    let session: PlaybackSession
    var onClose: (() -> Void)?
    var onFailure: ((Double) -> Void)?

    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var didStart = false
    private var handingOff = false
    /// Where steady playback was first seen, for the no-picture check.
    private var pictureFrom: Double?
    private var pictureChecked = false
    /// Seconds spent not starting, or stuck loading while playing; see watchdogTick().
    private var stuckSeconds = 0
    private var watchdog: Timer?
    private var closed = false
    private var appeared = false
    private var contextKey = ""
    private var failedBeforeAppearing = false
    private var networkFailed = false
    #if os(iOS)
    var player: AVPlayer? {
        didSet { videoView.playerLayer.player = player }
    }
    private let playback = ApplePlayback()
    private let skipState = SkipState()
    private let videoView: PlayerLayerView
    private var pip: AVPictureInPictureController?
    /// The video goes on in the app when its window closes: the window's button, or the app was opened.
    private var restoring = false
    /// The small window is on its way back into the app.
    private var pipClosing = false
    private var headphones: HeadphoneControls?
    private let moreButton = PostPlayButton.make()
    /// Mac: the pointer goes away after 8 seconds still.
    private let idleCursor = IdleCursor()
    private lazy var previews = ScrubPreviews(url: session.request.url, headers: session.request.headers,
                                              enabled: !session.request.isLive)
    private var controlsView: UIView?
    private var controlsShown = true
    /// More Like This over the player, with the credits in a small window.
    private lazy var showcase = InPlayerShowcase(player: self, video: videoView, session: session) { [weak self] in
        [self?.controlsView].compactMap { $0 }
    }
    #endif
    private var endObserver: NSObjectProtocol?

    init(session: PlaybackSession, pip: ApplePipWindow? = nil) {
        self.session = session
        #if os(iOS)
        videoView = pip?.view ?? PlayerLayerView()
        self.pip = pip?.controller
        #endif
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    #if os(iOS)
    // The same as the Universal Engine's player: landscape on iPhone.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? .landscape : .all
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        UIDevice.current.userInterfaceIdiom == .phone ? .landscapeRight : super.preferredInterfaceOrientationForPresentation
    }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        #if os(tvOS)
        delegate = self
        allowsPictureInPicturePlayback = true
        #else
        view.backgroundColor = .black
        videoView.backgroundColor = .black
        videoView.frame = view.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        videoView.playerLayer.videoGravity = .resizeAspect
        view.addSubview(videoView)
        #endif

        let request = session.request
        var options: [String: Any] = [:]
        if !request.headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = request.headers }
        let asset = AVURLAsset(url: request.url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.externalMetadata = Self.metadata(title: request.title, subtitle: request.subtitle)

        let player = AVPlayer(playerItem: item)
        let audioLanguages = LanguageCode.list(BestStream.audioLanguages)
        if !audioLanguages.isEmpty {
            let criteria = AVPlayerMediaSelectionCriteria(preferredLanguages: audioLanguages, preferredMediaCharacteristics: nil)
            player.setMediaSelectionCriteria(criteria, forMediaCharacteristic: .audible)
        }
        #if os(iOS)
        player.allowsExternalPlayback = true
        #endif
        self.player = player
        #if os(iOS)
        playback.attach(player)
        setUpControls()
        #endif

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.statusChanged(item) }
        }
        #if os(iOS)
        // AirPods, the Lock Screen and Control Center: play/pause, skip, scrub; pause when
        // headphones disconnect and resume when they come back.
        headphones = HeadphoneControls(
            title: request.title, subtitle: request.subtitle, handlesCommands: true,
            actions: .init(
                play: { [weak self] in self?.playback.play() },
                pause: { [weak self] in self?.playback.pause() },
                isPaused: { [weak self] in (self?.player?.rate ?? 0) == 0 },
                skip: { [weak self] seconds in
                    guard let self else { return }
                    self.playback.skip(seconds)
                    self.session.seeked(to: self.playback.position)
                },
                seek: { [weak self] seconds in
                    self?.playback.seek(to: seconds)
                    self?.session.seeked(to: seconds)
                }
            )
        )
        #endif
        session.requestClose = { [weak self] in
            guard let self else { return }
            // From below, so the Stream Check over it goes too.
            if let presenter = self.presentingViewController { presenter.dismiss(animated: true) } else { self.dismiss(animated: true) }
        }
        session.check.readFacts = { [weak self] in await self?.facts() }
        #if os(tvOS)
        transportBarCustomMenuItems = [
            UIAction(title: "Stream Check", image: UIImage(systemName: "checkmark.seal")) { [weak self] _ in self?.showCheck() },
        ]
        #endif
        session.isPlayingFine = { [weak self] in
            guard let self, let player = self.player else { return false }
            return self.didStart && player.timeControlStatus == .playing
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.reachedEnd() }
        }
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        moreButton.pin(in: view)
        idleCursor.attach(to: view)
        moreButton.onTap = { [weak self] in self?.session.openMoreLikeThis() }
        moreButton.onDismiss = { [weak self] in self?.session.dismissMoreLikeThis() }
        session.showShowcase = { [weak self] creditsWindow in
            // Not in Picture in Picture or on AirPlay, where the small window would be empty: the player
            // closes to the showcase instead.
            guard let self, self.pip?.isPictureInPictureActive != true,
                  self.player?.isExternalPlaybackActive != true else { return false }
            self.moreButton.setShown(false)
            return self.showcase.show(creditsWindow: creditsWindow)
        }
        session.creditsWindowEnded = { [weak self] in self?.showcase.creditsEnded() }
        #endif
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600),
                                                      queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportTime() }
        }
    }

    #if os(iOS)
    /// The Watcher controls over the video, with Picture in Picture and AirPlay.
    private func setUpControls() {
        if let pip {
            pip.delegate = self
        } else if AVPictureInPictureController.isPictureInPictureSupported(),
           let controller = AVPictureInPictureController(playerLayer: videoView.playerLayer) {
            controller.delegate = self
            // Swipe home while a video plays and it goes into PiP.
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pip = controller
        }
        let request = session.request
        let controls = PlayerControlsView(
            player: playback,
            title: request.title,
            subtitle: request.subtitle,
            notice: nil,
            canHandOff: !request.url.isFileURL,
            onClose: { [weak self] in self?.dismiss(animated: true) },
            onOpenIn: { [weak self] app in self?.openIn(app) },
            onSeek: { [weak self] seconds in self?.session.seeked(to: seconds) },
            skipState: skipState,
            onSkipSegment: { [weak self] segment in self?.skipPast(segment) },
            upNext: session.upNext,
            onPlayNext: { [weak self] in self?.session.playNext() },
            onDismissUpNext: { [weak self] in self?.session.dismissUpNext() },
            canPictureInPicture: pip != nil,
            onPictureInPicture: { [weak self] in self?.pip?.startPictureInPicture() },
            previews: previews,
            canAirPlay: true,
            keyEvents: keyEvents,
            check: session.check,
            onControls: { [weak self] shown in self?.controlsShown = shown }
        )
        let host = UIHostingController(rootView: controls)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        controlsView = host.view
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        showcase.layout()
    }

    /// Back in the app: the video goes from the small window to full screen by itself.
    @objc private func didBecomeActive() {
        guard let pip, pip.isPictureInPictureActive, !restoring else { return }
        restoring = true
        pip.closeIntoApp(closing: { [weak self] in self?.pipClosing ?? true }, gaveUp: { [weak self] in self?.restoring = false })
    }

    /// Closes this player but leaves its Picture in Picture window up, for the next episode to go on in.
    /// Nil when there's no window.
    func handOverPip() -> ApplePipWindow? {
        guard !closed, !handingOff, let pip, pip.isPictureInPictureActive else { return nil }
        closed = true
        reportTime()
        self.pip = nil
        cleanup()
        return ApplePipWindow(view: videoView, controller: pip)
    }

    private func openIn(_ app: ExternalPlayerApp) {
        guard let target = app.link(for: session.request.url) else { return }
        dismiss(animated: true) { UIApplication.shared.open(target) }
    }
    #endif

    /// What's really playing, from Apple's player and the file's own description of its tracks.
    private func facts() async -> StreamFacts? {
        guard let item = player?.currentItem else { return nil }
        var out = StreamFacts()
        out.engine = "Apple Engine"
        out.width = Int(item.presentationSize.width)
        out.height = Int(item.presentationSize.height)
        out.showsHDR = AVPlayer.eligibleForHDRPlayback
        for track in item.tracks where track.isEnabled {
            guard let source = track.assetTrack,
                  let (formats, rate, language) = try? await source.load(.formatDescriptions, .estimatedDataRate, .languageCode),
                  let format = formats.first else { continue }
            let code = CMFormatDescriptionGetMediaSubType(format)
            let name = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            if source.mediaType == .video {
                out.videoCodec = name
                out.bitrate = Double(rate)
                out.framesPerSecond = Double(track.currentVideoFrameRate)
                if name.hasPrefix("dv") { out.dolbyVision = true }
                let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String {
                    out.transfer = "pq"
                } else if transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String {
                    out.transfer = "hlg"
                } else {
                    out.transfer = transfer ?? ""
                }
            } else if source.mediaType == .audio {
                // The codec's own letters: "mp4a" is AAC.
                out.audioCodec = name == "mp4a" ? "aac" : name
                out.audioChannels = format.audioStreamBasicDescription.map { Int($0.mChannelsPerFrame) } ?? 0
                if let code = LanguageCode.canonical(language) { out.audioLanguage = Locale.current.localizedString(forLanguageCode: code) ?? "" }
            }
        }
        // A playlist: what its server says this quality takes.
        if out.bitrate <= 0, let event = item.accessLog()?.events.last, event.indicatedBitrate > 0 { out.bitrate = event.indicatedBitrate }
        out.size = session.request.probe?.size ?? 0
        out.buffered = loadedAhead(item)
        return out
    }

    private func loadedAhead(_ item: AVPlayerItem) -> Double {
        let now = item.currentTime()
        let range = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }
        return range.map { max(0, ($0.end - now).seconds) } ?? 0
    }

    #if os(tvOS)
    /// Apple's player has no place of its own for it: it goes over the video, which plays on.
    private func showCheck() {
        guard presentedViewController == nil else { return }
        weak var shown: UIViewController?
        let panel = StreamCheckView(check: session.check) { shown?.dismiss(animated: true) }
            .padding(50)
            .frame(width: 760)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(60)
            .onExitCommand { shown?.dismiss(animated: true) }
        let host = UIHostingController(rootView: panel)
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        shown = host
        present(host, animated: true)
    }
    #endif

    private static func metadata(title: String, subtitle: String?) -> [AVMetadataItem] {
        let t = AVMutableMetadataItem()
        t.identifier = .commonIdentifierTitle
        t.value = title as NSString
        t.extendedLanguageTag = "und"
        var items: [AVMetadataItem] = [t]
        if let subtitle {
            let s = AVMutableMetadataItem()
            s.identifier = .iTunesMetadataTrackSubTitle
            s.value = subtitle as NSString
            s.extendedLanguageTag = "und"
            items.append(s)
        }
        return items
    }

    private func statusChanged(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay where !didStart:
            didStart = true
            checkPictureSupport(item)
            #if os(iOS)
            playback.loadTracks(chooseFileAudio: session.request.chooseFileAudio)
            #else
            let chooseFileAudio = session.request.chooseFileAudio
            Task {
                await AppleSound.turnOn(for: item, chooseFileAudio: chooseFileAudio)
                await AppleSubtitles.turnOn(for: item)
            }
            #endif
            let start = session.request.startAt
            if start > 1 {
                player?.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                             toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
                    DispatchQueue.main.async {
                        // Only a seek that completed, on this same video, in a player that's still open.
                        // One interrupted by the viewer's own scrub (or by closing) can't restart playback
                        // or put back the resume point over their newer position.
                        guard let self, finished, !self.closed, !self.handingOff, let item,
                              let player = self.player, player.currentItem === item else { return }
                        let actual = player.currentTime().seconds
                        if actual.isFinite { self.session.seeked(to: actual) }
                        player.play()
                    }
                }
            } else {
                player?.play()
            }
        case .failed:
            handOffToMPV(networkFailed: Self.isNetworkError(item.error))
        default:
            break
        }
    }

    /// The connection failed, not the file.
    private static func isNetworkError(_ error: Error?) -> Bool {
        if !NetworkStatus.shared.isOnline { return true }
        var next = error as NSError?
        while let e = next {
            if e.domain == NSURLErrorDomain { return true }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
        #if os(iOS)
        if !closed { becomeFirstResponder() }
        #endif
        if failedBeforeAppearing { handOffToMPV(networkFailed: networkFailed) }
    }

    #if os(iOS)
    // Keyboard: Space, Left and Right (see PlayerKeys).
    private let keyEvents = PassthroughSubject<PlayerKey, Never>()
    override var canBecomeFirstResponder: Bool { !closed }
    override var keyCommands: [UIKeyCommand]? {
        closed ? nil : PlayerKeys.commands(pause: #selector(keyPause), back: #selector(keyBack), forward: #selector(keyForward))
    }
    @objc private func keyPause() { keyEvents.send(.togglePause) }
    @objc private func keyBack() { keyEvents.send(.back) }
    @objc private func keyForward() { keyEvents.send(.forward) }
    #endif

    /// Some files open fine but Apple's player can't show their picture (HEVC stored as hev1, some Dolby Vision
    /// layouts, AV1 without a hardware decoder): it plays the sound over its audio-only screen. Asked as soon
    /// as the file opens, so those go to mpv right away instead of after seconds of sound with no picture.
    private func checkPictureSupport(_ item: AVPlayerItem) {
        let asset = item.asset
        Task { [weak self] in
            guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return }
            var showable = false
            for track in tracks {
                let decodable = (try? await track.load(.isDecodable)) ?? true
                let formats = (try? await track.load(.formatDescriptions)) ?? []
                let codecs = formats.map { CMFormatDescriptionGetMediaSubType($0) }
                if decodable && !codecs.contains(where: Self.unshowable) { showable = true }
            }
            guard !showable else { return }
            await MainActor.run {
                guard let self, !self.closed, !self.handingOff, self.player?.currentItem === item else { return }
                self.handOffToMPV()
            }
        }
    }

    /// Video formats Apple's player opens but doesn't draw.
    private nonisolated static func unshowable(_ codec: FourCharCode) -> Bool {
        switch codec {
        case FourCharCode(0x68657631):   // 'hev1': HEVC with its setup inside the stream; Apple needs 'hvc1'
            return true
        case FourCharCode(0x64766865):   // 'dvhe': Dolby Vision stored the same way
            return true
        case kCMVideoCodecType_AV1:
            return !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        default:
            return false
        }
    }

    private func handOffToMPV(networkFailed: Bool = false) {
        // Wait until the presentation finishes; dismissing mid-animation is ignored by UIKit.
        guard appeared else {
            failedBeforeAppearing = true
            self.networkFailed = networkFailed
            return
        }
        guard !handingOff, !closed else { return }
        handingOff = true
        // Opened, but not shown: next time this file goes straight to mpv. (A lost connection says nothing about it.)
        if didStart, !networkFailed { AppleCantShow.remember(session.request) }
        let position = player?.currentTime().seconds ?? 0
        cleanup()
        onFailure?(position.isFinite ? position : 0)
    }

    private var inSmallWindow: Bool {
        #if os(iOS)
        return pip?.isPictureInPictureActive == true
        #else
        return false
        #endif
    }

    private func reportTime() {
        guard let player, let item = player.currentItem, didStart else { return }
        let pos = player.currentTime().seconds
        let dur = item.duration.seconds
        // A file AVPlayer can only half decode (HEVC tagged hev1, AV1 without hardware support,
        // some Dolby Vision layouts) plays its sound over a black screen without failing.
        // After a few seconds of playback with no picture size, hand it to mpv instead.
        if player.isExternalPlaybackActive {
            // AirPlay: the picture is on the other screen, so this device decodes no frames of its own.
            // The check starts over if playback comes back here.
            pictureFrom = nil
        } else if UIApplication.shared.applicationState == .background, !inSmallWindow {
            // Only the sound goes on while nothing shows the picture: that says nothing about the file.
            pictureFrom = nil
        } else if !pictureChecked, player.rate > 0, pos.isFinite {
            // Two seconds of sound with no picture size at all is already the audio-only screen.
            if let from = pictureFrom, pos - from >= 2, pos - from < 5, item.presentationSize == .zero {
                pictureChecked = true
                handOffToMPV()
                return
            }
            if let from = pictureFrom, pos - from >= 5 {
                pictureChecked = true
                // No picture size, no video track actually producing frames, or no sound track
                // AVPlayer can play: mpv decodes far more formats.
                let videoTracks = item.tracks.filter { $0.assetTrack?.mediaType == .video }
                let showingFrames = videoTracks.contains { $0.isEnabled && $0.currentVideoFrameRate > 0 }
                let hasSound = item.tracks.contains { $0.assetTrack?.mediaType == .audio && $0.isEnabled }
                if item.presentationSize == .zero || !showingFrames || !hasSound {
                    handOffToMPV()
                    return
                }
            } else if pictureFrom == nil || pos < (pictureFrom ?? 0) {
                pictureFrom = pos
            }
        }
        session.tick(position: pos, duration: dur.isFinite ? dur : 0, playing: player.rate > 0)
        #if os(iOS)
        headphones?.update(position: pos, duration: dur, playing: player.rate > 0)
        moreButton.setShown(session.showsMoreLikeThisButton)
        #endif
        if let auto = session.autoSkip(at: pos) { skipPast(auto); return }
        let segment = session.activeSkip(at: pos)
        let upNext = session.upNext.visible
        #if os(iOS)
        skipState.update(upNext ? nil : segment)
        #else
        // Apple TV corner button: Next Episode, Skip Intro / Skip Recap, or More Like This during a movie's credits.
        let key = upNext ? "next" : segment?.label ?? (session.showsMoreLikeThisButton ? "more" : "")
        guard key != contextKey else { return }
        contextKey = key
        if upNext {
            contextualActions = [UIAction(title: "Next Episode", image: UIImage(systemName: "play.fill")) { [weak self] _ in
                self?.session.playNext()
            }]
        } else if let segment {
            contextualActions = [UIAction(title: segment.label, image: UIImage(systemName: "forward.end.fill")) { [weak self] _ in
                self?.skipPast(segment)
            }]
        } else if key == "more" {
            contextualActions = [UIAction(title: "More Like This", image: UIImage(systemName: "square.grid.2x2.fill")) { [weak self] _ in
                self?.session.openMoreLikeThis()
            }]
        } else {
            contextualActions = []
        }
        #endif
    }

    private func skipPast(_ segment: SkipSegment) {
        let item = player?.currentItem
        player?.seek(to: CMTime(seconds: segment.end, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                // Recorded only once the skip really landed, at the player's actual time. A canceled skip
                // leaves the last good position.
                // Not once mpv is taking over (or the player closed): a late answer from this player must not
                // move the position the new one is using.
                guard let self, finished, !self.closed, !self.handingOff,
                      let player = self.player, player.currentItem === item else { return }
                let actual = player.currentTime().seconds
                if actual.isFinite { self.session.seeked(to: actual) }
            }
        }
        #if os(iOS)
        skipState.update(nil)
        #endif
    }

    /// Not started after 20 seconds, or stuck loading for 20 seconds while playing (not paused by
    /// the viewer, not seeking): switch to a backup, or switch as soon as one arrives.
    private func watchdogTick() {
        guard let player, !closed, !handingOff else { return }
        let starting = !didStart && player.currentItem?.status != .failed
        let stuck = didStart && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if starting || stuck { stuckSeconds += 1 } else {
            if stuckSeconds >= 20 { session.stopWaitingForBackup() }
            stuckSeconds = 0
        }
        guard stuckSeconds == 20 else { return }
        session.recoverOrWait(markWhenReplaced: session.request.url)
    }

    private func cleanup() {
        watchdog?.invalidate()
        watchdog = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        #if os(iOS)
        headphones?.invalidate()
        headphones = nil
        playback.detach()
        previews.close()
        idleCursor.detach()
        NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        pip?.canStartPictureInPictureAutomaticallyFromInline = false   // the next player's turn
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
        #endif
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil, !handingOff, !closed else { return }
        closed = true
        reportTime()
        cleanup()
        player?.replaceCurrentItem(with: nil)
        onClose?()
    }

}

#if os(iOS)
extension ApplePlayerViewController: HandsOver {
    var place: Double {
        let now = player?.currentTime().seconds ?? 0
        return now.isFinite ? now : playback.position
    }
    var length: Double { playback.duration }
    var speedNow: Double { playback.speed }
    var isElsewhere: Bool { pip?.isPictureInPictureActive == true || player?.isExternalPlaybackActive == true }
    var isInUse: Bool { controlsShown }
    var isStarved: Bool { didStart && player?.timeControlStatus == .waitingToPlayAtSpecifiedRate }
    var isSteady: Bool {
        didStart && !closed && !handingOff && player?.timeControlStatus == .playing && !isElsewhere && !session.isEnding
            && UIApplication.shared.applicationState == .active
    }

    func tracksOn() async -> MPVPlayer.TracksOn {
        var out = MPVPlayer.TracksOn()
        guard let item = player?.currentItem else { return out }
        let chosen = item.currentMediaSelection
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
           let option = chosen.selectedMediaOption(in: group) {
            out.audio = option.extendedLanguageTag ?? option.locale?.identifier
            out.isAside = option.hasMediaCharacteristic(.describesVideoForAccessibility)
        }
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
           let option = chosen.selectedMediaOption(in: group), !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            out.subtitles = true
            out.subtitleLanguage = option.extendedLanguageTag ?? option.locale?.identifier
        }
        return out
    }

    func hasPlenty() async -> Bool {
        guard let item = player?.currentItem else { return false }
        return item.isPlaybackBufferFull || loadedAhead(item) >= 20
    }

    func carryOn() { player?.play() }

    func letGo(then done: @escaping () -> Void) {
        player?.pause()
        done()
    }

    func retire(for new: UIViewController) {
        guard !closed else { return }
        closed = true
        reportTime()
        cleanup()
        pip = nil
        player?.replaceCurrentItem(with: nil)
        leaveScreen(to: new)
    }
}
#endif

#if os(tvOS)
extension ApplePlayerViewController: AVPlayerViewControllerDelegate {
    // Keep the player on screen when Picture in Picture starts, so closing PiP returns here.
    func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
        false
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}
#else
extension ApplePlayerViewController: AVPictureInPictureControllerDelegate {
    // The player stays on screen under the PiP window, so tapping "back to app" returns here.
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        restoring = true
        completionHandler(true)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipClosing = false
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipClosing = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        pipClosing = false
        // Closed with its ✕: the video waits, paused, at this spot.
        if !restoring {
            player?.pause()
            session.saveNow()
        }
        restoring = false
    }
}
#endif


// MARK: - Skip Intro / Recap

struct SkipSegment: Hashable {
    enum Kind: String { case intro, recap }
    let kind: Kind
    /// Seconds.
    let start: Double
    let end: Double
    var label: String { kind == .intro ? "Skip Intro" : "Skip Recap" }
}

/// What the player's skip button shows right now.
final class SkipState: ObservableObject {
    @Published private(set) var segment: SkipSegment?

    func update(_ new: SkipSegment?) {
        guard new != segment else { return }
        withAnimation(.easeInOut(duration: 0.25)) { segment = new }
    }
}

/// Intro, recap and credits times from TheIntroDB (theintrodb.org): community-submitted, free, no key needed.
enum IntroDB {
    struct Result {
        var segments: [SkipSegment] = []
        /// When the end credits start, in seconds.
        var creditsStart: Double?
    }

    /// "tt0903747:1:2" -> (imdb, season, episode). Movies and local files give nil.
    static func episode(from videoId: String?) -> (imdb: String, season: Int, episode: Int)? {
        guard let parts = videoId?.split(separator: ":"), parts.count == 3, parts[0].hasPrefix("tt"),
              let season = Int(parts[1]), let episode = Int(parts[2]) else { return nil }
        return (String(parts[0]), season, episode)
    }

    /// Both community databases, asked at once. TheIntroDB first; IntroDB.app fills whatever it lacks.
    static func segments(imdb: String, season: Int, episode: Int, durationMs: Int?) async -> Result {
        async let primary = theIntroDB(imdb: imdb, season: season, episode: episode, durationMs: durationMs)
        async let secondary = introDBApp(imdb: imdb, season: season, episode: episode)
        var out = await primary
        let extra = await secondary
        let have = Set(out.segments.map(\.kind))
        out.segments += extra.segments.filter { !have.contains($0.kind) }
        if out.creditsStart == nil { out.creditsStart = extra.creditsStart }
        return out
    }

    /// IntroDB.app (introdb.app): a second free, keyless community database.
    private static func introDBApp(imdb: String, season: Int, episode: Int) async -> Result {
        guard var components = URLComponents(string: "https://api.introdb.app/segments") else { return Result() }
        components.queryItems = [URLQueryItem(name: "imdb_id", value: imdb),
                                 URLQueryItem(name: "season", value: String(season)),
                                 URLQueryItem(name: "episode", value: String(episode))]
        guard let url = components.url else { return Result() }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Watcher", forHTTPHeaderField: "User-Agent")
        guard let json = await fetchJSON(request) else { return Result() }
        var out = Result()
        for kind in [SkipSegment.Kind.recap, .intro] {
            guard let t = json[kind.rawValue] as? [String: Any],
                  let endMs = (t["end_ms"] as? NSNumber)?.doubleValue else { continue }
            let start = ((t["start_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
            let end = endMs / 1000
            guard end > start + 3, end - start < 600 else { continue }
            out.segments.append(SkipSegment(kind: kind, start: start, end: end))
        }
        if let outro = json["outro"] as? [String: Any], let startMs = (outro["start_ms"] as? NSNumber)?.doubleValue {
            out.creditsStart = startMs / 1000
        }
        return out
    }

    /// A GET that returns a JSON object. One retry after a short pause: a single dropped
    /// request would otherwise leave the whole episode without Skip Intro.
    private static func fetchJSON(_ request: URLRequest) async -> [String: Any]? {
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { continue }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { return nil }   // the database doesn't have this episode
            guard status == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            return json
        }
        return nil
    }

    /// When a movie's end credits start, from TheIntroDB. Nil when nobody has submitted this movie.
    static func movieCredits(imdb: String, durationMs: Int?) async -> Double? {
        await theIntroDB(imdb: imdb, season: nil, episode: nil, durationMs: durationMs).creditsStart
    }

    private static func theIntroDB(imdb: String, season: Int?, episode: Int?, durationMs: Int?) async -> Result {
        guard var components = URLComponents(string: "https://api.theintrodb.org/v4/media") else { return Result() }
        var query = [URLQueryItem(name: "imdb_id", value: imdb)]
        if let season, let episode {
            query += [URLQueryItem(name: "season", value: String(season)),
                      URLQueryItem(name: "episode", value: String(episode))]
        }
        // The file's length picks the right cut when an episode has more than one version.
        if let durationMs, durationMs >= 300_000 { query.append(URLQueryItem(name: "duration_ms", value: String(durationMs))) }
        components.queryItems = query
        guard let url = components.url else { return Result() }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Watcher", forHTTPHeaderField: "User-Agent")
        guard let json = await fetchJSON(request) else { return Result() }
        var out = Result()
        for kind in [SkipSegment.Kind.recap, .intro] {
            for t in json[kind.rawValue] as? [[String: Any]] ?? [] {
                let start = ((t["start_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000  // null start = from 0:00
                guard let endMs = (t["end_ms"] as? NSNumber)?.doubleValue else { continue }
                let end = endMs / 1000
                guard end > start + 3, end - start < 600 else { continue }
                out.segments.append(SkipSegment(kind: kind, start: start, end: end))
            }
        }
        if let credits = (json["credits"] as? [[String: Any]])?.first,
           let startMs = (credits["start_ms"] as? NSNumber)?.doubleValue {
            out.creditsStart = startMs / 1000
        }
        return out
    }

    /// The file's own chapters named like an intro, recap or end credits, for episodes TheIntroDB doesn't have.
    static func segments(fromChapters chapters: [(title: String, time: Double)], duration: Double) -> Result {
        var out = Result()
        let total = max(duration, chapters.last?.time ?? 0)
        for (i, chapter) in chapters.enumerated() {
            let t = chapter.title.lowercased().trimmingCharacters(in: .whitespaces)
            if out.creditsStart == nil, i > 0, total > 0, chapter.time > total * 0.5,
               t.contains("credits") || t.contains("ending") || t == "ed" || t.contains("outro") {
                out.creditsStart = chapter.time
                continue
            }
            let kind: SkipSegment.Kind
            if t.contains("recap") || t.contains("previously") { kind = .recap }
            else if t.contains("intro") || t.contains("opening") || t == "op" || t.contains("title sequence")
                        || t.contains("theme song") { kind = .intro }
            else { continue }
            let end = i + 1 < chapters.count ? chapters[i + 1].time : duration
            guard end > chapter.time + 3, end - chapter.time < 600 else { continue }
            out.segments.append(SkipSegment(kind: kind, start: chapter.time, end: end))
        }
        return out
    }
}

/// What the Next Episode card shows right now.
final class UpNextState: ObservableObject {
    @Published private(set) var visible = false
    @Published private(set) var secondsLeft = 15
    @Published private(set) var title = ""
    /// Short, for the button: "S1 E2".
    @Published private(set) var episode = ""
    private(set) var totalSeconds = 15
    /// How far the countdown has run, 0 to 1: the ring around the button's play icon.
    var progress: Double { totalSeconds > 0 ? Double(totalSeconds - secondsLeft) / Double(totalSeconds) : 1 }

    func show(title: String, episode: String, seconds: Int) {
        self.title = title
        self.episode = episode
        totalSeconds = seconds
        secondsLeft = seconds
        withAnimation(.easeInOut(duration: 0.25)) { visible = true }
    }

    func countDown() { secondsLeft = max(0, secondsLeft - 1) }

    func hide() {
        guard visible else { return }
        withAnimation(.easeInOut(duration: 0.25)) { visible = false }
    }
}

/// Finds the stream for the next episode the same way Play Best Match does, and builds its request.
@MainActor
enum UpNext {
    static func request(for target: StreamTarget, model: AppModel) async -> PlaybackRequest? {
        #if os(iOS)
        if let item = Downloads.shared.matching(target, profile: model.activeProfileId),
           let request = Downloads.shared.localRequest(item, model: model, restart: false, context: target,
                                                       includeLocal: false) {
            return request
        }
        #endif
        let streams = StreamsModel()
        await streams.load(addons: model.addons, for: target)
        guard !Task.isCancelled else { return nil }
        // Open the leading files before choosing (this runs while the current episode plays).
        await checkFiles(target, streams: streams, upTo: 6)
        guard !Task.isCancelled else { return nil }
        return build(target, streams: streams, model: model, includeLocal: false)
    }

    /// Instant Play and the manual Best Match button wait on the same provider and
    /// probe windows. A viewer selecting an individual source still plays it directly.
    static func prepareBestMatch(_ target: StreamTarget, streams: StreamsModel) async {
        let top = BestStream.targetHeight
        let live = target.meta.isLive
        for step in 0..<120 {
            guard !Task.isCancelled else { return }
            if streams.started && streams.allLoaded { break }
            if step >= 5 && step % 5 == 0, !live {
                ProbeCache.shared.start(contenders(target, streams: streams, count: 3), reserve: 1)
            }
            // The leading files are being opened meanwhile. One that is still opening holds an early start back.
            if step >= 15 && step % 5 == 0,
               let best = live ? streams.best : contenders(target, streams: streams, count: 1).first {
                if step >= 50 { break }
                let file = ProbeCache.shared.file(for: best)
                let ready = live ? BestStream.isStrong(best, target: top, probe: file)
                                 : BestStream.canStartEarly(best, target: top, probe: file, after: Double(step) / 10)
                if ready { break }
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        // Pick by the files themselves: wait (briefly) for the leading ones to be read, skipping any that turn out
        // dead or a debrid "not cached yet" clip.
        await checkFiles(target, streams: streams, upTo: 4, patience: 3)
    }

    /// The few streams in the running to play, best first: the ones worth opening to see what they really
    /// contain. Different files only (the same release from two addons is the same file).
    static func contenders(_ target: StreamTarget, streams: StreamsModel, count: Int, matching cut: Edition? = nil) -> [StreamItem] {
        let probes = ProbeCache.shared
        let ranked = BestStream.ranked(streams.candidates(matching: cut),
                                       probe: { probes.file(for: $0) }, unread: { !probes.isChecked($0) })
        return BestStream.distinct(ranked, count: count)
    }

    /// Opens the leading files and waits (up to `seconds`) so the pick goes by what they really contain.
    /// If they turn out dead, "not cached yet" clips or less than they said, the next ones are opened too. Never
    /// for live games and channels: they start at once.
    ///
    /// `patience` is extra time for the leading file alone, when it's still being opened and would look clearly
    /// better than the best one read so far (4K against 1080p).
    static func checkFiles(_ target: StreamTarget, streams: StreamsModel, upTo seconds: TimeInterval,
                           count: Int = 4, matching cut: Edition? = nil, patience: TimeInterval = 0) async {
        guard !target.meta.isLive else { return }
        let probes = ProbeCache.shared
        let deadline = Date().addingTimeInterval(seconds)
        var requested = Set<UUID>()
        // Re-rank when a header or a provider returns. Waiting for the entire first
        // batch can consume the deadline before a later 4K match even starts.
        while Date() < deadline, !Task.isCancelled {
            let leaders = contenders(target, streams: streams, count: count, matching: cut)
            let unread = leaders.filter { !probes.isChecked($0) }
            guard !unread.isEmpty else { return }
            let budget = max(0, 3 * count - requested.count)
            let fresh = unread.filter { !requested.contains($0.id) }.prefix(budget)
            requested.formUnion(fresh.map(\.id))
            guard unread.contains(where: { requested.contains($0.id) }) else { break }
            let revision = probes.revision, replies = streams.responseCount
            probes.start(Array(fresh))
            while Date() < deadline, probes.revision == revision, streams.responseCount == replies {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
        guard patience > 0, !Task.isCancelled else { return }
        let leaders = contenders(target, streams: streams, count: count, matching: cut)
        guard let first = leaders.first, !probes.isChecked(first) else { return }
        // Compare with the actual verified fallback, even if it fell out of the shortlist.
        let checked = streams.candidates(matching: cut).filter { probes.file(for: $0)?.heightClass != nil }
        if let known = BestStream.pick(checked, probe: { probes.file(for: $0) }),
           !BestStream.clearlyBetter(first, than: known, probe: { probes.file(for: $0) }) { return }
        await probes.check([first], upTo: patience)
    }

    /// Plays this stream of `target` in the profile that's active.
    static func request(for stream: StreamItem, target: StreamTarget, model: AppModel, startAt: Double) -> PlaybackRequest? {
        guard let url = stream.playURL else { return nil }
        let addons = model.addons, type = target.meta.type, videoId = target.videoId
        let live = target.meta.isLive
        return PlaybackRequest(url: url, headers: stream.requestHeaders,
            title: target.meta.name, subtitle: target.subtitle, filenameHint: stream.filename,
            startAt: startAt, seed: live ? nil : LibrarySeed(target.meta), videoId: videoId,
            edition: live ? nil : Edition.of(stream),
            nextVideoId: target.nextVideoId, nextTarget: target.nextTarget,
            subtitleLoader: {
                await AddonClient.subtitles(addons: addons, type: type, videoId: stream.sourceVideoId ?? videoId,
                                            filename: stream.filename, videoSize: stream.videoSize)
            }, account: model.currentAccount, isLive: live,
            probe: ProbeCache.shared.file(for: stream), stream: stream, target: target)
    }

    static func build(_ target: StreamTarget, streams: StreamsModel, model: AppModel,
                      includeLocal: Bool = true, restart: Bool = false, matching cut: Edition? = nil) -> PlaybackRequest? {
        let videoId = target.videoId
        // (Live sports and channels start at the live edge and never go into Continue Watching.)
        let position = model.startPosition(for: target, restart: restart, includeLocal: includeLocal)
        let renamedFrom = target.savedVideoId == videoId ? nil : target.savedVideoId
        let probes = ProbeCache.shared
        // A file that was opened and found dead, or a debrid "not cached yet" clip, is never chosen.
        // Only the version picked for this title (Theatrical, Unrated…) when it comes in more than one.
        let ranked = BestStream.ranked(streams.candidates(matching: cut), probe: { probes.file(for: $0) })
        var choices: [PlaybackRequest] = []
        for stream in BestStream.distinct(ranked, count: 4) {
            guard var choice = request(for: stream, target: target, model: model, startAt: position) else { continue }
            choice.renamedFrom = renamedFrom
            choice.isAutomatic = true
            choice.streams = streams
            choices.append(choice)
        }
        guard var first = choices.first else { return nil }
        first.alternatives = Array(choices.dropFirst())
        return first
    }
}

/// The on-device resume key for a local file: the system's persistent document id when it has one
/// (it survives renames and moves on the same volume), otherwise a digest of the file's full path.
enum LocalFileKey {
    static func make(_ url: URL) -> String {
        if let id = (try? url.resourceValues(forKeys: [.documentIdentifierKey]))?.documentIdentifier {
            return "file-id:\(id)"
        }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return "file-path:" + digest
    }
}
