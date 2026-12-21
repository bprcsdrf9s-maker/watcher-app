import SwiftUI
import UIKit

// Views used by both the iPhone/iPad app and the Apple TV app.

struct RemoteImage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    let url: URL?
    var contentMode: ContentMode = .fill
    var placeholderText: String? = nil
    /// Tried when `url` fails to load.
    var fallback: URL? = nil

    /// The decoded image and the address it came from (a reused view never shows the last title's art).
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?
    @State private var failedURL: URL?
    /// The decode size, from the size the image is shown at. Only ever grows.
    @State private var pixels = 0

    var body: some View {
        let shown = loadedURL == url ? loaded : nil
        Group {
            if let image = shown ?? url.flatMap({ ImagePipeline.shared.cached($0) }) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else if url != nil, failedURL == url, let fallback {
                RemoteImage(url: fallback, contentMode: contentMode, placeholderText: placeholderText)
            } else if url != nil, failedURL != url {
                // Still loading: a soft shimmer, not a grey box with the title in it.
                Shimmer()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.16), Color(white: 0.1)], startPoint: .top, endPoint: .bottom)
                    if let placeholderText {
                        Text(placeholderText)
                            .font(.caption.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { max($0.size.width, $0.size.height) }) { side in
            let wanted = ImagePipeline.bucket(side * displayScale)
            if side > 0, wanted > pixels { pixels = wanted }
        }
        .task(id: LoadKey(url: url, pixels: pixels)) { await load() }
    }

    private struct LoadKey: Equatable { let url: URL?; let pixels: Int }

    #if os(tvOS)
    private static let defaultPixels = 1280
    #else
    private static let defaultPixels = 900
    #endif

    private func load() async {
        guard let url else { return }
        if loadedURL != url { loaded = nil; loadedURL = nil }
        var pixels = self.pixels
        if pixels == 0 {
            // The shown size normally arrives first (and restarts this); if it doesn't, a sensible size.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            pixels = Self.defaultPixels
        }
        // A sharp enough copy already in memory: no work at all.
        if let exact = ImagePipeline.shared.cached(url, maxPixel: pixels) {
            loaded = exact
            loadedURL = url
            if failedURL == url { failedURL = nil }
            return
        }
        let wasShowing = ImagePipeline.shared.cached(url) != nil
        let image = await ImagePipeline.shared.image(url, maxPixel: pixels)
        guard !Task.isCancelled, url == self.url else { return }
        if let image {
            // Fades in only when there was nothing there before.
            withAnimation(wasShowing || reduceMotion ? nil : .easeOut(duration: 0.25)) {
                loaded = image
                loadedURL = url
                failedURL = nil
            }
        } else if loaded == nil {
            failedURL = url
        }
    }
}

/// A small image (a logo, a headshot, a team badge) through ImagePipeline: shown at once when it's already
/// in memory, `placeholder` until it arrives. `content` styles the loaded image.
struct CachedImage<Content: View, Placeholder: View>: View {
    let url: URL
    let maxPixel: Int
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    /// The image and the address it came from, so a reused view never shows the last one's image.
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        let ready = loadedURL == url ? loaded : nil
        Group {
            if let image = ready ?? ImagePipeline.shared.cached(url, maxPixel: maxPixel) {
                content(Image(uiImage: image))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            if let hit = ImagePipeline.shared.cached(url, maxPixel: maxPixel) {
                loaded = hit
                loadedURL = url
                return
            }
            let image = await ImagePipeline.shared.image(url, maxPixel: maxPixel)
            guard !Task.isCancelled, let image else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                loaded = image
                loadedURL = url
            }
        }
    }
}

// MARK: - Loading

