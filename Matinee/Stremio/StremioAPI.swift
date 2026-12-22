import Foundation

enum StremioError: LocalizedError {
    case api(String, code: Int)
    case badResponse
    case notSignedIn

    var isConflict: Bool {
        if case .api(_, code: 10) = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case let .api(message, _): return message
        case .badResponse: return "Stremio sent an unexpected response."
        case .notSignedIn: return "You're signed out."
        }
    }

    /// The server answered, and the answer was no (rather than a connection problem or a garbled reply).
    var isRefusal: Bool {
        if case .api = self { return true }
        return false
    }

    /// Stremio's API answers a dead session with code 1 ("Session does not exist").
    var isSessionExpired: Bool {
        if case let .api(message, code) = self {
            return code == 1 || message.localizedCaseInsensitiveContains("session")
        }
        return false
    }
}

/// Stremio's account API, matching stremio-core (types/api/request.rs):
/// every call is a POST to https://api.strem.io/api/<method> and answers {"result": …} or {"error": {message, code}}.
enum StremioAPI {
    static let apiBase = URL(string: "https://api.strem.io/api/")!
    static let linkBase = URL(string: "https://link.stremio.com/api/v2/")!
    /// Watcher's own accounts answer the same calls in the same shape (accounts-server/worker.js).
    /// Their auth keys start with "w1_", so every call that carries one goes there.
    static let watcherBase = URL(string: "https://watcher-accounts.danielayala.workers.dev/api/")!

    static func isWatcherKey(_ key: String?) -> Bool { key?.hasPrefix("w1_") == true }

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: Transport

    private static func call(_ method: String, _ body: [String: Any], base: URL? = nil) async throws -> Any {
        let base = base ?? (isWatcherKey(body["authKey"] as? String) ? watcherBase : apiBase)
        var request = URLRequest(url: base.appendingPathComponent(method))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await session.data(for: request)
        return try unwrap(data)
    }

