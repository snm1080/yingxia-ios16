import Foundation

/// Search terms are separate from playback history and remain portable in settings backups.
public enum MusicSearchHistory {
    public static let defaultsKey = "musicSearchHistory"
    public static let limit = 30

    public static func load(_ defaults: UserDefaults = .standard) -> [String] {
        var seen = Set<String>()
        return Array((defaults.stringArray(forKey: defaultsKey) ?? []).compactMap { term in
            let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
            return !term.isEmpty && seen.insert(key(term)).inserted ? term : nil
        }.prefix(limit))
    }

    @discardableResult public static func record(_ term: String, defaults: UserDefaults = .standard) -> [String] {
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return load(defaults) }
        var history = load(defaults).filter { key($0) != key(term) }
        history.insert(term, at: 0); history = Array(history.prefix(limit))
        defaults.set(history, forKey: defaultsKey)
        return history
    }

    public static func clear(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: defaultsKey) }

    private static func key(_ term: String) -> String {
        term.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