/// A dark block with a soft light sweeping across it, for anything still loading. Placeholders that appear
/// together sweep together. With Reduce Motion it's a still block.
struct Shimmer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 0 to 1 across the card. One repeating animation moves it, so the view is built once rather than
    /// redrawn every frame (a loading screen can show dozens of these).
    @State private var phase: CGFloat = 0
    private static let period = 1.6

    var body: some View {
        if reduceMotion {
            Theme.card
        } else {
            Theme.card
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        let w = max(geo.size.width, 1)
                        let band = max(80, w * 0.65)
                        LinearGradient(colors: [.white.opacity(0), .white.opacity(0.075), .white.opacity(0)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: band, height: geo.size.height)
                            .offset(x: -band + phase * (w + band))
                    }
                }
                .clipped()
                .onAppear {
                    withAnimation(.linear(duration: Self.period).repeatForever(autoreverses: false)) { phase = 1 }
                }
                // Starts again from the left if the same placeholder comes back on screen.
                .onDisappear { phase = 0 }
        }
    }
}

/// A grid of shimmering posters while a page's first titles load.
struct ShimmerGrid: View {
    var columns: [GridItem]
    var count = 12
    var aspect: CGFloat = 2.0 / 3.0

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(0..<count, id: \.self) { _ in
                Shimmer()
                    .aspectRatio(aspect, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading titles")
    }
}

// MARK: - Badges

/// "4K  Dolby Vision  Dolby Atmos": small outlined tags, as in Apple's TV app.
struct QualityBadges: View {
    let badges: [String]
    #if os(tvOS)
    private let font = Font.caption.weight(.bold)
    #else
    private let font = Font.caption2.weight(.bold)
    #endif

    var body: some View {
        HStack(spacing: 6) {
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(font)
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.white.opacity(0.55), lineWidth: 1))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(badges.joined(separator: ", "))
        .transition(.opacity)
    }
}

/// "PG-13", "TV-MA": the age rating in a small box, as the streaming apps show it.
struct RatingBadge: View {
    let rating: String
    #if os(tvOS)
    private let font = Font.caption.weight(.semibold)
    #else
    private let font = Font.caption2.weight(.semibold)
    #endif

    var body: some View {
        Text(rating)
            .font(font)
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.white.opacity(0.4), lineWidth: 1))
            .fixedSize()
            .accessibilityLabel("Rated \(rating)")
    }
}

/// "NEW EPISODE" across the bottom of a show's poster.
struct NewEpisodeRibbon: View {
    let text: String
    #if os(tvOS)
    private let font = Font.system(size: 19, weight: .heavy)
    #else
    private let font = Font.system(size: 9.5, weight: .heavy)
    #endif

    var body: some View {
        Text(text.uppercased())
            .font(font)
            .tracking(0.5)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
            .accessibilityLabel(text)
    }
}

struct WatchedBadge: View {
    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(Theme.onAccent)
            .frame(width: 20, height: 20)
            .background(Theme.accent, in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1.2))
            .accessibilityLabel("Watched")
    }
}

struct ProgressLine: View {
    let value: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(Theme.accent).frame(width: max(4, geo.size.width * value))
            }
        }
        .frame(height: 4)
    }
}

// MARK: - Misc

/// A designed screen for "nothing here": the symbol in a soft gold ring, a short title, what to do next,
/// and, when there's something to do, a button for it.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    #if os(tvOS)
    private let ring: CGFloat = 150, glyph: CGFloat = 54, textWidth: CGFloat = 760
    #else
    private let ring: CGFloat = 88, glyph: CGFloat = 32, textWidth: CGFloat = 330
    #endif

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Theme.accent.opacity(0.22), Theme.accent.opacity(0.02)],
                                         center: .center, startRadius: 0, endRadius: ring * 0.6))
                Circle().strokeBorder(Theme.accent.opacity(0.35), lineWidth: 1)
                Image(systemName: symbol)
                    .font(.system(size: glyph, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [Color(red: 1.0, green: 0.86, blue: 0.56), Theme.accent],
                                                    startPoint: .top, endPoint: .bottom))
            }
            .frame(width: ring, height: ring)
            .padding(.bottom, 6)
            .accessibilityHidden(true)

            Text(title)
                .font(.watcher(.title3))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: textWidth)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.headline)
                    #if os(iOS)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(.white)
                    .foregroundStyle(.black)
                    .controlSize(.large)
                    #endif
                    .padding(.top, 8)
            }
        }
        .padding(.vertical, 36)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
    }
}

