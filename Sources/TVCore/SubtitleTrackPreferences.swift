import Foundation

/// The ID is usable only in the current input; the persisted identity deliberately omits it.
public struct SubtitleSemanticTrack: Equatable, Sendable {
    public let id: String
    public let identity: SubtitleTrackIdentity
    public init(id: String, title: String, language: String?, format: String?, rendition: String?) {
        self.id = id
        identity = SubtitleTrackIdentity(title: title, language: language, format: format, rendition: rendition)
    }
}

public struct SubtitleTrackIdentity: Codable, Equatable, Sendable {
    public let title: String
    public let language: String?
    public let format: String?
    public let rendition: String?

    public init(title: String, language: String?, format: String?, rendition: String?) {
        self.title = Self.normalizedTitle(title)
        self.language = Self.normalizedLanguage(language)
        let value = Self.normalized(format)
        self.format = ["hdmv_pgs_subtitle": "pgs", "dvd_subtitle": "vobsub", "subrip": "srt", "webvtt": "vtt"][value ?? ""] ?? value
        self.rendition = Self.normalized(rendition)
    }

    public func match(_ tracks: [SubtitleSemanticTrack]) -> String? {
        let ranked = tracks.compactMap { track -> (String, Int)? in
            let other = track.identity
            guard language == other.language else { return nil }
            // An external request must never attach itself to an unrelated native track while loading.
            if let rendition, let otherRendition = other.rendition, rendition != otherRendition { return nil }
            let sameTitle = !title.isEmpty && title == other.title
            guard sameTitle || language != nil else { return nil }
            return (track.id, (sameTitle ? 100 : 0) + (format != nil && format == other.format ? 20 : 0) +
                (rendition != nil && rendition == other.rendition ? 10 : 0))
        }
        guard let best = ranked.map(\.1).max() else { return nil }
        let matches = ranked.filter { $0.1 == best }
        // Identical labels cannot distinguish two renditions safely; keep the request pending.
        return matches.count == 1 ? matches[0].0 : nil
    }
    private static func normalized(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == nil || value == "" || value == "und" ? nil : value
    }
    private static func normalizedLanguage(_ value: String?) -> String? {
        guard let value = normalized(value)?.replacingOccurrences(of: "_", with: "-") else { return nil }
        return ["chi": "zh", "zho": "zh", "eng": "en", "jpn": "ja", "kor": "ko", "fra": "fr", "fre": "fr", "deu": "de", "ger": "de", "spa": "es"][value] ?? value
    }
    private static func normalizedTitle(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: #"(?i)(?:s\d{1,2}e\d{1,4}|第\s*[0-9一二三四五六七八九十百]+\s*[集话話])"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct SubtitleTrackPreferences: Codable, Equatable, Sendable {
    public enum Choice: Codable, Equatable, Sendable {
        case automatic, off, track(SubtitleTrackIdentity)
        fileprivate func selection(tracks: [SubtitleSemanticTrack]) -> String? {
            switch self { case .automatic: nil; case .off: "no"; case .track(let identity): identity.match(tracks) ?? "no" }
        }
    }
    public var primary: Choice = .automatic
    public var secondary: Choice = .off
    public static let key = "player.subtitleSemanticPair.v1"

    public static func load(scope: String?, defaults: UserDefaults = .standard) -> Self {
        guard let scope, !scope.isEmpty else { return Self() }
        if let data = defaults.data(forKey: key + "." + scope), let value = try? JSONDecoder().decode(Self.self, from: data) { return value }
        // The old AVPlayer record used display name/language and had only a primary slot.
        struct LegacyChoice: Decodable {
            let scope: String; let name: String; let language: String?; let format: String?; let rendition: String?
            // AVPlayer's HLS playlist NAME is not the native codec disposition used here.
            // Preserve its title/language/format while allowing the new track to supply its rendition.
            var identity: SubtitleTrackIdentity { SubtitleTrackIdentity(title: name, language: language, format: format, rendition: nil) }
        }
        enum LegacyPreference: Decodable { case off, track(LegacyChoice) }
        var result = Self()
        if let data = defaults.data(forKey: "player.subtitleChoice.title." + scope),
           let old = try? JSONDecoder().decode(LegacyPreference.self, from: data) {
            switch old { case .off: result.primary = .off; case .track(let choice): result.primary = .track(choice.identity) }
        } else if let data = defaults.data(forKey: "player.subtitleChoice"),
                  let old = try? JSONDecoder().decode(LegacyChoice.self, from: data), old.scope == scope {
            result.primary = .track(old.identity)
        }
        return result
    }
    public func save(scope: String?, defaults: UserDefaults = .standard) {
        guard let scope, !scope.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key + "." + scope)
    }
}

/// Restoration is retried as tracks arrive. A choice made during this input always wins over disk.
public struct SubtitleTrackPreferenceSession: Sendable {
    public private(set) var selection: SubtitleTrackSelection
    private let scope: String?
    private var preferences: SubtitleTrackPreferences
    private var manual: Set<SubtitleTrackSelection.Target> = []

    public init(scope: String?, defaults: UserDefaults = .standard, preserving: SubtitleTrackSelection? = nil) {
        self.scope = scope
        preferences = SubtitleTrackPreferences.load(scope: scope, defaults: defaults)
        selection = preserving ?? SubtitleTrackSelection(primary: preferences.primary.selection(tracks: []), secondary: preferences.secondary.selection(tracks: []))
        if preserving != nil { manual = [.primary, .secondary] }
    }
    public var allowsAutomaticExternalPrimary: Bool {
        preferences.primary == .automatic && selection.primary == nil
    }
    public mutating func restore(tracks: [SubtitleSemanticTrack]) {
        let previous = selection
        var restored = SubtitleTrackSelection(primary: preferences.primary.selection(tracks: tracks), secondary: preferences.secondary.selection(tracks: tracks))
        // Apply explicit in-session choices last, including Off and Automatic.
        for target in SubtitleTrackSelection.Target.allCases where manual.contains(target) {
            restored.select(previous.selection(for: target), for: target)
        }
        selection = restored
    }
    public mutating func select(_ id: String?, for target: SubtitleTrackSelection.Target,
                                tracks: [SubtitleSemanticTrack], defaults: UserDefaults = .standard, remember: Bool = true) {
        let previous = selection
        selection.select(id, for: target)
        manual.insert(target)
        let other: SubtitleTrackSelection.Target = target == .primary ? .secondary : .primary
        if previous.selection(for: other) != selection.selection(for: other) { manual.insert(other) }
        guard remember else { return }
        for slot in SubtitleTrackSelection.Target.allCases where slot == target || previous.selection(for: slot) != selection.selection(for: slot) {
            let choice: SubtitleTrackPreferences.Choice
            switch selection.selection(for: slot) {
            case nil: choice = .automatic
            case "no": choice = .off
            case let id?:
                guard let track = tracks.first(where: { $0.id == id }) else { continue }
                choice = .track(track.identity)
            }
            if slot == .primary { preferences.primary = choice } else { preferences.secondary = choice }
        }
        preferences.save(scope: scope, defaults: defaults)
    }
}
