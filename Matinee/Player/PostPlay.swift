import SwiftUI
import UIKit

/// "More Like This" at the end of a movie: a button while the credits roll, and a full screen of
/// similar titles when the movie ends or is closed during the credits. Series go on to the next
/// episode instead, so this is for movies only.
enum PostPlay {
    static func eligible(_ request: PlaybackRequest) -> Bool {
        guard let seed = request.seed else { return false }
        return seed.type == "movie" && request.nextVideoId == nil && seed.id.hasPrefix("tt")
    }

    /// Whether the end credits are rolling. `creditsStart` is the real time when it's known (the file's
    /// chapters or TheIntroDB). Without it, only the last 2½% of the movie counts (1 to 2½ minutes):
    /// late enough to stay off the final scene, since most credits run well past that.
    static func inCredits(position: Double, duration: Double, creditsStart: Double? = nil) -> Bool {
        guard duration > 300, position.isFinite else { return false }
        if let start = creditsStart, start > duration * 0.5, start < duration - 5 { return position >= start }
        let window = max(60, min(150, duration * 0.025))
        return duration - position <= window
    }
}

/// Full-screen list of similar titles. Picking one opens its page; Close goes back where you were.
struct PostPlayView: View {
    let finishedTitle: String
    let backdrop: URL?
    let load: () async -> [MetaItem]
    let onPick: (MetaItem) -> Void
    let onClose: () -> Void

    @State private var items: [MetaItem]? = nil

    var body: some View {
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
/// The "More Like This" button that shows in the player while the credits roll, with an × beside it.
/// The × or a swipe (right or down) puts it away, for watching the credits.
final class PostPlayButton: UIView {
    var onTap: (() -> Void)?
    /// The viewer put the button away.
    var onDismiss: (() -> Void)?

    static func make() -> PostPlayButton {
        let b = PostPlayButton(frame: .zero)
        b.isHidden = true
        b.alpha = 0
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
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
        let main = UIButton(configuration: config)
        main.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .touchUpInside)

        var closeConfig = UIButton.Configuration.filled()
        closeConfig.image = UIImage(systemName: "xmark",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        closeConfig.cornerStyle = .capsule
        closeConfig.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        closeConfig.baseForegroundColor = .white
        closeConfig.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        let close = UIButton(configuration: closeConfig)
        close.accessibilityLabel = "Hide More Like This"
        close.addAction(UIAction { [weak self] _ in self?.putAway(toward: CGPoint(x: 0, y: 40)) }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [main, close])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            close.widthAnchor.constraint(equalTo: close.heightAnchor),
        ])

        for direction in [UISwipeGestureRecognizer.Direction.right, .down] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }
        accessibilityElements = [main, close]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) {
        putAway(toward: swipe.direction == .right ? CGPoint(x: 160, y: 0) : CGPoint(x: 0, y: 80))
    }

    /// Slides out and stays hidden until the player shows it again.
    private func putAway(toward offset: CGPoint) {
        guard !isHidden else { return }
        onDismiss?()
        UIView.animate(withDuration: 0.25, animations: {
            self.alpha = 0
            self.transform = CGAffineTransform(translationX: offset.x, y: offset.y)
        }) { _ in
            self.isHidden = true
            self.transform = .identity
        }
    }

    /// Bottom-right, above the player's own controls.
    func pin(in view: UIView) {
        view.addSubview(self)
        NSLayoutConstraint.activate([
            trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -96),
        ])
    }

    func setShown(_ shown: Bool) {
        guard shown == isHidden else { return }
        if shown {
            transform = .identity
            isHidden = false
        }
        UIView.animate(withDuration: 0.25, animations: { self.alpha = shown ? 1 : 0 }) { _ in
            if !shown { self.isHidden = true }
        }
    }
}
#endif