/// "You're offline" across the top while there's no connection; "Back online" for a moment after.
struct OfflineBanner: View {
    @Environment(AppModel.self) private var model
    @State private var connectivity = Connectivity.shared
    @State private var showBack = false

    var body: some View {
        Group {
            if connectivity.offline {
                label("You're offline", symbol: "wifi.slash", tint: .orange)
            } else if showBack {
                label("Back online", symbol: "wifi", tint: .green)
            }
        }
        .onChange(of: connectivity.offline) { _, offline in
            guard !offline else { showBack = false; return }
            model.retryPendingCloses()
            withAnimation { showBack = true }
            Task {
                try? await Task.sleep(for: .seconds(2.5))
                withAnimation { showBack = false }
            }
        }
    }

    private func label(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.5), lineWidth: 1))
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityAddTraits(.updatesFrequently)
    }
}

struct Chip: View {
    let text: String
    var highlighted = false

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(highlighted ? Theme.onAccent : Color.primary)
            .background(highlighted ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.white.opacity(0.12)),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// The credit TMDB asks every app using its API to show: their logo and this notice.
struct TMDBAttribution: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let logo = UIImage(named: "TMDBLogo") {
                Image(uiImage: logo)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 16)
                    .accessibilityLabel("TMDB")
            }
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// A short message over the app (e.g. a My List change that couldn't be saved). Hides after 4 seconds.
struct NoticeBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let notice = model.notice {
            Text(notice)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 8)
                .padding(.horizontal, 20)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: notice) {
                    try? await Task.sleep(for: .seconds(4))
                    if model.notice == notice { withAnimation { model.notice = nil } }
                }
        }
    }
}

/// The few playback choices most people want, on the Profile screen.
struct BasicWatchOptions: View {
    @AppStorage(Pref.quality) private var quality = 0
    @AppStorage(Pref.autoplayNext) private var autoplay = true
    @AppStorage(Pref.autoSubtitles) private var autoSubs = false
    @AppStorage(Pref.autoSkipIntros) private var autoSkip = false
    var body: some View {
        Section {
            Picker("Video Quality", selection: $quality) {
                Text("Auto").tag(0)
                Text("4K").tag(2160)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
            }
            Toggle("Autoplay Next Episode", isOn: $autoplay)
            Toggle("Subtitles", isOn: $autoSubs)
            Toggle("Skip Intros and Recaps", isOn: $autoSkip)
        } header: {
            Text("Playback")
        } footer: {
            Text("Auto picks 4K on Wi-Fi and 1080p on cellular data.")
        }
    }
}

/// Everything else about starting playback, under Advanced.
struct AdvancedWatchOptions: View {
    @AppStorage(Pref.playMode) private var mode = "instant"
    @AppStorage(Pref.posterPlays) private var posterPlays = false
    @AppStorage(Pref.recover) private var retry = true
    @AppStorage(Pref.remember) private var remember = false
    @AppStorage(Pref.homeAllRows) private var homeAllRows = false
    var body: some View {
        Section {
            Picker("Pressing Play", selection: $mode) {
                Text("Instant Play").tag("instant")
                Text("Choose Stream Manually").tag("manual")
            }
            Toggle("Tap a Poster to Play", isOn: $posterPlays)
            Toggle("Try Another Stream on Failure", isOn: $retry).disabled(mode == "manual")
            Toggle("Remember Last Profile", isOn: $remember)
        } header: {
            Text("Starting Playback")
        } footer: {
            Text("With Tap a Poster to Play off, a poster opens the title's page and Play starts the stream. Manual selection pauses automatic retries and next episodes.")
        }
        // "Show Details First" was a choice here before; posters now do that unless the toggle is on.
        .onAppear { if mode == "details" { mode = "instant" } }

        Section {
            Toggle("Show Every Row on Home", isOn: $homeAllRows)
        } header: {
            Text("Home")
        } footer: {
            Text("Adds New for You, Hidden Gems, more Because You Watched and a row for every list your add-ons have. With it off, those lists are under Movies and TV Shows.")
        }
    }
}

struct VisibleTabKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var watcherTabVisible: Bool {
        get { self[VisibleTabKey.self] }
        set { self[VisibleTabKey.self] = newValue }
    }
}

