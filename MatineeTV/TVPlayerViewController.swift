import SwiftUI
import UIKit
import Combine
import AVKit
import CoreMedia

/// Full-screen mpv player for Apple TV, driven by the Siri Remote:
/// click or Play/Pause to pause, left/right to skip, swipe left/right to scrub the whole timeline
/// (click to jump there, Back to cancel), hold left/right to fast-scan, down for audio and subtitles, Back to close.
final class MPVPlayerViewController: UIViewController {
    let session: PlaybackSession
    let player = MPVPlayer()
    var onClose: (() -> Void)?

    private let startAt: Double
    private let notice: String?
    private let videoView = UIView()
    private var host: UIHostingController<TVMPVControlsView>?
    private var timer: Timer?
    private var closed = false
    private var addedSubtitles = false
    private var errorWatch: AnyCancellable?
    private var stallWatch: AnyCancellable?
    private var endWatch: AnyCancellable?
    private var frameRateWatch: AnyCancellable?
    private weak var displayManager: AVDisplayManager?
    private lazy var scrub = TVScrubber(player: player)
    private let skipState = SkipState()
    private var introDetector: IntroDetector?
    private var headphones: HeadphoneControls?
    /// Opened behind another player, to take over from it with these tracks on. Nil once it's the one on screen.
    private var standby: MPVPlayer.TracksOn?
    private var hasLetGo = false
    private var controlsShown = true
    /// The frame rate the TV was switched to.
    private var matchedRate: Double = 0

    init(session: PlaybackSession, startAt: Double, notice: String?, standby: MPVPlayer.TracksOn? = nil) {
        self.session = session
        self.standby = standby
        self.startAt = startAt
        self.notice = notice
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        if closed, let next = children.last(where: { $0 is MPVPlayerViewController }) { return [next] }
        return host.map { [$0] } ?? super.preferredFocusEnvironments
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        videoView.backgroundColor = .black
        videoView.frame = view.bounds
        videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(videoView)
        player.layer.frame = videoView.bounds
        player.layer.contentsScale = traitCollection.displayScale
        videoView.layer.addSublayer(player.layer)

        if standby == nil { setUpScreen(notice: notice) }

        let request = session.request
        let defaults = UserDefaults.standard
        var options = MPVPlayer.Options(
            hardwareDecoding: defaults.bool(forKey: Pref.hardwareDecoding),
            audioLanguages: BestStream.audioLanguages,
            subtitleLanguages: defaults.string(forKey: Pref.subtitleLanguages) ?? "en,eng",
            autoSubtitles: defaults.bool(forKey: Pref.autoSubtitles),
            isLive: request.isLive
        )
        if let standby { options.standBy(with: standby) }
        player.onFileLoaded = { [weak self] in
            self?.loadAddonSubtitles()
            self?.loadChapterSkips()
        }
        if standby == nil { watchPlayer() }
        player.start(url: request.url, headers: request.headers, startAt: startAt, options: options)
        if standby == nil {
            startIntroDetection()
            startReporting()
        }
    }

