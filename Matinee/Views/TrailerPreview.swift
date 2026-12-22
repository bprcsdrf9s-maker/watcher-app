import SwiftUI
import UIKit
import WebKit
import Observation

/// Muted trailer previews behind a title's artwork, like the big streaming apps: after a few seconds on a
/// title page (or the Home banner) its trailer fades in over the art, silent, once it's really playing.
/// Off when Profile → Autoplay Previews is off, the system's Auto-Play Video Previews setting is off,
/// in Low Power Mode, in Low Data Mode, or offline.
@MainActor
enum TrailerSource {
    static let enabledKey = "watcher.previews"
    private static var cache: [String: String] = [:]
    private static var missing: Set<String> = []

    static var allowed: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
            && UIAccessibility.isVideoAutoplayEnabled
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && !NetworkStatus.shared.isConstrained
            && NetworkStatus.shared.isOnline
    }

    /// The YouTube id of the title's trailer: the addon's (Cinemeta lists them) first, else TMDB's.
    static func id(for meta: MetaItem) async -> String? {
        if let first = meta.trailerIds.first { return first }
        let base = meta.id.split(separator: ":").first.map(String.init) ?? meta.id
        guard base.hasPrefix("tt"), meta.type == "movie" || meta.type == "series" else { return nil }
        if let hit = cache[base] { return hit }
        guard !missing.contains(base) else { return nil }
        // No answer (no connection, say) isn't "no trailer": it's asked for again the next time.
        do {
            guard let found = try await TMDB.trailer(imdb: base, type: meta.type) else {
                missing.insert(base)
                return nil
            }
            cache[base] = found
            return found
        } catch { return nil }
    }
}

/// One preview's state, shared by the page (mute button) and the player view.
@MainActor
@Observable
final class TrailerState {
    var videoId: String?
    /// Playing and faded in.
    var showing = false
    var muted = true
    /// Played to the end (or failed): the artwork comes back and stays.
    var finished = false
    /// Trailers already watched to the end this session don't start again by themselves.
    static var watched: Set<String> = []

    func reset() {
        videoId = nil
        showing = false
        finished = false
        muted = true
    }

    /// Waits `delay` seconds, then looks up the trailer. Call from a .task keyed on the title and whether the
    /// preview may play; cancelling it (title changed, page covered) stops the preview.
    func start(for meta: MetaItem, after delay: Double) async {
        reset()
        guard TrailerSource.allowed else { return }
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard !Task.isCancelled, TrailerSource.allowed else { return }
        let id = await TrailerSource.id(for: meta)
        guard !Task.isCancelled, let id, !Self.watched.contains(id) else { return }
        videoId = id
    }
}

/// The preview itself, laid over the artwork. Shows nothing until the trailer is playing.
struct TrailerLayer: View {
    let state: TrailerState
    var body: some View {
        if let id = state.videoId, !state.finished {
            YouTubePreview(videoId: id, state: state)
                .opacity(state.showing ? 1 : 0)
                .animation(.easeInOut(duration: 0.9), value: state.showing)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Sound on/off for a playing preview.
struct TrailerMuteButton: View {
    let state: TrailerState
    var body: some View {
        if state.showing {
            Button {
                Haptics.tap()
                state.muted.toggle()
            } label: {
                Image(systemName: state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.muted ? "Turn on trailer sound" : "Mute trailer")
            .transition(.opacity)
        }
    }
}

/// YouTube's embedded player in a web view, cropped to fill the space (its own title bar and logo fall
/// outside it), with no controls and no touches.
private struct YouTubePreview: UIViewRepresentable {
    let videoId: String
    let state: TrailerState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = false
        config.userContentController.add(WeakMessageHandler(context.coordinator), name: "trailer")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.isUserInteractionEnabled = false
        web.loadHTMLString(Self.page(videoId), baseURL: URL(string: "https://bprcsdrf9s-maker.github.io/watcher/"))
        context.coordinator.web = web
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.apply(muted: state.muted)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "trailer")
        web.stopLoading()
        web.loadHTMLString("", baseURL: nil)
    }

    private static func page(_ id: String) -> String {
        """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
        <style>
        html,body{margin:0;padding:0;background:transparent;overflow:hidden;width:100%;height:100%}
        #p{position:absolute;top:50%;left:50%;pointer-events:none;
           width:max(100vw,177.78vh);height:max(56.25vw,100vh);transform:translate(-50%,-50%) scale(1.3)}
        </style></head><body><div id="p"></div>
        <script>
        var player, muted = true;
        function send(m){ try { window.webkit.messageHandlers.trailer.postMessage(m) } catch(e) {} }
        function setMuted(m){ muted = m; if (player && player.mute) { m ? player.mute() : player.unMute() } }
        function onYouTubeIframeAPIReady(){
          player = new YT.Player('p', { videoId: '\(id)', host: 'https://www.youtube-nocookie.com',
            playerVars: { autoplay: 1, mute: 1, controls: 0, playsinline: 1, rel: 0, iv_load_policy: 3,
                          disablekb: 1, fs: 0, cc_load_policy: 0, origin: 'https://bprcsdrf9s-maker.github.io' },
            events: {
              onReady: function(e){ e.target.mute(); e.target.playVideo(); },
              onStateChange: function(e){ send(String(e.data)); },
              onError: function(){ send('error'); }
            } });
        }
        var tag = document.createElement('script'); tag.src = 'https://www.youtube.com/iframe_api';
        tag.onerror = function(){ send('error'); };
        document.body.appendChild(tag);
        </script></body></html>
        """
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler {
        let state: TrailerState
        weak var web: WKWebView?
        private var shownMuted = true
        private var revealTask: Task<Void, Never>?

        init(state: TrailerState) { self.state = state }

        func apply(muted: Bool) {
            guard muted != shownMuted else { return }
            shownMuted = muted
            web?.evaluateJavaScript("setMuted(\(muted))", completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String else { return }
            switch text {
            case "1":
                // Playing. YouTube's own title fades after a moment, so the preview fades in a little later.
                guard !state.showing, revealTask == nil else { return }
                revealTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.6))
                    guard let self, !Task.isCancelled, !self.state.finished else { return }
                    self.state.showing = true
                }
            case "0", "error":
                if text == "0", let id = state.videoId { TrailerState.watched.insert(id) }
                revealTask?.cancel()
                state.showing = false
                // Let the fade-out finish before the web view goes.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.state.finished = true
                }
            default:
                break
            }
        }
    }
}

/// The web view keeps its message handlers alive; this keeps it from keeping the coordinator alive too.
@MainActor
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
