import Foundation
import Observation
import CryptoKit

/// Account, addons and library for the whole app.
@MainActor
@Observable
final class AppModel {
    private(set) var authKey: String?
    private(set) var email: String?
    private(set) var addons: [AddonDescriptor] = [] {
        didSet {
            if oldValue.map({ [$0.transportUrl, $0.manifest.id, $0.manifest.version] }) !=
                addons.map({ [$0.transportUrl, $0.manifest.id, $0.manifest.version] }) {
                TitleDetails.shared.reset()
            }
        }
    }
    private(set) var library: [LibraryEntry] = []
    /// A title to open from outside the navigation stack (the end-of-movie screen). The tab view pushes it.
    var pendingDetail: MetaItem?
    var remotePlay: MetaItem?
    /// Favorites were folded into My List. The saved Favorites list doubles as the "still to add"
    /// list: each title leaves it only once the server has it in My List (or the viewer removed it
    /// from My List on purpose), so a failed save is retried after the next successful refresh.
    /// A list that can't be read is kept as it is.
    @ObservationIgnored private var importingFavorites: Set<String> = []

    private func favoritesKey(_ profile: String) -> String { "watcher.favorites." + profile }

    private func pendingFavorites(_ profile: String) -> [MetaItem]? {
        guard let data = UserDefaults.standard.data(forKey: favoritesKey(profile)) else { return [] }
        return try? JSONDecoder().decode([MetaItem].self, from: data)
    }

    /// Removes one title from the "still to add" list, keeping the rest exactly as stored.
    private func dropFavorite(_ id: String, profile: String?) {
        guard let profile, let data = UserDefaults.standard.data(forKey: favoritesKey(profile)),
              var rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        rows.removeAll { ($0["id"] as? String) == id }
        if rows.isEmpty {
            UserDefaults.standard.removeObject(forKey: favoritesKey(profile))
        } else if let updated = try? JSONSerialization.data(withJSONObject: rows) {
            UserDefaults.standard.set(updated, forKey: favoritesKey(profile))
        }
    }

    private func mergeFavoritesIntoMyList() {
        guard let profile = activeProfileId, authKey != nil,
              let items = pendingFavorites(profile), !items.isEmpty else { return }
        for meta in items.reversed() {
            let tag = profile + "|" + meta.id
            guard !importingFavorites.contains(tag) else { continue }
            importingFavorites.insert(tag)
            let seed = LibrarySeed(meta)
            let before = entry(for: meta.id)?.raw
            if entry(for: meta.id)?.isInLibrary != true {
                replaceLocal(ProgressRules.setInLibrary(
                    before ?? LibraryEntry.newRaw(id: seed.id, type: seed.type, name: seed.name, poster: seed.poster), true))
            }
            enqueue(itemId: meta.id, onFailure: { [weak self] in
                // Not saved: show it as it was; it stays on the list for the next refresh.
                guard let self else { return }
                self.importingFavorites.remove(tag)
                if let before { self.replaceLocal(before, profileId: profile) }
                else if self.activeProfileId == profile { self.setLibrary(self.library.filter { $0.id != meta.id }) }
            }) { [weak self] key, profileId in
                guard let self else { return }
                defer { self.importingFavorites.remove(tag) }
                // Only the server's own copy counts as confirmation (the screen may show an unsaved add).
                let server = try await StremioAPI.libraryItems(authKey: key, ids: [seed.id]).first
                guard self.ownsSession(key, profileId: profileId) else { return }
                if let server, LibraryEntry(server)?.isInLibrary == true {
                    self.replaceLocal(server, profileId: profileId)
                } else {
                    let updated = ProgressRules.setInLibrary(
                        server ?? LibraryEntry.newRaw(id: seed.id, type: seed.type, name: seed.name, poster: seed.poster), true)
                    try await StremioAPI.putLibraryItems(authKey: key, [updated])
                    guard self.ownsSession(key, profileId: profileId) else { return }
                    self.confirm(updated, key: key, profileId: profileId)
                    self.replaceLocal(updated, profileId: profileId)
                }
                self.dropFavorite(seed.id, profile: profileId)
            }
        }
    }

    func openDetail(_ item: MetaItem, play: Bool = false) {
        pendingAutoplay = play ? (item.type == "series" ? "first" : item.playableVideoId) : nil
        pendingDetail = item
    }
    /// With `pendingDetail`: the video to start once its page opens ("first" for a show), from Watch Now.
    private(set) var pendingAutoplay: String?
    func takePendingAutoplay() -> String? {
        defer { pendingAutoplay = nil }
        return pendingAutoplay
    }
    /// Same entries keyed by id, for quick lookups from every poster.
    private(set) var libraryById: [String: LibraryEntry] = [:]

    /// Continue Watching and My List, filtered and sorted once each time the library changes rather than
    /// on every redraw of Home or My List (each read used to filter and sort the whole library again).
    private(set) var continueWatching: [LibraryEntry] = []
    private(set) var savedLibrary: [LibraryEntry] = []
    /// The kinds of titles in My List, in order of first appearance, for the type filter.
    private(set) var savedTypes: [String] = []

    private func setLibrary(_ entries: [LibraryEntry]) {
        library = entries
        libraryById = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        continueWatching = entries.filter(\.isInContinueWatching).sorted { $0.sortDate > $1.sortDate }
        let saved = entries.filter(\.isInLibrary).sorted { ($0.mtime ?? .distantPast) > ($1.mtime ?? .distantPast) }
        savedLibrary = saved
        var seen = Set<String>()
        savedTypes = saved.compactMap { seen.insert($0.type).inserted ? $0.type : nil }
    }
    private(set) var isRefreshing = false
    var errorMessage: String?
    /// A one-line message shown briefly over the app, e.g. when a My List change couldn't be saved.
    var notice: String?

    /// One save queue per Stremio account, so one account retrying offline never holds up another.
    @ObservationIgnored private var syncChains: [String: Task<Void, Never>] = [:]
    /// A pending write for one viewer must never suppress another viewer's library refresh.
    @ObservationIgnored private var writes = LibraryWriteState()

    private func confirm(_ raw: [String: Any], key: String, profileId: String?) {
        guard let id = raw["_id"] as? String, let stamp = raw["_mtime"] as? String else { return }
        writes.confirm(.init(session: key, profile: profileId, title: id), stamp: stamp)
    }

    // MARK: Profiles

    private(set) var profiles: [Profile] = []
    private(set) var activeProfileId: String?
    /// Showing the "Who's watching?" screen.
    var choosingProfile = false

    var activeProfile: Profile? { profiles.first { $0.id == activeProfileId } }

    /// The profile on screen, when its session ended and it has to sign in again (not one that was just added).
    var signedOutProfile: Profile? {
        guard authKey == nil, let profile = activeProfile, !profile.isNew else { return nil }
        return profile
    }

    var isSignedIn: Bool { authKey != nil }

