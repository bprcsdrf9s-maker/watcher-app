import SwiftUI
import UIKit

/// A player screen that another player can take over from without the video stopping.
@MainActor
protocol HandsOver: UIViewController {
    var session: PlaybackSession { get }
    /// Where the video is right now.
    var place: Double { get }
    var length: Double { get }
    var speedNow: Double { get }
    /// Playing on this screen: not paused, loading, ending or under anything else.
    var isSteady: Bool { get }
    /// It ran out of video and is loading more.
    var isStarved: Bool { get }
    /// The picture is in a Picture in Picture window or on AirPlay.
    var isElsewhere: Bool { get }
    /// The viewer is using the controls.
    var isInUse: Bool { get }
    func tracksOn() async -> MPVPlayer.TracksOn
    /// It has enough loaded to share the connection for a while.
    func hasPlenty() async -> Bool
    func carryOn()
    /// Stops the picture and the sound where they are; `done` once the sound is let go of.
    func letGo(then done: @escaping () -> Void)
    /// Another player goes on with the video: this one closes, without the screen closing.
    func retire(for new: UIViewController)
}

extension UIViewController {
    /// Takes this player's views away. A player opened inside this one stays.
    func leaveScreen(to new: UIViewController) {
        for gesture in view.gestureRecognizers ?? [] { view.removeGestureRecognizer(gesture) }
        guard new.parent === self else {
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
            return
        }
        for child in children where child !== new {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        for sub in view.subviews where sub !== new.view { sub.removeFromSuperview() }
    }
}

/// Goes from one stream to another in the middle of a video. The new one opens behind the player that's on
/// screen, a little further on, silent and standing still. When the video gets there and enough has loaded, it
/// takes over at that picture. If it never gets that far it's closed again, and nothing was to be seen of it.
@MainActor
final class StreamSwitch {
    private let old: any HandsOver
    private let request: PlaybackRequest
    /// The viewer asked for it: it needn't wait for the controls to go away.
    private let byHand: Bool
    private weak var model: AppModel?
    private var stopped = false
    private var observers: [NSObjectProtocol] = []

    init(from old: any HandsOver, to request: PlaybackRequest, byHand: Bool, model: AppModel?) {
        self.old = old
        self.request = request
        self.byHand = byHand
        self.model = model
    }

    func stop() { stopped = true }

    private var canGoOn: Bool {
        !stopped && !Task.isCancelled && !old.session.finished && !old.session.recovering
            && old.viewIfLoaded?.window != nil && !old.isElsewhere && old.session.isCurrentProfile
            && (byHand || PlayerPresenter.mayChange)
    }

    private func spot(attempt: Int) -> Double {
        let ahead = old.place + BetterStream.lead(attempt: attempt, speed: old.speedNow)
        return max(0, min(ahead, old.length - 30))
    }