    /// It has taken over: from now on it's the player on screen.
    func goLive(notice: String) {
        guard standby != nil, !closed else { return }
        standby = nil
        controlsShown = false
        setUpScreen(notice: notice, hidden: true)
        watchPlayer()
        startReporting()
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    /// The controls over the video, and the remote.
    private func setUpScreen(notice: String?, hidden: Bool = false) {
        session.requestClose = { [weak self] in self?.close() }
        session.check.readFacts = { [weak self] in await self?.player.facts() }
        let request = session.request
        let controls = TVMPVControlsView(
            player: player,
            scrub: scrub,
            title: request.title,
            subtitle: request.subtitle,
            notice: notice,
            canHandOff: !request.url.isFileURL,
            onClose: { [weak self] in self?.close() },
            onOpenInInfuse: { [weak self] in self?.openInInfuse() },
            onSeek: { [weak self] seconds in self?.session.seeked(to: seconds) },
            skipState: skipState,
            onSkipSegment: { [weak self] segment in self?.skipPast(segment) },
            upNext: session.upNext,
            onPlayNext: { [weak self] in self?.session.playNext() },
            onDismissUpNext: { [weak self] in self?.session.dismissUpNext() },
            check: session.check,
            onControls: { [weak self] shown in self?.controlsShown = shown },
            startsHidden: hidden
        )
        let host = UIHostingController(rootView: controls)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        self.host = host

        scrub.onSeek = { [weak self] seconds in self?.session.seeked(to: seconds) }
        scrub.source = (request.url, request.headers)
        // Swiping on the clickpad scrubs the timeline, like the Apple TV app.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        pan.cancelsTouchesInView = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
        // Holding left or right scans backward or forward, faster the longer it's held.
        for (press, action) in [(UIPress.PressType.leftArrow, #selector(holdLeft(_:))),
                                (UIPress.PressType.rightArrow, #selector(holdRight(_:)))] {
            let hold = UILongPressGestureRecognizer(target: self, action: action)
            hold.allowedPressTypes = [NSNumber(value: press.rawValue)]
            hold.allowedTouchTypes = []
            hold.minimumPressDuration = 0.5
            hold.delegate = self
            view.addGestureRecognizer(hold)
        }
    }

    private func watchPlayer() {
        errorWatch = player.$errorMessage
            .compactMap { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.session.streamFailed(self.player.failure)
            }
        endWatch = player.$ended
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.session.reachedEnd() }
        frameRateWatch = player.$videoFrameRate
            .filter { $0 > 1 }
            .removeDuplicates()
            .sink { [weak self] fps in self?.matchFrameRate(fps) }
        // Stuck loading for 20 seconds: hand over to a backup if there is one; otherwise keep waiting.
        stallWatch = player.$longStall
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] stuck in
                guard let self else { return }
                if stuck {
                    // Only hidden for a week when it's actually replaced; a stall can clear by itself.
                    self.session.recoverOrWait(markWhenReplaced: self.session.request.url)
                } else if self.player.errorMessage == nil {
                    self.session.stopWaitingForBackup()
                }
            }
        session.isPlayingFine = { [weak self] in
            guard let player = self?.player else { return false }
            return player.started && !player.buffering && player.errorMessage == nil
        }
    }

    private func startReporting() {
        let request = session.request
        // AirPods connected to the Apple TV: press the stem to play or pause.
        headphones = HeadphoneControls(
            title: request.title, subtitle: request.subtitle, handlesCommands: true,
            actions: .init(
                play: { [weak self] in self?.player.play() },
                pause: { [weak self] in self?.player.pause() },
                isPaused: { [weak self] in self?.player.paused ?? true },
                skip: { [weak self] seconds in self?.player.skip(seconds) },
                seek: { [weak self] seconds in
                    self?.player.seek(to: seconds)
                    self?.session.seeked(to: seconds)
                }
            )
        )

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.report() }
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.layer.frame = videoView.bounds
        player.layer.contentsScale = traitCollection.displayScale
        CATransaction.commit()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // If the system dismissed the player (Back pressed with nothing focused), still stop and save progress.
        if isBeingDismissed || parent?.isBeingDismissed == true || presentingViewController == nil { teardown() }
    }

    private func report() {
        guard player.started else { return }
        // The screen may lock during a long wait for the connection.
        session.tick(position: player.position, duration: player.duration, playing: !player.paused && !player.buffering,
                     keepAwake: !player.paused && !player.reconnecting)
        headphones?.update(position: player.position, duration: player.duration,
                           playing: !player.paused && !player.buffering)
        updateSkip()
    }

    private func updateSkip() {
        let position = player.position
        if let auto = session.autoSkip(at: position) { skipPast(auto); return }
        skipState.update(session.activeSkip(at: position))
    }

    private func skipPast(_ segment: SkipSegment) {
        player.seek(to: segment.end)
        session.seeked(to: segment.end)
        skipState.update(nil)
    }

    /// Intro/recap chapters in the file itself (common in MKVs), as a fallback for TheIntroDB.
    private func loadChapterSkips() {
        guard !session.isMovie else { return }
        session.addChapterSegments(IntroDB.segments(fromChapters: player.chapters(), duration: player.duration))
    }

    /// Listens for the show's theme music in what the player has already downloaded, so
    /// Skip Intro is timed to this exact file.
    private func startIntroDetection() {
        guard !session.isMovie, let videoId = session.request.videoId else { return }
        let parts = videoId.split(separator: ":")
        guard parts.count == 3 else { return }
        let show = session.request.seed?.id ?? String(parts[0])
        introDetector = IntroDetector(player: player, show: show, videoId: videoId, startAt: startAt) { [weak self] segment in
            self?.session.setDetectedIntro(segment)
        }
        introDetector?.start()
    }

    private func loadAddonSubtitles() {
        guard !addedSubtitles, let loader = session.request.subtitleLoader else { return }
        addedSubtitles = true
        Task { [weak self] in
            let subs = await loader()
            guard let self, !self.closed else { return }
            self.player.addSubtitles(subs)
        }
    }

    @objc private func didEnterBackground() {
        player.pause()
        player.setVideoEnabled(false)
    }

    @objc private func willEnterForeground() {
        player.setVideoEnabled(true)
    }

    /// Switches the TV to the video's frame rate (24p, 25p, 30p…) the way the Apple TV app does,
    /// so motion is smooth instead of juddering at 60 Hz. Uses an SDR mode because mpv
    /// tone-maps HDR to SDR here. Needs Settings > Video and Audio > Match Content > Match Frame Rate.
    private func matchFrameRate(_ fps: Double) {
        // (A better stream keeps the mode it finds: the TV goes dark for a moment when that changes.)
        guard #available(tvOS 17.0, *), !closed, abs(fps - matchedRate) > 0.05, let manager = view.window?.avDisplayManager,
              manager.isDisplayCriteriaMatchingEnabled else { return }
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC,
                                       width: 3840, height: 2160,
                                       extensions: extensions as CFDictionary,
                                       formatDescriptionOut: &format)
        guard let format else { return }
        displayManager = manager
        matchedRate = fps
        manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: Float(fps), formatDescription: format)
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        displayManager?.preferredDisplayCriteria = nil // back to the home screen's mode
        stopWatching()
        player.shutdown()
        onClose?()
    }

    /// It stood by for nothing: closed without ever having been seen.
    func abandon() {
        guard !closed else { return }
        closed = true
        player.shutdown()
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
    }

    private func stopWatching() {
        frameRateWatch = nil
        scrub.stopHold()
        scrub.closePreviews()
        report()
        timer?.invalidate()
        timer = nil
        headphones?.invalidate()
        headphones = nil
        NotificationCenter.default.removeObserver(self)
        introDetector?.stop()
    }

    private func close() {
        teardown()
        if presentingViewController != nil { dismiss(animated: true) }
    }

    private func openInInfuse() {
        let encoded = AddonClient.encode(session.request.url.absoluteString)
        guard let target = URL(string: "infuse://x-callback-url/play?url=\(encoded)") else { return }
        close()
        UIApplication.shared.open(target)
    }
}

