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
    // Older downloads have no recorded cut. They remain available from Downloads.
    var edition: Edition? = nil
    var sourceVideoId: String? = nil
    var profileId: String?
    let created: Date
    var wifiOnly: Bool? = nil
    var expectedBytes: Int64
    var receivedBytes: Int64
    var state: State
    var error: String?

    struct Successor: Codable, Hashable {
        let id, title: String
        let season, episode: Int?
        let released: String?

        init(_ video: Video) {
            id = video.id
            title = video.title
            season = video.season
            episode = video.episode
            released = video.released
        }

        var video: Video {
            Video(id: id, title: title, season: season, episode: episode, released: released)
        }
    }
    var successor: Successor? = nil

    var isEpisode: Bool { type == "series" || season != nil || episode != nil }

    var offlineTarget: StreamTarget {
        let meta = MetaItem(id: metaId, type: type, name: name, poster: poster, background: backdrop)
        var base = StreamTarget.offline(meta: meta, videoID: videoId, season: season, episode: episode, title: episodeTitle)
        if type == "movie", let sourceVideoId, sourceVideoId != videoId {
            var grouped = base.meta
            grouped.alternateVideoIds = [sourceVideoId]
            base = StreamTarget(meta: grouped, video: nil)
        }
        guard let current = base.video, let next = successor?.video else { return base }
        var details = base.meta
        details.videos = [current, next]
        return StreamTarget(meta: details, video: current)
    }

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
    @MainActor static func isDownloadable(_ stream: StreamItem) -> Bool {
        guard let url = stream.playURL, !url.isFileURL else { return false }
        let file = ProbeCache.shared.file(for: stream)
        return !MediaRules.isPlaylist(url: url, filename: stream.filename, container: file?.container)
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
        return MediaRules.bytes(in: text)
    }

    /// The file to download: the best 1080p-or-smaller file under 8 GB, else the smallest listed file under
    /// 20 GB, else the best match. A 4K remux (often 50 GB or more) is never picked by itself.
    @MainActor static func choose(_ streams: [StreamItem]) -> StreamItem? {
        let probes = ProbeCache.shared
        let pool = streams.filter {
            $0.isWorking && isDownloadable($0) && !probes.isUnplayable($0, isTitle: true, isLive: false)
        }
        func size(_ stream: StreamItem) -> Int64? {
            if let bytes = probes.file(for: stream)?.size, bytes > 0 { return bytes }
            return listedBytes(stream)
        }
        let sized = pool.compactMap { s in size(s).map { (s, $0) } }
        let fits = sized.filter { stream, bytes in
            let height = probes.file(for: stream)?.heightClass ?? BestStream.height(([stream.name ?? "", stream.details, stream.filename ?? ""]
                .joined(separator: " ")).lowercased()) ?? 1080
            return bytes <= 8 * 1_073_741_824 && height <= 1080
        }.map(\.0)
        if let best = BestStream.pick(fits, probe: { probes.file(for: $0) }) { return best }
        if let smallest = sized.filter({ $0.1 <= 20 * 1_073_741_824 }).min(by: { $0.1 < $1.1 }) { return smallest.0 }
        // An unknown size is no evidence that a 4K remux will fit. Leave those to manual selection.
        let unknown = pool.filter {
            let label = [$0.name ?? "", $0.details, $0.filename ?? ""].joined(separator: " ").lowercased()
            let height = probes.file(for: $0)?.heightClass ?? BestStream.height(label)
            return size($0) == nil && (height ?? 1080) <= 1080 && !label.contains("remux")
        }
        return BestStream.pick(unknown, probe: { probes.file(for: $0) })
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
        reconcileFiles()
        let session = session
        let existing = Set(items.filter { $0.state == .downloading }.map(\.id))
        session.getAllTasks { tasks in
            let running = Set(tasks.compactMap { $0.taskDescription?.split(separator: "|").first.map(String.init) })
            Task { @MainActor in
                // One marked as downloading with nothing behind it was stopped (the app was removed from memory
                // mid-download long ago, or the system dropped it): offer Retry.
                for i in self.items.indices where self.items[i].state == .downloading && existing.contains(self.items[i].id) && !running.contains(self.items[i].id) {
                    self.items[i].state = .failed
                    self.items[i].error = "Stopped before it finished."
                }
                self.save()
            }
        }
    }

    // MARK: Looking up

    /// A profile was deleted or signed out: its downloads go, files and all. The dialogs that lead here say so
    /// first (`removalNote`).
    func removeAll(for profile: String) {
        for item in items where item.profileId == profile { remove(item) }
    }

    /// The profile signed in to another account: its downloads stay on the device, but no longer belong to
    /// anyone. Downloads lists them under "Remove unassigned downloads…".
    func detachFiles(for profile: String) {
        guard items.contains(where: { $0.profileId == profile }) else { return }
        for i in items.indices where items[i].profileId == profile { items[i].profileId = nil }
        save()
    }

    /// For the dialogs that remove a profile: what goes with it, " Its 3 downloads (4.2 GB) are deleted from
    /// this device.", or nothing when it has none.
    func removalNote(for profile: String?) -> String {
        let mine = visibleItems(for: profile)
        guard !mine.isEmpty else { return "" }
        let bytes = mine.reduce(Int64(0)) { $0 + ($1.state == .done ? $1.receivedBytes : 0) }
        let size = bytes > 0 ? " (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))" : ""
        return mine.count == 1 ? " Its download\(size) is deleted from this device."
                               : " Its \(mine.count) downloads\(size) are deleted from this device."
    }

    func visibleItems(for profile: String?) -> [DownloadItem] {
        guard let profile else { return [] }
        return items.filter { $0.profileId == profile }
    }

    func item(forVideo videoId: String, profile: String?) -> DownloadItem? {
        guard let profile else { return nil }
        return items.first { $0.profileId == profile && $0.videoId == videoId }
    }

    func completed(forVideo videoId: String, profile: String?) -> DownloadItem? {
        guard let item = item(forVideo: videoId, profile: profile), item.state == .done else { return nil }
        guard FileManager.default.fileExists(atPath: DownloadFiles.url(item.fileName).path) else { return nil }
        return item
    }

    /// Automatic playback never replaces the selected version with a different offline copy.
    func matching(_ target: StreamTarget, profile: String?) -> DownloadItem? {
        guard let item = completed(forVideo: target.videoId, profile: profile),
              item.metaId == target.meta.id, item.type == target.meta.type else { return nil }
        if let choice = EditionChoice.shared.picked(for: target.meta.id), choice != item.edition { return nil }
        return item
    }

    private func reconcileFiles() {
        var changed = false
        for i in items.indices where items[i].state == .done {
            if !FileManager.default.fileExists(atPath: DownloadFiles.url(items[i].fileName).path) {
                items[i].state = .failed
                items[i].error = "File missing. Download again."
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: Starting

    /// Finds a good file for `target` (1080p or smaller, under 8 GB when the addons list sizes) and downloads it.
    func download(_ target: StreamTarget, model: AppModel, replacing id: String? = nil) async {
        reconcileFiles()
        if let existing = item(forVideo: target.videoId, profile: model.activeProfileId), existing.state != .failed {
            model.notice = existing.state == .done ? "Already downloaded." : "Already downloading."
            return
        }
        guard let account = model.currentAccount, !model.addons.isEmpty else { return }
        // A failed transfer retries the same version, even if the preference has since changed.
        let requested = id.flatMap { old in items.first { $0.id == old }?.edition }
            ?? EditionChoice.shared.picked(for: target.meta.id)
        model.notice = "Finding a file to download…"
        let streams = StreamsModel()
        await streams.load(addons: model.addons, for: target)
        guard !Task.isCancelled, account.key == model.currentAccount?.key,
              account.profileId == model.activeProfileId else { return }
        if let id, !items.contains(where: { $0.id == id && $0.state == .failed }) { return }
        guard let stream = DownloadFiles.choose(streams.candidates(matching: requested)) else {
            model.notice = requested.map { "No downloadable \($0.label) version. Choose another version to continue." }
                ?? "No file to download for this one right now."
            return
        }
        start(stream, for: target, model: model)
    }

    /// Downloads this stream's file (the stream list's Download).
    func start(_ stream: StreamItem, for target: StreamTarget, model: AppModel) {
        guard !target.meta.isLive, model.isSignedIn, model.activeProfileId != nil,
              let url = stream.playURL, DownloadFiles.isDownloadable(stream) else {
            model.notice = "This stream can't be downloaded. Try another one."
            return
        }
        reconcileFiles()
        if let old = item(forVideo: target.videoId, profile: model.activeProfileId) {
            guard old.state == .failed else {
                model.notice = old.state == .done ? "Already downloaded." : "Already downloading."
                return
            }
        }
        let measured = ProbeCache.shared.file(for: stream)?.size ?? 0
        let expected = measured > 0 ? measured : (DownloadFiles.listedBytes(stream) ?? 0)
        if expected > 0, let free = DownloadFiles.freeBytes, expected > free - 1_073_741_824 {
            let need = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
            let have = ByteCountFormatter.string(fromByteCount: max(0, free), countStyle: .file)
            model.notice = "Not enough space: this file is \(need) and \(have) is free."
            return
        }
        if let old = item(forVideo: target.videoId, profile: model.activeProfileId) { remove(old) }
        let id = UUID().uuidString
        let source = stream.filename ?? url.lastPathComponent
        var ext = (source as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 4 || !ext.allSatisfy({ $0.isLetter || $0.isNumber }) { ext = "mkv" }
        let video = target.video
        let item = DownloadItem(
            id: id, metaId: target.meta.id, type: target.meta.type, name: target.meta.name,
            poster: target.meta.poster, backdrop: target.meta.backdrop, videoId: target.videoId,
            season: video?.season, episode: video?.episode, episodeTitle: video?.title,
            fileName: "\(id).\(ext)", sourceFilename: stream.filename, quality: DownloadFiles.quality(stream),
            edition: Edition.of(stream), sourceVideoId: stream.sourceVideoId,
            profileId: model.activeProfileId, created: Date(),
            wifiOnly: UserDefaults.standard.bool(forKey: Self.wifiOnlyKey),
            expectedBytes: expected, receivedBytes: 0, state: .downloading, error: nil,
            successor: target.meta.video(after: target.videoId).map(DownloadItem.Successor.init))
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
        let allowCellular = !UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        request.allowsCellularAccess = allowCellular
        request.allowsExpensiveNetworkAccess = allowCellular
        let task = session.downloadTask(with: request)
        task.taskDescription = "\(item.id)|\(item.fileName)"
        task.resume()
    }

    /// Tries a stopped download again: from where it stopped when possible, else with a fresh link.
    func retry(_ item: DownloadItem, model: AppModel) {
        guard item.profileId == model.activeProfileId, model.isSignedIn,
              let i = items.firstIndex(where: { $0.id == item.id }), items[i].state == .failed else { return }
        let resumeFile = DownloadFiles.url(item.id + ".resume")
        // Respect Wi-Fi-only when retrying a request that originally allowed cellular.
        let requiresWiFi = UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        if item.wifiOnly == requiresWiFi,
           let data = try? Data(contentsOf: resumeFile) {
            try? FileManager.default.removeItem(at: resumeFile)
            items[i].state = .downloading
            items[i].error = nil
            save()
            let task = session.downloadTask(withResumeData: data)
            task.taskDescription = "\(item.id)|\(item.fileName)"
            task.resume()
            return
        }
        // Keep the failed row until a valid replacement is ready.
        Task {
            guard item.profileId == model.activeProfileId, items.contains(where: { $0.id == item.id }) else { return }
            await download(item.offlineTarget, model: model, replacing: item.id)
        }
    }

    func remove(_ item: DownloadItem) {
        session.getAllTasks { tasks in
            for task in tasks where task.taskDescription?.hasPrefix(item.id + "|") == true { task.cancel() }
        }
        try? FileManager.default.removeItem(at: DownloadFiles.url(item.fileName))
        try? FileManager.default.removeItem(at: DownloadFiles.url(item.id + ".resume"))
        lastProgress[item.id] = nil
        items.removeAll { $0.id == item.id }
        save()
    }

    // MARK: Playing

    func play(_ item: DownloadItem, model: AppModel, restart: Bool = false, target: StreamTarget? = nil) {
        guard let request = localRequest(item, model: model, restart: restart, context: target) else { return }
        Haptics.play()
        PlayerPresenter.shared.play(request)
    }

    /// `includeLocal: false` is Next Episode's rule, the same as streaming: start where the account says,
    /// ignoring this device's own older resume points.
    func localRequest(_ item: DownloadItem, model: AppModel, restart: Bool,
                      context: StreamTarget? = nil, includeLocal: Bool = true) -> PlaybackRequest? {
        guard item.state == .done, item.profileId == model.activeProfileId, model.isSignedIn else { return nil }
        guard FileManager.default.fileExists(atPath: DownloadFiles.url(item.fileName).path) else {
            finished(item.id, bytes: nil, error: "File missing.")
            return nil
        }
        var target = item.offlineTarget
        if let context, context.meta.id == item.metaId, context.videoId == item.videoId,
           context.meta.video(after: item.videoId) != nil || item.successor == nil {
            target = context
        }
        let meta = target.meta
        let addons = model.addons, type = item.type, videoId = item.videoId
        let filename = item.sourceFilename, size = item.expectedBytes
        var request = PlaybackRequest(url: DownloadFiles.url(item.fileName), title: item.name, subtitle: target.subtitle,
                                      filenameHint: item.sourceFilename ?? item.fileName,
                                      startAt: model.startPosition(for: target, restart: restart, includeLocal: includeLocal),
                                      seed: LibrarySeed(meta), videoId: videoId)
        request.nextTarget = target.nextTarget
        request.nextVideoId = target.nextVideoId
        request.account = model.currentAccount
        request.subtitleLoader = {
            await AddonClient.subtitles(addons: addons, type: type, videoId: item.sourceVideoId ?? videoId, filename: filename,
                                        videoSize: size > 0 ? size : nil)
        }
        return request
    }

    // MARK: From the session (main actor)

    fileprivate func progress(_ id: String, written: Int64, expected: Int64) {
        let now = Date()
        if let last = lastProgress[id], now.timeIntervalSince(last) < 0.5 { return }
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].state == .downloading else { return }
        lastProgress[id] = now
        items[i].receivedBytes = written
        if expected > 0 { items[i].expectedBytes = expected }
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
        } else if let response = downloadTask.response,
                  MediaRules.isPlaylist(url: response.url ?? location, filename: response.suggestedFilename, container: nil)
                    || ["application/dash+xml", "application/vnd.apple.mpegurl", "application/x-mpegurl",
                        "audio/mpegurl", "audio/x-mpegurl"].contains(response.mimeType?.lowercased() ?? "") {
            problem = "This stream is a playlist. Choose a single video file to download."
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
        Task { @MainActor in
            guard Downloads.shared.items.contains(where: { $0.id == id }) else {
                if result == nil { try? FileManager.default.removeItem(at: DownloadFiles.url(file)) }
                return
            }
            Downloads.shared.finished(id, bytes: size, error: result)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = parts(task)?.id else { return }
        let nsError = error as NSError
        let resume = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        // A deleted row is ignored below. A system cancellation of an existing job should offer Retry.
        let message = nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost
            ? "The connection dropped." : "The download stopped."
        Task { @MainActor in
            guard Downloads.shared.items.contains(where: { $0.id == id }) else { return }
            if let resume { try? resume.write(to: DownloadFiles.url(id + ".resume")) }
            Downloads.shared.finished(id, bytes: nil, error: message)
        }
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