    /// True once the new stream has taken over; `takenOver` runs at that moment.
    func run(_ takenOver: (PlaybackSession, MPVPlayerViewController) -> Void) async -> Bool {
        let tracks = await old.tracksOn()
        guard canGoOn else { return false }
        var request = self.request
        request.startAt = spot(attempt: 0)
        request.renamedFrom = nil   // moved when the first stream started
        let session = PlaybackSession(request: request, model: model)
        let new = MPVPlayerViewController(session: session, startAt: request.startAt, notice: nil, standby: tracks)
        // Inside the player that was presented, under its picture: a layer that isn't on screen can't draw.
        let host: UIViewController = old.parent is any HandsOver ? old.parent! : old
        host.addChild(new)
        new.view.frame = host.view.bounds
        new.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        new.view.isUserInteractionEnabled = false
        new.view.accessibilityElementsHidden = true
        host.view.insertSubview(new.view, at: 0)
        new.didMove(toParent: host)
        new.view.layoutIfNeeded()

        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didReceiveMemoryWarningNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak new] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.stopped = true
                    // Metal can't draw outside the app.
                    new?.player.setVideoEnabled(false)
                }
            })
        }
        defer {
            for observer in observers { center.removeObserver(observer) }
            observers = []
        }

        if let place = await waitUntilReady(new), await old.tracksOn() == tracks, canGoOn {
            await withCheckedContinuation { done in old.letGo { done.resume() } }
            if canGoOn {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.view.bringSubviewToFront(new.view)
                CATransaction.commit()
                new.view.isUserInteractionEnabled = true
                new.view.accessibilityElementsHidden = false
                new.player.takeOver(from: place, speed: old.speedNow)
                takenOver(session, new)
                return true
            }
            if !old.session.finished { old.carryOn() }
        }
        new.abandon()
        return false
    }

    /// Waits for the new stream to load and the video to get to where it stands. Nil when that didn't work out.
    private func waitUntilReady(_ new: MPVPlayerViewController) async -> Double? {
        let deadline = Date().addingTimeInterval(byHand ? 60 : 120)
        var attempt = 0
        /// When this spot started loading, and how much was there.
        var began: (at: Date, buffered: Double)?
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
            guard canGoOn, new.player.errorMessage == nil else { return nil }
            // The video on screen needs the whole connection.
            if old.isStarved, !byHand { return nil }
            guard let standing = await new.player.standing() else { began = nil; continue }
            guard canGoOn else { return nil }
            let since = began ?? (Date(), standing.buffered)
            began = since
            let ready = BetterStream.isLoaded(standing.buffered, full: standing.full)
                && BetterStream.keepsUp(gained: standing.buffered - since.buffered, in: Date().timeIntervalSince(since.at),
                                        full: standing.full, speed: old.speedNow)
            let ahead = standing.place - old.place
            if byHand, !old.isSteady {
                // Asked for while this stream is stuck (or paused): no use waiting for it to get anywhere.
                let near = ahead > -20 && ahead < 1
                if ready, near { return standing.place }
                if !near {
                    new.player.standBy(at: old.place)
                    began = nil
                }
                continue
            }
            guard old.isSteady else { continue }
            if ahead < 0.3 || ahead > 90 * max(1, old.speedNow) {
                // The video was there first, or the viewer went elsewhere.
                attempt += 1
                guard attempt < 8 else { return nil }
                new.player.standBy(at: spot(attempt: attempt))
                began = nil
                continue
            }
            if ready, await videoReaches(standing.place) { return standing.place }
        }
        return nil
    }

    /// The new stream is ready by now, so the time limit for loading doesn't count here: it only waits for the video
    /// to get there, for as long as that one moves.
    private func videoReaches(_ place: Double) async -> Bool {
        var watch = BetterStream.StillWatch(at: old.place)
        while canGoOn, old.isSteady, byHand || !old.isInUse {
            if watch.isStill(at: old.place) { return false }
            let left = (place - old.place) / max(0.25, old.speedNow)
            guard left.isFinite else { return false }
            if left <= 0.02 { return left > -0.5 }
            if left > 120 { return false }
            try? await Task.sleep(for: .milliseconds(Int(min(max(left * 500, 8), 250))))
        }
        return false
    }
}

/// Looks for a better stream than the one playing among what the add-ons gave.
@MainActor
enum StreamFinder {
    /// What's known of the file that's playing, and of the others.
    static func probe(for request: PlaybackRequest) -> (StreamItem) -> ProbedFile? {
        { stream in
            ProbeCache.shared.file(for: stream) ?? (stream.id == request.stream?.id ? request.probe : nil)
        }
    }

    /// The best one that improves on `request`. `orRicher` also takes the same kind of picture with many more bits.
    static func better(than request: PlaybackRequest, in streams: StreamsModel, orRicher: Bool = false,
                       where fits: (StreamItem, ProbedFile) -> Bool = { _, _ in true }) -> StreamItem? {
        guard let current = request.stream else { return nil }
        let probe = Self.probe(for: request)
        return BestStream.ranked(streams.candidates(matching: request.edition), probe: probe).first { stream in
            guard BetterStream.isNewCandidate(stream, excluding: request.failed),
                  let file = probe(stream), BetterStream.improves(stream, on: current, probe: probe)
                    || (orRicher && BetterStream.isRicher(stream, than: current, probe: probe)) else { return false }
            return fits(stream, file)
        }
    }

