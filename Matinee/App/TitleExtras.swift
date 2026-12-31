import SwiftUI
import ImageIO
import Observation
import Vision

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

// MARK: - Official names

/// What TMDB calls each title in English, and originally. Posters carry the English name; catalogs sometimes list the
/// original one ("En nombre de otro" under a poster that says PROXIES), so the English one is shown wherever a title is.
@MainActor
@Observable
final class OfficialNames {
    static let shared = OfficialNames()

    /// The year, the English name and the original one, with tabs between: "2026", "Proxies", "En nombre de otro".
    private var names: [String: String]
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Comparisons already made: a poster is drawn many times.
    @ObservationIgnored private var compared: [String: String?] = [:]
    private static let storeKey = "watcher.officialNames"
    private static let limit = 2500

    private init() {
        names = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    }

    /// The IMDb id names are kept under; nil for titles TMDB can't look up (channels, games, other ids).
    nonisolated static func key(type: String, id: String) -> String? {
        guard type == "movie" || type == "series" else { return nil }
        let base = id.split(separator: ":").first.map(String.init) ?? id
        return base.hasPrefix("tt") ? base : nil
    }

    /// The official name, when the catalog's is another one altogether.
    func name(for meta: MetaItem) -> String? {
        guard let key = Self.key(type: meta.type, id: meta.id), let official = names[key]?.split(separator: "\t", omittingEmptySubsequences: false).dropFirst().first else { return nil }
        let catalog = meta.displayName, pair = "\(official)\t\(catalog)"
        if let known = compared[pair] { return known }
        let better = TitleNames.better(String(official), than: catalog)
        if compared.count > 5000 { compared = [:] }
        compared[pair] = .some(better)
        return better
    }

    /// Every name and year known for a title, to tell its files by.
    func all(for meta: MetaItem) -> (names: [String], years: [Int]) {
        let official = Self.key(type: meta.type, id: meta.id).flatMap { names[$0] }?
            .split(separator: "\t", omittingEmptySubsequences: false).map(String.init) ?? []
        let year = meta.releaseInfo.flatMap { info in
            info.range(of: #"(19|20)\d{2}"#, options: .regularExpression).map { String(info[$0]) }
        }
        return ([meta.displayName] + official.dropFirst(), [year, official.first].compactMap { $0.flatMap(Int.init) })
    }

    func remember(_ facts: TMDB.Facts, for key: String) {
        func line(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: " ") }
        var value = facts.year + "\t" + line(facts.name)
        if let original = facts.original, original != facts.name { value += "\t" + line(original) }
        guard names[key] != value else { return }
        names[key] = value
        if names.count > Self.limit { names = [key: value] }
        UserDefaults.standard.set(names, forKey: Self.storeKey)
    }

    func load(_ meta: MetaItem) async {
        guard let key = Self.key(type: meta.type, id: meta.id), names[key] == nil, !missing.contains(key),
              inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        // No answer (no connection, say) isn't "no name": it's asked for again the next time the title is shown.
        do {
            if let facts = try await TMDB.facts(imdb: key, type: meta.type) { remember(facts, for: key) } else { missing.insert(key) }
        } catch { return }
    }
}

extension MetaItem {
    /// The name to show for this title, everywhere: the one on its poster.
    @MainActor var shownName: String { OfficialNames.shared.name(for: self) ?? displayName }

    /// This title under that name, for what's kept or played from it.
    @MainActor var officiallyNamed: MetaItem {
        guard let name = OfficialNames.shared.name(for: self) else { return self }
        var m = self
        m.name = name
        return m
    }
}

// MARK: - Title art

/// Title art (a film's logo) is shown only when it says the title's own name; otherwise the name is written out.
/// The art is read on the device, once for each logo and name, and the answer is kept.
@MainActor
@Observable
final class TitleArt {
    static let shared = TitleArt()

    enum Choice: Equatable { case art(URL), name, checking }

    private var fits: [String: Bool]
    @ObservationIgnored private var inFlight: Set<String> = []
    private static let storeKey = "watcher.titleArt"
    private static let limit = 3000

    private init() {
        fits = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: Bool] ?? [:]
    }

    /// The logo's address isn't kept: an add-on's can hold private parts.
    private static func key(_ logo: URL, _ name: String) -> String {
        String(MediaRules.badgeKey(type: "titleArt", videoID: logo.absoluteString, height: 0, providers: [name]).prefix(16))
    }

    func choice(for meta: MetaItem) -> Choice {
        guard let logo = meta.logo else { return .name }
        // Channels and games have a badge there, not a name.
        guard meta.type == "movie" || meta.type == "series" else { return .art(logo) }
        switch fits[Self.key(logo, meta.shownName)] {
        case true?: return .art(logo)
        case false?: return .name
        case nil: return .checking
        }
    }

    func check(_ meta: MetaItem) async {
        guard let logo = meta.logo, choice(for: meta) == .checking else { return }
        let name = meta.shownName, key = Self.key(logo, name)
        guard inFlight.insert(key).inserted else { return }
        defer { inFlight.remove(key) }
        // (No connection isn't an answer: the name stays, and it's tried again the next time the title is shown.)
        guard let image = await ImagePipeline.shared.image(logo, maxPixel: 1280)?.cgImage else { return }
        let answer = await Task.detached(priority: .userInitiated) { Self.says(name, in: image) }.value
        withAnimation(.easeOut(duration: 0.2)) { fits[key] = answer ?? true }
        guard answer != nil else { return }
        if fits.count > Self.limit { fits = [key: fits[key] ?? true] }
        UserDefaults.standard.set(fits, forKey: Self.storeKey)
    }

    /// Nil when the device can't read images.
    nonisolated static func says(_ name: String, in logo: CGImage) -> Bool? {
        var reads: [[TitleNames.Reading]] = []
        // As it looks on a dark page, then only its shape, for dark or busy lettering.
        for shape in [false, true] {
            guard let picture = drawn(logo, shape: shape), let read = words(in: picture) else { return nil }
            reads.append(read)
            // Most logos match at first sight.
            if TitleNames.read(read, matches: name) { return true }
        }
        return TitleNames.art(reads: reads, matches: name)
    }

    nonisolated private static func words(in picture: CGImage) -> [TitleNames.Reading]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: picture).perform([request]) } catch { return nil }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }
            .map { .init(text: $0.string, confidence: Double($0.confidence)) }
    }

    nonisolated private static func drawn(_ logo: CGImage, shape: Bool) -> CGImage? {
        let scale = min(1, 800 / Double(max(logo.width, logo.height, 1))), margin = 40
        let width = Int(Double(logo.width) * scale), height = Int(Double(logo.height) * scale)
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width + 2 * margin, height: height + 2 * margin, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: width + 2 * margin, height: height + 2 * margin)
        let place = CGRect(x: margin, y: margin, width: width, height: height)
        if shape {
            ctx.draw(logo, in: place)
            ctx.setBlendMode(.sourceIn)
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(all)
            ctx.setBlendMode(.destinationOver)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(all)
        } else {
            ctx.setFillColor(gray: 0.12, alpha: 1)
            ctx.fill(all)
            ctx.draw(logo, in: place)
        }
        return ctx.makeImage()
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