    /// Cache files are kept per profile so switching shows the right library straight away.
    private func cacheName(_ base: String) -> String {
        guard let id = activeProfileId else { return base + ".json" }
        return "\(base)-\(id).json"
    }

    init() {
        profiles = ProfileStore.load()
        migrateSingleAccount()
        markSignedIn()
        activeProfileId = ProfileStore.activeId.flatMap { id in profiles.contains { $0.id == id } ? id : nil }
            ?? profiles.first?.id
        loadActiveSession()
        // Like the streaming apps: ask who's watching at launch once there's more than one profile.
        choosingProfile = profiles.count > 1 && !UserDefaults.standard.bool(forKey: Pref.remember)
    }

    /// Versions before profiles kept one account under "authKey"; that becomes the first profile.
    private func migrateSingleAccount() {
        guard profiles.isEmpty, let key = Keychain.get("authKey") else { return }
        let mail = UserDefaults.standard.string(forKey: "account.email")
        var profile = Profile(name: Profile.name(fromEmail: mail), avatar: 1, email: mail)
        profile.hasSignedIn = true
        Keychain.set(key, for: profile.keychainAccount)
        profiles = [profile]
        ProfileStore.save(profiles)
        ProfileStore.activeId = profile.id
        Keychain.set(nil, for: "authKey")
        UserDefaults.standard.removeObject(forKey: "account.email")
    }

    /// Versions before `Profile.hasSignedIn` only kept the email, which isn't always known: a session or a saved
    /// library shows that a profile has been signed in.
    private func markSignedIn() {
        for i in profiles.indices where profiles[i].isNew
            && (Keychain.get(profiles[i].keychainAccount) != nil || DiskCache.has("library-\(profiles[i].id).json")) {
            profiles[i].hasSignedIn = true
            ProfileStore.save(profiles)
        }
    }

    private func loadActiveSession() {
        TitleDetails.shared.reset()
        remotePlay = nil
        pendingDetail = nil
        addons = []
        setLibrary([])
        errorMessage = nil
        lastRefresh = nil
        guard let profile = activeProfile else {
            authKey = nil
            email = nil
            return
        }
        authKey = Keychain.get(profile.keychainAccount)
        email = profile.email
        if authKey != nil { loadCache() }
    }

    /// Switches to a profile from the "Who's watching?" screen.
    func select(_ profile: Profile) {
        guard profiles.contains(profile) else { return }
        if profile.id != activeProfileId {
            activeProfileId = profile.id
            ProfileStore.activeId = profile.id
            loadActiveSession()
        }
        choosingProfile = false
        Task { await refresh() }
    }

