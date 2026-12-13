import SwiftUI
import UIKit

// Views used by both the iPhone/iPad app and the Apple TV app.

struct RemoteImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    var placeholderText: String? = nil
    /// Tried when `url` fails to load.
    var fallback: URL? = nil

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
            switch phase {
            case let .success(image):
                image.resizable().aspectRatio(contentMode: contentMode)
            case .failure where fallback != nil:
                RemoteImage(url: fallback, contentMode: contentMode, placeholderText: placeholderText)
            default:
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
    }
}

// MARK: - Badges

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

struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        }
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
    @AppStorage(Pref.recover) private var retry = true
    @AppStorage(Pref.remember) private var remember = false
    var body: some View {
        Section {
            Picker("Opening a Movie", selection: $mode) {
                Text("Instant Play").tag("instant")
                Text("Show Details First").tag("details")
                Text("Choose Stream Manually").tag("manual")
            }
            Toggle("Try Another Stream on Failure", isOn: $retry).disabled(mode == "manual")
            Toggle("Remember Last Profile", isOn: $remember)
        } header: {
            Text("Starting Playback")
        } footer: {
            Text("Manual selection pauses automatic retries and next episodes.")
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
    @State private var streams = StreamsModel()
    @State private var completed = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.84).ignoresSafeArea()
            VStack(spacing: 20) {
                ProgressView().tint(Theme.accent)
                Text(target.subtitle ?? target.meta.name).font(.title3.bold()).lineLimit(2)
                Text("Finding the best stream…").foregroundStyle(.secondary)
                Button("Choose Stream") { finish(choose) }.buttonStyle(.borderedProminent)
                    .foregroundStyle(Theme.onAccent)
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
            Task { await streams.load(addons: model.addons, type: target.meta.type, videoId: target.videoId) }
        }
        .task {
            let account = model.currentAccount
            let top = BestStream.targetHeight
            for step in 0..<120 {
                guard !Task.isCancelled, !completed else { return }
                if streams.started && streams.allLoaded { break }
                // After a short ranking window, start right away only with a strong result: the
                // target resolution, no camera copy or upscale, a WEB-DL/Blu-ray/remux source, more
                // than stereo, and a picture Apple devices show. Anything weaker waits up to 5 seconds
                // for slower providers.
                if step >= 15 && step % 5 == 0, let best = streams.best {
                    if BestStream.isStrong(best, target: top) || step >= 50 { break }
                }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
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
            let streams = streams, target = target, model = model, restart = restart, first = request
            Task { @MainActor in
                // Each provider that answers later re-ranks the backups for this playback, one at a time.
                var answered = streams.groups.filter { !$0.loading }.count
                for _ in 0..<200 {
                    try? await Task.sleep(for: .milliseconds(100))
                    let now = streams.groups.filter { !$0.loading }.count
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