extension MPVPlayerViewController: HandsOver {
    var place: Double { player.position }
    var length: Double { player.duration }
    var speedNow: Double { player.speed }
    var isElsewhere: Bool { false }
    var isInUse: Bool { controlsShown }
    var isStarved: Bool { player.started && !player.paused && player.buffering }
    var isSteady: Bool {
        player.started && !player.paused && !player.buffering && player.errorMessage == nil && !closed && !hasLetGo
            && standby == nil && !session.isEnding && UIApplication.shared.applicationState == .active
    }

    func tracksOn() async -> MPVPlayer.TracksOn { await player.tracksOn() }

    func hasPlenty() async -> Bool {
        let ahead = await player.loadedAhead()
        return ahead.full || ahead.seconds >= 20
    }

    func carryOn() {
        if hasLetGo { player.carryOn() } else { player.play() }
        hasLetGo = false
    }

    func letGo(then done: @escaping () -> Void) {
        hasLetGo = true
        player.letGo(then: done)
    }

    func retire(for new: UIViewController) {
        guard !closed else { return }
        closed = true
        if let new = new as? MPVPlayerViewController {
            new.displayManager = displayManager
            new.matchedRate = matchedRate
        }
        stopWatching()
        player.shutdown()
        leaveScreen(to: new)
    }
}

extension MPVPlayerViewController: UIGestureRecognizerDelegate {
    @objc fileprivate func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !scrub.blocked, player.started, player.duration > 0 else { return }
        switch gesture.state {
        case .began:
            scrub.panBegan()
        case .changed:
            // A swipe the width of the screen moves about a tenth of the movie (4 to 12 minutes),
            // so the marker can be placed precisely; keep swiping to go further.
            let width = max(1, view.bounds.width)
            let perSwipe = min(max(player.duration * 0.1, 240), 720)
            scrub.panChanged(seconds: Double(gesture.translation(in: view).x / width) * perSwipe)
        case .ended, .cancelled, .failed:
            scrub.panEnded()
        default:
            break
        }
    }

    @objc fileprivate func holdLeft(_ gesture: UILongPressGestureRecognizer) { hold(gesture, direction: -1) }
    @objc fileprivate func holdRight(_ gesture: UILongPressGestureRecognizer) { hold(gesture, direction: 1) }

    private func hold(_ gesture: UILongPressGestureRecognizer, direction: Double) {
        switch gesture.state {
        case .began:
            guard !scrub.blocked, player.started, player.duration > 0 else { return }
            scrub.startHold(direction)
        case .ended, .cancelled, .failed:
            scrub.endHold()
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Only mostly-sideways swipes scrub, so swiping down still opens Audio & Subtitles.
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let v = pan.velocity(in: view)
        return abs(v.x) > abs(v.y)
    }
}

