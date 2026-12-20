import SwiftUI
import UIKit

/// "More Like This" at the end of a movie: a button while the credits roll, and a full screen of
/// similar titles when the movie ends or is closed during the credits. On iPhone and iPad that screen
/// comes up inside the player by itself when the credits start, with the credits rolling on in a small
/// window at the top right. Series go on to the next episode
/// instead, so this is for movies only.
enum PostPlay {
    static func eligible(_ request: PlaybackRequest) -> Bool {
        guard let seed = request.seed else { return false }
        return seed.type == "movie" && request.nextVideoId == nil && seed.id.hasPrefix("tt")
    }

    /// The credits: from their real start when the file's chapters or TheIntroDB give it. Otherwise a
    /// cautious guess, the last 2.5% of the movie (at least 45 seconds, at most 3 minutes), so the
    /// button never covers the ending itself; most films' credits run longer than that.
    static func inCredits(position: Double, duration: Double, creditsStart: Double? = nil) -> Bool {
        guard duration > 300, position.isFinite else { return false }
        if let creditsStart { return position >= creditsStart }
        let window = max(45, min(180, duration * 0.025))
        return duration - position <= window
    }
}

/// What comes after a movie. iPhone and iPad: a full-screen showcase of up to five titles (sequels first),
/// turning every few seconds, each with Watch Now and More Info. Apple TV: a row of posters.
/// ✕ (or Back to Browse) goes back where you were.
struct PostPlayView: View {
    let finishedTitle: String
    let backdrop: URL?
    let load: () async -> [MetaItem]
    /// Opens the title's page and starts it.
    var onPlay: (MetaItem) -> Void = { _ in }
    /// Opens the title's page.
    let onPick: (MetaItem) -> Void
    let onClose: () -> Void

    @State private var items: [MetaItem]? = nil

    var body: some View {
        #if os(iOS)
        PostPlayShowcase(finishedTitle: finishedTitle, items: items, onPlay: onPlay, onPick: onPick, onClose: onClose)
            .task {
                if items == nil { items = await load() }
            }
        #else
        ZStack {
            Theme.background.ignoresSafeArea()
            if let art = backdrop ?? items?.first?.background {
                RemoteImage(url: art)
                    .ignoresSafeArea()
                    .opacity(0.35)
                    .overlay(LinearGradient(colors: [Theme.background.opacity(0.2), Theme.background],
                                            startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            }
            content
        }
        .task {
            if items == nil { items = await load() }
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 40) {
            VStack(alignment: .leading, spacing: 8) {
                Text("More Like This").font(.watcher(size: 64, .heavy))
                Text("Because you watched \(finishedTitle)").font(.title3).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 80)
            row
            Button("Back to Browse", action: onClose)
                .padding(.horizontal, 80)
            Spacer(minLength: 0)
        }
        .padding(.top, 80)
        #else
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("More Like This").font(.watcher(size: 34, .heavy))
                    Text("Because you watched \(finishedTitle)").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .bold))
                        .frame(width: 40, height: 40)
                        .background(Theme.pill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 24)
            row
            Button(action: onClose) {
                Text("Back to Browse")
                    .font(.headline)
                    .padding(.horizontal, 22).frame(height: 44)
                    .background(Theme.pill, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 24)
        }
        .padding(.top, 24)
        .frame(maxHeight: .infinity, alignment: .center)
        #endif
    }

    @ViewBuilder private var row: some View {
        if let items {
            if items.isEmpty {
                Text("Nothing similar found right now.")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, rowPadding)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: rowSpacing) {
                        ForEach(items) { item in
                            Button { onPick(item) } label: { poster(item) }
                                #if os(tvOS)
                                .buttonStyle(.card)
                                #else
                                .buttonStyle(.plain)
                                #endif
                        }
                    }
                    .padding(.horizontal, rowPadding)
                    .padding(.vertical, rowVerticalPadding)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: posterWidth * 1.5)
        }
    }

    private func poster(_ item: MetaItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteImage(url: item.poster, placeholderText: item.name)
                .frame(width: posterWidth, height: posterWidth * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
            #if os(iOS)
            Text(item.name).font(.footnote.weight(.semibold)).lineLimit(1).frame(width: posterWidth, alignment: .leading)
            if let year = item.releaseInfo { Text(year).font(.caption).foregroundStyle(.secondary) }
            #endif
        }
    }

    #if os(tvOS)
    private let posterWidth: CGFloat = 240
    private let rowPadding: CGFloat = 80
    private let rowSpacing: CGFloat = 48
    private let rowVerticalPadding: CGFloat = 30
    #else
    private var posterWidth: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 150 : 118 }
    private let rowPadding: CGFloat = 24
    private let rowSpacing: CGFloat = 12
    private let rowVerticalPadding: CGFloat = 0
    #endif
}

