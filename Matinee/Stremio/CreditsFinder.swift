import Foundation

/// Finds where a movie's end credits start by looking at frames of the file itself, for when neither its
/// chapters nor TheIntroDB know. End credits are a dark screen with a little light, colorless text; the
/// finder looks for the last long run of such frames before the end and walks back to where it begins.
/// The frames come from elsewhere (a second, silent player), so this file is only the judging.
enum CreditsFinder {
    enum Frame: Equatable {
        /// Light text on a dark screen.
        case credits
        /// (Nearly) all black: a fade, or the end. Neither starts nor breaks a run of credits.
        case dark
        /// Anything else: the movie itself.
        case picture
    }

    /// Judges one frame from its pixels, 4 bytes each (red, green, blue, then one ignored), row after row.
    static func classify(rgbx pixels: [UInt8], width: Int, height: Int) -> Frame {
        let count = width * height
        guard count > 0, pixels.count >= count * 4 else { return .picture }
        var dark = 0, bright = 0, mid = 0, grayBright = 0
        // Every other pixel in both directions: plenty for this, and four times faster.
        var sampled = 0
        for y in stride(from: 0, to: height, by: 2) {
            var i = y * width * 4
            for _ in stride(from: 0, to: width, by: 2) {
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                let luma = (299 * r + 587 * g + 114 * b) / 1000
                if luma < 48 {
                    dark += 1
                } else if luma > 140 {
                    bright += 1
                    if max(r, g, b) - min(r, g, b) < 50 { grayBright += 1 }
                } else {
                    mid += 1
                }
                sampled += 1
                i += 8
            }
        }
        let total = Double(sampled)
        let darkShare = Double(dark) / total, brightShare = Double(bright) / total, midShare = Double(mid) / total
        if brightShare < 0.003 { return darkShare > 0.97 ? .dark : .picture }
        // Text is small, so it's a sliver of the screen; and its edges are the only in-between shades.
        let textLike = darkShare >= 0.75 && brightShare <= 0.2 && midShare <= 0.12
            && Double(grayBright) / Double(bright) >= 0.75
        return textLike ? .credits : .picture
    }

    /// How far apart the frames looked at are, in seconds.
    static let step: Double = 15

    /// Where the credits start, or nil when there's no clear run of them. `frame` gives the judged frame at
    /// a time (nil when it couldn't be read). Looks back from the end, so a scene after the credits (a
    /// "stinger") is allowed for; a run must last at least a minute, so a dark scene with subtitles isn't one.
    static func find(duration: Double, frame: (Double) async -> Frame?) async -> Double? {
        guard duration > 600 else { return nil }
        let last = duration - 10
        // Credits never take more than the last quarter, or 25 minutes.
        let earliest = max(duration * 0.75, duration - 25 * 60)
        var misses = 0
        func look(_ t: Double) async -> Frame? {
            if Task.isCancelled { return nil }
            let f = await frame(t)
            if f == nil { misses += 1 }
            return f
        }

        // 1. From the end back to the first credits frame, past at most 4 minutes of after-credits scene.
        var t = last
        var runEnd: Double?
        while t >= max(earliest, last - 4 * 60) {
            if misses > 6 || Task.isCancelled { return nil }
            if await look(t) == .credits { runEnd = t; break }
            t -= step
        }
        guard let runEnd else { return nil }

        // 2. On back while it's still credits (or black); two pictures in a row end the run.
        var first = runEnd
        var creditFrames = 1
        var pictures = 0
        var lastPicture: Double?
        t = runEnd - step
        while t >= earliest {
            if misses > 6 || Task.isCancelled { return nil }
            switch await look(t) {
            case .credits?:
                first = t
                creditFrames += 1
                pictures = 0
                lastPicture = nil
            case .picture?:
                pictures += 1
                if pictures == 1 { lastPicture = t }
            case .dark?, nil:
                break
            }
            if pictures >= 2 { break }
            t -= step
        }
        guard creditFrames >= 4, runEnd - first >= 45 else { return nil }

        // 3. Closer, between the last picture and the first credits frame: to within about 4 seconds.
        guard var low = lastPicture, low < first else { return first }
        var high = first
        while high - low > 4 {
            if Task.isCancelled { break }
            let mid = (low + high) / 2
            if await look(mid) == .credits { high = mid } else { low = mid }
        }
        return high
    }
}