    /// The request to go on with `stream` in place of the one playing. That one is the first to go back to.
    static func replacement(for request: PlaybackRequest, with stream: StreamItem, model: AppModel) -> PlaybackRequest? {
        guard let target = request.target,
              var out = UpNext.request(for: stream, target: target, model: model, startAt: 0) else { return nil }
        out.account = request.account
        out.launchID = request.launchID
        out.edition = request.edition
        out.isAutomatic = request.isAutomatic
        out.isUpgrade = true
        out.failed = request.failed
        out.streams = request.streams
        var back = request
        back.alternatives = []
        back.renamedFrom = nil
        out.alternatives = [back]
        return out
    }
}

/// The "Stream Check" in the player: what's really playing, and whether any add-on has something better.
@MainActor
final class StreamCheck: ObservableObject {
    enum Answer: Equatable {
        case none
        case looking
        /// Nothing better among this many streams.
        case best(Int)
        /// A clearly better picture, or the same kind with many more bits.
        case better(String)
        case richer(String)
        /// A file that says it's better didn't open in time, so that isn't known.
        case unsure(String)
        case cannot(String)
    }

    @Published private(set) var answer = Answer.none
    @Published private(set) var facts: StreamFacts?
    @Published private(set) var switching = false
    @Published private(set) var message: String?
    /// Set by the player that's showing the video.
    var readFacts: (() async -> StreamFacts?)?

    private weak var session: PlaybackSession?
    private var found: PlaybackRequest?
    private var looking: Task<Void, Never>?

    init(session: PlaybackSession) { self.session = session }

    /// Why it isn't aiming for 4K, when it isn't.
    var limit: String? { BestStream.targetReason }

    var release: String? { session?.request.filenameHint }

    func refreshFacts() async {
        guard var new = await readFacts?() else { return }
        if let video = session?.request.probe?.video, let profile = video.dvProfile, profile != 7 { new.dolbyVision = true }
        if new != facts { facts = new }
    }

    func look() {
        guard looking == nil, !switching, let session, let model = PlayerPresenter.shared.model else { return }
        let request = session.request
        found = nil
        message = nil
        guard !request.url.isFileURL else { answer = .cannot("This one plays from this device, so nothing needs to be streamed."); return }
        guard !request.isLive else { answer = .cannot("Live streams can't be compared while they're on."); return }
        guard session.isCurrentProfile else {
            answer = .cannot("Switch back to the profile that started this video to compare streams.")
            return
        }
        guard let target = request.target, let current = request.stream else {
            answer = .cannot("There's nothing to compare this video with.")
            return
        }
        let addons = model.addons
        answer = .looking
        looking = Task { [weak self] in
            // Asked again, not from what was found before playing.
            let streams = StreamsModel()
            guard !Task.isCancelled else { return }
            let load = Task { await streams.load(addons: addons, for: target) }
            for _ in 0..<200 {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled || (streams.started && streams.allLoaded) { break }
            }
            guard !Task.isCancelled, self?.session?.isCurrentProfile == true else {
                load.cancel()
                if !Task.isCancelled {
                    self?.looking = nil
                    self?.answer = .cannot("The active profile changed. Check again from the original profile.")
                }
                return
            }
            async let own: Void = ProbeCache.shared.check([current], upTo: 6)
            await UpNext.checkFiles(target, streams: streams, upTo: 10, count: 6, matching: request.edition)
            await own
            if !streams.allLoaded { load.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.looking = nil
            guard self.session?.isCurrentProfile == true else {
                self.answer = .cannot("The active profile changed. Check again from the original profile.")
                return
            }
            let probe = StreamFinder.probe(for: request)
            let candidates = streams.candidates(matching: request.edition).filter {
                BetterStream.isNewCandidate($0, excluding: request.failed)
            }
            if let better = StreamFinder.better(than: request, in: streams, orRicher: true),
               let replacement = StreamFinder.replacement(for: request, with: better, model: model) {
                self.found = replacement
                let label = BetterStream.label(better, file: probe(better))
                self.answer = BetterStream.improves(better, on: current, probe: probe) ? .better(label) : .richer(label)
            } else if candidates.isEmpty {
                self.answer = .cannot("No playable matches came back for this version. Try again in a moment.")
            } else if let unread = BetterStream.unverifiedImprovement(
                in: BestStream.ranked(candidates, probe: probe, unread: { probe($0) == nil }), over: current, probe: probe) {
                let info = StreamInfo(unread)
                self.answer = .unsure([info.resolution, info.hdr].compactMap { $0 }.joined(separator: " · "))
            } else if probe(current)?.heightClass == nil {
                self.answer = .cannot("Watcher couldn't verify the current stream's picture quality. Try again in a moment.")
            } else if !streams.allLoaded || streams.groups.contains(where: \.failed) {
                self.answer = .cannot("No better match found so far. Some add-ons didn't answer.")
            } else {
                self.answer = .best(candidates.filter { probe($0)?.heightClass != nil }.count)
            }
        }
    }

    func stopLooking() {
        looking?.cancel()
        looking = nil
        if answer == .looking { answer = .none }
    }

    func switchNow() {
        guard let found, let session, !switching else { return }
        switching = true
        message = nil
        Task { [weak self] in
            let changed = await PlayerPresenter.shared.change(session, to: found, byHand: true)
            self?.switching = false
            if !changed { self?.message = "That one didn't load fast enough. You're still watching the same stream." }
        }
    }
}

/// The panel itself, the same on iPhone, iPad, Mac and Apple TV.
struct StreamCheckView: View {
    @ObservedObject var check: StreamCheck
    let onClose: () -> Void