#if os(iOS)
/// The end-of-movie showcase: one title at a time over its full-screen artwork, with its logo, rating, year,
/// genre and story, Watch Now and More Info. Swipe for the next; it also moves on by itself every 8 seconds
/// (not with Reduce Motion or VoiceOver on). The dots show where you are.
struct PostPlayShowcase: View {
    let finishedTitle: String
    let items: [MetaItem]?
    let onPlay: (MetaItem) -> Void
    let onPick: (MetaItem) -> Void
    let onClose: () -> Void

    @State private var page = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var shown: [MetaItem] { Array((items ?? []).prefix(5)) }
    private var turnsByItself: Bool { !reduceMotion && !UIAccessibility.isVoiceOverRunning && shown.count > 1 }

    var body: some View {
        // ✕ at the top left: the top right is the credits window's, away from the title and its logo.
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if items == nil {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                VStack(spacing: 18) {
                    Text("Nothing similar found right now.").foregroundStyle(.secondary)
                    Button("Back to Browse", action: onClose)
                        .font(.headline)
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TabView(selection: $page) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                        slide(item).tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                .overlay(alignment: .bottom) { dots.padding(.bottom, 18) }
                .task(id: page) {
                    // Each swipe restarts the wait, so a title you just moved to stays a while.
                    guard turnsByItself else { return }
                    try? await Task.sleep(for: .seconds(8))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.6)) { page = (page + 1) % shown.count }
                }
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .padding(.top, 12)
            .padding(.leading, 20)
        }
        .preferredColorScheme(.dark)
        .accessibilityAction(named: "Close") { onClose() }
    }

    private func slide(_ item: MetaItem) -> some View {
        let wide = sizeClass == .regular
        return ZStack(alignment: .bottomLeading) {
            Color.clear
                .overlay { RemoteImage(url: item.background ?? item.poster, fallback: item.poster) }
                .clipped()
                .accessibilityHidden(true)
            // Dark toward the bottom and left, so the text stays readable over any artwork.
            LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: .black.opacity(0.75), location: 0.7),
                                   .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .leading, endPoint: .center)
            VStack(alignment: .leading, spacing: 12) {
                WatcherTitle(meta: item, size: wide ? 44 : 32, logoHeight: wide ? 110 : 80)
                    .frame(maxWidth: wide ? 440 : 300, alignment: .leading)
                metaLine(item)
                if let story = item.description, !story.isEmpty {
                    Text(story)
                        .font(wide ? .body : .subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(3)
                        .frame(maxWidth: 560, alignment: .leading)
                }
                HStack(spacing: 12) {
                    Button { onPlay(item) } label: {
                        Label("Watch Now", systemImage: "play.fill")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .frame(height: 46)
                            .foregroundStyle(.black)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    Button { onPick(item) } label: {
                        Label("More Info", systemImage: "info.circle")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .frame(height: 46)
                            .foregroundStyle(.white)
                            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .padding(.horizontal, wide ? 48 : 24)
            .padding(.bottom, 56)
        }
        .task { await ContentRatings.shared.load(item) }
    }

    /// "PG-13  2024  Action", or "TV-MA  Series  Drama".
    private func metaLine(_ item: MetaItem) -> some View {
        HStack(spacing: 10) {
            if let rating = ContentRatings.shared.rating(for: item) { Text(rating) }
            if item.type == "series" { Text("Series") }
            if let year = item.year { Text(year) }
            if let genre = item.genres.first { Text(genre) }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.white.opacity(0.85))
    }

    private var dots: some View {
        HStack(spacing: 9) {
            ForEach(shown.indices, id: \.self) { i in
                Circle()
                    .fill(i == page ? Color.white : Color.white.opacity(0.35))
                    .frame(width: 8, height: 8)
                    .onTapGesture { withAnimation { page = i } }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Title \(page + 1) of \(shown.count)")
        .accessibilityHint("Swipe left or right to see the others.")
    }
}
#endif

#if os(iOS)
/// The showcase inside the player, the way it comes up while the credits roll: it fills the screen, and
/// the movie goes on in a small window at the top right. Tap the window to go back to the movie; it goes
/// away by itself when the movie ends. The player keeps playing underneath the whole time, so nothing
/// reloads; the video view is only scaled down (a transform), which neither player has to redraw for.
@MainActor
final class InPlayerShowcase {
    private weak var player: UIViewController?
    private let video: UIView
    private let session: PlaybackSession
    /// What the player shows over the video (its controls, the More Like This button): hidden meanwhile.
    private let covering: () -> [UIView]
    private var host: UIHostingController<PostPlayView>?
    private var hidden: [UIView] = []
    private var videoIndex: Int?
    private var hasWindow = false
    /// Over the small window: takes the tap (and VoiceOver), and draws its rounded border.
    private lazy var windowButton: UIButton = {
        let b = UIButton(type: .custom)
        b.backgroundColor = .clear
        b.layer.cornerRadius = Self.corner
        b.layer.borderWidth = 1
        b.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        b.accessibilityLabel = "Credits"
        b.accessibilityHint = "Goes back to the movie."
        b.addAction(UIAction { [weak self] _ in self?.backToMovie() }, for: .touchUpInside)
        return b
    }()

    private static let corner: CGFloat = 12

    var isShown: Bool { host != nil }

    init(player: UIViewController, video: UIView, session: PlaybackSession, covering: @escaping () -> [UIView]) {
        self.player = player
        self.video = video
        self.session = session
        self.covering = covering
    }

    /// Shows it over the player; false when it can't (no screen to show it on).
    func show(creditsWindow: Bool) -> Bool {
        guard let player, player.viewIfLoaded?.window != nil, host == nil else { return false }
        let root = player.view!
        let session = self.session
        let view = PostPlayView(
            finishedTitle: session.request.title,
            backdrop: nil,
            load: { await session.similarTitles() },
            onPlay: { item in session.closeShowcase(choosing: .play(item)) },
            onPick: { item in session.closeShowcase(choosing: .info(item)) },
            onClose: { session.closeShowcase(choosing: nil) }
        )
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .black
        host.view.frame = root.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.alpha = 0
        player.addChild(host)
        root.addSubview(host.view)
        host.didMove(toParent: player)
        self.host = host

        hidden = covering().filter { !$0.isHidden }
        hidden.forEach { $0.isHidden = true }

        if creditsWindow {
            hasWindow = true
            videoIndex = root.subviews.firstIndex(of: video)
            // Above the showcase, then down into its corner.
            root.bringSubviewToFront(video)
            root.addSubview(windowButton)
            windowButton.frame = windowFrame(in: root)
            windowButton.alpha = 0
            video.layer.cornerRadius = Self.corner / miniScale(in: root)
            video.clipsToBounds = true
        }
        UIView.animate(withDuration: 0.45, delay: 0, options: [.curveEaseInOut]) {
            host.view.alpha = 1
            if creditsWindow {
                self.layout()
                self.windowButton.alpha = 1
            }
        }
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
        return true
    }

    /// Keeps the window in its corner after a rotation or a size change; the player calls it on layout.
    func layout() {
        guard hasWindow, let root = player?.viewIfLoaded else { return }
        let scale = miniScale(in: root)
        let window = windowFrame(in: root)
        // Full screen underneath the transform, which scales around the view's center: that center moves
        // to the small window's.
        if video.bounds.size != root.bounds.size {
            video.transform = .identity
            video.frame = root.bounds
        }
        video.transform = CGAffineTransform(translationX: window.midX - root.bounds.midX, y: window.midY - root.bounds.midY)
            .scaledBy(x: scale, y: scale)
        video.layer.cornerRadius = Self.corner / scale
        windowButton.frame = window
    }

    /// Where the small window sits: the top right, inside the safe area (clear of the title on the left).
    private func windowFrame(in root: UIView) -> CGRect {
        let scale = miniScale(in: root)
        let insets = root.safeAreaInsets
        let width = (root.bounds.width * scale).rounded()
        return CGRect(x: root.bounds.width - insets.right - 20 - width, y: max(insets.top, 12) + 8,
                      width: width, height: (root.bounds.height * scale).rounded())
    }

    /// About a third of the screen across on iPhone, a quarter on iPad.
    private func miniScale(in root: UIView) -> CGFloat {
        let fraction: CGFloat = root.traitCollection.horizontalSizeClass == .regular && root.bounds.width > 900 ? 0.26 : 0.34
        let width = min(root.bounds.width * fraction, 460)
        return max(0.1, width / max(root.bounds.width, 1))
    }

    /// The movie ended under the showcase: the window goes, the showcase stays.
    func creditsEnded() {
        guard hasWindow else { return }
        hasWindow = false
        windowButton.removeFromSuperview()
        UIView.animate(withDuration: 0.3) { self.video.alpha = 0 }
    }

    /// The window was tapped: the movie grows back to full screen with its controls, and the showcase goes.
    private func backToMovie() {
        guard hasWindow, let host else { return }
        session.backToMovie()
        hasWindow = false
        windowButton.removeFromSuperview()
        UIView.animate(withDuration: 0.4, delay: 0, options: [.curveEaseInOut]) {
            self.video.transform = .identity
            self.video.layer.cornerRadius = 0
            host.view.alpha = 0
        } completion: { _ in
            self.restoreVideo()
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            self.host = nil
            self.hidden.forEach { $0.isHidden = false }
            self.hidden = []
        }
    }

    private func restoreVideo() {
        guard let root = player?.viewIfLoaded else { return }
        video.transform = .identity
        video.layer.cornerRadius = 0
        video.alpha = 1
        if let videoIndex, videoIndex < root.subviews.count {
            root.insertSubview(video, at: videoIndex)
        } else {
            root.sendSubviewToBack(video)
        }
        videoIndex = nil
    }
}
#endif

#if os(iOS)
/// The "More Like This" button that shows in the player while the credits roll. The ✕ beside it, or a
/// swipe right or down on it, puts it away to keep watching the credits.
final class PostPlayButton: UIButton {
    var onTap: (() -> Void)?
    var onDismiss: (() -> Void)?
    private let closeButton: UIButton = {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        let b = UIButton(configuration: config)
        b.accessibilityLabel = "Hide More Like This"
        b.isHidden = true
        b.alpha = 0
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    static func make() -> PostPlayButton {
        var config = UIButton.Configuration.filled()
        config.title = "More Like This"
        config.image = UIImage(systemName: "square.grid.2x2.fill")
        config.imagePadding = 8
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .white
        config.baseForegroundColor = .black
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 20)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = .systemFont(ofSize: 16, weight: .semibold)
            return a
        }
        let b = PostPlayButton(configuration: config)
        b.isHidden = true
        b.alpha = 0
        b.translatesAutoresizingMaskIntoConstraints = false
        b.addAction(UIAction { [weak b] _ in b?.onTap?() }, for: .touchUpInside)
        b.closeButton.addAction(UIAction { [weak b] _ in b?.dismissByUser() }, for: .touchUpInside)
        for direction: UISwipeGestureRecognizer.Direction in [.right, .down] {
            let swipe = UISwipeGestureRecognizer(target: b, action: #selector(PostPlayButton.swiped))
            swipe.direction = direction
            b.addGestureRecognizer(swipe)
        }
        b.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Hide") { [weak b] _ in
            b?.dismissByUser()
            return true
        }]
        return b
    }

    @objc private func swiped() { dismissByUser() }

    private func dismissByUser() {
        onDismiss?()
        setShown(false)
    }

    /// Bottom-right, above the player's own controls.
    func pin(in view: UIView) {
        view.addSubview(self)
        view.addSubview(closeButton)
        NSLayoutConstraint.activate([
            trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -96),
            closeButton.trailingAnchor.constraint(equalTo: leadingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func setShown(_ shown: Bool) {
        guard shown == isHidden else { return }
        if shown { isHidden = false; closeButton.isHidden = false }
        UIView.animate(withDuration: 0.25, animations: {
            self.alpha = shown ? 1 : 0
            self.closeButton.alpha = shown ? 1 : 0
        }) { _ in
            // A quick show right after a hide can land here late: only hide if still meant to be hidden.
            if !shown && self.alpha == 0 { self.isHidden = true; self.closeButton.isHidden = true }
        }
    }
}
#endif
