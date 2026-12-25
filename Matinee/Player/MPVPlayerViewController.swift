import SwiftUI
import UIKit
import Combine
import AVKit
import CoreMedia

/// Full-screen mpv player: a Metal video layer with SwiftUI controls on top.
final class MPVPlayerViewController: UIViewController {
    let session: PlaybackSession
    let player = MPVPlayer()
    private let skipState = SkipState()
    private var introDetector: IntroDetector?
    var onClose: (() -> Void)?

    private let startAt: Double
    private let notice: String?
    private let videoView = UIView()
    private var timer: Timer?
    private var closed = false
    private var addedSubtitles = false
    private var errorWatch: AnyCancellable?
    private var stallWatch: AnyCancellable?
    private var endWatch: AnyCancellable?
    private var outputPixels: CGSize = .zero   // size mpv's video output was last built at
    private var rebuildWork: DispatchWorkItem?
    private var rotating = false
    private var headphones: HeadphoneControls?
    private let moreButton = PostPlayButton.make()
    /// Mac: the pointer goes away after 8 seconds still.
    private let idleCursor = IdleCursor()
    private var controlsView: UIView?
    /// More Like This over the player, with the credits in a small window.
    private lazy var showcase = InPlayerShowcase(player: self, video: videoView, session: session) { [weak self] in
        [self?.controlsView].compactMap { $0 }
    }
    /// The Picture in Picture window the episode before this one was playing in, still up.
    private let inheritedPip: MPVPictureInPicture?
    private var pip: MPVPictureInPicture?
    /// Opened behind another player, to take over from it with these tracks on. Nil once it's the one on screen.
    private var standby: MPVPlayer.TracksOn?
    private var hasLetGo = false
    private var controlsShown = true
    /// The picture is off: the app went to the background, or the window was closed there.
    private var videoOff = false
    private let keyEvents = PassthroughSubject<PlayerKey, Never>()
    private lazy var previews = ScrubPreviews(url: session.request.url, headers: session.request.headers,
                                              enabled: !session.request.isLive)

