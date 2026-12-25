import SwiftUI

/// Test only: a player that does nothing but tick, like the real ones do.
final class FakePlayer: ObservableObject, PlayerControlling {
    @Published var started = true
    @Published var buffering = false
    @Published var paused = false
    @Published var reconnecting = false
    @Published var errorMessage: String?
    @Published var position: Double = 100
    @Published var duration: Double = 7200
    @Published var speed: Double = 1
    @Published var audioTracks = [MPVTrack(id: 1, title: "English", selected: true), MPVTrack(id: 2, title: "Spanish", selected: false),
                                  MPVTrack(id: 3, title: "English (Commentary)", selected: false)]
    @Published var subtitleTracks: [MPVTrack] = {
        var names = ["English", "English 2", "English 3", "Spanish", "Spanish 2", "Portuguese (Brazil)"]
        names += (1...33).map { "Language \($0)" } + ["Zulu"]
        return names.enumerated().map { MPVTrack(id: $0.offset, title: $0.element + " sub", selected: $0.offset == 0) }
    }()
    private var timer: Timer?

    init() {
        // Stands still at first, so the buttons stay while a slow test finds them; PLAY=1 plays from the start.
        if ProcessInfo.processInfo.environment["PLAY"] == nil {
            paused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) { [weak self] in self?.paused = false }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, !self.paused else { return }
            self.position += 0.1
        }
    }
    func togglePause() { paused.toggle() }
    func skip(_ seconds: Double) { position += seconds }
    func seek(to seconds: Double) { position = seconds }
    func selectAudio(_ id: Int) {
        audioTracks = audioTracks.map { MPVTrack(id: $0.id, title: $0.title, selected: $0.id == id) }
    }
    func selectSubtitle(_ id: Int?) {
        subtitleTracks = subtitleTracks.map { MPVTrack(id: $0.id, title: $0.title, selected: $0.id == id) }
    }
    func setSpeed(_ value: Double) { speed = value }
}

struct PanelTestHost: View {
    @StateObject private var player = FakePlayer()
    @StateObject private var skip = SkipState()
    @StateObject private var next = UpNextState()
    @StateObject private var previews = ScrubPreviews(url: URL(string: "https://example.com/a.mkv")!, headers: [:], enabled: false)
    @State private var session = PlaybackSession(request: PlaybackRequest(url: URL(string: "https://example.com/a.mkv")!, title: "Test"), model: nil)

    private var state: String {
        "sub=\(player.subtitleTracks.first(where: \.selected)?.title ?? "none") audio=\(player.audioTracks.first(where: \.selected)?.title ?? "none") speed=\(player.speed)"
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [.indigo, .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            PlayerControlsView(player: player, title: "A Test Movie", subtitle: nil, notice: nil, canHandOff: true,
                               onClose: {}, onOpenIn: { _ in }, onSeek: { _ in }, skipState: skip, onSkipSegment: { _ in },
                               upNext: next, onPlayNext: {}, onDismissUpNext: {}, canPictureInPicture: true,
                               onPictureInPicture: {}, previews: previews, check: session.check)
            VStack { Spacer(); Text(state).font(.system(size: 8)).accessibilityIdentifier("state") }.allowsHitTesting(false)
        }
        .onAppear {
            skip.update(SkipSegment(kind: .intro, start: 0, end: 7000))
            session.check.readFacts = {
                StreamFacts(engine: "Universal Engine", width: 3840, height: 2160, videoCodec: "hevc", transfer: "pq",
                            bitrate: 40_000_000, audioCodec: "truehd", audioChannels: 8, audioLanguage: "English",
                            buffered: 30, size: 40_000_000_000)
            }
        }
    }
}