// Resolve sources while artwork is on screen. A slow provider shouldn't block a playable option.
struct QuickLaunch: View {
    let target: StreamTarget
    let restart: Bool
    let cancel: () -> Void
    let choose: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.watcherTabVisible) private var visible
    @Environment(\.scenePhase) private var phase
    @State private var completed = false

    /// The video's stream list: the one the title page already fetched (for its quality badges) when it's
    /// recent, so Play starts from it.
    private var streams: StreamsModel { StreamPrefetch.shared.model(for: target, addons: model.addons) }

    var body: some View {
        ZStack {
            Theme.background.opacity(0.94).ignoresSafeArea()
            VStack(spacing: 20) {
                ProgressView().tint(Theme.accent)
                Text(target.meta.name).font(.watcher(.title3)).lineLimit(2)
                if let episode = target.subtitle { Text(episode).font(.headline).lineLimit(2) }
                Text(target.meta.isLive ? "Connecting…" : (target.video == nil
                     ? "Getting your movie ready…" : "Getting your episode ready…"))
                    .foregroundStyle(.secondary)
                Button("Choose Stream") { finish(choose) }.buttonStyle(.bordered)
                Button("Cancel") { finish(cancel) }
            }.padding(28).multilineTextAlignment(.center)
        }
        #if os(tvOS)
        .onExitCommand { finish(cancel) }
        #endif
        .onChange(of: visible) { _, active in if !active { finish(cancel) } }
        .onChange(of: phase) { _, value in if value == .background { finish(cancel) } }
        .onAppear {
            // Not tied to this overlay: providers that answer after playback starts still count as backups.
            let model = model, streams = streams, target = target
            Task { await streams.load(addons: model.addons, type: target.meta.type, videoId: target.videoId, titleId: target.meta.id) }
        }
        .task {
            let streams = streams
            let account = model.currentAccount
            let top = BestStream.targetHeight
            for step in 0..<120 {
                guard !Task.isCancelled, !completed else { return }
                if streams.started && streams.allLoaded { break }
                // After a short ranking window, start right away only with a strong result: the
                // target resolution, no camera copy or upscale, a WEB-DL/Blu-ray/remux source, more
                // than stereo, and a picture Apple devices show. Anything weaker waits up to 5 seconds
                // for slower providers.
                // Meanwhile the leading files are opened in the background, to see what they really contain.
                if step >= 5 && step % 5 == 0, !target.meta.isLive {
                    ProbeCache.shared.start(UpNext.contenders(target, streams: streams, count: 4))
                }
                if step >= 15 && step % 5 == 0, let best = streams.best {
                    if BestStream.isStrong(best, target: top, probe: ProbeCache.shared.file(for: best)) || step >= 50 { break }
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled, !completed else { return }
            // Pick by the files themselves: wait (briefly) for the leading ones to be read, skipping any that
            // turn out dead or a debrid "not cached yet" clip.
            await UpNext.checkFiles(target, streams: streams, upTo: 4)
            guard !Task.isCancelled, !completed else { return }
            guard visible, phase == .active, let account, account.key == model.currentAccount?.key,
                  account.profileId == model.activeProfileId else { finish(cancel); return }
            guard var request = UpNext.build(target, streams: streams, model: model, restart: restart) else {
                finish(choose)
                return
            }
            request.launchID = UUID()
            for i in request.alternatives.indices { request.alternatives[i].launchID = request.launchID }
            finish(cancel)
            PlayerPresenter.shared.play(request)
            guard !streams.allLoaded else { return }
            let target = target, model = model, restart = restart, first = request
            Task { @MainActor in
                // Each provider that answers later re-ranks the backups for this playback, one at a time.
                var answered = streams.groups.filter { !$0.loading }.count
                for _ in 0..<200 {
                    try? await Task.sleep(for: .milliseconds(100))
                    let now = streams.groups.filter { !$0.loading }.count
                    if now != answered, !target.meta.isLive {
                        // Late answers' best files are read too, so the backups go by what they contain.
                        ProbeCache.shared.start(UpNext.contenders(target, streams: streams, count: 4))
                    }
                    if now != answered, let ranked = UpNext.build(target, streams: streams, model: model, restart: restart) {
                        answered = now
                        PlayerPresenter.shared.addLateBackups([ranked] + ranked.alternatives, for: first)
                    }
                    if streams.allLoaded { break }
                }
            }
        }
    }

    private func finish(_ action: () -> Void) {
        guard !completed else { return }
        completed = true
        action()
    }
}

struct RankNumber: View {
    let number: Int
    var body: some View {
        #if os(tvOS)
        let size: CGFloat = 160
        #else
        let size: CGFloat = 84
        #endif
        Text(String(number))
            .font(.system(size: size, weight: .black, design: .rounded))
            .tracking(-size * 0.08)
            .foregroundStyle(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.28)],
                                            startPoint: .top, endPoint: .bottom))
            .accessibilityLabel("Rank \(number)")
    }
}


