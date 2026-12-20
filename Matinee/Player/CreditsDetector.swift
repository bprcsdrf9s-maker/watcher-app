import UIKit

#if os(iOS)
/// Looks at frames near the end of the movie, in a second, silent player (the scrub bar's thumbnailer), to
/// find where the end credits start when neither the file's chapters nor TheIntroDB say. CreditsFinder does
/// the judging; this fetches the frames, one at a time, and hands them over as pixels.
@MainActor
final class CreditsDetector {
    private var thumbnailer: MPVThumbnailer?
    private var task: Task<Void, Never>?
    private var requested: Double?
    private var frame: UIImage?

    /// Starts looking; `found` gets the credits' start, once, if there's a clear one.
    func start(url: URL, headers: [String: String], duration: Double, found: @escaping (Double) -> Void) {
        guard task == nil else { return }
        let thumbnailer = MPVThumbnailer(url: url, headers: headers)
        thumbnailer.onImage = { [weak self] image, time in self?.received(image, at: time) }
        self.thumbnailer = thumbnailer
        task = Task { [weak self] in
            let start = await CreditsFinder.find(duration: duration) { time in
                await self?.judge(time)
            }
            guard let self, !Task.isCancelled else { return }
            self.stop()
            if let start { found(start) }
        }
    }

    /// Frees the second player. Safe to call more than once.
    func stop() {
        task?.cancel()
        task = nil
        thumbnailer?.onImage = nil
        thumbnailer?.close()
        thumbnailer = nil
    }

    private func received(_ image: UIImage, at time: Double) {
        guard let requested, abs(time - requested) < 0.01 else { return }
        frame = image
    }

    /// The frame at this time, judged. Nil when it doesn't come within 10 seconds.
    private func judge(_ time: Double) async -> CreditsFinder.Frame? {
        guard let thumbnailer else { return nil }
        frame = nil
        requested = time
        thumbnailer.request(time)
        let deadline = Date().addingTimeInterval(10)
        while frame == nil, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard frame != nil else { return nil }
        // A moment more, in case the first frame drawn was from before the seek landed.
        try? await Task.sleep(for: .milliseconds(400))
        guard let image = frame else { return nil }
        return Self.classify(image)
    }

    private static func classify(_ image: UIImage) -> CreditsFinder.Frame? {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            // Red, green, blue, then an unused byte: what CreditsFinder reads.
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? CreditsFinder.classify(rgbx: pixels, width: width, height: height) : nil
    }
}
#endif
