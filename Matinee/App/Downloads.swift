#if os(iOS)
import SwiftUI
import UIKit
import Observation
import UserNotifications

/// A movie or episode saved on the device to watch without internet.
struct DownloadItem: Codable, Identifiable, Hashable {
    enum State: String, Codable { case downloading, done, failed }

    let id: String
    let metaId: String
    let type: String
    let name: String
    let poster: URL?
    let backdrop: URL?
    let videoId: String
    let season: Int?
    let episode: Int?
    let episodeTitle: String?
    /// The file's name in the downloads folder: "<id>.<ext>".
    let fileName: String
    /// The stream's own file name, which helps pick the player and find subtitles.
    let sourceFilename: String?
    let quality: String?
    let profileId: String?
    let created: Date
    var expectedBytes: Int64
    var receivedBytes: Int64
    var state: State
    var error: String?

    var isEpisode: Bool { videoId != metaId && (season != nil || episode != nil) }

    /// "S2 · E5 · The Long Night", or nil for a movie.
    var episodeLine: String? {
        guard isEpisode else { return nil }
        let label = Video(id: videoId, title: "", season: season, episode: episode).episodeLabel
        guard let episodeTitle, !episodeTitle.isEmpty else { return label }
        return "\(label) · \(episodeTitle)"
    }

    var progress: Double {
        guard expectedBytes > 0 else { return 0 }
        return min(1, Double(receivedBytes) / Double(expectedBytes))
    }
}

