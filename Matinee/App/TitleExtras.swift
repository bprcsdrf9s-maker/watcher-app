import SwiftUI
import ImageIO
import Observation

// MARK: - Age ratings

/// US age ratings ("PG-13", "TV-MA") from TMDB, looked up once per title. Found ratings are kept on the
/// device; titles TMDB has no rating for are asked again on the next launch.
@MainActor
@Observable
final class ContentRatings {
    static let shared = ContentRatings()

    private var ratings: [String: String]
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    private static let storeKey = "watcher.ratings"
    private static let limit = 3000

    private init() {
        ratings = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    }

    /// The IMDb id a rating is kept under; nil for titles TMDB can't look up (channels, games, other ids).
    private static func key(_ meta: MetaItem) -> String? {
        guard meta.type == "movie" || meta.type == "series" else { return nil }
        let base = meta.id.split(separator: ":").first.map(String.init) ?? meta.id
        return base.hasPrefix("tt") ? base : nil
    }

    func rating(for meta: MetaItem) -> String? {
        Self.key(meta).flatMap { ratings[$0] }
    }

    func load(_ meta: MetaItem) async {
        guard let k = Self.key(meta), ratings[k] == nil, !missing.contains(k), !inFlight.contains(k) else { return }
        inFlight.insert(k)
        defer { inFlight.remove(k) }
        let found: String?
        // No answer (no connection, say) isn't "no rating": it's asked for again the next time the title is shown.
        do { found = try await TMDB.certification(imdb: k, type: meta.type) } catch { return }
        guard let found, !found.isEmpty, found.count <= 8 else { missing.insert(k); return }
        ratings[k] = found
        if ratings.count > Self.limit { ratings = [k: found] }
        UserDefaults.standard.set(ratings, forKey: Self.storeKey)
    }
}

// MARK: - Artwork color

/// A deep version of a title's main artwork color, for its page background (like the Apple TV app).
/// Worked out once per image from a small copy of it; the image itself is already in the download cache.
@MainActor
@Observable
final class ArtworkTint {
    static let shared = ArtworkTint()

    private var colors: [URL: Color] = [:]
    @ObservationIgnored private var inFlight: Set<URL> = []
    @ObservationIgnored private var order: [URL] = []

    func tint(for url: URL?) -> Color? { url.flatMap { colors[$0] } }

    func load(_ url: URL?) async {
        guard let url, colors[url] == nil, !inFlight.contains(url) else { return }
        inFlight.insert(url)
        defer { inFlight.remove(url) }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
        let rgb = await Task.detached(priority: .utility) { Self.averageColor(data) }.value
        guard let rgb else { return }
        colors[url] = Self.pageColor(rgb)
        order.append(url)
        if order.count > 120 {
            let old = order.removeFirst()
            colors[old] = nil
        }
    }

    /// The artwork's color, weighted toward its most colorful parts so a dark scene's hue still comes through.
    nonisolated static func averageColor(_ data: Data) -> (r: Double, g: Double, b: Double)? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let w = 24, h = 24
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let pr = Double(pixels[i]) / 255, pg = Double(pixels[i + 1]) / 255, pb = Double(pixels[i + 2]) / 255
            let hi = max(pr, pg, pb), lo = min(pr, pg, pb)
            // Near-black shadows and blown-out highlights say little about the artwork's color.
            guard hi > 0.06, lo < 0.96 else { continue }
            let saturation = hi > 0 ? (hi - lo) / hi : 0
            let weight = 0.12 + saturation * saturation * 2.5
            r += pr * weight; g += pg * weight; b += pb * weight
            total += weight
        }
        guard total > 0 else { return nil }
        return (r / total, g / total, b / total)
    }

    /// Dark and calm enough for white text: the artwork's hue at a fixed low brightness.
    nonisolated static func pageColor(_ rgb: (r: Double, g: Double, b: Double)) -> Color {
        let hi = max(rgb.r, rgb.g, rgb.b), lo = min(rgb.r, rgb.g, rgb.b)
        let delta = hi - lo
        var hue = 0.0
        if delta > 0 {
            if hi == rgb.r { hue = ((rgb.g - rgb.b) / delta).truncatingRemainder(dividingBy: 6) }
            else if hi == rgb.g { hue = (rgb.b - rgb.r) / delta + 2 }
            else { hue = (rgb.r - rgb.g) / delta + 4 }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        let saturation = hi > 0 ? delta / hi : 0
        #if os(tvOS)
        let brightness = 0.15
        #else
        let brightness = 0.17
        #endif
        // Grey artwork stays a cool slate close to Watcher's own background.
        guard saturation > 0.08 else { return Color(hue: 0.62, saturation: 0.35, brightness: brightness * 0.8) }
        return Color(hue: hue, saturation: min(0.62, max(0.3, saturation * 0.85)), brightness: brightness)
    }
}

// MARK: - Connection

/// Whether the device is online, for the offline banner and offline-aware empty screens.
@MainActor
@Observable
final class Connectivity {
    static let shared = Connectivity()
    private(set) var offline = false
    /// On cellular data (a phone's hotspot counts), where Wi-Fi-only downloads wait.
    private(set) var cellular = false
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        offline = !NetworkStatus.shared.isOnline
        cellular = NetworkStatus.shared.isCellular
        observer = NotificationCenter.default.addObserver(forName: .watcherReachabilityChanged, object: nil,
                                                          queue: .main) { note in
            let online = note.userInfo?["online"] as? Bool ?? true
            let cellular = note.userInfo?["cellular"] as? Bool ?? false
            MainActor.assumeIsolated { Connectivity.shared.set(offline: !online, cellular: cellular) }
        }
    }

    private func set(offline value: Bool, cellular onCellular: Bool) {
        if onCellular != cellular { cellular = onCellular }
        guard value != offline else { return }
        withAnimation(.easeInOut(duration: 0.3)) { offline = value }
    }
}

// MARK: - Playback on screen

/// Whether a player is open, so previews and other motion behind it stop.
@MainActor
@Observable
final class PlaybackActivity {
    static let shared = PlaybackActivity()
    var playing = false
}