    #if os(tvOS)
    private let spacing: CGFloat = 26
    #else
    private let spacing: CGFloat = 14
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack {
                Text("Stream Check").font(.headline)
                Spacer()
                #if !os(tvOS)
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 36, height: 36)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                #endif
            }
            answer
            Divider()
            Text("Playing now").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if let rows = check.facts?.rows, !rows.isEmpty {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.name).foregroundStyle(.secondary)
                        Spacer(minLength: 16)
                        Text(row.value).multilineTextAlignment(.trailing)
                    }
                    .font(.footnote)
                    .accessibilityElement(children: .combine)
                }
            } else {
                ProgressView()
            }
            if let limit = check.limit {
                Text(limit).font(.caption).foregroundStyle(.secondary)
            }
            #if os(tvOS)
            Button("Back", action: onClose)
            #endif
        }
        .foregroundStyle(.white)
        .task {
            if check.answer == .none { check.look() }
            while !Task.isCancelled {
                await check.refreshFacts()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onDisappear { check.stopLooking() }
    }

    @ViewBuilder private var answer: some View {
        switch check.answer {
        case .none, .looking:
            HStack(spacing: 12) {
                ProgressView()
                Text("Asking every add-on and opening the best files…").font(.subheadline)
            }
        case .best(let count):
            Label("No better stream found", systemImage: "checkmark.seal.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
            Text(count == 0 ? "No other files could be verified." : count == 1 ? "Watcher verified one file." : "Watcher verified \(count) files.")
                .font(.footnote).foregroundStyle(.secondary)
            again
        case .better(let label):
            offer("There's a better one", label)
        case .richer(let label):
            offer("There's one with more detail", label.isEmpty ? "The same kind of picture in a much bigger file." : "\(label), in a much bigger file.")
        case .unsure(let label):
            Label("Nothing better that opens", systemImage: "questionmark.circle.fill").font(.subheadline.weight(.semibold))
            Text("One stream says it's \(label.isEmpty ? "better" : label), but Watcher couldn't verify its picture quality yet.")
                .font(.footnote).foregroundStyle(.secondary)
            again
        case .cannot(let why):
            Text(why).font(.subheadline)
            again
        }
        if let message = check.message { Text(message).font(.footnote).foregroundStyle(.orange) }
    }

    @ViewBuilder private func offer(_ title: String, _ detail: String) -> some View {
        Label(title, systemImage: "arrow.up.circle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent)
        if !detail.isEmpty { Text(detail).font(.footnote) }
        Button { check.switchNow() } label: {
            HStack(spacing: 10) {
                if check.switching { ProgressView() }
                Text(check.switching ? "Getting it ready…" : "Switch")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.accent)
        #if !os(tvOS)
        .foregroundStyle(Theme.onAccent)
        #endif
        .disabled(check.switching)
    }

    private var again: some View {
        Button("Check Again") { check.look() }
            .buttonStyle(.bordered)
            .font(.footnote)
    }
}