/// Timeline scrubbing for the Siri Remote: a marker you move by swiping or holding,
/// then commit with a click (or Play) or throw away with Back.
@MainActor
final class TVScrubber: ObservableObject {
    /// Where the marker is while scrubbing; nil when not scrubbing.
    @Published private(set) var target: Double? {
        didSet { if let target { thumbnails?.request(target) } }
    }
    /// The newest preview frame and the time it shows.
    @Published private(set) var preview: UIImage?
    @Published private(set) var previewTime: Double?
    /// The stream, for the preview player.
    var source: (url: URL, headers: [String: String])?
    private var thumbnails: MPVThumbnailer?
    /// Set by the controls while the options panel or an error covers the player.
    var blocked = false
    var onSeek: ((Double) -> Void)?

    private let player: MPVPlayer
    private var wasPlaying = false
    private var panStart: Double = 0
    private var panning = false
    private var lastPanEnd = Date.distantPast
    private var holdTimer: Timer?
    private var holdDirection: Double = 0
    private var holdStarted = Date()

    init(player: MPVPlayer) { self.player = player }

    var active: Bool { target != nil }
    private(set) var holding = false

    /// Swipes and holds can also produce left/right move commands; those shouldn't add a 10s skip on top.
    var swallowsMove: Bool { panning || holding || Date().timeIntervalSince(lastPanEnd) < 0.4 }

    private func begin() {
        guard target == nil else { return }
        startPreviews()
        wasPlaying = !player.paused
        if wasPlaying { player.pause() }
        target = player.position
    }

    private func clamp(_ t: Double) -> Double {
        guard player.duration > 0 else { return max(0, t) }
        return min(max(0, t), max(0, player.duration - 1))
    }

    func move(by seconds: Double) {
        begin()
        target = clamp((target ?? player.position) + seconds)
    }

    func panBegan() {
        begin()
        panning = true
        panStart = target ?? player.position
    }

    func panChanged(seconds: Double) {
        guard player.duration > 0 else { return }
        target = clamp(panStart + seconds)
    }

    /// Opens the preview player the first time scrubbing starts; it stays open for later scrubs.
    private func startPreviews() {
        guard thumbnails == nil, let source else { return }
        let t = MPVThumbnailer(url: source.url, headers: source.headers)
        t.onImage = { [weak self] image, time in
            guard let self else { return }
            self.preview = image
            self.previewTime = time
        }
        thumbnails = t
    }

    func closePreviews() {
        thumbnails?.close()
        thumbnails = nil
    }

    func panEnded() {
        panning = false
        lastPanEnd = Date()
    }

    func startHold(_ direction: Double) {
        begin()
        holding = true
        holdDirection = direction
        holdStarted = Date()
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.holdTick() }
        }
    }

    /// Letting go of a hold jumps to where the marker got to.
    func endHold() {
        guard holding else { return }
        stopHold()
        commit()
    }

    func stopHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        holding = false
    }

    private func holdTick() {
        // Video-seconds per real second: 30s, then 1.5 min, 4 min and 8 min the longer it's held.
        let held = Date().timeIntervalSince(holdStarted)
        let rate: Double = held < 2 ? 30 : held < 4 ? 90 : held < 6 ? 240 : 480
        move(by: holdDirection * rate * 0.1)
    }

    func commit() {
        guard let t = target else { return }
        stopHold()
        target = nil
        preview = nil
        player.seek(to: t)
        onSeek?(t)
        if wasPlaying { player.play() }
    }

    func cancel() {
        guard target != nil else { return }
        stopHold()
        target = nil
        preview = nil
        if wasPlaying { player.play() }
    }
}