/// Where downloaded files live: Application Support, kept out of iCloud backups and never cleared by iOS.
enum DownloadFiles {
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Its own folder: nothing that clears Watcher's caches can touch it.
        var dir = base.appendingPathComponent("Watcher Downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    static func url(_ fileName: String) -> URL { folder.appendingPathComponent(fileName) }

    /// Live streams and HLS playlists are many small pieces, not one file: they can't be saved this way.
    static func isDownloadable(_ stream: StreamItem) -> Bool {
        guard let url = stream.playURL, !url.isFileURL else { return false }
        let name = (stream.filename ?? url.path).lowercased()
        return !name.hasSuffix(".m3u8") && !name.hasSuffix(".m3u") && !url.path.lowercased().hasSuffix(".m3u8")
    }

    /// Space left for downloads, in bytes.
    static var freeBytes: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// The size a stream lists for its file: the addon's exact size, or "2.3 GB" in its description.
    static func listedBytes(_ stream: StreamItem) -> Int64? {
        if let bytes = stream.videoSize, bytes > 0 { return bytes }
        let text = [stream.name ?? "", stream.details, stream.filename ?? ""].joined(separator: "\n")
        guard let range = text.range(of: #"(\d+(?:[.,]\d+)?)\s?(GB|GiB|MB|MiB)"#, options: .regularExpression) else { return nil }
        let match = String(text[range])
        let number = Double(match.prefix { $0.isNumber || $0 == "." || $0 == "," }.replacingOccurrences(of: ",", with: ".")) ?? 0
        let gigs = match.uppercased().contains("G")
        return Int64(number * (gigs ? 1_073_741_824 : 1_048_576))
    }

    /// The file to download: the best 1080p-or-smaller file under 8 GB, else the smallest listed file under
    /// 20 GB, else the best match. A 4K remux (often 50 GB or more) is never picked by itself.
    static func choose(_ streams: [StreamItem]) -> StreamItem? {
        let pool = streams.filter { $0.isWorking && isDownloadable($0) }
        let sized = pool.compactMap { s in listedBytes(s).map { (s, $0) } }
        let fits = sized.filter { stream, bytes in
            let height = BestStream.height(([stream.name ?? "", stream.details, stream.filename ?? ""]
                .joined(separator: " ")).lowercased()) ?? 1080
            return bytes <= 8 * 1_073_741_824 && height <= 1080
        }.map(\.0)
        if let best = BestStream.pick(fits) { return best }
        if let smallest = sized.filter({ $0.1 <= 20 * 1_073_741_824 }).min(by: { $0.1 < $1.1 }) { return smallest.0 }
        return sized.isEmpty ? BestStream.pick(pool) : nil
    }

    static func quality(_ stream: StreamItem) -> String? { StreamInfo(stream).resolution }
}

/// Downloads movies and episodes with a background session, so they keep going with the app closed.
@MainActor
@Observable
final class Downloads {
    static let shared = Downloads()

    private(set) var items: [DownloadItem] = []
    /// Called by iOS when background downloads finish while the app wasn't running.
    @ObservationIgnored static var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private var lastProgress: [String: Date] = [:]
    @ObservationIgnored private let delegate: DownloadDelegate
    @ObservationIgnored private let session: URLSession

    static let wifiOnlyKey = "downloads.wifiOnly"
    private static var listFile: URL { DownloadFiles.url("downloads.json") }

    private init() {
        let config = URLSessionConfiguration.background(withIdentifier: "com.daniel.matinee.downloads")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        let receiver = DownloadDelegate()
        delegate = receiver
        session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        UserDefaults.standard.register(defaults: [Self.wifiOnlyKey: true])
        if let data = try? Data(contentsOf: Self.listFile),
           let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = saved
        }
    }

    /// At launch: reconnects to downloads that kept going while the app was closed.
    func reconnect() {
        let session = session
        session.getAllTasks { tasks in
            let running = Set(tasks.compactMap { $0.taskDescription?.split(separator: "|").first.map(String.init) })
            Task { @MainActor in
                // One marked as downloading with nothing behind it was stopped (the app was removed from memory
                // mid-download long ago, or the system dropped it): offer Retry.
                for i in self.items.indices where self.items[i].state == .downloading && !running.contains(self.items[i].id) {
                    self.items[i].state = .failed
                    self.items[i].error = "Stopped before it finished."
                }
                self.save()
            }
        }
    }

    // MARK: Looking up

    func item(forVideo videoId: String) -> DownloadItem? {
        items.first { $0.videoId == videoId }
    }

    func completed(forVideo videoId: String) -> DownloadItem? {
        items.first { $0.videoId == videoId && $0.state == .done }
    }

    var usedBytes: Int64 { items.filter { $0.state == .done }.reduce(0) { $0 + $1.receivedBytes } }

    // MARK: Starting

    /// Finds a good file for `target` (1080p or smaller, under 8 GB when the addons list sizes) and downloads it.
    func download(_ target: StreamTarget, model: AppModel) async {
        if let existing = item(forVideo: target.videoId), existing.state != .failed {
            model.notice = existing.state == .done ? "Already downloaded." : "Already downloading."
            return
        }
        guard !model.addons.isEmpty else { return }
        model.notice = "Finding a file to download…"
        let streams = StreamsModel()
        await streams.load(addons: model.addons, type: target.meta.type, videoId: target.videoId)
        guard !Task.isCancelled else { return }
        guard let stream = DownloadFiles.choose(streams.groups.flatMap(\.streams)) else {
            model.notice = "No file to download for this one right now."
            return
        }
        start(stream, for: target, model: model)
    }

    /// Downloads this stream's file (the stream list's Download).
    func start(_ stream: StreamItem, for target: StreamTarget, model: AppModel) {
        guard let url = stream.playURL, DownloadFiles.isDownloadable(stream) else {
            model.notice = "This stream can't be downloaded. Try another one."
            return
        }
        if let old = item(forVideo: target.videoId) {
            guard old.state == .failed else {
                model.notice = old.state == .done ? "Already downloaded." : "Already downloading."
                return
            }
            remove(old)
        }
        let expected = DownloadFiles.listedBytes(stream) ?? 0
        if expected > 0, let free = DownloadFiles.freeBytes, expected > free - 1_073_741_824 {
            let need = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
            let have = ByteCountFormatter.string(fromByteCount: max(0, free), countStyle: .file)
            model.notice = "Not enough space: this file is \(need) and \(have) is free."
            return
        }
        let id = UUID().uuidString
        let source = stream.filename ?? url.lastPathComponent
        var ext = (source as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 4 { ext = "mkv" }
        let video = target.video
        let item = DownloadItem(
            id: id, metaId: target.meta.id, type: target.meta.type, name: target.meta.name,
            poster: target.meta.poster, backdrop: target.meta.backdrop, videoId: target.videoId,
            season: video?.season, episode: video?.episode, episodeTitle: video?.title,
            fileName: "\(id).\(ext)", sourceFilename: stream.filename, quality: DownloadFiles.quality(stream),
            profileId: model.activeProfileId, created: Date(),
            expectedBytes: expected, receivedBytes: 0, state: .downloading, error: nil)
        items.insert(item, at: 0)
        save()
        begin(item, url: url, headers: stream.requestHeaders)
        Haptics.tap()
        let size = expected > 0 ? " (\(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)))" : ""
        let what = item.episodeLine.map { "\(item.name) \($0)" } ?? item.name
        if Self.waitsForWiFi {
            // Wi-Fi only, and on cellular now: it starts by itself on Wi-Fi.
            model.notice = "\(what)\(size) will download when you're on Wi-Fi."
        } else {
            model.notice = "Downloading \(what)\(size)"
        }
    }

    /// "Download on Wi-Fi Only" is on and the device is on cellular data: new downloads wait for Wi-Fi.
    static var waitsForWiFi: Bool {
        UserDefaults.standard.bool(forKey: wifiOnlyKey) && NetworkStatus.shared.isCellular
    }

    private func begin(_ item: DownloadItem, url: URL, headers: [String: String]) {
        var request = URLRequest(url: url)
        for (name, value) in headers where !name.isEmpty { request.setValue(value, forHTTPHeaderField: name) }
        request.allowsExpensiveNetworkAccess = !UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        let task = session.downloadTask(with: request)
        task.taskDescription = "\(item.id)|\(item.fileName)"
        task.resume()
    }

    /// Tries a stopped download again: from where it stopped when possible, else with a fresh link.
    func retry(_ item: DownloadItem, model: AppModel) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let resumeFile = DownloadFiles.url(item.id + ".resume")
        if let data = try? Data(contentsOf: resumeFile) {
            try? FileManager.default.removeItem(at: resumeFile)
            items[i].state = .downloading
            items[i].error = nil
            save()
            let task = session.downloadTask(withResumeData: data)
            task.taskDescription = "\(item.id)|\(item.fileName)"
            task.resume()
            return
        }
        // Debrid links expire: find the file again.
        let meta = MetaItem(id: item.metaId, type: item.type, name: item.name, poster: item.poster, background: item.backdrop)
        let video = item.isEpisode ? Video(id: item.videoId, title: item.episodeTitle ?? "", season: item.season, episode: item.episode) : nil
        remove(item)
        Task { await download(StreamTarget(meta: meta, video: video), model: model) }
    }

    func remove(_ item: DownloadItem) {
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription?.hasPrefix(item.id + "|") == true { task.cancel() }
        }
        try? FileManager.default.removeItem(at: DownloadFiles.url(item.fileName))
        try? FileManager.default.removeItem(at: DownloadFiles.url(item.id + ".resume"))
        items.removeAll { $0.id == item.id }
        save()
    }