// MARK: - Watcher artwork and playback state

struct WatcherTitle: View {
    let meta: MetaItem
    let size: CGFloat
    let logoHeight: CGFloat
    var centered = false

    var body: some View {
        Group {
            if let logo = meta.logo {
                // Through the image cache: a logo seen before is there at once, without the name flashing first.
                CachedImage(url: logo, maxPixel: 1280) { $0.resizable().scaledToFit() } placeholder: { name }
                    .frame(height: logoHeight, alignment: centered ? .bottom : .bottomLeading)
            } else { name }
        }
        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meta.name)
        .accessibilityAddTraits(.isHeader)
    }

    private var name: some View {
        Text(meta.name).font(.watcher(size: size, .heavy)).tracking(-size * 0.015)
            .multilineTextAlignment(centered ? .center : .leading)
            .foregroundStyle(.white)
            .lineLimit(2).minimumScaleFactor(0.62)
    }
}

struct WatcherBackdrop: View {
    let meta: MetaItem
    /// The Home banner's art drifts slowly; a title page's stays still.
    var drifts = false
    /// The color the art fades into: a title page's artwork color, or Watcher's background.
    var base: Color = Theme.background
    /// A trailer playing over the art (title pages and the Home banner on iPhone and iPad).
    var trailer: AnyView? = nil
    var body: some View {
        base
            .overlay { RemoteImage(url: meta.backdrop ?? meta.poster, fallback: meta.poster).slowDrift(drifts) }
            .overlay { trailer }
            .clipped()
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.58), location: 0),
                    .init(color: .clear, location: 0.27),
                    .init(color: base.opacity(0.20), location: 0.46),
                    .init(color: base.opacity(0.9), location: 0.87),
                    .init(color: base, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}

extension LibraryEntry {
    var watcherTimeLabel: String {
        if timeOffset <= 1 { return "Up next" }
        if duration > timeOffset {
            let left = ceil((duration - timeOffset) / 60_000)
            if left.isFinite && left < 1_000_000 { return "\(max(1, Int(left))) min left" }
        }
        return "Resume"
    }

    var watcherVideoID: String {
        videoId ?? (type == "series" ? "first" : id)
    }
}

/// Only visible series cards need episode stills. Share the existing title cache with Details.
struct WatcherStill: View {
    let entry: LibraryEntry
    @Environment(AppModel.self) private var model
    @Environment(\.watcherTabVisible) private var visible

    var body: some View {
        let item = TitleDetails.shared.enriched(entry.asMeta)
        let still = item.episode(savedAs: entry.videoId).video?.thumbnail
        let wide = item.backdrop ?? item.poster
        RemoteImage(url: still ?? wide, fallback: still == nil ? item.poster : wide)
            .accessibilityHidden(true)
            .task(id: "\(entry.id)|\(entry.watcherVideoID)|\(visible)") {
                guard visible, entry.type == "series", still == nil else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                await TitleDetails.shared.ensure(entry.asMeta, addons: model.addons)
            }
    }
}

struct WatcherEventArt: View {
    let meta: MetaItem
    let width: CGFloat
    /// iPhone and iPad put the name and time under the picture; Apple TV keeps them on it.
    var textBelow = false
    @ScaledMetric(relativeTo: .caption) private var inset: CGFloat = 12