    /// Adds a profile and shows its Stremio sign-in.
    func addProfile(name: String, avatar: Int) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Profile(name: trimmed.isEmpty ? "Profile \(profiles.count + 1)" : trimmed, avatar: avatar)
        profiles.append(profile)
        ProfileStore.save(profiles)
        activeProfileId = profile.id
        loadActiveSession()
        choosingProfile = false
    }

    /// Backs out of signing in a newly added profile. (One that was signed in before is never removed by this.)
    func cancelAddingProfile() {
        guard let profile = activeProfile, authKey == nil, profile.isNew else { return }
        profiles.removeAll { $0.id == profile.id }
        ProfileStore.save(profiles)
        activeProfileId = ProfileStore.activeId.flatMap { id in profiles.contains { $0.id == id } ? id : nil }
            ?? profiles.first?.id
        loadActiveSession()
        choosingProfile = !profiles.isEmpty
    }

    func updateProfile(_ id: String, name: String, avatar: Int) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { profiles[i].name = trimmed }
        profiles[i].avatar = avatar
        ProfileStore.save(profiles)
    }

    /// Removes a profile from this device and signs its Stremio session out.
    func deleteProfile(_ id: String) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        if let key = Keychain.get(profile.keychainAccount) {
            Task.detached { await StremioAPI.logout(authKey: key) }
        }
        Keychain.set(nil, for: profile.keychainAccount)
        DiskCache.remove("addons-\(id).json")
        DiskCache.remove("library-\(id).json")
        UserDefaults.standard.removeObject(forKey: "watcher.favorites." + id)
        NotInterested.clear(profile: id)
        LocalResume.clear(profile: id)
        PendingClose.clear(id)
        #if os(iOS)
        EpisodeAlerts.clearHistory(for: id)
        Downloads.shared.removeAll(for: id)
        #endif
        profiles.removeAll { $0.id == id }
        ProfileStore.save(profiles)
        if activeProfileId == id {
            activeProfileId = profiles.first?.id
            ProfileStore.activeId = activeProfileId
            loadActiveSession()
            choosingProfile = profiles.count > 1
        }
    }

    // MARK: Session

    /// One sign-in attempt: the profile it's for, and how many sign-ins that profile had finished when it began.
    struct SignInTicket {
        let profileId: String?
        let epoch: Int
    }

    @ObservationIgnored private var signInEpochs: [String: Int] = [:]

    /// Call when a sign-in screen or attempt starts.
    func beginSignIn() -> SignInTicket {
        SignInTicket(profileId: activeProfileId, epoch: signInEpochs[activeProfileId ?? "", default: 0])
    }

    func signIn(email: String, password: String) async throws {
        // Remember which profile this sign-in is for before waiting on Stremio.
        let ticket = beginSignIn()
        let account = try await StremioAPI.login(email: email, password: password)
        await finishSignIn(account, ticket: ticket)
    }

    /// Signs in to (or creates) a Watcher account: no Stremio account needed.
    func signInWatcher(email: String, password: String, create: Bool) async throws {
        let ticket = beginSignIn()
        let account = create
            ? try await StremioAPI.registerWatcher(email: email, password: password)
            : try await StremioAPI.loginWatcher(email: email, password: password)
        await finishSignIn(account, ticket: ticket)
    }

    /// `ticket` comes from beginSignIn() when the code sign-in screen opened.
    func signIn(linkAuthKey: String, ticket: SignInTicket) async throws {
        // The link service hands back an auth key; Stremio says whose it is. The code can't be approved twice, so with
        // no answer (the app was just in the background, say) this asks again rather than giving up on it.
        while true {
            do {
                let mail = try await StremioAPI.getUserEmail(authKey: linkAuthKey)
                return await finishSignIn(.init(authKey: linkAuthKey, email: mail), ticket: ticket)
            } catch let error as StremioError where error.isRefusal {
                throw error
            } catch {
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Saves a finished sign-in to the profile it was started for, never to whichever profile
    /// happens to be active when Stremio answers. The first attempt to finish wins: a slower,
    /// older attempt (say, a code approved after a password sign-in went through) is dropped.
    private func finishSignIn(_ account: StremioAPI.Account, ticket: SignInTicket) async {
        let epochKey = ticket.profileId ?? ""
        guard signInEpochs[epochKey, default: 0] == ticket.epoch else {
            Task.detached { await StremioAPI.logout(authKey: account.authKey) }
            return
        }
        signInEpochs[epochKey, default: 0] += 1
        let target = ticket.profileId
        let profileId: String
        if let target {
            // That profile was cancelled or deleted while signing in: drop the session
            // rather than hand it to another profile.
            guard profiles.contains(where: { $0.id == target }) else {
                Task.detached { await StremioAPI.logout(authKey: account.authKey) }
                return
            }
            profileId = target
        } else {
            // Signing in with no profiles yet creates the first one, named from the account.
            let profile = Profile(name: Profile.name(fromEmail: account.email), avatar: profiles.count + 1)
            profiles.append(profile)
            profileId = profile.id
            if activeProfileId == nil { activeProfileId = profile.id }
        }
        guard let i = profiles.firstIndex(where: { $0.id == profileId }) else { return }
        // Signed in to a different account than before (another email, or Watcher instead of
        // Stremio): drop the old account's cached library, Not Interested list and resume points,
        // so none of it carries over.
        // (A profile whose email was never known keeps its data, unless it was the other kind of account.)
        let service: String? = StremioAPI.isWatcherKey(account.authKey) ? "watcher" : nil
        let old = profiles[i]
        if !old.isNew, old.service != service || (old.email != nil && old.email?.lowercased() != account.email?.lowercased()) {
            DiskCache.remove("addons-\(profileId).json")
            DiskCache.remove("library-\(profileId).json")
            UserDefaults.standard.removeObject(forKey: "watcher.favorites." + profileId)
            NotInterested.clear(profile: profileId)
            LocalResume.clear(profile: profileId)
            PendingClose.clear(profileId)
            #if os(iOS)
            Downloads.shared.detachFiles(for: profileId)
            EpisodeAlerts.clearHistory(for: profileId)
            #endif
            if profileId == activeProfileId { setLibrary([]) }
        }
        profiles[i].email = account.email
        profiles[i].service = service
        profiles[i].hasSignedIn = true
        ProfileStore.save(profiles)
        Keychain.set(account.authKey, for: profiles[i].keychainAccount)
        // Someone switched to another profile meanwhile: keep the sign-in saved, but don't switch back.
        guard activeProfileId == profileId else { return }
        ProfileStore.activeId = profileId
        TitleDetails.shared.reset()
        authKey = account.authKey
        email = account.email
        choosingProfile = false
        await refresh()
        // A new (or empty) Watcher account: walk through adding a source before the first Play.
        #if os(iOS)
        if activeProfileId == profileId { offerStreamSetupIfNeeded() }
        #endif
    }

    /// The Stremio account playback progress belongs to. Captured when a video starts, so
    /// switching profiles mid-video can't send its progress to the other account.
    struct SyncAccount {
        let key: String
        let profileId: String?
        /// The account behind the key, which stays the same when the viewer has to sign in again.
        let owner: String
    }

    /// Whether a video's progress still belongs to a profile on this device, signed in or waiting for it.
    func stillHas(_ account: SyncAccount) -> Bool {
        if case .gone = standing(of: account) { return false }
        return true
    }

    var currentAccount: SyncAccount? {
        authKey.map { SyncAccount(key: $0, profileId: activeProfileId, owner: owner(of: activeProfile) ?? PendingClose.fingerprint($0)) }
    }

    /// The account a profile belongs to (its service and email), scrambled. Nil when the email isn't known.
    private func owner(of profile: Profile?) -> String? {
        guard let profile, let email = profile.email, !email.isEmpty else { return nil }
        return PendingClose.fingerprint((profile.service ?? "stremio") + "|" + email.lowercased())
    }

    /// What became of the account a video was started with.
    enum Standing {
        /// Still signed in, under this session: the same one, or a newer one if the viewer signed in again.
        case signedIn(SyncAccount)
        /// Its session ended, and its profile waits for the viewer to sign in again.
        case signedOut
        /// The profile was removed, or belongs to another account now.
        case gone
    }

    func standing(of account: SyncAccount) -> Standing {
        if ownsSession(account.key, profileId: account.profileId) { return .signedIn(account) }
        guard let profile = profiles.first(where: { $0.id == account.profileId }), owner(of: profile) == account.owner else { return .gone }
        guard let key = profile.id == activeProfileId ? authKey : Keychain.get(profile.keychainAccount) else { return .signedOut }
        return .signedIn(SyncAccount(key: key, profileId: profile.id, owner: account.owner))
    }

    /// The device profile can stay the same through a sign-out and a replacement login.
    /// Check background saves against the original profile, even when another profile is open.
    func ownsSession(_ key: String, profileId: String?) -> Bool {
        if profileId == activeProfileId { return authKey == key }
        guard let profileId, let owner = profiles.first(where: { $0.id == profileId }) else { return false }
        return Keychain.get(owner.keychainAccount) == key
    }

    /// Signs this profile out of Stremio and removes it from the device.
    func signOut() {
        guard let id = activeProfileId else { return }
        deleteProfile(id)
    }

    /// Watcher accounts keep their addons on Watcher's server, so they're managed in the app.
    var usesWatcherAccount: Bool { StremioAPI.isWatcherKey(authKey) }

    /// Whether any installed addon can return streams. Cinemeta and OpenSubtitles alone can't.
    var hasStreamSources: Bool {
        addons.contains { $0.manifest.resources.contains { $0.name == "stream" } }
    }

    /// The Set Up Streaming sheet: shown after a Watcher sign-in when the account has nothing to play
    /// from yet, and when Play is pressed with no stream sources.
    var showStreamSetup = false

    /// Opens Set Up Streaming when a Watcher account has no stream sources. Returns true when it did.
    @discardableResult
    func offerStreamSetupIfNeeded() -> Bool {
        guard usesWatcherAccount, !addons.isEmpty, !hasStreamSources else { return false }
        showStreamSetup = true
        return true
    }

    /// Copies the addons of a Stremio account into this Watcher account, keeping the ones already here.
    /// Signs in to Stremio once and signs out again; the password isn't stored. Returns how many were added.
    func importAddonsFromStremio(email: String, password: String) async throws -> Int {
        guard let key = authKey, usesWatcherAccount else { return 0 }
        let stremio = try await StremioAPI.login(email: email, password: password)
        let theirs: [[String: Any]]
        do {
            theirs = try await StremioAPI.addonDescriptors(authKey: stremio.authKey).items
        } catch {
            await StremioAPI.logout(authKey: stremio.authKey)
            throw error
        }
        await StremioAPI.logout(authKey: stremio.authKey)
        guard authKey == key else { return 0 }
        var added = 0
        try await editProviders(key: key) { list in
            added = 0
            var seen = Set(list.compactMap { $0["transportUrl"] as? String })
            for var item in theirs {
                guard list.count < 60,
                      let url = item["transportUrl"] as? String, url.lowercased().hasPrefix("https://"),
                      let manifest = item["manifest"] as? [String: Any],
                      let id = manifest["id"] as? String, !id.isEmpty, manifest["name"] is String,
                      !seen.contains(url) else { continue }
                seen.insert(url)
                item["flags"] = ["official": false, "protected": false]
                list.append(item)
                added += 1
            }
        }
        return added
    }

    /// Adds an addon by its link (https://… or stremio://…/manifest.json) to a Watcher account.
    func installAddon(from link: String) async throws {
        guard let key = authKey, usesWatcherAccount else { return }
        guard let url = AddonDescriptor.manifestURL(fromLink: link) else { throw AddonError.badLink }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, _) = try await URLSession.shared.data(for: request)
        guard authKey == key else { return }
        guard let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["id"] is String, manifest["name"] is String,
              (try? JSONDecoder().decode(Manifest.self, from: data)) != nil else { throw AddonError.notAddon }
        try await editProviders(key: key) { list in
            list.removeAll { ($0["transportUrl"] as? String) == url.absoluteString }
            list.append(["transportUrl": url.absoluteString, "transportName": "", "manifest": manifest,
                         "flags": ["official": false, "protected": false]])
        }
    }

    func removeAddon(_ addon: AddonDescriptor) async throws {
        guard let key = authKey, usesWatcherAccount else { return }
        try await editProviders(key: key) { list in
            list.removeAll { ($0["transportUrl"] as? String) == addon.transportUrl
                && (($0["flags"] as? [String: Any])?["protected"] as? Bool) != true }
        }
    }

    private func editProviders(key: String, change: (inout [[String: Any]]) -> Void) async throws {
        let owner = activeProfileId
        for attempt in 0..<3 {
            var snapshot = try await StremioAPI.addonDescriptors(authKey: key)
            guard authKey == key, owner == activeProfileId else { return }
            change(&snapshot.items)
            do {
                try await StremioAPI.setAddons(authKey: key, snapshot.items, stamp: snapshot.stamp)
                providerEdits += 1
                // This is the list now, whether or not the refresh below gets through.
                if authKey == key, owner == activeProfileId,
                   let raw = try? JSONSerialization.data(withJSONObject: ["addons": snapshot.items]) {
                    addons = StremioAPI.decodeAddons(raw)
                    DiskCache.write(raw, name: cacheName("addons"))
                }
                break
            } catch let error as StremioError where error.isConflict && attempt < 2 {
                continue
            }
        }
        guard authKey == key, owner == activeProfileId else { return }
        await refresh()
    }

    enum AddonError: LocalizedError {
        case badLink, notAddon
        var errorDescription: String? {
            switch self {
            case .badLink: return "That doesn't look like an addon link."
            case .notAddon: return "That link isn't a Stremio-style addon (no valid manifest.json)."
            }
        }
    }

    /// Signs this Watcher account out everywhere except here: other phones, tablets, TVs and the web must
    /// sign in again.
    func signOutOtherDevices() async throws {
        guard let key = authKey, usesWatcherAccount else { return }
        try await StremioAPI.signOutOtherWatcherSessions(authKey: key)
    }

    /// Permanently deletes this profile's Watcher account, then removes the profile from the device.
    func deleteWatcherAccount() async throws {
        guard let key = authKey, usesWatcherAccount, let id = activeProfileId else { return }
        try await StremioAPI.deleteWatcherAccount(authKey: key)
        deleteProfile(id)
    }

    /// Keeps the profile but asks it to sign in again (an expired Stremio session).
    private func endSession() {
        TitleDetails.shared.reset()
        if let profile = activeProfile { Keychain.set(nil, for: profile.keychainAccount) }
        authKey = nil
        addons = []
        setLibrary([])
    }

    // MARK: Loading

    private func loadCache() {
        if let data = DiskCache.read(cacheName("addons")) {
            addons = StremioAPI.decodeAddons(data)
        }
        if let data = DiskCache.read(cacheName("library")),
           let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            setLibrary(items.compactMap(LibraryEntry.init))
        }
    }

    @ObservationIgnored private var lastRefresh: Date?

    /// Reloads when returning to the app, at most once every 30 seconds.
    func refreshIfStale() async {
        retryPendingCloses()
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < 30 { return }
        await refresh()
    }

    @ObservationIgnored private var refreshingProfileId: String?
    @ObservationIgnored private var refreshingKey: String?
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    /// Loads the addons and library again. When it returns they're loaded (or couldn't be), also when a refresh was
    /// under way already.
    func refresh() async {
        guard authKey != nil else { return }
        retryPendingCloses()
        if let refreshing {
            // A refresh for another profile is still running (a profile switch or sign-in):
            // load this profile as soon as it ends, instead of dropping the request.
            // Or a provider edit landed after it started: read once more when it ends.
            if refreshingProfileId != activeProfileId || refreshingKey != authKey
                || refreshStartEdits != providerEdits { refreshQueued = true }
            return await refreshing.value
        }
        isRefreshing = true
        // Its own task, so the old profile's screen closing (which cancels its .task)
        // can't cancel the load for the profile that replaced it.
        let work = Task {
            repeat {
                refreshQueued = false
                await refreshOnce()
            } while refreshQueued && authKey != nil
            isRefreshing = false
            refreshingProfileId = nil
            refreshingKey = nil
            refreshing = nil
        }
        refreshing = work
        await work.value
    }

    /// Counts provider edits that the server accepted. A refresh that started before one of them may carry
    /// the old list: it's thrown away and read again, so an add or remove never looks undone.
    @ObservationIgnored private var providerEdits = 0
    @ObservationIgnored private var refreshStartEdits = 0

    private func refreshOnce() async {
        guard let key = authKey else { return }
        let profileId = activeProfileId
        refreshingProfileId = profileId
        refreshingKey = key
        lastRefresh = Date()
        let editsAtStart = providerEdits
        refreshStartEdits = editsAtStart
        do {
            async let addonsCall = StremioAPI.addonCollection(authKey: key)
            async let libraryCall = StremioAPI.libraryItems(authKey: key)
            let (collection, items) = try await (addonsCall, libraryCall)
            // The profile may have been switched while this was loading.
            guard activeProfileId == profileId, authKey == key else { return }
            let providersCurrent = editsAtStart == providerEdits
            if providersCurrent { addons = collection.addons } else { refreshQueued = true }
            let merged = keepingNewer(items)
            setLibrary(merged.compactMap(LibraryEntry.init))
            if providersCurrent { DiskCache.write(collection.raw, name: cacheName("addons")) }
            if let data = try? JSONSerialization.data(withJSONObject: merged) {
                DiskCache.write(data, name: cacheName("library"))
            }
            errorMessage = nil
            mergeFavoritesIntoMyList()
            retryPendingCloses()
        } catch let error as StremioError where error.isSessionExpired {
            guard activeProfileId == profileId, authKey == key else { return }
            endSession()   // the sign-in screen says so (`signedOutProfile`)
        } catch {
            guard activeProfileId == profileId, authKey == key else { return }
            if addons.isEmpty { errorMessage = error.localizedDescription }
        }
    }

    func refreshLibrary() async {
        let profileId = activeProfileId
        guard let key = authKey, let items = try? await StremioAPI.libraryItems(authKey: key),
              activeProfileId == profileId, authKey == key else { return }
        let merged = keepingNewer(items)
        setLibrary(merged.compactMap(LibraryEntry.init))
        if let data = try? JSONSerialization.data(withJSONObject: merged) {
            DiskCache.write(data, name: cacheName("library"))
        }
    }

    /// A fetched library, except where this device already has a newer copy of an entry (a progress
    /// save that landed after the fetch began, or one still on its way), so a refresh never moves
    /// Continue Watching or a resume point backward. Entries only this device has so far are kept too.
    private func keepingNewer(_ fetched: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<String>()
        var out = fetched.map { raw -> [String: Any] in
            guard let id = raw["_id"] as? String else { return raw }
            seen.insert(id)
            guard let local = libraryById[id], let localTime = local.mtime, isOursToKeep(local) else { return raw }
            let fetchedTime = (raw["_mtime"] as? String).flatMap(ISODate.parse) ?? .distantPast
            return localTime > fetchedTime ? local.raw : raw
        }
        out += library.filter { !seen.contains($0.id) && isOursToKeep($0) }.map(\.raw)
        return out
    }

    /// This device's copy of an item counts only while its save is on the way or once Stremio confirmed it.
    /// A change that failed (or another account's leftovers) gives way to what Stremio has.
    private func isOursToKeep(_ entry: LibraryEntry) -> Bool {
        guard let key = authKey else { return false }
        return writes.shouldKeep(.init(session: key, profile: activeProfileId, title: entry.id),
                                 stamp: entry.raw["_mtime"] as? String)
    }

    // MARK: Library views

    func entry(for id: String) -> LibraryEntry? {
        libraryById[id]
    }

    /// Catalogs shown as rows on Home, in addon order.
    var boardCatalogs: [(addon: AddonDescriptor, catalog: ManifestCatalog)] {
        addons.flatMap { addon in
            addon.manifest.catalogs.filter { $0.isBoard && !$0.isSports }.map { (addon: addon, catalog: $0) }
        }
    }

    /// True when some addon has a Movies or TV Shows list Discover can open for this type.
    func canDiscover(_ type: String) -> Bool {
        addons.contains { $0.manifest.catalogs.contains { $0.type == type && $0.isDiscoverable } }
    }

    /// Sports catalogs for the Live Sports section: one of each (the same addon installed twice
    /// lists them twice), with "Live Now" lists first.
    var sportsCatalogs: [(addon: AddonDescriptor, catalog: ManifestCatalog)] {
        var seen = Set<String>()
        var live: [(addon: AddonDescriptor, catalog: ManifestCatalog)] = []
        var others: [(addon: AddonDescriptor, catalog: ManifestCatalog)] = []
        for addon in addons {
            for catalog in addon.manifest.catalogs where catalog.isBoard && catalog.isSports {
                // The provider is part of the key: two providers can both call their list "live".
                let key: String = addon.manifest.id + "|" + catalog.type + "|" + catalog.id
                guard seen.insert(key).inserted else { continue }
                if catalog.isLiveNow { live.append((addon: addon, catalog: catalog)) }
                else { others.append((addon: addon, catalog: catalog)) }
            }
        }
        return live + others
    }

    // MARK: Writing to the library

    /// Puts a written entry into the shown library, unless it belongs to a profile that's no longer active.
    private func replaceLocal(_ raw: [String: Any], profileId: String? = nil) {
        if let profileId, profileId != activeProfileId { return }
        guard let entry = LibraryEntry(raw) else { return }
        var entries = library
        if let i = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[i] = entry
        } else {
            entries.append(entry)
        }
        setLibrary(entries)
    }

    /// Runs library writes one after another so a periodic save and a close never race.
    private func enqueue(account: SyncAccount? = nil, itemId: String? = nil,
                         onFailure: (@MainActor () -> Void)? = nil,
                         _ work: @escaping @MainActor (_ key: String, _ profileId: String?) async throws -> Void) {
        guard let key = account?.key ?? authKey else { return }
        let profileId = account != nil ? account?.profileId : activeProfileId
        let write = itemId.map { LibraryWriteState.Key(session: key, profile: profileId, title: $0) }
        if let write { writes.begin(write) }
        let previous = syncChains[key]
        syncChains[key] = Task { @MainActor [weak self] in
            await previous?.value
            if self?.ownsSession(key, profileId: profileId) == true {
                for attempt in 0..<3 {
                    guard self?.ownsSession(key, profileId: profileId) == true else { break }
                    do {
                        try await work(key, profileId)
                        break
                    } catch let error as StremioError where attempt < 2 && account == nil &&
                            StremioAPI.isWatcherKey(key) && error.isConflict {
                        continue // Read again and reapply the user's change to the new revision.
                    } catch {
                        if self?.ownsSession(key, profileId: profileId) == true {
                            onFailure?()
                            if StremioAPI.isWatcherKey(key), self?.activeProfileId == profileId,
                               let api = error as? StremioError, case let .api(_, code) = api, code == 2 {
                                self?.notice = "Watcher could not save this item. Check its provider and title ID."
                            }
                        }
                        break
                    }
                }
            }
            if let write { self?.writes.end(write) }
        }
    }

    /// Pulls the account's newest copy first so changes from other devices aren't overwritten.
    private func latestRaw(key: String, profileId: String?, seed: LibrarySeed) async throws -> [String: Any] {
        let remote = try await StremioAPI.libraryItems(authKey: key, ids: [seed.id]).first
        guard ownsSession(key, profileId: profileId) else { throw CancellationError() }
        // The on-screen library is only a stand-in when it belongs to the same profile; otherwise
        // another profile's watch history would be written into this account.
        let local = profileId == activeProfileId && !StremioAPI.isWatcherKey(key) ? entry(for: seed.id)?.raw : nil
        return remote ?? local
            ?? LibraryEntry.newRaw(id: seed.id, type: seed.type, name: seed.name, poster: seed.poster)
    }

    func toggleLibrary(_ seed: LibrarySeed) {
        let adding = !(entry(for: seed.id)?.isInLibrary ?? false)
        // Removed on purpose: never add it back from the old Favorites list.
        if !adding { dropFavorite(seed.id, profile: activeProfileId) }
        // Update the screen right away, then sync.
        let base = entry(for: seed.id)?.raw
            ?? LibraryEntry.newRaw(id: seed.id, type: seed.type, name: seed.name, poster: seed.poster)
        let profileAtStart = activeProfileId
        replaceLocal(ProgressRules.setInLibrary(base, adding, kickoff: seed.kickoff))
        enqueue(itemId: seed.id, onFailure: { [weak self] in
            // Stremio never got it: put the button back the way it was and say so.
            guard let self else { return }
            self.replaceLocal(base, profileId: profileAtStart)
            if self.activeProfileId == profileAtStart {
                self.notice = "Couldn't update My List. Check your connection and try again."
            }
        }) { [weak self] key, profileId in
            guard let self else { return }
            let latest = try await self.latestRaw(key: key, profileId: profileId, seed: seed)
            let updated = ProgressRules.setInLibrary(latest, adding, kickoff: seed.kickoff)
            try await StremioAPI.putLibraryItems(authKey: key, [updated])
            guard self.ownsSession(key, profileId: profileId) else { return }
            self.confirm(updated, key: key, profileId: profileId)
            self.replaceLocal(updated, profileId: profileId)
        }
    }

    func dismissFromContinueWatching(_ entry: LibraryEntry) {
        let updated = ProgressRules.dismissFromContinueWatching(entry.raw)
        let profileAtStart = activeProfileId
        replaceLocal(updated)
        enqueue(itemId: entry.id, onFailure: { [weak self] in
            guard let self else { return }
            self.replaceLocal(entry.raw, profileId: profileAtStart)
            if self.activeProfileId == profileAtStart {
                self.notice = "Couldn't remove that from Continue Watching. Try again."
            }
        }) { [weak self] key, profileId in
            guard let self else { return }
            let latest = try await self.latestRaw(key: key, profileId: profileId, seed: LibrarySeed(entry.asMeta))
            // The tile could be stale if another device moved to a different episode.
            if (LibraryEntry(latest)?.videoId ?? entry.id) != (entry.videoId ?? entry.id) {
                self.replaceLocal(latest, profileId: profileId)
                if self.activeProfileId == profileId { self.notice = "The episode changed. Your newer progress was kept." }
                return
            }
            let fresh = ProgressRules.dismissFromContinueWatching(latest)
            try await StremioAPI.putLibraryItems(authKey: key, [fresh])
            guard self.ownsSession(key, profileId: profileId) else { return }
            self.confirm(fresh, key: key, profileId: profileId)
            self.replaceLocal(fresh, profileId: profileId)
        }
    }

    // The latest close for each title, plus earlier closes of the same title that never reached the
    // account (two offline sessions in a row). Never store a login token here.
    private struct PendingClose: Codable {
        /// An earlier close still waiting: its watched time and episode are applied first, in order.
        struct Carried: Codable {
            var video: String
            let position, duration, watched: UInt64
            let next: String?
            let revision: Int
            let date: Date
            let reset: Bool
            var expected: Data?
        }
        let owner: String
        let seed: LibrarySeed
        var video: String
        let position, duration, watched: UInt64
        let next: String?
        let revision: Int
        let date: Date
        let reset: Bool
        var expected: Data? = nil
        var carried: [Carried]? = nil

        var asCarried: Carried {
            Carried(video: video, position: position, duration: duration, watched: watched, next: next,
                    revision: revision, date: date, reset: reset, expected: expected)
        }

        static func fingerprint(_ key: String) -> String {
            Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        }
        static func name(_ profile: String) -> String { "watcher.pendingCloses.v1." + profile }
        static func read(_ profile: String) -> [String: PendingClose] {
            guard let data = UserDefaults.standard.data(forKey: name(profile)) else { return [:] }
            return (try? JSONDecoder().decode([String: PendingClose].self, from: data)) ?? [:]
        }
        static func clear(_ profile: String) { UserDefaults.standard.removeObject(forKey: name(profile)) }
        static func write(_ items: [String: PendingClose], _ profile: String) {
            if items.isEmpty { clear(profile) }
            else if let data = try? JSONEncoder().encode(items) {
                UserDefaults.standard.set(data, forKey: name(profile))
            }
        }
        func store(_ profile: String) {
            var items = Self.read(profile)
            var entry = self
            if let old = items[seed.id] {
                if old.revision > revision { return }
                // A newer close replaces an unsent one: the older one rides along instead of being lost.
                entry.carried = old.revision < revision ? (old.carried ?? []) + [old.asCarried] : (carried ?? old.carried)
            }
            items[seed.id] = entry
            Self.write(items, profile)
        }
        /// An upload of `revision` reached the account: it and every close it carried are done.
        static func acknowledge(_ profile: String, _ title: String, _ revision: Int) {
            var items = read(profile)
            guard var entry = items[title] else { return }
            if entry.revision == revision {
                items[title] = nil
            } else if let carried = entry.carried, carried.contains(where: { $0.revision <= revision }) {
                entry.carried = carried.filter { $0.revision > revision }
                items[title] = entry
            } else { return }
            write(items, profile)
        }
        static func remove(_ profile: String, _ title: String, _ revision: Int) {
            var items = read(profile)
            guard items[title]?.revision == revision else { return }
            items[title] = nil
            write(items, profile)
        }
    }

    /// An episode its addon renamed: closes still waiting under the old id follow the resume marker to the
    /// new one (call after `LocalResume.move`). If the new id already had a newer save, the marker stayed
    /// there and the old close is left to be dropped as superseded.
    func movePendingCloses(from old: String, to new: String, profile: String?) {
        guard let profile, old != new else { return }
        var items = PendingClose.read(profile)
        var changed = false
        for (title, var entry) in items {
            var touched = false
            if entry.video == old, LocalResume.save(for: new, profile: profile)?.pendingRevision == entry.revision {
                entry.video = new
                touched = true
            }
            if let carried = entry.carried, carried.contains(where: { $0.video == old }) {
                entry.carried = carried.map { var c = $0; if c.video == old { c.video = new }; return c }
                touched = true
            }
            if touched { items[title] = entry; changed = true }
        }
        if changed { PendingClose.write(items, profile) }
    }

    @ObservationIgnored private var submittingCloses: Set<Int> = []
    @ObservationIgnored private var retryTimer: Task<Void, Never>?

    private func scheduleCloseRetry() {
        guard retryTimer == nil else { return }
        retryTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(90))
            self?.retryTimer = nil
            self?.retryPendingCloses()
        }
    }

    func retryPendingCloses() {
        guard let account = currentAccount, let profile = account.profileId, NetworkStatus.shared.isOnline,
              UserDefaults.standard.bool(forKey: Pref.syncProgress) else { return }
        for close in PendingClose.read(profile).values {
            guard !submittingCloses.contains(close.revision) else { continue }
            // (Older versions kept the session's own mark here.)
            guard close.owner == account.owner || close.owner == PendingClose.fingerprint(account.key),
                  LocalResume.save(for: close.video, profile: profile)?.pendingRevision == close.revision else {
                PendingClose.remove(profile, close.seed.id, close.revision)
                continue
            }
            saveProgress(account: account, seed: close.seed, videoId: close.video,
                         positionMs: close.position, durationMs: close.duration, watchedMs: close.watched,
                         closing: true, nextVideoId: close.next, revision: close.revision,
                         sampledAt: close.date, resetToStart: close.reset)
        }
    }

    /// Writes progress to the account the video started on. A failed write is retried
    /// (after 5, 20 and 45 seconds) so a network blip doesn't lose it; if the final save still
    /// fails, this device's own resume point is used next time instead of Stremio's older one.
    /// `revision` is the number given to this save on the device: Stremio's answer clears the device's
    /// "not yet in Stremio" mark only for that save or an older one, never a newer close.
    /// `sampledAt` is when this progress was taken: it's what Stremio's "last watched" gets, however
    /// late the upload lands, so a delayed older save never looks newer than a later close.
    /// `resetToStart`: the viewer went back to the beginning and closed there; the old position is cleared.
    /// When the session ended while the video played, the close waits on this device for the next sign-in.
    func saveProgress(account original: SyncAccount, seed: LibrarySeed, videoId: String, positionMs: UInt64, durationMs: UInt64,
                      watchedMs: UInt64, closing: Bool, nextVideoId: String?, revision: Int, sampledAt: Date,
                      resetToStart: Bool = false) {
        guard UserDefaults.standard.bool(forKey: Pref.syncProgress) else { return }
        let account: SyncAccount
        let signedIn: Bool
        switch standing(of: original) {
        case .signedIn(let now): account = now; signedIn = true
        case .signedOut: account = original; signedIn = false
        case .gone: return
        }
        if closing, let profile = account.profileId {
            guard submittingCloses.insert(revision).inserted else { return }
            if PendingClose.read(profile)[seed.id]?.revision != revision {
                PendingClose(owner: account.owner, seed: seed, video: videoId,
                             position: positionMs, duration: durationMs, watched: watchedMs,
                             next: nextVideoId, revision: revision, date: sampledAt, reset: resetToStart).store(profile)
            }
        }
        if !signedIn || (closing && !NetworkStatus.shared.isOnline && account.profileId != nil) {
            submittingCloses.remove(revision)
            return // The connectivity observer, next launch or next sign-in replays the persisted close.
        }
        // Written down until an upload arrives with it: what a failed save leaves, the next one takes along.
        // (A close keeps its own watched time in PendingClose.)
        if !closing { LocalResume.owe(watchedMs, for: videoId, profile: account.profileId) }
        enqueue(account: account, itemId: seed.id) { [weak self] key, profileId in
            guard let self else { return }
            defer { if closing { self.submittingCloses.remove(revision) } }
            func confirmed() {
                LocalResume.confirm(videoId, profile: profileId, revision: revision)
                if closing, let profileId {
                    for c in PendingClose.read(profileId)[seed.id]?.carried ?? [] where c.revision < revision {
                        LocalResume.confirm(c.video, profile: profileId, revision: c.revision)
                    }
                    PendingClose.acknowledge(profileId, seed.id, revision)
                }
            }
            var attempt = 0
            // This progress's own watch time, in whole milliseconds as the server keeps it.
            let mine = ProgressRules.milliseconds(ISODate.parse(ISODate.string(sampledAt)) ?? sampledAt)
            // What the last try was going to save: on a retry, finding exactly that on the server means
            // it landed and only its answer was lost.
            var expected: [String: Any]?
            // The written-down watched time the last try took along, by video.
            var owed: [String: UInt64] = [:]
            if closing, let profileId, let saved = PendingClose.read(profileId)[seed.id],
               saved.revision == revision, let data = saved.expected {
                expected = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                owed = (expected?["owed"] as? [String: NSNumber])?.mapValues(\.uint64Value) ?? [:]
            }
            /// The written-down minutes of a video, once per try.
            func takeOwed(_ video: String) -> UInt64 {
                guard owed[video] == nil else { return 0 }
                let ms = LocalResume.owed(for: video, profile: profileId)
                owed[video] = ms
                return ms
            }
            func settleOwed() {
                for (video, ms) in owed { LocalResume.settle(ms, for: video, profile: profileId) }
            }
            while true {
                guard self.ownsSession(key, profileId: profileId),
                      UserDefaults.standard.bool(forKey: Pref.syncProgress) else { return }
                if closing, let profileId {
                    guard PendingClose.read(profileId)[seed.id]?.revision == revision,
                          LocalResume.save(for: videoId, profile: profileId)?.pendingRevision == revision else { return }
                }
                do {
                    // Checked after every read, on the first try and on retries.
                    let latest = try await self.latestRaw(key: key, profileId: profileId, seed: seed)
                    // An earlier try landed: not applied twice, so its watch time isn't counted twice. Judged
                    // by the playback state it was saving, not by time alone: a periodic save taken in the
                    // same millisecond as this close is a different write, and a My List change elsewhere
                    // doesn't count either.
                    if let expected, ProgressRules.sameProgress(latest, as: expected) {
                        self.replaceLocal(latest, profileId: profileId)
                        settleOwed()
                        confirmed()
                        return
                    }
                    // Someone watched on another device after this progress was taken (a rewind, or the
                    // next episode): their episode and position stand. This device's older save gives way.
                    // Removed from Continue Watching after this was watched: it stays removed. (Dismissing
                    // leaves lastWatched alone, so it needs its own time.)
                    let dismissed = ProgressRules.dismissedAt(latest).map(ProgressRules.milliseconds)
                    if let server = ProgressRules.lastWatched(latest).map(ProgressRules.milliseconds), server > mine {
                        self.replaceLocal(latest, profileId: profileId)
                        if !closing { LocalResume.settle(watchedMs, for: videoId, profile: profileId) }
                        confirmed()
                        return
                    }
                    if let dismissed, dismissed > mine {
                        self.replaceLocal(latest, profileId: profileId)
                        if !closing { LocalResume.settle(watchedMs, for: videoId, profile: profileId) }
                        confirmed()
                        return
                    }
                    // Earlier offline closes of this title go first, in order, each with its own episode, so
                    // two sessions' watched time both count (and a series still advances episode by episode).
                    // One that already landed (only its answer was lost) is never applied twice.
                    var base = latest
                    owed = [:]
                    if closing, let profileId, let entry = PendingClose.read(profileId)[seed.id], entry.revision == revision {
                        var carried = entry.carried ?? []
                        if let landed = carried.lastIndex(where: { c in
                            c.expected.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                                .map { ProgressRules.sameProgress(latest, as: $0) } ?? false
                        }) { carried.removeFirst(landed + 1) }
                        for c in carried where dismissed.map({ ProgressRules.milliseconds(c.date) > $0 }) ?? true {
                            base = ProgressRules.apply(to: base, videoId: c.video, positionMs: c.position,
                                                       durationMs: c.duration, watchedMs: c.watched &+ takeOwed(c.video), closing: true,
                                                       nextVideoId: c.next, watchedAt: c.date, resetToStart: c.reset)
                        }
                    }
                    // Applied on top of the latest copy, so a My List change made elsewhere survives.
                    let updated = ProgressRules.apply(to: base, videoId: videoId, positionMs: positionMs,
                                                      durationMs: durationMs,
                                                      watchedMs: (closing ? watchedMs : 0) &+ takeOwed(videoId),
                                                      closing: closing, nextVideoId: nextVideoId,
                                                      watchedAt: sampledAt, resetToStart: resetToStart)
                    if closing, let profileId {
                        guard var pending = PendingClose.read(profileId)[seed.id], pending.revision == revision,
                              LocalResume.save(for: videoId, profile: profileId)?.pendingRevision == revision else { return }
                        pending.expected = try JSONSerialization.data(withJSONObject: ["state": updated["state"] ?? [:], "owed": owed])
                        pending.store(profileId)
                    }
                    expected = updated
                    try await StremioAPI.putLibraryItems(authKey: key, [updated])
                    guard self.ownsSession(key, profileId: profileId) else { return }
                    self.confirm(updated, key: key, profileId: profileId)
                    self.replaceLocal(updated, profileId: profileId)
                    settleOwed()
                    confirmed()
                    return
                } catch {
                    guard self.ownsSession(key, profileId: profileId) else { return }
                    if StremioAPI.isWatcherKey(key), let api = error as? StremioError,
                       case let .api(message, code) = api, code == 2 || code == 8 {
                        if let profileId, closing { PendingClose.remove(profileId, seed.id, revision) }
                        if self.activeProfileId == profileId { self.notice = message }
                        throw error
                    }
                    attempt += 1
                    if (error as? StremioError)?.isSessionExpired == true || attempt > 3 {
                        if closing && (error as? StremioError)?.isSessionExpired != true { self.scheduleCloseRetry() }
                        throw error
                    }
                    if StremioAPI.isWatcherKey(key), (error as? StremioError)?.isConflict == true { continue }
                    if !NetworkStatus.shared.isOnline { return }
                    try? await Task.sleep(for: .seconds(5 * attempt * attempt))
                }
            }
        }
    }

    /// Where Play starts `target`, in seconds: its saved position when Resume Where I Left Off is on and
    /// the position is usable (not past the credits), else 0. The Play/Resume label asks the same question.
    func startPosition(for target: StreamTarget, restart: Bool = false, includeLocal: Bool = true) -> Double {
        guard !target.meta.isLive, !restart, UserDefaults.standard.bool(forKey: Pref.resumeAutomatically) else { return 0 }
        return savedPosition(for: target, includeLocal: includeLocal) ?? 0
    }

    /// The saved position for `target`, whatever the Resume setting says (the stream picker offers it as a
    /// switch). An episode the addon renamed is looked up under its current id first, then its old one.
    /// Live channels and games never have one: the same check Instant Play makes.
    func savedPosition(for target: StreamTarget, includeLocal: Bool = true) -> Double? {
        guard !target.meta.isLive else { return nil }
        return resumePosition(itemId: target.meta.id, videoIds: target.resumeLookupIds, includeLocal: includeLocal)
    }

    func resumePosition(itemId: String?, videoId: String, includeLocal: Bool = true) -> Double? {
        resumePosition(itemId: itemId, videoIds: [videoId], includeLocal: includeLocal)
    }

    /// Where to resume a video: the synced position if Stremio's library is on this video, else the local one.
    /// `videoIds` are the video's names, newest first (an episode the addon renamed has two): this device's
    /// save under the newest name is the latest one, even if it's earlier in the video (a rewind).
    /// `includeLocal: false` ignores this device's own resume points (Next Episode starts at the beginning
    /// unless Stremio itself has that episode in progress).
    func resumePosition(itemId: String?, videoIds: [String], includeLocal: Bool = true) -> Double? {
        let profile = activeProfileId
        let syncing = UserDefaults.standard.bool(forKey: Pref.syncProgress)
        // This device's newest save under any of the video's names. A finish counts as a save, so an
        // older spot under another name never comes back.
        let newest = includeLocal ? LocalResume.newest(of: videoIds, profile: profile) : nil
        let local = newest?.save.position.flatMap { ProgressRules.resumable(seconds: $0) ? $0 : nil }
        let server: LibraryEntry? = itemId.flatMap { id in
            entry(for: id).flatMap { videoIds.contains($0.videoId ?? id) ? $0 : nil }
        }
        // Progress sync off: Watcher isn't updating Stremio, so this device's newest save is the record,
        // even a finish (start from the beginning). Stremio is only asked when this device has none.
        if !syncing, newest != nil { return local }
        // A save Stremio hasn't confirmed yet (still uploading, or the upload failed) is the newest,
        // unless another device has saved to Stremio since.
        if let newest, newest.save.isPending {
            let serverIsNewer = server?.lastWatched.map { $0 > (newest.save.savedAt ?? .distantFuture) } ?? false
            if !serverIsNewer { return local }
        }
        if let e = server, ProgressRules.resumable(milliseconds: e.timeOffset), !ProgressRules.pastCredits(e.timeOffset, duration: e.duration) {
            return e.resumeSeconds
        }
        // With progress sync on, Stremio is the record for its titles: an old on-device position for
        // an episode Stremio has moved past (opened by hand later) isn't resumed. Local points are
        // for local files and for when sync is off.
        guard includeLocal, itemId == nil || !syncing else { return nil }
        return local
    }
}

