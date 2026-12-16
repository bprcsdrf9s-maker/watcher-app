import UIKit
import ImageIO

/// Loads artwork the way the big streaming apps do: through the shared download cache, decoded off the main
/// thread at no more than the size it's shown, and kept in memory, so scrolling back to a row shows its posters
/// at once instead of decoding full-size images again. Two posters asking for the same image share one download.
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()

    /// Decoded images by "size|url".
    private let memory = NSCache<NSString, UIImage>()
    /// The largest decoded copy of each URL, for showing something instantly before the exact size is known.
    private let latest = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var running: [String: Task<UIImage?, Never>] = [:]

    private init() {
        // Mostly the same images in both, so together they stay near the larger limit.
        #if os(tvOS)
        memory.totalCostLimit = 140 * 1024 * 1024
        latest.totalCostLimit = 100 * 1024 * 1024
        #else
        memory.totalCostLimit = 90 * 1024 * 1024
        latest.totalCostLimit = 64 * 1024 * 1024
        #endif
    }

    /// Decode sizes are rounded up to a few steps so nearby sizes share one copy.
    static func bucket(_ pixels: CGFloat) -> Int {
        let steps = [160, 320, 480, 640, 900, 1280, 1920, 2560, 3840]
        return steps.first { CGFloat($0) >= pixels } ?? 3840
    }

    /// The largest copy of this image in memory, at any size: shown at once instead of a placeholder.
    func cached(_ url: URL) -> UIImage? {
        latest.object(forKey: url.absoluteString as NSString)
    }

    /// A copy in memory at least as sharp as `maxPixel` asks for.
    func cached(_ url: URL, maxPixel: Int) -> UIImage? {
        if let exact = memory.object(forKey: Self.key(url, maxPixel)) { return exact }
        guard let any = latest.object(forKey: url.absoluteString as NSString) else { return nil }
        let side = max(any.size.width, any.size.height) * any.scale
        return side >= CGFloat(maxPixel) * 0.9 ? any : nil
    }

    func image(_ url: URL, maxPixel: Int) async -> UIImage? {
        let key = Self.key(url, maxPixel)
        if let hit = memory.object(forKey: key) { return hit }
        let textKey = key as String
        let task: Task<UIImage?, Never> = lock.withLock {
            if let existing = running[textKey] { return existing }
            let task = Task.detached(priority: .userInitiated) { await Self.load(url, maxPixel: maxPixel) }
            running[textKey] = task
            return task
        }
        let image = await task.value
        lock.withLock { running[textKey] = nil }
        if let image {
            let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
            memory.setObject(image, forKey: key, cost: cost)
            let urlKey = url.absoluteString as NSString
            if (latest.object(forKey: urlKey)?.size.width ?? 0) <= image.size.width {
                latest.setObject(image, forKey: urlKey, cost: cost)
            }
        }
        return image
    }

    private static func key(_ url: URL, _ maxPixel: Int) -> NSString { "\(maxPixel)|\(url.absoluteString)" as NSString }

    private static func load(_ url: URL, maxPixel: Int) async -> UIImage? {
        guard let (data, response) = try? await URLSession.shared.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return decode(data, maxPixel: maxPixel)
    }

    /// A copy no bigger than `maxPixel` on its long side, decoded now (not later on the main thread while drawing).
    static func decode(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceShouldCacheImmediately: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }
}