    /// "Live now", the provider's word for a game that's off, or the start time ("4:30 PM" today).
    static func status(_ meta: MetaItem) -> String? {
        guard let event = meta.event else { return nil }
        if event.live { return "Live now" }
        if let off = event.offStatus { return off }
        guard let start = event.kickoff else { return nil }
        return Calendar.current.isDateInToday(start)
            ? start.formatted(date: .omitted, time: .shortened)
            : start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    var body: some View {
        let event = meta.event
        let pad = min(inset, width * 0.065)
        Color.clear.frame(width: width, height: width * 9 / 16)
            .background {
                LinearGradient(colors: [Color.indigo.opacity(0.55), Theme.card],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            .overlay {
                if let image = meta.background ?? meta.poster {
                    RemoteImage(url: image, fallback: meta.poster)
                }
            }
            .clipped()
            .overlay {
                if !textBelow {
                    LinearGradient(colors: [.black.opacity(0.18), .black.opacity(0.22), .black.opacity(0.94)],
                                   startPoint: .top, endPoint: .bottom)
                }
            }
            .overlay(alignment: .topLeading) {
                if event?.live == true, !textBelow {
                    Text("LIVE").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color(red: 0.79, green: 0.06, blue: 0.16), in: Capsule())
                        .padding(pad)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let away = event?.awayLogo, let home = event?.homeLogo {
                    HStack(spacing: 6) {
                        badge(away)
                        badge(home)
                    }.padding(pad)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !textBelow {
                VStack(alignment: .leading, spacing: 3) {
                    Text(meta.name).font(.subheadline.bold()).lineLimit(2).minimumScaleFactor(0.75)
                    if let date = event?.kickoff, event?.live != true {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(.white).padding(pad)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .accessibilityElement(children: .combine)
    }

    private func badge(_ url: URL) -> some View {
        CachedImage(url: url, maxPixel: 200) { image in
            image.resizable().scaledToFit().padding(4)
                .frame(width: width * 0.15, height: width * 0.15)
                .background(.black.opacity(0.5), in: Circle())
        } placeholder: {
            EmptyView()
        }
        .accessibilityHidden(true)
    }
}

struct WatcherPlaceholders: View {
    let width: CGFloat
    var body: some View {
        HStack(spacing: width * 0.08) {
            ForEach(0..<6, id: \.self) { _ in
                Shimmer()
                    .frame(width: width, height: width * 1.48)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading titles")
    }
}

// MARK: - Brand mark and launch

/// Watcher's play mark: a gold triangle with softly rounded corners, the same shape as the app icon.
struct PlayMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let h = rect.height
        let w = min(rect.width, h * 0.866)
        let x0 = rect.midX - w / 2
        let a = CGPoint(x: x0, y: rect.minY)
        let b = CGPoint(x: x0, y: rect.maxY)
        let c = CGPoint(x: x0 + w, y: rect.midY)
        let r = h * 0.075
        var path = Path()
        path.move(to: CGPoint(x: x0, y: rect.midY))
        path.addArc(tangent1End: b, tangent2End: c, radius: r)
        path.addArc(tangent1End: c, tangent2End: a, radius: r)
        path.addArc(tangent1End: a, tangent2End: b, radius: r)
        path.closeSubpath()
        return path
    }
}

struct WatcherMark: View {
    var size: CGFloat = 20
    var glow = true

    var body: some View {
        PlayMarkShape()
            .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.84, blue: 0.5), Theme.accent,
                                          Color(red: 0.84, green: 0.54, blue: 0.12)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size * 0.866, height: size)
            .shadow(color: Theme.accent.opacity(glow ? 0.45 : 0), radius: size * 0.2)
            .accessibilityHidden(true)
    }
}

/// The Watcher mark on launch: the gold mark and the name settle in, then the app fades in underneath.
/// Under a second and once per launch; with Reduce Motion it's a quick fade.
struct LaunchReveal: View {
    var onFinished: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var leaving = false

    #if os(tvOS)
    private let markSize: CGFloat = 110, textSize: CGFloat = 86, gap: CGFloat = 30
    #else
    private let markSize: CGFloat = 50, textSize: CGFloat = 40, gap: CGFloat = 14
    #endif

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            RadialGradient(colors: [Color(red: 0.11, green: 0.16, blue: 0.32), Theme.background],
                           center: .center, startRadius: 0, endRadius: 520)
                .ignoresSafeArea()
            HStack(spacing: gap) {
                WatcherMark(size: markSize)
                    .scaleEffect(shown ? 1 : 0.72)
                    .opacity(shown ? 1 : 0)
                Text("Watcher")
                    .font(.watcher(size: textSize, .semibold))
                    .tracking(-textSize * 0.02)
                    .foregroundStyle(.white)
                    .opacity(shown ? 1 : 0)
                    .offset(x: shown || reduceMotion ? 0 : -14)
            }
            .scaleEffect(leaving && !reduceMotion ? 1.06 : 1)
        }
        .opacity(leaving ? 0 : 1)
        .allowsHitTesting(!leaving)
        .accessibilityHidden(true)
        .task {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.55, dampingFraction: 0.82)) {
                shown = true
            }
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 350 : 800))
            withAnimation(.easeIn(duration: 0.3)) { leaving = true }
            try? await Task.sleep(for: .milliseconds(320))
            onFinished()
        }
    }
}