/// Draws nothing for a button that only exists to receive remote presses.
/// White capsule when focused, like the Apple TV app's "Skip Intro".
private struct SkipButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.horizontal, 30).padding(.vertical, 16)
            .foregroundStyle(focused ? Color.black : Color.white)
            .background(focused ? Color.white : Color.black.opacity(0.55), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : (focused ? 1.08 : 1))
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

private struct InvisibleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct TVMPVControlsView: View {
    @ObservedObject var player: MPVPlayer
    @ObservedObject var scrub: TVScrubber
    let title: String
    let subtitle: String?
    let notice: String?
    let canHandOff: Bool
    let onClose: () -> Void
    let onOpenInInfuse: () -> Void
    let onSeek: (Double) -> Void
    @ObservedObject var skipState: SkipState
    let onSkipSegment: (SkipSegment) -> Void
    @ObservedObject var upNext: UpNextState
    let onPlayNext: () -> Void
    let onDismissUpNext: () -> Void
    let check: StreamCheck
    /// The controls came up or went away.
    let onControls: (Bool) -> Void
    /// Another stream took over in the middle of the video: the controls stay out of the way.
    let startsHidden: Bool

    @AppStorage(Pref.skipSeconds) private var skipSeconds = 10
    @State private var overlay = true
    @State private var panel = false
    @State private var checking = false
    @State private var interaction = 0
    @State private var flash: String?
    @State private var showNotice = true
    @FocusState private var focus: Focus?

    private enum Focus: Hashable {
        case surface
        case option(String)
        case errorClose
        case skip
        case upNextPlay
        case upNextDismiss
    }

    var body: some View {
        ZStack {
            // Takes the remote's presses while nothing else is on screen.
            Button {
                HeadphoneControls.noteLocalPress()
                if scrub.active { scrub.commit() } else { player.togglePause() }
                showOverlay()
            } label: {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .buttonStyle(InvisibleButtonStyle())
            .focused($focus, equals: .surface)
            .disabled(covered || player.errorMessage != nil)
            .onMoveCommand(perform: move)

            if (player.buffering || !player.started) && player.errorMessage == nil {
                ProgressView().scaleEffect(1.5)
                    .overlay {
                        if player.reconnecting { ReconnectingNote().offset(y: 110) }
                    }
            }

            if player.paused && player.started && !covered && !scrub.active && player.errorMessage == nil {
                Image(systemName: "pause.fill")
                    .font(.system(size: 80, weight: .semibold))
                    .padding(40)
                    .background(.ultraThinMaterial, in: Circle())
                    .transition(.opacity)
            }

            if let flash {
                Text(flash)
                    .font(.title2.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 30).padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: Capsule())
                    .transition(.opacity)
            }

            if (overlay || scrub.active) && !covered && player.errorMessage == nil {
                bottomBar.transition(.opacity)
            }

            if upNext.visible, player.errorMessage == nil, !covered, !scrub.active {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(alignment: .trailing, spacing: 14) {
                            Text("Up Next").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                            Text(upNext.title).font(.headline).lineLimit(1)
                            HStack(spacing: 24) {
                                Button {
                                    HeadphoneControls.noteLocalPress()
                                    onDismissUpNext()
                                } label: {
                                    Text("Watch Credits")
                                }
                                .buttonStyle(SkipButtonStyle())
                                .focused($focus, equals: .upNextDismiss)
                                Button {
                                    HeadphoneControls.noteLocalPress()
                                    onPlayNext()
                                } label: {
                                    NextEpisodeLabel(episode: upNext.episode, progress: upNext.progress, ringSize: 40, font: .body)
                                }
                                .accessibilityValue("Starts in \(upNext.secondsLeft) seconds")
                                .buttonStyle(SkipButtonStyle())
                                .focused($focus, equals: .upNextPlay)
                            }
                        }
                        .frame(maxWidth: 1000, alignment: .trailing)
                    }
                }
                .padding(.trailing, 90)
                .padding(.bottom, overlay ? 230 : 90)
                .transition(.opacity)
            }

