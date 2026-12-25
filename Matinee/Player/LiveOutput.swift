#if os(iOS)
import CoreVideo
import Foundation
import QuartzCore

/// The pictures one mpv player shows, for Picture in Picture too: as they are, without a stop (WatcherOutput.m).
final class LiveOutput {
    private let output: OpaquePointer
    private let show: (CVPixelBuffer) -> Void
    private let hand: WatcherPicture = { context, picture in
        guard let context else { return }
        Unmanaged<LiveOutput>.fromOpaque(context).takeUnretainedValue().show(picture)
    }

    /// `show` runs on mpv's drawing thread and must not ask mpv anything.
    init(_ layer: CAMetalLayer, show: @escaping (CVPixelBuffer) -> Void) {
        output = WatcherOutputCreate(Unmanaged.passUnretained(layer).toOpaque())
        self.show = show
    }

    /// Only once mpv is gone.
    deinit { WatcherOutputFree(output) }

    /// Every picture from now on, or none.
    func feed(_ on: Bool) {
        WatcherOutputFeed(output, on ? hand : nil, Unmanaged.passUnretained(self).toOpaque())
    }

    /// The picture that's on now, once. False when there is none.
    func showNow() -> Bool { WatcherOutputShowNow(output, hand, Unmanaged.passUnretained(self).toOpaque()) }

    /// Metal can't draw outside the app; the video goes on without it.
    func rest(_ on: Bool) { WatcherOutputRest(output, on) }

    func drawSubtitles(_ on: Bool) { WatcherOutputSetSubtitles(output, on) }

    /// How many pictures Metal has started to draw.
    var drawn: Int64 { WatcherOutputDrawn(output) }
}
#endif