    private static func unwrap(_ data: Data) throws -> Any {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StremioError.badResponse
        }
        if let err = root["error"] as? [String: Any] {
            let message = err["message"] as? String ?? "Stremio returned an error."
            let code = (err["code"] as? NSNumber)?.intValue ?? 0
            throw StremioError.api(message, code: code)
        }
        if let err = root["error"] as? String {
            throw StremioError.api(err, code: 0)
        }
        guard let result = root["result"] else { throw StremioError.badResponse }
        return result
    }

    // MARK: Auth

    struct Account {
        let authKey: String
        let email: String?
    }

    /// `email` is the one typed to sign in, for an answer that leaves it out.
    private static func account(from result: Any, email: String? = nil) throws -> Account {
        guard let dict = result as? [String: Any], let key = dict["authKey"] as? String else {
            throw StremioError.badResponse
        }
        let user = dict["user"] as? [String: Any]
        return Account(authKey: key, email: user?["email"] as? String ?? email)
    }

    static func login(email: String, password: String) async throws -> Account {
        let result = try await call("login", ["type": "Login", "email": email, "password": password, "facebook": false])
        return try account(from: result, email: email)
    }

    /// Creates a Watcher account (no Stremio needed). It starts with Cinemeta and OpenSubtitles.
    static func registerWatcher(email: String, password: String) async throws -> Account {
        let result = try await call("register", ["email": email, "password": password], base: watcherBase)
        return try account(from: result, email: email)
    }

    static func loginWatcher(email: String, password: String) async throws -> Account {
        let result = try await call("login", ["email": email, "password": password], base: watcherBase)
        return try account(from: result, email: email)
    }

    /// Ends every other session of this Watcher account (other phones, tablets, TVs, the web); this one stays.
    static func signOutOtherWatcherSessions(authKey: String) async throws {
        guard isWatcherKey(authKey) else { return }
        _ = try await call("logoutOthers", ["authKey": authKey])
    }

    /// Permanently deletes a Watcher account with its library and addons.
    static func deleteWatcherAccount(authKey: String) async throws {
        guard isWatcherKey(authKey) else { return }
        _ = try await call("deleteAccount", ["authKey": authKey])
    }

    static func loginWithToken(_ token: String) async throws -> Account {
        let result = try await call("loginWithToken", ["type": "LoginWithToken", "token": token])
        return try account(from: result)
    }

    /// The account's email; nil when it has none.
    static func getUserEmail(authKey: String) async throws -> String? {
        let result = try await call("getUser", ["type": "GetUser", "authKey": authKey])
        guard let user = result as? [String: Any] else { throw StremioError.badResponse }
        return user["email"] as? String
    }

    static func logout(authKey: String) async {
        _ = try? await call("logout", ["type": "Logout", "authKey": authKey])
    }

    // MARK: Sign in with a code (link.stremio.com)

    struct LinkCode {
        let code: String
        let link: URL?
    }

    static func createLinkCode() async throws -> LinkCode {
        var comps = URLComponents(url: linkBase.appendingPathComponent("create"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "type", value: "Create")]
        let (data, _) = try await session.data(from: comps.url!)
        guard let dict = try unwrap(data) as? [String: Any], let code = dict["code"] as? String else {
            throw StremioError.badResponse
        }
        return LinkCode(code: code, link: (dict["link"] as? String).flatMap(URL.init(string:)))
    }

    /// Waits until a code is approved and returns the auth key; nil once it's `lifetime` seconds old. A check that
    /// doesn't get through (approving it in Safari puts the app in the background, which ends its requests) says
    /// nothing about the code: it's kept until Stremio has answered.
    static func approval(of code: LinkCode, lifetime: TimeInterval = 300, every seconds: Double = 3) async throws -> String? {
        let expires = Date().addingTimeInterval(lifetime)
        while true {
            try await Task.sleep(for: .seconds(seconds))
            do {
                if let key = try await readLinkCode(code.code) { return key }
            } catch { continue }
            if Date() >= expires { return nil }
        }
    }

    /// Returns the auth key once the code has been approved, or nil while it's still waiting.
    private static func readLinkCode(_ code: String) async throws -> String? {
        var comps = URLComponents(url: linkBase.appendingPathComponent("read"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "type", value: "Read"), URLQueryItem(name: "code", value: code)]
        let (data, _) = try await session.data(from: comps.url!)
        do {
            let result = try unwrap(data)
            return (result as? [String: Any])?["authKey"] as? String
        } catch let error as StremioError where error.isRefusal {
            // "not approved yet" comes back as an API error; keep polling.
            return nil
        }
    }

    // MARK: Addons

    /// Returns the raw JSON of the addon collection plus the decoded addons.
    static func addonCollection(authKey: String) async throws -> (raw: Data, addons: [AddonDescriptor]) {
        let result = try await call("addonCollectionGet", ["type": "AddonCollectionGet", "authKey": authKey, "update": true])
        let raw = try JSONSerialization.data(withJSONObject: result)
        return (raw, decodeAddons(raw))
    }

    /// The collection's addons exactly as stored, so a change keeps every field the server sent.
    static func addonDescriptors(authKey: String) async throws -> (items: [[String: Any]], stamp: String) {
        let result = try await call("addonCollectionGet", ["type": "AddonCollectionGet", "authKey": authKey, "update": true])
        guard let raw = result as? [String: Any], let list = raw["addons"] as? [[String: Any]],
              let stamp = raw["lastModified"] as? String else { throw StremioError.badResponse }
        return (list, stamp)
    }

    static func setAddons(authKey: String, _ addons: [[String: Any]], stamp: String) async throws {
        _ = try await call("addonCollectionSet", ["type": "AddonCollectionSet", "authKey": authKey, "addons": addons, "lastModified": stamp])
    }

    static func decodeAddons(_ raw: Data) -> [AddonDescriptor] {
        struct AddonCollection: Decodable {
            let addons: [AddonDescriptor]
            enum CodingKeys: String, CodingKey { case addons }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                addons = c.lossyArray(AddonDescriptor.self, .addons)
            }
        }
        return (try? JSONDecoder().decode(AddonCollection.self, from: raw))?.addons ?? []
    }

    // MARK: Library (datastore, collection "libraryItem")

    static func libraryItems(authKey: String, ids: [String] = []) async throws -> [[String: Any]] {
        let result = try await call("datastoreGet", [
            "authKey": authKey,
            "collection": "libraryItem",
            "ids": ids,
            "all": ids.isEmpty,
        ])
        return result as? [[String: Any]] ?? []
    }

    static func putLibraryItems(authKey: String, _ items: [[String: Any]]) async throws {
        let result = try await call("datastorePut", [
            "authKey": authKey,
            "collection": "libraryItem",
            "changes": items,
        ])
        if isWatcherKey(authKey), (result as? [String: Any])?["success"] as? Bool != true {
            throw StremioError.badResponse
        }
    }
}
