#if os(iOS)
import SwiftUI
import UIKit
import BackgroundTasks
import UserNotifications
import Observation

/// "New episode of Severance is out": a few times a day iOS wakes Watcher briefly in the background, and it
/// checks the shows in My List for an episode that came out since the last look. iOS decides exactly when,
/// so an alert can come a few hours after release. The first look at a show only remembers where it is.
enum EpisodeAlerts {
    static let taskId = "com.daniel.matinee.newEpisodes"
    static let enabledKey = "watcher.episodeAlerts"
    private static let seenKey = "watcher.episodeAlerts.seen"
    private static let lastCheckKey = "watcher.episodeAlerts.lastCheck"

    private static var currentProfile: String? { ProfileStore.activeId ?? ProfileStore.load().first?.id }
    static func clearHistory(for profile: String) {
        for key in [seenKey + "." + profile, seenKey + "." + profile + ".offset", lastCheckKey + "." + profile] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// At launch (before it finishes), so iOS can wake the app for the check.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskId, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            schedule()
            let work = Task {
                await check()
                refresh.setTaskCompleted(success: !Task.isCancelled)
            }
            refresh.expirationHandler = { work.cancel() }
        }
    }

    /// Asks iOS for the next background check (or cancels them when alerts are off).
    static func schedule() {
        guard enabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskId)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: taskId)
        request.earliestBeginDate = Date().addingTimeInterval(3 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// When the app opens: catch up if the background checks haven't run for a while.
    static func checkIfDue() {
        guard enabled else { return }
        guard let profile = currentProfile else { return }
        let last = UserDefaults.standard.object(forKey: lastCheckKey + "." + profile) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 6 * 3600 else { return }
        Task.detached(priority: .utility) { await check() }
    }

    /// Looks at each show in My List and posts an alert for any new episode out in the last 4 days.
    @MainActor private static var checking = false

    @MainActor
    static func check() async {
        guard enabled, !checking else { return }
        checking = true
        defer { checking = false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
        guard let profile = currentProfile, !Task.isCancelled else { return }
        let suffix = "-\(profile).json"
        let history = seenKey + "." + profile
        let cursor = history + ".offset"
        guard let libraryData = DiskCache.read("library" + suffix),
              let rows = try? JSONSerialization.jsonObject(with: libraryData) as? [[String: Any]],
              let addonData = DiskCache.read("addons" + suffix) else { return }
        let addons = StremioAPI.decodeAddons(addonData)
        let shows = rows.compactMap(LibraryEntry.init)
            .filter { $0.isInLibrary && $0.type == "series" }
        guard !shows.isEmpty, !addons.isEmpty else { return }

        var seen = UserDefaults.standard.dictionary(forKey: history) as? [String: String] ?? [:]
        let now = Date()
        // Four shows at a time: iOS gives a background check about 30 seconds.
        let ids = shows.map(\.id)
        let offset = max(0, UserDefaults.standard.integer(forKey: cursor)) % ids.count
        var queue = MediaRules.alertBatch(ids, offset: offset)
        var started = 0
        var retry = false
        await withTaskGroup(of: (String, MetaItem?).self) { group in
            for _ in 0..<min(4, queue.count) {
                let id = queue.removeFirst()
                started += 1
                group.addTask { (id, await AddonClient.meta(addons: addons, type: "series", id: id, facts: false)) }
            }
            while let (id, meta) = await group.next() {
                guard !Task.isCancelled, enabled, profile == currentProfile else {
                    group.cancelAll()
                    break
                }
                if !queue.isEmpty {
                    started += 1
                    let nextId = queue.removeFirst()
                    group.addTask { (nextId, await AddonClient.meta(addons: addons, type: "series", id: nextId, facts: false)) }
                }
                guard let meta, let newest = meta.newestReleasedEpisode(now: now) else { continue }
                let before = seen[id]
                if MediaRules.shouldNotify(previous: before, newest: newest.id, released: newest.releasedDate, now: now) {
                    guard await notify(meta, episode: newest, profile: profile) else {
                        retry = true
                        continue
                    }
                }
                // A baseline, old episode or successfully scheduled alert can advance history.
                seen[id] = newest.id
            }
        }
        guard enabled, profile == currentProfile else { return }
        UserDefaults.standard.set(seen, forKey: history)
        guard !Task.isCancelled else { return }
        UserDefaults.standard.set((offset + started) % ids.count, forKey: cursor)
        if !retry {
            UserDefaults.standard.set(Date(), forKey: lastCheckKey + "." + profile)
        }
    }

    private static func notify(_ meta: MetaItem, episode: Video, profile: String) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = meta.name
        let name = episode.title.trimmingCharacters(in: .whitespaces)
        content.body = name.isEmpty ? "\(episode.episodeLabel) is out now." : "\(episode.episodeLabel) · \(name) is out now."
        content.sound = .default
        content.threadIdentifier = profile + "|" + meta.id
        content.userInfo = ["profile": profile, "metaId": meta.id, "type": meta.type, "name": meta.name,
                            "poster": meta.poster?.absoluteString ?? ""]
        // The show's art beside the alert.
        if let art = episode.thumbnail ?? meta.backdrop ?? meta.poster,
           let (data, _) = try? await URLSession.shared.data(from: art) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            if (try? data.write(to: file)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "art", url: file) {
                content.attachments = [attachment]
            }
        }
        guard !Task.isCancelled, enabled, currentProfile == profile else { return false }
        let request = UNNotificationRequest(identifier: "\(profile)|\(meta.id)|\(episode.id)", content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }

    /// Turning alerts on: asks for permission first. Returns whether alerts can be shown.
    @MainActor
    static func enable() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        let status = await center.notificationSettings().authorizationStatus
        let allowed = granted || status == .authorized || status == .provisional
        UserDefaults.standard.set(allowed, forKey: enabledKey)
        schedule()
        // Learn where every show is now, so the first alert is for something actually new.
        if allowed { Task.detached(priority: .utility) { await check() } }
        return allowed
    }
}

/// Opens a show's page when its alert is tapped.
@MainActor
@Observable
final class NotificationRoute {
    static let shared = NotificationRoute()
    struct Destination: Equatable {
        let owner: String
        let item: MetaItem
    }
    var pending: Destination?
}

final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationRouter()

    // Shown even while Watcher is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let owner = info["profile"] as? String, let id = info["metaId"] as? String, let type = info["type"] as? String {
            let name = info["name"] as? String ?? ""
            let poster = (info["poster"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            Task { @MainActor in
                NotificationRoute.shared.pending = .init(owner: owner,
                    item: MetaItem(id: id, type: type, name: name, poster: poster))
            }
        }
        completionHandler()
    }
}

/// Profile → New Episode Alerts.
struct EpisodeAlertsToggle: View {
    @AppStorage(EpisodeAlerts.enabledKey) private var enabled = false
    @State private var denied = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Toggle(isOn: Binding(get: { enabled }, set: { on in
            if on {
                Task {
                    let ok = await EpisodeAlerts.enable()
                    enabled = ok
                    denied = !ok
                }
            } else {
                enabled = false
                EpisodeAlerts.schedule()
            }
        })) {
            Label("New Episode Alerts", systemImage: "bell.badge")
        }
        if denied {
            Button("Allow Notifications in Settings") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            }
            .font(.footnote)
        }
    }
}
#endif