/// The Next Episode button's label: a play icon inside a ring that fills as the countdown runs, then
/// "Next Episode S1 E2". The ring and text take the button's foreground color.
struct NextEpisodeLabel: View {
    let episode: String
    /// 0 to 1.
    let progress: Double
    var ringSize: CGFloat = 26
    var font: Font = .subheadline

    var body: some View {
        HStack(spacing: ringSize * 0.4) {
            ZStack {
                Circle().stroke(lineWidth: ringSize * 0.1).opacity(0.3)
                Circle()
                    .trim(from: 0, to: max(0, min(1, progress)))
                    .stroke(style: StrokeStyle(lineWidth: ringSize * 0.1, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    // One second per step: the ring moves smoothly between the countdown's ticks.
                    .animation(.linear(duration: 1), value: progress)
                Image(systemName: "play.fill")
                    .font(.system(size: ringSize * 0.38, weight: .bold))
                    .offset(x: ringSize * 0.03)
            }
            .frame(width: ringSize, height: ringSize)
            Group {
                if episode.isEmpty {
                    Text("Next Episode").bold()
                } else {
                    Text("\(Text("Next Episode").bold())  \(episode)")
                }
            }
            .font(font)
            .lineLimit(1)
        }
    }
}

/// A colored tile for a category on the Search tab: its name at the bottom left, its symbol at the top right.
struct CategoryTile: View {
    let title: String
    let symbol: String
    let tint: Color
    let height: CGFloat
    #if os(tvOS)
    private let inset: CGFloat = 24, glyph: CGFloat = 44, font = Font.headline
    #else
    private let inset: CGFloat = 12, glyph: CGFloat = 24, font = Font.headline
    #endif

    var body: some View {
        // Darkened toward the name, so white reads on every color.
        ZStack(alignment: .bottomLeading) {
            Color.black
            LinearGradient(colors: [tint.opacity(0.85), tint.opacity(0.4)], startPoint: .topTrailing, endPoint: .bottomLeading)
            Image(systemName: symbol)
                .font(.system(size: glyph, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(inset)
                .accessibilityHidden(true)
            Text(title)
                .font(font).foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(inset)
        }
        .frame(maxWidth: .infinity).frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

extension BrowseGenre {
    var tint: Color {
        switch self {
        case .action, .war: return .red
        case .adventure, .documentary: return .green
        case .animation, .talk: return .cyan
        case .biography, .drama: return .purple
        case .comedy, .game: return .yellow
        case .crime, .mystery: return .indigo
        case .family, .sport: return .teal
        case .fantasy, .reality: return .pink
        case .history, .western: return .brown
        case .horror, .thriller: return .gray
        case .romance: return Color(red: 0.9, green: 0.25, blue: 0.45)
        case .sciFi: return .blue
        }
    }
}
