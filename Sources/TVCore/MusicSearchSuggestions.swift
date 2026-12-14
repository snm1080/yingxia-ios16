import Foundation
import Perception

public struct MusicSuggestion: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case song, artist, album }
    public var kind: Kind
    public var title: String
    public var artist: String
    public var id: String { kind.rawValue + "|" + title.lowercased() + "|" + artist.lowercased() }
    public var searchTerm: String { kind == .song && !artist.isEmpty ? title + " " + artist : title }
    public init(kind: Kind, title: String, artist: String = "") {
        self.kind = kind; self.title = title; self.artist = artist
    }
    /// Keep room for each category even when both providers return many songs.
    public static func merged(_ lists: [[MusicSuggestion]]) -> [MusicSuggestion] {
        var seen = Set<String>(), counts: [Kind: Int] = [:]
        return lists.flatMap { $0 }.filter { item in
            let limit = item.kind == .song ? 6 : 3
            guard counts[item.kind, default: 0] < limit, seen.insert(item.id).inserted else { return false }
            counts[item.kind, default: 0] += 1
            return true
        }
    }
}

public protocol MusicSuggestionSource: Sendable {
    func suggestions(_ query: String) async throws -> [MusicSuggestion]
}

public struct MusicSuggestionProvider: MusicSuggestionSource {
    public enum Source: Sendable { case qq, netease }
    private let source: Source
    private let transport: any MusicTransport
    public init(source: Source, transport: any MusicTransport = URLSessionMusicTransport()) {
        self.source = source; self.transport = transport
    }
    public func suggestions(_ query: String) async throws -> [MusicSuggestion] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        try Task.checkCancellation()
        let url: URL, referer: String
        switch source {
        case .qq:
            url = MusicHTTP.url("https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg", [("key", term), ("format", "json")])
            referer = "https://y.qq.com/"
        case .netease:
            url = MusicHTTP.url("https://music.163.com/api/search/suggest/web", [("s", term), ("limit", "8")])
            referer = "https://music.163.com/"
        }
        let json = try await MusicHTTP.json(transport, MusicHTTP.request(url, timeout: 4, headers: ["Referer": referer]),
                                            timeout: 4, limit: 256_000)
        try Task.checkCancellation()
        switch source {
        case .qq:
            guard json["code"]?.int == 0, let data = json["data"]?.object else {
                throw MusicProviderError.invalidResponse("QQ suggestions unavailable")
            }
            return [("song", MusicSuggestion.Kind.song), ("singer", .artist), ("album", .album)].flatMap { key, kind in
                (data[key]?["itemlist"]?.array ?? []).prefix(6).compactMap { row in
                    Self.item(kind: kind, title: row["name"]?.string, artist: kind == .artist ? "" : row["singer"]?.string)
                }
            }
        case .netease:
            guard json["code"]?.int == 200, let data = json["result"]?.object else {
                throw MusicProviderError.invalidResponse("NetEase suggestions unavailable")
            }
            return [("songs", MusicSuggestion.Kind.song), ("artists", .artist), ("albums", .album)].flatMap { key, kind in
                (data[key]?.array ?? []).prefix(6).compactMap { row in
                    let artists = row["artists"]?.array?.compactMap { $0["name"]?.string }.joined(separator: " / ")
                        ?? row[path: "artist", "name"]?.string
                    return Self.item(kind: kind, title: row["name"]?.string, artist: kind == .artist ? "" : artists)
                }
            }
        }
    }

    private static func item(kind: MusicSuggestion.Kind, title: String?, artist: String?) -> MusicSuggestion? {
        guard let title else { return nil }
        let plain = MusicText.plain(title)
        guard !plain.isEmpty, plain.count <= 200 else { return nil }
        return MusicSuggestion(kind: kind, title: plain, artist: String(MusicText.plain(artist ?? "").prefix(200)))
    }
}

@MainActor @Perceptible public final class MusicSuggestionModel {
    public private(set) var suggestions: [MusicSuggestion] = []
    public private(set) var loading = false
    private let sources: [any MusicSuggestionSource]
    private let debounce: Duration
    private var query = ""
    private var generation = UUID()
    private var task: Task<Void, Never>?

    public init(sources: [any MusicSuggestionSource]? = nil, debounce: Duration = .milliseconds(300)) {
        self.sources = sources ?? [MusicSuggestionProvider(source: .qq), MusicSuggestionProvider(source: .netease)]
        self.debounce = debounce
    }

    /// This draft never reaches MusicSearchModel or search history. Only a UI submission does.
    public func update(_ text: String, active: Bool) {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !term.isEmpty else { cancel(); return }
        guard term != query else { return }
        cancel()
        query = term
        let run = generation, sources = sources, delay = debounce
        loading = true
        task = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == run, !Task.isCancelled else { return }
            await withTaskGroup(of: (Int, [MusicSuggestion]).self) { group in
                for (index, source) in sources.enumerated() {
                    group.addTask { (index, (try? await source.suggestions(term)) ?? []) }
                }
                var responses: [Int: [MusicSuggestion]] = [:]
                for await (index, items) in group {
                    guard self.generation == run, !Task.isCancelled else { group.cancelAll(); return }
                    responses[index] = items
                    self.suggestions = MusicSuggestion.merged(responses.keys.sorted().compactMap { responses[$0] })
                }
            }
            guard self.generation == run, !Task.isCancelled else { return }
            self.loading = false
            self.task = nil
        }
    }

    /// Invalidates the generation even when a remote source ignores cancellation.
    public func cancel() {
        generation = UUID()
        task?.cancel(); task = nil
        query = ""; suggestions = []; loading = false
    }
}