extension AppModel {
    // Preserve other devices' fields and mark only the current library entry.
    func markFinished(_ entry: LibraryEntry) {
        let original = activeProfileId
        let seed = LibrarySeed(entry.asMeta)
        enqueue(itemId: seed.id, onFailure: { [weak self] in
            if self?.activeProfileId == original { self?.notice = "Couldn’t mark as watched. Please retry." }
        }) { [weak self] key, profile in
            guard let self else { return }
            let raw = try await self.latestRaw(key: key, profileId: profile, seed: seed)
            var item = ProgressRules.dismissFromContinueWatching(raw)
            var state = item["state"] as? [String: Any] ?? [:]
            guard (state["video_id"] as? String ?? entry.id) == (entry.videoId ?? entry.id) else {
                if self.activeProfileId == profile { self.notice = "This episode changed. Refresh and try again." }
                return
            }
            state["flaggedWatched"] = 1
            state["timesWatched"] = max(1, (state["timesWatched"] as? NSNumber)?.intValue ?? 0)
            state["lastWatched"] = item["_mtime"]
            item["state"] = state
            try await StremioAPI.putLibraryItems(authKey: key, [item])
            guard self.ownsSession(key, profileId: profile) else { return }
            self.confirm(item, key: key, profileId: profile)
            self.replaceLocal(item, profileId: profile)
            // Finished on this device too, and nothing left waiting for Stremio.
            LocalResume.record(nil, for: entry.videoId ?? entry.id, profile: profile, pending: false)
        }
    }
}