    init(session: PlaybackSession, startAt: Double, notice: String?, pip: MPVPictureInPicture? = nil,
         standby: MPVPlayer.TracksOn? = nil) {
        self.session = session
        self.standby = standby
        inheritedPip = pip
        self.startAt = startAt
        self.notice = notice
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? .landscape : .all
    }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        UIDevice.current.userInterfaceIdiom == .phone ? .landscapeRight : super.preferredInterfaceOrientationForPresentation
    }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // Keyboard: Space, Left and Right (see PlayerKeys).
    override var canBecomeFirstResponder: Bool { !closed }
    override var keyCommands: [UIKeyCommand]? {
        closed ? nil : PlayerKeys.commands(pause: #selector(keyPause), back: #selector(keyBack), forward: #selector(keyForward))
    }
    @objc private func keyPause() { keyEvents.send(.togglePause) }
    @objc private func keyBack() { keyEvents.send(.back) }
    @objc private func keyForward() { keyEvents.send(.forward) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if standby == nil, !closed { becomeFirstResponder() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        videoView.backgroundColor = .black
        videoView.clipsToBounds = true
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
            isLive: request.isLive,
            hdrScreen: defaults.bool(forKey: Pref.hdrOutput) && (view.window?.screen ?? UIScreen.main).potentialEDRHeadroom > 1,
            pictureInPicture: inheritedPip?.isActive == true
        )
        if let standby { options.standBy(with: standby) }
        inheritedPip?.show(player)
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
        view.setNeedsLayout()
        becomeFirstResponder()
    }

    /// The controls over the video, Picture in Picture and what the session needs from the player.
    private func setUpScreen(notice: String?, hidden: Bool = false) {
        pip = inheritedPip ?? MPVPictureInPicture(player: player)
        let request = session.request
        let controls = PlayerControlsView(
            player: player,
            title: request.title,
            subtitle: request.subtitle,
            notice: notice,
            canHandOff: !request.url.isFileURL,
            onClose: { [weak self] in self?.close() },
            onOpenIn: { [weak self] app in self?.openIn(app) },
            onSeek: { [weak self] seconds in self?.session.seeked(to: seconds) },
            skipState: skipState,
            onSkipSegment: { [weak self] segment in self?.skipPast(segment) },
            upNext: session.upNext,
            onPlayNext: { [weak self] in self?.session.playNext() },
            onDismissUpNext: { [weak self] in self?.session.dismissUpNext() },
            canPictureInPicture: pip != nil,
            onPictureInPicture: { [weak self] in self?.pip?.start() },
            previews: previews,
            keyEvents: keyEvents,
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
        controlsView = host.view
        moreButton.pin(in: view)
        idleCursor.attach(to: view)
        moreButton.onTap = { [weak self] in self?.session.openMoreLikeThis() }
        moreButton.onDismiss = { [weak self] in self?.session.dismissMoreLikeThis() }
        session.showShowcase = { [weak self] creditsWindow in
            // Not while the video is in Picture in Picture: the player closes to the showcase instead.
            guard let self, !self.closed, self.pip?.isActive != true, !self.player.isRenderingForPip else { return false }
            self.moreButton.setShown(false)
            return self.showcase.show(creditsWindow: creditsWindow)
        }
        session.creditsWindowEnded = { [weak self] in self?.showcase.creditsEnded() }
        if let pip {
            pip.displayLayer.frame = videoView.bounds
            // Under the Metal layer: out of sight, but on screen with a recent frame, so iOS can
            // take it into PiP when the app is swiped away.
            videoView.layer.insertSublayer(pip.displayLayer, below: player.layer)
            pip.onStop = { [weak self] restored, showing in self?.pipEnded(restored: restored, showing: showing) }
        }
        session.requestClose = { [weak self] in self?.close() }
        session.check.readFacts = { [weak self] in await self?.player.facts() }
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
        // AirPods: press to play/pause, take one out to pause, put it back to resume.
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
        center.addObserver(self, selector: #selector(willResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(didBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !closed else { return }
        fitVideoToView()
        showcase.layout()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        rotating = true
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.rotating = false
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.fitVideoToView()
        }
    }

    /// The video layer is a square as big as the screen's long side, centered, so its size is
    /// the same in portrait and landscape. Rotating only changes the margins mpv keeps the
    /// picture inside, which is instant. A real size change (Split View) rebuilds the output.
    private func fitVideoToView() {
        let bounds = videoView.bounds
        guard !closed, bounds.width > 1, bounds.height > 1 else { return }
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        let side = max(bounds.width, bounds.height)
        let frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        let pixels = CGSize(width: (side * scale).rounded(), height: (side * scale).rounded())
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.layer.frame = frame
        player.layer.contentsScale = scale
        player.layer.drawableSize = pixels
        pip?.displayLayer.frame = bounds
        CATransaction.commit()
        player.setVisibleMargins(x: Double((side - bounds.width) / 2 / side),
                                 y: Double((side - bounds.height) / 2 / side))

        if outputPixels == .zero { outputPixels = pixels; return }
        // Resting for Picture in Picture, there's nothing to draw into; the layout when that ends comes back here.
        guard !rotating, !player.isResting, pixels != outputPixels else { return }
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.rotating, !self.player.isResting else { return }
            let current = self.player.layer.drawableSize
            guard current != self.outputPixels else { return }
            self.outputPixels = current
            self.player.rebuildVideoOutput()
        }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func report() {
        guard player.started else { return }
        // The screen may lock during a long wait for the connection.
        session.tick(position: player.position, duration: player.duration, playing: !player.paused && !player.buffering,
                     keepAwake: !player.paused && !player.reconnecting)
        headphones?.update(position: player.position, duration: player.duration,
                           playing: !player.paused && !player.buffering)
        moreButton.setShown(session.showsMoreLikeThisButton)
        updateSkip()
        pip?.syncTimebase()
        pip?.refreshPreview()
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
        let found = IntroDB.segments(fromChapters: player.chapters(), duration: player.duration)
        // A movie only uses its credits chapter (for More Like This).
        if session.isMovie { session.setChapterCredits(found.creditsStart); return }
        session.addChapterSegments(found)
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

    /// The finger is swiping up (or a call came in, or Control Center).
    @objc private func willResignActive() {
        pip?.warmUp()
    }

    @objc private func didEnterBackground() {
        pip?.abandonSettling()
        // Picture in Picture keeps playing outside the app.
        if pip?.isActive == true || player.isStayingInPip { player.restMetal(); return }
        player.coolDownFromPip()
        player.pause()
        player.setVideoEnabled(false)
        videoOff = true
    }

    @objc private func willEnterForeground() {
        if pip?.isActive != true { showVideoAgain() }
    }

    @objc private func didBecomeActive() {
        // Back in the app: the video goes from the small window to full screen by itself. (Asked any sooner, iOS
        // ignores it.)
        if pip?.isActive == true { pip?.comeBack() } else { player.coolDownFromPip(); showVideoAgain() }
    }

    private func showVideoAgain() {
        guard videoOff else { return }
        videoOff = false
        player.setVideoEnabled(true)
        outputPixels = player.layer.drawableSize
    }

    private func pipEnded(restored: Bool, showing: Bool) {
        if !showing { videoOff = true }
        // An output that's built next has the screen's size of that moment. One that was only resting is still the same.
        if restored, showing, !player.isLive { outputPixels = .zero }
        // Closed with its ✕: the video waits, paused, at this spot.
        if !restored { session.saveNow() }
        view.setNeedsLayout()
    }

    /// Closes this player but leaves its Picture in Picture window up, for the next episode to go on in.
    /// False when there's no window. `next` runs once this player is gone.
    func handOverPip(_ next: @escaping (MPVPictureInPicture) -> Void) -> Bool {
        guard !closed, let window = pip, window.isActive else { return false }
        closed = true
        stopWatching()
        window.onStop = nil
        pip = nil
        player.onPipFrame = nil
        player.shutdown { next(window) }
        return true
    }

    private func close() {
        guard !closed else { return }
        closed = true
        stopWatching()
        pip?.stop()
        player.shutdown()
        onClose?()
        dismiss(animated: true)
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
        report()
        timer?.invalidate()
        timer = nil
        headphones?.invalidate()
        headphones = nil
        NotificationCenter.default.removeObserver(self)
        introDetector?.stop()
        previews.close()
        idleCursor.detach()
    }

    typealias ExternalApp = ExternalPlayerApp

    private func openIn(_ app: ExternalApp) {
        guard let target = app.link(for: session.request.url) else { return }
        close()
        UIApplication.shared.open(target)
    }
}

extension MPVPlayerViewController: HandsOver {
    var place: Double { player.position }
    var length: Double { player.duration }
    var speedNow: Double { player.speed }
    var isElsewhere: Bool { pip?.isActive == true || player.isRenderingForPip }
    var isInUse: Bool { controlsShown }
    var isStarved: Bool { player.started && !player.paused && player.buffering }
    var isSteady: Bool {
        player.started && !player.paused && !player.buffering && player.errorMessage == nil && !closed && !hasLetGo
            && standby == nil && !isElsewhere && !session.isEnding && UIApplication.shared.applicationState == .active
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
        stopWatching()
        pip?.onStop = nil
        pip?.stop()
        pip = nil
        player.onPipFrame = nil
        player.shutdown()
        leaveScreen(to: new)
    }
}

/// Another video app a stream can be sent to.
enum ExternalPlayerApp {
    case infuse, vlc

    func link(for url: URL) -> URL? {
        let encoded = AddonClient.encode(url.absoluteString)
        return URL(string: self == .infuse
            ? "infuse://x-callback-url/play?url=\(encoded)"
            : "vlc-x-callback://x-callback-url/stream?url=\(encoded)")
    }
}

/// What the Watcher player controls need from an engine. Both the Universal Engine (mpv) and
/// the Apple Engine (AVPlayer) provide it, so both wear the same controls on iPhone and iPad.
protocol PlayerControlling: ObservableObject {
    var started: Bool { get }
    var buffering: Bool { get }
    var paused: Bool { get }
    /// The connection was lost and the stream is being opened again.
    var reconnecting: Bool { get }
    var errorMessage: String? { get }
    var position: Double { get }
    var duration: Double { get }
    var speed: Double { get }
    var audioTracks: [MPVTrack] { get }
    var subtitleTracks: [MPVTrack] { get }
    func togglePause()
    func skip(_ seconds: Double)
    func seek(to seconds: Double)
    func selectAudio(_ id: Int)
    func selectSubtitle(_ id: Int?)
    func setSpeed(_ value: Double)
}

extension MPVPlayer: PlayerControlling {}

/// Keys from a hardware keyboard (a Mac, or an iPad keyboard). The player's view controller hears them and
/// the controls act on them exactly as if their buttons were tapped.
enum PlayerKey { case togglePause, back, forward }

enum PlayerKeys {
    /// Space plays and pauses; Left and Right skip back and forward by the Skip setting. They win over
    /// keyboard focus moving between buttons.
    static func commands(pause: Selector, back: Selector, forward: Selector) -> [UIKeyCommand] {
        let keys = [
            UIKeyCommand(title: "Play/Pause", action: pause, input: " "),
            UIKeyCommand(title: "Skip Back", action: back, input: UIKeyCommand.inputLeftArrow),
            UIKeyCommand(title: "Skip Forward", action: forward, input: UIKeyCommand.inputRightArrow),
        ]
        for key in keys { key.wantsPriorityOverSystemBehavior = true }
        return keys
    }
}

/// AirPlay, as a button in the player's top bar.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = UIColor(Theme.accent)
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Frames for the scrub bar on iPhone and iPad, from a second silent player opened the first time the
/// viewer scrubs (the same way Apple TV does it). Kept open for later scrubs; closed with the player.
final class ScrubPreviews: ObservableObject {
    @Published private(set) var image: UIImage?
    private let source: (url: URL, headers: [String: String])?
    private var thumbnailer: MPVThumbnailer?

    init(url: URL, headers: [String: String], enabled: Bool) {
        source = enabled ? (url, headers) : nil
    }

    var available: Bool { source != nil }

    func request(_ seconds: Double) {
        guard let source else { return }
        if thumbnailer == nil {
            let t = MPVThumbnailer(url: source.url, headers: source.headers)
            t.onImage = { [weak self] image, _ in self?.image = image }
            thumbnailer = t
        }
        thumbnailer?.request(seconds)
    }

    func close() {
        thumbnailer?.onImage = nil
        thumbnailer?.close()
        thumbnailer = nil
    }
}

/// The frame above the scrub bar while scrubbing, with the time under it.
private struct ScrubPreviewBubble: View {
    let image: UIImage?
    let time: Double
    let width: CGFloat

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color.black
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 2))
            .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
            Text(Format.clock(time))
                .font(.footnote.weight(.bold).monospacedDigit())
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Lists to pick from, side by side, each scrolling by itself. Picking a row closes the panel. Drawn again only
/// when the rows change, not with every tick of the video's clock.
private struct ChoicePanel: View, Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        var selected = false
        let pick: () -> Void

        static func == (a: Row, b: Row) -> Bool { a.id == b.id && a.title == b.title && a.selected == b.selected }
    }

    struct Column: Equatable {
        let title: String?
        let rows: [Row]
    }

    let title: String
    let columns: [Column]
    let onClose: () -> Void

    static func == (a: ChoicePanel, b: ChoicePanel) -> Bool { a.title == b.title && a.columns == b.columns }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.footnote.weight(.bold)).frame(width: 36, height: 36)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            HStack(alignment: .top, spacing: 16) {
                ForEach(columns, id: \.title) { column in
                    VStack(alignment: .leading, spacing: 6) {
                        if let name = column.title {
                            Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        // As tall as its rows, and scrolling when they don't fit.
                        ViewThatFits(in: .vertical) {
                            list(column.rows)
                            ScrollView { list(column.rows) }
                                .scrollIndicatorsFlash(onAppear: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .foregroundStyle(.white)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private func list(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                Button {
                    Haptics.tap()
                    row.pick()
                    onClose()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark").font(.footnote.weight(.bold)).opacity(row.selected ? 1 : 0)
                        Text(row.title).font(.subheadline.weight(row.selected ? .semibold : .regular))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 5)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(row.selected ? .isSelected : [])
            }
        }
    }
}

struct PlayerControlsView<Player: PlayerControlling>: View {
    @ObservedObject var player: Player
    let title: String
    let subtitle: String?
    let notice: String?
    let canHandOff: Bool
    let onClose: () -> Void
    let onOpenIn: (ExternalPlayerApp) -> Void
    let onSeek: (Double) -> Void
    @ObservedObject var skipState: SkipState
    let onSkipSegment: (SkipSegment) -> Void
    @ObservedObject var upNext: UpNextState
    let onPlayNext: () -> Void
    let onDismissUpNext: () -> Void
    let canPictureInPicture: Bool
    let onPictureInPicture: () -> Void
    @ObservedObject var previews: ScrubPreviews
    var canAirPlay = false
    var keyEvents: PassthroughSubject<PlayerKey, Never>? = nil
    var check: StreamCheck? = nil
    /// The controls came up or went away.
    var onControls: (Bool) -> Void = { _ in }
    /// Another stream took over in the middle of the video: the controls stay out of the way.
    var startsHidden = false

    @AppStorage(Pref.skipSeconds) private var skipSeconds = 10
    @State private var locked = false
    @State private var visible = true
    @State private var panel: Panel?
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var interaction = 0
    @State private var flash: String?
    @State private var showNotice = true

    /// A list over the video. It stays until something is picked or it's closed, however long that takes. (Not a
    /// pop-up menu: those jump back to the top each time the clock ticks, and go away with the controls.)
    private enum Panel { case check, tracks, speed, apps }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { value in
                                let forward = value.location.x > geo.size.width / 2
                                skip(forward ? Double(skipSeconds) : -Double(skipSeconds))
                            }
                            .exclusively(before: TapGesture().onEnded {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    if panel != nil { panel = nil } else { visible.toggle() }
                                }
                                poke()
                            })
                    )

                if (player.buffering || !player.started) && player.errorMessage == nil {
                    ProgressView().controlSize(.large).tint(.white)
                        .overlay {
                            if player.reconnecting { ReconnectingNote().offset(y: 62) }
                        }
                }

                if let flash {
                    Text(flash)
                        .font(.headline)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                }

                if visible && panel == nil && player.errorMessage == nil {
                    controls(geo)
                        .transition(.opacity)
                }

                if upNext.visible, panel == nil, player.errorMessage == nil {
                    VStack {
                        Spacer()
                        HStack(spacing: 10) {
                            Spacer()
                            // ✕, or a swipe on the button: watch the credits instead.
                            Button(action: onDismissUpNext) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(.black.opacity(0.55), in: Circle())
                            }
                            .accessibilityLabel("Watch Credits")
                            Button { Haptics.play(); onPlayNext() } label: {
                                NextEpisodeLabel(episode: upNext.episode, progress: upNext.progress)
                                    .foregroundStyle(Color.black)
                                    .padding(.leading, 12).padding(.trailing, 16).padding(.vertical, 9)
                                    .background(Color(white: 0.86), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .accessibilityLabel("Next Episode, \(upNext.title)")
                            .accessibilityValue("Starts in \(upNext.secondsLeft) seconds")
                            .accessibilityAction(named: "Watch Credits", onDismissUpNext)
                            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
                                if drag.translation.width > 40 || drag.translation.height > 40 { onDismissUpNext() }
                            })
                        }
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, visible ? 110 : 36)
                    .transition(.opacity)
                }

                if let segment = skipState.segment, panel == nil, player.errorMessage == nil {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button { Haptics.tap(); onSkipSegment(segment) } label: {
                                Label(segment.label, systemImage: "forward.end.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 18).padding(.vertical, 12)
                                    .foregroundStyle(Color.black)
                                    .background(Color.white, in: Capsule())
                            }
                        }
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, visible ? 110 : 36)
                    .transition(.opacity)
                }

                // The Skip and Next Episode buttons wait until it's closed: they'd be under its last rows.
                if let panel, player.errorMessage == nil {
                    sidePanel(panel, in: geo.size)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(12)
                        .transition(.opacity)
                }

                if locked && player.errorMessage == nil {
                    Color.black.opacity(0.001).contentShape(Rectangle()).onTapGesture { }
                        .overlay(alignment: .topTrailing) {
                            Button { locked = false; visible = true; poke() } label: {
                                Image(systemName: "lock.fill").frame(width: 48, height: 48)
                                    .background(.ultraThinMaterial, in: Circle())
                            }.accessibilityLabel("Unlock controls").padding(20)
                        }
                }
                if let error = player.errorMessage {
                    errorOverlay(error)
                }

                if let notice, showNotice {
                    VStack {
                        Text(notice)
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 60)
                        Spacer()
                    }
                    .task {
                        try? await Task.sleep(for: .seconds(4))
                        withAnimation { showNotice = false }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .onAppear { if startsHidden { visible = false } }
        .onChange(of: visible || panel != nil || scrubbing) { _, shown in onControls(shown) }
        .task(id: interaction) {
            // Hide the controls a few seconds after the last touch while playing.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !player.paused, !scrubbing else { return }
            withAnimation(.easeOut(duration: 0.3)) { visible = false }
        }
        .onReceive(keyEvents?.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { key in
            guard !locked else { return }
            switch key {
            case .togglePause:
                Haptics.tap()
                player.togglePause()
            case .back: skip(-Double(skipSeconds))
            case .forward: skip(Double(skipSeconds))
            }
            withAnimation(.easeOut(duration: 0.2)) { visible = true }
            poke()
        }
        .statusBarHidden()
    }

    private func poke() { interaction += 1 }

    private func skip(_ seconds: Double) {
        Haptics.tap()
        // Worked out first: the Apple engine moves its position the moment it seeks.
        let target = max(0, player.position + seconds)
        player.skip(seconds)
        onSeek(target)
        withAnimation { flash = seconds > 0 ? "+\(Int(seconds))s" : "−\(Int(-seconds))s" }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            withAnimation { flash = nil }
        }
        poke()
    }

    @ViewBuilder
    private func controls(_ geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(alignment: .center, spacing: 16) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.title3.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.caption).opacity(0.75).lineLimit(1) }
                }
                Spacer()
                if canAirPlay {
                    AirPlayButton()
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("AirPlay")
                }
                if canPictureInPicture {
                    Button(action: onPictureInPicture) {
                        Image(systemName: "pip.enter").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Picture in Picture")
                }
                if check != nil {
                    opener(.check, icon: "checkmark.seal", name: "Stream Check")
                }
                opener(.tracks, icon: "captions.bubble", name: "Audio and Subtitles")
                opener(.speed, icon: "gauge.with.dots.needle.67percent", name: "Speed")
                if canHandOff { opener(.apps, icon: "arrow.up.forward.app", name: "Open in Another App") }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .background(LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea())

            Spacer()

            // Center transport
            HStack(spacing: geo.size.width > 600 ? 80 : 50) {
                Button { skip(-Double(skipSeconds)) } label: {
                    Image(systemName: "gobackward.\(skipSeconds)").font(.system(size: 34, weight: .medium))
                }
                Button {
                    Haptics.tap()
                    player.togglePause()
                    poke()
                } label: {
                    Image(systemName: player.paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 50, weight: .medium))
                        .frame(width: 70, height: 70)
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { skip(Double(skipSeconds)) } label: {
                    Image(systemName: "goforward.\(skipSeconds)").font(.system(size: 34, weight: .medium))
                }
            }
            .opacity(player.buffering && !player.paused ? 0 : 1)

            Spacer()

            // Scrubber
            VStack(spacing: 6) {
                Slider(value: Binding(
                    get: { scrubbing ? scrubValue : player.position },
                    set: { scrubValue = $0 }
                ), in: 0...max(player.duration, 1), onEditingChanged: { editing in
                    if editing {
                        scrubValue = player.position
                        scrubbing = true
                        if player.duration > 0 { previews.request(scrubValue) }
                    } else {
                        player.seek(to: scrubValue)
                        onSeek(scrubValue)
                        scrubbing = false
                    }
                    poke()
                })
                .tint(Theme.accent)
                .onChange(of: scrubValue) { _, value in
                    if scrubbing, player.duration > 0 { previews.request(value) }
                }
                .overlay(alignment: .topLeading) {
                    if scrubbing, previews.available, player.duration > 0 {
                        GeometryReader { geo in
                            let bubble: CGFloat = geo.size.width > 600 ? 240 : 168
                            let inset: CGFloat = 14
                            let fraction = min(1, max(0, scrubValue / max(player.duration, 1)))
                            let x = inset + fraction * max(0, geo.size.width - inset * 2)
                            ScrubPreviewBubble(image: previews.image, time: scrubValue, width: bubble)
                                .position(x: min(max(x, bubble / 2), max(bubble / 2, geo.size.width - bubble / 2)),
                                          y: -(bubble * 9 / 16) / 2 - 30)
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                HStack {
                    Text(Format.clock(scrubbing ? scrubValue : player.position))
                    Spacer()
                    Text("-" + Format.clock(max(0, player.duration - (scrubbing ? scrubValue : player.position))))
                }
                .font(.caption.monospacedDigit())
                .opacity(0.85)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea())
        }
    }

    private func opener(_ kind: Panel, icon: String, name: String) -> some View {
        Button {
            Haptics.tap()
            withAnimation(.easeOut(duration: 0.2)) { panel = kind }
            poke()
        } label: {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44)
        }
        .accessibilityLabel(name)
    }

    private func closePanel() { withAnimation(.easeOut(duration: 0.2)) { panel = nil } }

    @ViewBuilder
    private func sidePanel(_ kind: Panel, in size: CGSize) -> some View {
        switch kind {
        case .check:
            if let check {
                ScrollView {
                    StreamCheckView(check: check, onClose: closePanel).padding(20)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: min(380, size.width - 24))
                .frame(maxHeight: min(620, size.height - 24))
                .fixedSize(horizontal: false, vertical: true)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .environment(\.colorScheme, .dark)
            }
        case .tracks:
            choices("Audio & Subtitles", audioChoices + [subtitleChoices], in: size)
        case .speed:
            choices("Speed", [ChoicePanel.Column(title: nil, rows: speedRows)], in: size)
        case .apps:
            choices("Open in Another App", [ChoicePanel.Column(title: nil, rows: [
                ChoicePanel.Row(id: "infuse", title: "Infuse") { onOpenIn(.infuse) },
                ChoicePanel.Row(id: "vlc", title: "VLC") { onOpenIn(.vlc) },
            ])], in: size)
        }
    }

    private func choices(_ title: String, _ columns: [ChoicePanel.Column], in size: CGSize) -> some View {
        ChoicePanel(title: title, columns: columns, onClose: closePanel)
            .equatable()
            .frame(width: min(columns.count > 1 ? 520 : 320, size.width - 24))
            .frame(maxHeight: min(620, size.height - 24))
    }

    private var audioChoices: [ChoicePanel.Column] {
        guard !player.audioTracks.isEmpty else { return [] }
        return [ChoicePanel.Column(title: "Audio", rows: player.audioTracks.map { track in
            ChoicePanel.Row(id: "a\(track.id)", title: track.title, selected: track.selected) { player.selectAudio(track.id) }
        })]
    }

    private var subtitleChoices: ChoicePanel.Column {
        let off = ChoicePanel.Row(id: "s-off", title: "Off", selected: !player.subtitleTracks.contains(where: \.selected)) {
            player.selectSubtitle(nil)
        }
        return ChoicePanel.Column(title: "Subtitles", rows: [off] + player.subtitleTracks.map { track in
            ChoicePanel.Row(id: "s\(track.id)", title: track.title, selected: track.selected) { player.selectSubtitle(track.id) }
        })
    }

    private var speedRows: [ChoicePanel.Row] {
        [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].map { rate in
            ChoicePanel.Row(id: "r\(rate)", title: rate == 1 ? "Normal" : String(format: "%gx", rate),
                            selected: abs(player.speed - rate) < 0.01) { player.setSpeed(rate) }
        } + [ChoicePanel.Row(id: "lock", title: "Lock Controls") { locked = true; visible = false }]
    }

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(Theme.accent)
            Text(message).font(.headline).multilineTextAlignment(.center)
            Text("Watcher switches to another stream when there is one. You can also pick one with Choose Stream.")
                .font(.subheadline).opacity(0.75).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Close", action: onClose).buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent)
                if canHandOff {
                    Button("Open in Infuse") { onOpenIn(.infuse) }.buttonStyle(.bordered)
                }
            }
        }
        .padding(30)
        .frame(maxWidth: 460)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