    // MARK: Playing

    func play(_ item: DownloadItem, model: AppModel, restart: Bool = false) {
        guard item.state == .done else { return }
        let meta = MetaItem(id: item.metaId, type: item.type, name: item.name, poster: item.poster, background: item.backdrop)
        let video = item.isEpisode ? Video(id: item.videoId, title: item.episodeTitle ?? "", season: item.season, episode: item.episode) : nil
        let target = StreamTarget(meta: meta, video: video)
        let addons = model.addons, type = item.type, videoId = item.videoId
        let filename = item.sourceFilename, size = item.expectedBytes
        var request = PlaybackRequest(url: DownloadFiles.url(item.fileName), title: item.name, subtitle: target.subtitle,
                                      filenameHint: item.sourceFilename ?? item.fileName,
                                      startAt: model.startPosition(for: target, restart: restart),
                                      seed: LibrarySeed(meta), videoId: videoId)
        request.account = model.currentAccount
        request.subtitleLoader = {
            await AddonClient.subtitles(addons: addons, type: type, videoId: videoId, filename: filename,
                                        videoSize: size > 0 ? size : nil)
        }
        Haptics.play()
        PlayerPresenter.shared.play(request)
    }

    // MARK: From the session (main actor)

    fileprivate func progress(_ id: String, written: Int64, expected: Int64) {
        let now = Date()
        if let last = lastProgress[id], now.timeIntervalSince(last) < 0.5 { return }
        lastProgress[id] = now
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].receivedBytes = written
        if expected > 0 { items[i].expectedBytes = expected }
        if items[i].state != .downloading { items[i].state = .downloading; items[i].error = nil }
    }

    fileprivate func finished(_ id: String, bytes: Int64?, error: String?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        lastProgress[id] = nil
        if let error {
            items[i].state = .failed
            items[i].error = error
        } else {
            items[i].state = .done
            items[i].error = nil
            if let bytes { items[i].receivedBytes = bytes; items[i].expectedBytes = bytes }
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: Self.listFile, options: .atomic) }
    }
}

/// Receives the background session's events (on its own queue) and hands them to `Downloads`.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private func parts(_ task: URLSessionTask) -> (id: String, file: String)? {
        guard let parts = task.taskDescription?.split(separator: "|"), parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = parts(downloadTask)?.id else { return }
        Task { @MainActor in
            Downloads.shared.progress(id, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (id, file) = parts(downloadTask) else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
        var problem: String?
        if !(200..<300).contains(status) {
            problem = "The server said no (error \(status))."
        } else if size < 5_000_000 {
            // An error page or a "not ready yet" clip, not the movie.
            problem = "The file wasn't ready. Try again later."
        } else {
            // Moved now: the temporary file is gone once this returns.
            let destination = DownloadFiles.url(file)
            try? FileManager.default.removeItem(at: destination)
            do { try FileManager.default.moveItem(at: location, to: destination) } catch {
                problem = "Couldn't save the file."
            }
        }
        let result = problem
        Task { @MainActor in Downloads.shared.finished(id, bytes: size, error: result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = parts(task)?.id else { return }
        let nsError = error as NSError
        let resume = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        // Cancelled by Delete: nothing to report.
        if nsError.code == NSURLErrorCancelled && resume == nil { return }
        if let resume { try? resume.write(to: DownloadFiles.url(id + ".resume")) }
        let message = nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost
            ? "The connection dropped." : "The download stopped."
        Task { @MainActor in Downloads.shared.finished(id, bytes: nil, error: message) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            Downloads.backgroundCompletion?()
            Downloads.backgroundCompletion = nil
        }
    }
}

/// Background downloads and new-episode alerts need a few app-level hooks SwiftUI doesn't offer.
final class WatcherAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        EpisodeAlerts.register()
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        Downloads.shared.reconnect()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Downloads.backgroundCompletion = completionHandler
        Downloads.shared.reconnect()
    }
}
#endif
