import Foundation

/// Source metadata follows resolved media URLs through Channel copies and quality changes.
/// The live descriptor remains structured: cookies/tokens never become a downloadable feed URL.
public struct MediaDanmakuDescriptor: Sendable, Equatable {
    public let feed: String?
    public let live: JSONValue?
    public let baseURL: String
    public let headers: [String: String]
    public init?(result: [String: JSONValue], baseURL: String, headers: [String: String]) {
        var result = result
        // A playback descriptor can come back from a Python/script wrapper or
        // a stored Channel, without passing through Catalog's choice parser.
        for _ in 0..<4 {
            guard let key = ["data", "result", "play"].first(where: { result[$0] != nil }) else { break }
            var nested = result[key]
            if let text = nested?.string, let data = text.data(using: .utf8) { nested = try? JSONDecoder().decode(JSONValue.self, from: data) }
            guard let fields = nested?.object else { break }
            result.removeValue(forKey: key)
            result.merge(fields) { _, new in new }
        }
        let extra = result["extra"]?.object ?? [:]
        let suppliedFeed = [extra["danmaku"], result["danmaku"]].compactMap { value -> String? in
            guard let feed = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !feed.isEmpty else { return nil }
            return feed
        }.first
        let websocket = suppliedFeed?.lowercased().hasPrefix("ws:") == true || suppliedFeed?.lowercased().hasPrefix("wss:") == true
        let live = [extra["liveDanmaku"], result["liveDanmaku"], websocket ? suppliedFeed.map(JSONValue.string) : nil]
            .compactMap { $0 }.first { value in
                if let text = value.string { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                return value.object?.isEmpty == false
            }
        // Build 69: a canonical feed (WorkerAddress) is kept verbatim —
        // WebAddress.resolve speaks only http — and resolved at fetch
        // time in suppliedComments().
        let feed = websocket ? nil : suppliedFeed.flatMap { text -> String? in
            if WorkerAddress.isCanonical(text) { return text }
            return try? WebAddress.resolve(text, relativeTo: URL(string: baseURL)).absoluteString
        }
        guard live != nil || feed?.isEmpty == false else { return nil }
        self.feed = feed; self.live = live; self.baseURL = baseURL; self.headers = headers
    }
}
public extension MediaDanmakuDescriptor {
    /// Downloads the source-supplied comment feed and parses it with the shared
    /// danmaku parser (Bilibili-style XML, dandanplay JSON). Returns nil on any
    /// failure and for an empty feed, so callers fall back to their other comment
    /// sources silently. The feed address is minted by the serving worker, so
    /// callers fetch it as playback starts, never later.
    func suppliedComments(session: URLSession = .shared) async -> [Danmaku]? {
        guard let feed else { return nil }
        // Build 69: the feed address is resolved at use — a canonical
        // address against the bundle's current base, a written loopback
        // address relocated — so a feed registered by an earlier worker
        // generation still answers. Resolution failing keeps the written
        // address, whose failure is the one this method already reports.
        let target = await WorkerAddress.resolve(feed, http: HTTPClient())
        guard let url = URL(string: target) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (data, response) = try? await session.data(for: request) else {
            Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-failed feed=\(feed) reason=network")
            return nil
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-failed feed=\(feed) reason=http-\((response as? HTTPURLResponse)?.statusCode ?? -1)")
            return nil
        }
        guard let parsed = try? CatalogDanmakuParser.parse(data), !parsed.isEmpty else {
            // The fetch answered; the body simply holds no usable
            // comments (a live channel whose danmaku proxy returns an
            // empty stub). That is "no danmaku", not a failure, and the
            // record says so - supplied-feed-failed is reserved for the
            // network and HTTP failures above.
            Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-empty feed=\(feed) bytes=\(data.count)")
            return nil
        }
        Diagnostics.shared.record(.info, "danmaku", "event=supplied-feed feed=\(feed) comments=\(parsed.count) bytes=\(data.count)")
        return parsed.map { comment in
            Danmaku(time: comment.time,
                    position: comment.mode == .top ? .top : comment.mode == .bottom ? .bottom : .scroll,
                    color: comment.color, text: comment.text)
        }
    }
}

public enum MediaDanmakuRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: MediaDanmakuDescriptor] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    public static func register(_ descriptor: MediaDanmakuDescriptor, for url: URL) {
        lock.withLock {
            let key = url.absoluteString
            order.removeAll { $0 == key }; order.append(key); entries[key] = descriptor
            while order.count > 256 { entries[order.removeFirst()] = nil }
        }
    }
    public static func descriptor(for url: URL) -> MediaDanmakuDescriptor? { lock.withLock { entries[url.absoluteString] } }
    public static func copy(from source: URL, to destination: URL) {
        if let descriptor = descriptor(for: source) { register(descriptor, for: destination) }
    }
}
