import Foundation
import Observation

/// Which cut of a movie (or episode) a stream is: read from its name, description and file name.
/// Releases with no edition tag are the theatrical cut.
enum Edition: String, Codable, CaseIterable, Identifiable, Sendable {
    case theatrical, unrated, extended, directorsCut, uncut, finalCut, imax

    var id: String { rawValue }

    var label: String {
        switch self {
        case .theatrical: return "Theatrical"
        case .unrated: return "Unrated"
        case .extended: return "Extended"
        case .directorsCut: return "Director's Cut"
        case .uncut: return "Uncut"
        case .finalCut: return "Final Cut"
        case .imax: return "IMAX"
        }
    }

    /// Menu order: the theatrical cut first, then the others.
    private var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// The edition a release name names. When it names two ("Unrated Extended"), the more specific
    /// cut wins: Director's Cut, Final Cut, Extended, Unrated, Uncut, IMAX.
    static func of(text: String) -> Edition {
        let lower = text.lowercased()
        func word(_ pattern: String) -> Bool {
            lower.range(of: "(^|[^a-z0-9])(\(pattern))([^a-z0-9]|$)", options: .regularExpression) != nil
        }
        let sep = "[ ._-]?"
        if word("director'?s?\(sep)(cut|edition)") { return .directorsCut }
        if word("final\(sep)cut") { return .finalCut }
        if word("extended(\(sep)(cut|edition|version))?") { return .extended }
        if word("unrated") { return .unrated }
        if word("uncut|uncensored") { return .uncut }
        if word("imax") { return .imax }
        return .theatrical
    }

    static func of(_ stream: StreamItem) -> Edition {
        cache.withLock { $0[stream.id] } ?? {
            let found = of(text: stream.text { of(text: $0) != .theatrical })
            cache.withLock {
                if $0.count > 3000 { $0.removeAll(keepingCapacity: true) }
                $0[stream.id] = found
            }
            return found
        }()
    }

    private static let cache = LockedBox<[UUID: Edition]>([:])

    /// The menu and automatic playback use the same fallback. An explicit choice, even if
    /// missing from a partial answer, must never silently turn into a different cut.
    static func selection(in available: [Edition], preferred: Edition?) -> Edition? {
        preferred ?? available.min { $0.order < $1.order }
    }

    static func matching(_ streams: [StreamItem], preferred: Edition?) -> [StreamItem] {
        guard let selected = selection(in: available(in: streams), preferred: preferred) else { return [] }
        return streams.filter { of($0) == selected }
    }

    /// The different editions in a list of streams, theatrical first. Empty or one means there's no choice to make.
    static func available(in streams: [StreamItem]) -> [Edition] {
        Set(streams.map { of($0) }).sorted { $0.order < $1.order }
    }
}

/// A value behind a lock, for caches read from more than one thread.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// The version picked for each title ("Unrated" for Step Brothers), kept on this device. A series' choice
/// covers all its episodes. Titles nobody picked for play the theatrical cut when there is one.
@MainActor
@Observable
final class EditionChoice {
    static let shared = EditionChoice()
    private static let storeKey = "watcher.editions"

    private var picks: [String: String]

    private init() {
        picks = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:]
    }

    /// The key a pick is kept under: the title's own id ("tt0838283", "tmdb:603", "kitsu:1376"). An IMDb
    /// episode id ("tt0903747:1:2") counts as its show. Other ids are kept whole: their prefix ("tmdb", "kitsu")
    /// is shared by every title from that addon, so cutting at the first ":" would give them all one pick.
    nonisolated static func titleId(_ id: String) -> String {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].hasPrefix("tt"), Int(parts[1]) != nil, Int(parts[2]) != nil {
            return String(parts[0])
        }
        return id
    }

    func picked(for id: String) -> Edition? {
        picks[Self.titleId(id)].flatMap(Edition.init(rawValue:))
    }

    func pick(_ edition: Edition, for id: String) {
        let key = Self.titleId(id)
        guard picks[key] != edition.rawValue else { return }
        // Trim before writing so dictionary iteration order can never evict the new choice.
        if picks.count >= 500, picks[key] == nil {
            picks = Dictionary(uniqueKeysWithValues: picks.prefix(400).map { ($0.key, $0.value) })
        }
        picks[key] = edition.rawValue
        UserDefaults.standard.set(picks, forKey: Self.storeKey)
    }

    /// The version displayed by the picker. If the saved choice is missing, the picker can
    /// offer an explicit alternative. Automatic selection still waits for the saved cut.
    func current(for id: String, available: [Edition]) -> Edition? {
        let wanted = picked(for: id)
        return Edition.selection(in: available, preferred: wanted.flatMap { available.contains($0) ? $0 : nil })
    }
}