// MARK: - Picture in Picture for mpv

extension AVPictureInPictureController {
    /// Closes the window because the app is open again. iOS can ignore that while the app is still coming up, so
    /// it's asked again until the window is on its way (`closing`); `gaveUp` when the app was left again first.
    func closeIntoApp(tries: Int = 30, closing: @escaping () -> Bool, gaveUp: @escaping () -> Void) {
        guard isPictureInPictureActive, !closing() else { return }
        guard tries > 0, UIApplication.shared.applicationState == .active else { gaveUp(); return }
        stopPictureInPicture()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.closeIntoApp(tries: tries - 1, closing: closing, gaveUp: gaveUp)
        }
    }
}

/// Floats mpv's video in an iOS Picture in Picture window, with play/pause and skip buttons.
/// mpv's frames go into an AVSampleBufferDisplayLayer, which iOS can move into the PiP window.
final class MPVPictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
                                 AVPictureInPictureSampleBufferPlaybackDelegate {
    let displayLayer = AVSampleBufferDisplayLayer()
    /// Called on the main thread when PiP ends. `restored`: the video goes on in the app (the window's button, or
    /// the app was opened); false when the window was closed. `showing`: the app is on screen right now.
    var onStop: ((_ restored: Bool, _ showing: Bool) -> Void)?
    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    private weak var player: MPVPlayer?
    private var controller: AVPictureInPictureController?
    private let timebase: CMTimebase
    /// Set on mpv's PiP frame queue and cleared on the main thread, so it sits behind a lock.
    private let formatLock = NSLock()
    private var lockedFormat: CMVideoFormatDescription?
    private var format: CMVideoFormatDescription? {
        get { formatLock.withLock { lockedFormat } }
        set { formatLock.withLock { lockedFormat = newValue } }
    }
    private var waitingToStart = false
    private var restoring = false
    /// The window is on its way back into the app.
    private var closing = false
    /// The player is closing, so nothing goes on in the app.
    private var stopping = false
    /// The window has closed and its frames fill the screen until mpv draws there itself.
    private(set) var isSettling = false
    private var nextPreview = Date.distantPast
    private var lastPaused: Bool?
    private var lastDuration: Double = 0

    init?(player: MPVPlayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return nil }
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        guard let tb else { return nil }
        timebase = tb
        self.player = player
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.controlTimebase = timebase
        displayLayer.backgroundColor = UIColor.black.cgColor
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        // Swipe home while a video plays and it goes into PiP, like Apple's player.
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        controller = pip
        player.onPipFrame = { [weak self] buffer in self?.enqueue(buffer) }
    }

    /// The window is up and another player (the next episode) goes on in it.
    func show(_ player: MPVPlayer) {
        self.player = player
        lastPaused = nil
        player.onPipFrame = { [weak self] buffer in self?.enqueue(buffer) }
    }

    /// The app is opened while the window is up: the video goes back to full screen, still playing.
    func comeBack() {
        guard isActive, !restoring else { return }
        restoring = true
        wakeFullScreen()
        controller?.closeIntoApp(closing: { [weak self] in self?.closing ?? true },
                                 gaveUp: { [weak self] in
                                     guard let self else { return }
                                     self.restoring = false
                                     guard self.isActive, !self.closing else { return }
                                     self.setLayer(front: true)
                                     self.player?.restMetal()
                                 })
    }

    /// While the window flies back, mpv's own picture is already there behind it, instead of iOS's sign that the
    /// video plays in Picture in Picture, which would still show for a moment after the window has landed.
    private func wakeFullScreen() {
        guard let player, player.isLive else { return }
        player.wakeMetal()
        player.whenMetalShows { [weak self] in
            guard let self, self.closing || self.restoring || self.isSettling else { return }
            self.setLayer(front: false)
        }
    }

    /// PiP button: switch mpv to frames for the PiP layer, then open the window once the first frame is up.
    func start() {
        guard let player, let controller, !controller.isPictureInPictureActive, !waitingToStart else { return }
        keepFrames()
        syncTimebase()
        waitingToStart = true
        player.startPictureInPictureRendering()
        tryStart(attempt: 0)
    }

    func stop() {
        waitingToStart = false
        stopping = true
        controller?.canStartPictureInPictureAutomaticallyFromInline = false   // the next player's turn
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() } else { finish(restored: true) }
    }

    /// Keeps the PiP window's progress bar in step with mpv. Cheap; called once a second.
    func syncTimebase() {
        guard let player else { return }
        CMTimebaseSetTime(timebase, time: CMTime(seconds: max(0, player.position), preferredTimescale: 600))
        CMTimebaseSetRate(timebase, rate: player.paused ? 0 : 1)
        // iOS only offers automatic PiP while it knows the video is playing. The window's bar needs the length.
        if lastPaused != player.paused || lastDuration != player.duration {
            lastPaused = player.paused
            lastDuration = player.duration
            controller?.invalidatePlaybackState()
        }
    }

    /// Every few seconds of playback, puts a fresh still frame in the PiP layer, so a swipe home
    /// has something to start from. Cheap: one downscaled frame per 4 s, only while playing.
    func refreshPreview() {
        guard let player, player.started, !player.paused, !isActive, !waitingToStart, !isSettling,
              !player.isRenderingForPip, Date() >= nextPreview else { return }
        nextPreview = Date().addingTimeInterval(4)
        player.capturePipPreview()
    }

    /// A swipe home has begun, perhaps: the window should open on the video as it is at that moment.
    func warmUp() {
        guard let player, player.started, !player.paused, !isActive, !waitingToStart, !isSettling else { return }
        player.warmUpForPip()
    }

    private func tryStart(attempt: Int) {
        guard waitingToStart, let controller else { return }
        if controller.isPictureInPicturePossible, displayLayer.sampleBufferRenderer.status != .failed, format != nil {
            waitingToStart = false
            controller.startPictureInPicture()
        } else if attempt < 30 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tryStart(attempt: attempt + 1) }
        } else {
            // Never got going (no video yet?): go back to the normal player.
            waitingToStart = false
            finish(restored: true)
        }
    }

    private func enqueue(_ buffer: CVPixelBuffer) {
        // One read into a local: PiP closing on the main thread can clear `format` mid-frame.
        var current = format
        if current.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: buffer) }) ?? true {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &fd)
            current = fd
            format = fd
        }
        guard let current else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTimebaseGetTime(timebase), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: current,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }

    private func finish(restored: Bool) {
        let showing = UIApplication.shared.applicationState != .background
        isSettling = false
        player?.stopPictureInPictureRendering(showing: showing)
        emptyLayer()
        // Closing the PiP window with its X stops the video, like Apple's player.
        if !restored { player?.pause() }
        onStop?(restored, showing)
    }

    /// The window has closed into the app: the video simply goes on in its layer, now as big as the screen, and
    /// fades into mpv's own picture when that's there.
    private func settle(_ player: MPVPlayer) {
        isSettling = true
        onStop?(true, true)
        player.leavePictureInPicture { [weak self] in
            guard let self, self.isSettling else { return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.isSettling else { return }
                self.isSettling = false
                self.emptyLayer()
            }
            self.displayLayer.opacity = 0
            CATransaction.commit()
        }
    }

    /// A new window opens while the last one's frames still fill the screen: they're for it now.
    private func keepFrames() {
        guard isSettling else { return }
        isSettling = false
        setLayer(front: true)
        player?.stayInPictureInPicture()
    }

    /// The app was left without a window: stop drawing.
    func abandonSettling() {
        guard isSettling else { return }
        isSettling = false
        player?.stopPictureInPictureRendering(showing: false)
        emptyLayer()
    }

    private func emptyLayer() {
        setLayer(front: false)
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        format = nil
        nextPreview = .distantPast   // refill the layer so the next swipe home works too
    }

    /// In front of mpv's layer, which still shows the picture from when the window opened, or back under it.
    private func setLayer(front: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.removeAnimation(forKey: "opacity")
        displayLayer.opacity = 1
        displayLayer.zPosition = front ? 1 : 0
        CATransaction.commit()
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        closing = false
        keepFrames()
        // Started by a swipe home (not the button): switch mpv to frames for the PiP window now.
        if let player, !player.isRenderingForPip || player.isSwitchingBack {
            waitingToStart = false
            syncTimebase()
            player.startPictureInPictureRendering()
        }
        // On the way out of the app. (With the button, the full screen plays on until the window is there.)
        if UIApplication.shared.applicationState != .active { player?.restMetal() }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        setLayer(front: true)
        player?.restMetal()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        closing = true
        if UIApplication.shared.applicationState != .background { wakeFullScreen() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        // Outside the app there's nothing to see it in: it pauses, as without Picture in Picture.
        finish(restored: UIApplication.shared.applicationState != .background)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        restoring = true
        completionHandler(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        let restored = restoring
        restoring = false
        closing = false
        if restored, !stopping, let player, player.isRenderingForPip, !player.isSwitchingBack,
           UIApplication.shared.applicationState != .background {
            settle(player)
        } else {
            finish(restored: restored)
        }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        DispatchQueue.main.async {
            if playing { self.player?.play() } else { self.player?.pause() }
            CMTimebaseSetRate(self.timebase, rate: playing ? 1 : 0)
            controller.invalidatePlaybackState()
        }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        let duration = player?.duration ?? 0
        guard duration > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        player?.paused ?? true
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.player?.skip(skipInterval.seconds)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.syncTimebase()
                completionHandler()
            }
        }
    }
}
