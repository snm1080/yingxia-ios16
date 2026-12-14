import Foundation

enum MangaReaderMode: String, CaseIterable, Identifiable, Sendable {
    case vertical, leftToRight, rightToLeft
    var id: String { rawValue }
    var paged: Bool { self != .vertical }
}

/// Shared by comic sources and catalog image readers. Old per-book/catalog defaults
/// are used until the user makes a new choice; opening a book does not rewrite them.
enum ReaderModePreferences {
    static let modeKey = "reader.mode"
    static let directionKey = "reader.pageDirection"

    static func mode(in defaults: UserDefaults, fallback: MangaReaderMode) -> MangaReaderMode {
        defaults.string(forKey: modeKey).flatMap(MangaReaderMode.init(rawValue:)) ?? fallback
    }

    static func direction(in defaults: UserDefaults, mode: MangaReaderMode) -> MangaReaderMode {
        if mode.paged { return mode }
        if let saved = defaults.string(forKey: directionKey).flatMap(MangaReaderMode.init(rawValue:)), saved.paged { return saved }
        return .leftToRight
    }

    static func save(_ mode: MangaReaderMode, to defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: modeKey)
        if mode.paged { saveDirection(mode, to: defaults) }
    }

    static func saveDirection(_ mode: MangaReaderMode, to defaults: UserDefaults) {
        guard mode.paged else { return }
        defaults.set(mode.rawValue, forKey: directionKey)
    }
}
