#if os(iOS)
import AVFoundation
import Combine
import UIKit

/// The Apple Engine (AVPlayer) seen through the same Watcher controls as the Universal Engine.
/// Keeps the few things the controls show (time, play state, tracks, speed) current.
final class ApplePlayback: ObservableObject, PlayerControlling {
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var paused = true
    @Published private(set) var buffering = true
    @Published private(set) var started = false
    @Published private(set) var speed: Double = 1
    @Published private(set) var audioTracks: [MPVTrack] = []
    @Published private(set) var subtitleTracks: [MPVTrack] = []
    /// AVPlayer waits for the connection and goes on by itself.
    let reconnecting = false
    /// Always nil: a file the Apple Engine can't play goes to the Universal Engine instead.
    @Published var errorMessage: String?

    private weak var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    /// Where a seek is heading, so the scrubber doesn't jump back while it lands.
    private var seekTarget: Double?
    private var audioGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?

    func attach(_ player: AVPlayer) {
        self.player = player
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.statusChanged() }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                      queue: .main) { [weak self] _ in
            self?.tick()
        }
    }

    func detach() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
    }

    /// Once the file has opened: read its audio and subtitle choices.
    func loadTracks(chooseFileAudio: Bool) {
        guard let item = player?.currentItem else { return }
        Task { @MainActor [weak self] in
            let audio = await AppleSound.turnOn(for: item, chooseFileAudio: chooseFileAudio)
            let legible = await AppleSubtitles.turnOn(for: item)
            guard let self, self.player?.currentItem === item else { return }
            self.audioGroup = audio
            self.legibleGroup = legible
            self.refreshTracks()
        }
    }

    // MARK: PlayerControlling

    func play() { player?.play() }   // plays at defaultRate, the chosen speed
    func pause() { player?.pause() }

    func togglePause() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
            paused = false
            player.play()
        } else {
            paused = true
            player.pause()
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        var target = max(0, seconds)
        if duration > 1 { target = min(target, duration - 1) }
        seekTarget = target
        position = target
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.seekTarget == target else { return }
                self.seekTarget = nil
            }
        }
    }

    func skip(_ seconds: Double) { seek(to: (seekTarget ?? position) + seconds) }

    func setSpeed(_ value: Double) {
        guard let player else { return }
        speed = value
        player.defaultRate = Float(value)
        if player.timeControlStatus != .paused { player.rate = Float(value) }
    }

    func selectAudio(_ id: Int) {
        guard let item = player?.currentItem, let group = audioGroup, group.options.indices.contains(id) else { return }
        item.select(group.options[id], in: group)
        refreshTracks()
    }

    func selectSubtitle(_ id: Int?) {
        guard let item = player?.currentItem, let group = legibleGroup else { return }
        if let id {
            guard group.options.indices.contains(id) else { return }
            item.select(group.options[id], in: group)
        } else {
            item.select(nil, in: group)
        }
        refreshTracks()
    }

    // MARK: Updates

    private func statusChanged() {
        guard let player else { return }
        let status = player.timeControlStatus
        if status == .playing, !started { started = true }
        let nowPaused = status == .paused
        if nowPaused != paused { paused = nowPaused }
        let nowBuffering = status == .waitingToPlayAtSpecifiedRate
        if nowBuffering != buffering { buffering = nowBuffering }
    }

    private func tick() {
        guard let player, let item = player.currentItem else { return }
        let now = player.currentTime().seconds
        let shown = seekTarget ?? (now.isFinite ? now : position)
        if abs(shown - position) > 0.05 { position = shown }
        let length = item.duration.seconds
        if length.isFinite, length > 0, abs(length - duration) > 0.5 { duration = length }
    }

    private func refreshTracks() {
        guard let item = player?.currentItem else { return }
        if let group = audioGroup {
            let chosen = item.currentMediaSelection.selectedMediaOption(in: group)
            audioTracks = Self.tracks(group.options.enumerated().map { ($0.offset, $0.element) }, chosen: chosen)
        }
        if let group = legibleGroup {
            let chosen = item.currentMediaSelection.selectedMediaOption(in: group)
            // Forced-only tracks come on by themselves when needed; they aren't a choice.
            let options = group.options.enumerated()
                .filter { !$0.element.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                .map { ($0.offset, $0.element) }
            subtitleTracks = Self.tracks(options, chosen: chosen)
        }
    }

    /// Names for the menu, numbered where two would read the same ("English", "English 2").
    private static func tracks(_ options: [(Int, AVMediaSelectionOption)], chosen: AVMediaSelectionOption?) -> [MPVTrack] {
        var seen: [String: Int] = [:]
        return options.map { index, option in
            let name = option.displayName.isEmpty ? "Track \(index + 1)" : option.displayName
            let count = seen[name, default: 0] + 1
            seen[name] = count
            return MPVTrack(id: index, title: count > 1 ? "\(name) \(count)" : name, selected: option == chosen)
        }
    }
}

/// A view whose layer is an AVPlayerLayer.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
#endif