            if let segment = skipState.segment, player.errorMessage == nil, !covered, !scrub.active {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            HeadphoneControls.noteLocalPress()
                            onSkipSegment(segment)
                        } label: {
                            Label(segment.label, systemImage: "forward.end.fill")
                        }
                        .buttonStyle(SkipButtonStyle())
                        .focused($focus, equals: .skip)
                        .onMoveCommand(perform: move)
                    }
                }
                .padding(.trailing, 90)
                .padding(.bottom, overlay ? 230 : 90)
                .transition(.opacity)
            }

            if panel {
                HStack {
                    Spacer()
                    optionsPanel
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if checking, player.errorMessage == nil {
                HStack {
                    Spacer()
                    ScrollView { StreamCheckView(check: check, onClose: closeCheck).padding(50) }
                        .frame(width: 760)
                        .frame(maxHeight: .infinity)
                        .background(.regularMaterial)
                        .ignoresSafeArea()
                        .focusSection()
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if let error = player.errorMessage {
                errorOverlay(error)
            }

            if let notice, showNotice {
                VStack {
                    Text(notice)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 26).padding(.vertical, 14)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .task {
                    try? await Task.sleep(for: .seconds(5))
                    withAnimation { showNotice = false }
                }
            }
        }
        .foregroundStyle(.white)
        .onPlayPauseCommand {
            HeadphoneControls.noteLocalPress()
            if scrub.active {
                scrub.commit()
                player.play()
            } else {
                player.togglePause()
            }
            showOverlay()
        }
        .onExitCommand(perform: exit)
        .onAppear {
            if startsHidden { overlay = false }
            focus = .surface
        }
        .onChange(of: overlay || covered || scrub.active) { _, shown in onControls(shown) }
        .onChange(of: upNext.visible) { _, shown in
            // Next Episode takes focus when the card appears, so one click plays it.
            if shown, !covered, player.errorMessage == nil {
                focus = .upNextPlay
            } else if !shown, focus == .upNextPlay || focus == .upNextDismiss {
                focus = .surface
            }
        }
        .onChange(of: skipState.segment) { _, segment in
            // The skip button takes focus when it appears, so one click skips; it hands focus back after.
            if segment != nil, !covered, player.errorMessage == nil, focus == .surface || focus == nil {
                focus = .skip
            } else if segment == nil, focus == .skip {
                focus = .surface
            }
        }
        .onChange(of: player.errorMessage) { _, message in
            if message != nil { checking = false; focus = .errorClose; scrub.cancel() }
            scrub.blocked = covered || message != nil
        }
        .onChange(of: covered) { _, open in
            scrub.blocked = open || player.errorMessage != nil
        }
        .onChange(of: scrub.active) { _, _ in showOverlay() }
        .task(id: interaction) {
            // Hide the bar a few seconds after the last press while playing.
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, !player.paused, !covered, !scrub.active else { return }
            withAnimation(.easeOut(duration: 0.4)) { overlay = false }
        }
        .animation(.easeInOut(duration: 0.25), value: panel)
        .animation(.easeInOut(duration: 0.25), value: checking)
        .animation(.easeInOut(duration: 0.2), value: player.paused)
    }

    /// A panel is open over the video.
    private var covered: Bool { panel || checking }

    private func closeCheck() {
        checking = false
        focus = .surface
        showOverlay()
    }

    // MARK: Remote

    private func showOverlay() {
        withAnimation(.easeOut(duration: 0.2)) { overlay = true }
        interaction += 1
    }

    private func move(_ direction: MoveCommandDirection) {
        switch direction {
        case .left, .right:
            guard !scrub.swallowsMove else { return }
            let step = direction == .left ? -Double(skipSeconds) : Double(skipSeconds)
            if scrub.active { scrub.move(by: step); showOverlay() } else { skip(step) }
        case .down:
            scrub.cancel()
            openPanel()
        case .up: showOverlay()
        @unknown default: break
        }
    }

    private func exit() {
        if scrub.active {
            scrub.cancel()
            showOverlay()
        } else if checking {
            closeCheck()
        } else if panel {
            panel = false
            focus = .surface
            showOverlay()
        } else if overlay && !player.paused {
            withAnimation(.easeOut(duration: 0.3)) { overlay = false }
        } else {
            onClose()
        }
    }

    private func skip(_ seconds: Double) {
        // Some engines update position synchronously. Read it before the skip.
        let target = max(0, player.position + seconds)
        player.skip(seconds)
        onSeek(target)
        withAnimation { flash = seconds > 0 ? "+\(Int(seconds))s" : "−\(Int(-seconds))s" }
        let shown = flash
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            if flash == shown { withAnimation { flash = nil } }
        }
        showOverlay()
    }

    private func openPanel() {
        panel = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            let first = player.audioTracks.first(where: \.selected).map { "a\($0.id)" }
                ?? player.subtitleTracks.first(where: \.selected).map { "s\($0.id)" }
                ?? "s-off"
            focus = .option(first)
        }
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.watcher(.title3)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.callout).opacity(0.8).lineLimit(1) }
            }
            GeometryReader { geo in
                let shown = scrub.target ?? player.position
                let played = player.duration > 0 ? min(1, max(0, player.position / player.duration)) : 0
                let marker = player.duration > 0 ? min(1, max(0, shown / player.duration)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.3))
                    Capsule().fill(.white.opacity(scrub.active ? 0.55 : 1))
                        .frame(width: max(10, geo.size.width * played))
                    if scrub.active {
                        Capsule().fill(.white)
                            .frame(width: 6, height: 36)
                            .offset(x: geo.size.width * marker - 3)
                        ScrubPreviewCard(image: scrub.preview, time: shown)
                            .position(x: min(max(geo.size.width * marker, 200), geo.size.width - 200),
                                      y: -(ScrubPreviewCard.height / 2) - 34)
                    }
                }
            }
            .frame(height: 10)
            .padding(.top, scrub.active ? ScrubPreviewCard.height + 50 : 0)
            HStack {
                Text(Format.clock(scrub.target ?? player.position))
                Spacer()
                Text(scrub.active
                     ? "Click to jump here     Back to cancel"
                     : "◀︎ ▶︎ \(skipSeconds)s     Swipe or hold to scrub     ▼ Audio & Subtitles")
                    .opacity(0.7)
                Spacer()
                Text("-" + Format.clock(max(0, player.duration - (scrub.target ?? player.position))))
            }
            .font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 90)
        .padding(.bottom, 60)
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .frame(height: 420)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    // MARK: Audio, subtitles, speed

    private var optionsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !player.audioTracks.isEmpty {
                    header("Audio")
                    ForEach(player.audioTracks) { track in
                        option(track.title, id: "a\(track.id)", selected: track.selected) {
                            player.selectAudio(track.id)
                        }
                    }
                }

                header("Subtitles")
                option("Off", id: "s-off", selected: !player.subtitleTracks.contains(where: \.selected)) {
                    player.selectSubtitle(nil)
                }
                ForEach(player.subtitleTracks) { track in
                    option(track.title, id: "s\(track.id)", selected: track.selected) {
                        player.selectSubtitle(track.id)
                    }
                }

                header("Speed")
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5], id: \.self) { rate in
                    option(rate == 1 ? "Normal" : String(format: "%gx", rate), id: "r\(rate)",
                           selected: abs(player.speed - rate) < 0.01) {
                        player.setSpeed(rate)
                    }
                }

                header("Picture Quality")
                option("Stream Check", id: "check", selected: false) {
                    panel = false
                    checking = true
                }

                if canHandOff {
                    header("Other Apps")
                    option("Open in Infuse", id: "infuse", selected: false, action: onOpenInInfuse)
                }
            }
            .padding(40)
        }
        .frame(width: 640)
        .frame(maxHeight: .infinity)
        .background(.regularMaterial)
        .ignoresSafeArea()
        .focusSection()
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(.callout.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.top, 20)
    }

    private func option(_ title: String, id: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
            .font(.callout)
        }
        .focused($focus, equals: .option(id))
    }

    // MARK: Errors

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 70)).foregroundStyle(Theme.accent)
            Text(message).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text("Watcher switches to another stream when there is one. You can also pick one with Choose Stream.")
                .font(.callout).opacity(0.8).multilineTextAlignment(.center)
            HStack(spacing: 30) {
                Button("Close", action: onClose)
                    .focused($focus, equals: .errorClose)
                if canHandOff {
                    Button("Open in Infuse", action: onOpenInInfuse)
                }
            }
        }
        .padding(60)
        .frame(maxWidth: 900)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30))
    }
}

/// The frame preview above the scrub marker, with the time under it, like the Apple TV app.
struct ScrubPreviewCard: View {
    let image: UIImage?
    let time: Double

    static let width: CGFloat = 384
    static let height: CGFloat = 216 + 52

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView()
                }
            }
            .frame(width: Self.width, height: 216)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 3)
            }
            .shadow(color: .black.opacity(0.6), radius: 18, y: 6)

            Text(Format.clock(time))
                .font(.title3.weight(.bold).monospacedDigit())
                .padding(.horizontal, 16).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .fixedSize()
        .animation(.easeOut(duration: 0.12), value: image)
    }
}
