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
/// How a source-supplied feed fetch ended, kept apart so the player can
/// say which happened: comments arrived, the feed answered with none, or
/// the fetch itself failed. `suppliedComments()` collapses the last two
/// to nil for callers that only fall back silently.
public enum SuppliedDanmakuOutcome: Sendable {
    case loaded([Danmaku])
    case empty
    case failed
    public var comments: [Danmaku]? {
        if case .loaded(let comments) = self { return comments }
        return nil
    }
}

public extension MediaDanmakuDescriptor {
    /// Downloads the source-supplied comment feed and parses it with the shared
    /// danmaku parser (Bilibili-style XML, dandanplay JSON). Returns nil on any
    /// failure and for an empty feed, so callers fall back to their other comment
    /// sources silently. The feed address is minted by the serving worker, so
    /// callers fetch it as playback starts, never later.
    func suppliedComments(session: URLSession = .shared) async -> [Danmaku]? {
        await suppliedOutcome(session: session).comments
    }

    /// The same fetch as `suppliedComments()`, with the empty and failed
    /// endings kept apart for display.
    /// The loopback port the feed resolves to right now, when the feed is
    /// served by the bundle's own worker. Shown in the danmaku source
    /// line so the worker's other routes (e.g. dou's
    /// /spider/hongguo/3/identity) can be opened in a browser; nil for
    /// remote feeds, which have no local port worth naming.
    func resolvedLoopbackPort() async -> Int? {
        guard let feed else { return nil }
        let target = await WorkerAddress.resolve(feed, http: HTTPClient())
        guard let url = URL(string: target), WorkerAddress.isLoopbackWorker(url) else { return nil }
        return url.port
    }

    func suppliedOutcome(session: URLSession = .shared) async -> SuppliedDanmakuOutcome {
        guard let feed else { return .failed }
        // Build 71: within a session the same feed is fetched once. The
        // KS session and the playback view used to fetch an episode's
        // feed two or three times over, and dou's /danmaku route answers
        // rapid repeats with a fixed unusable stub (a rate limit, in
        // effect) - so the repeats both provoked the stub and then read
        // as failures of a feed that had already loaded. Successful
        // results are shared and briefly cached in SuppliedFeedStore.
        return await SuppliedFeedStore.shared.outcome(for: feed) {
            await self.fetchSuppliedOutcome(session: session)
        }
    }

    private func fetchSuppliedOutcome(session: URLSession) async -> SuppliedDanmakuOutcome {
        guard let feed else { return .failed }
        // Build 69: the feed address is resolved at use — a canonical
        // address against the bundle's current base, a written loopback
        // address relocated — so a feed registered by an earlier worker
        // generation still answers. Resolution failing keeps the written
        // address, whose failure is the one this method already reports.
        let target = await WorkerAddress.resolve(feed, http: HTTPClient())
        guard let url = URL(string: target) else { return .failed }
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        // Build 71: an answered-but-unusable body is retried before it
        // is judged - dou's route meets rapid repeats with a fixed
        // 219-byte stub that clears within seconds, and with no danmaku
        // API configured this feed is the episode's only source, so it
        // is worth two more tries (3 s, then 5 s). Network and HTTP
        // failures keep the original single-attempt path: they are not
        // the rate-limit shape.
        for attempt in 0..<3 {
            if attempt > 0 {
                Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-retry feed=\(feed) attempt=\(attempt)")
                try? await Task.sleep(nanoseconds: attempt == 1 ? 3_000_000_000 : 5_000_000_000)
                if Task.isCancelled { return .failed }
            }
            guard let (data, response) = try? await session.data(for: request) else {
                Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-failed feed=\(feed) reason=network")
                return .failed
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-failed feed=\(feed) reason=http-\((response as? HTTPURLResponse)?.statusCode ?? -1)")
                return .failed
            }
            if let parsed = try? CatalogDanmakuParser.parse(data), !parsed.isEmpty {
                Diagnostics.shared.record(.info, "danmaku", "event=supplied-feed feed=\(feed) comments=\(parsed.count) bytes=\(data.count)")
                return .loaded(parsed.map { comment in
                    Danmaku(time: comment.time,
                            position: comment.mode == .top ? .top : comment.mode == .bottom ? .bottom : .scroll,
                            color: comment.color, text: comment.text)
                })
            }
            guard attempt == 2 else { continue }
            // The fetch answered every time; the body simply holds no
            // usable comments (a live channel whose danmaku proxy
            // returns an empty stub, or the rate-limit stub outlasting
            // the retries). That is "no danmaku", not a failure, and
            // the record says so - supplied-feed-failed is reserved
            // for the network and HTTP failures above.
            Diagnostics.shared.record(.debug, "danmaku", "event=supplied-feed-empty feed=\(feed) bytes=\(data.count)")
            return .empty
        }
        return .empty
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

/// Build 71: one fetch per feed per session, shared while in flight and
/// reused while fresh (10 minutes), so an episode's supplied feed is not
/// re-asked of its worker every time another consumer wants it. Only
/// non-empty successes are cached; failures and empty answers are not,
/// so a later consumer can still try again.
private actor SuppliedFeedStore {
    static let shared = SuppliedFeedStore()
    private struct Entry { let comments: [Danmaku]; let storedAt: Date }
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<SuppliedDanmakuOutcome, Never>] = [:]
    private let freshness: TimeInterval = 600

    func outcome(for feed: String, fetch: @Sendable @escaping () async -> SuppliedDanmakuOutcome) async -> SuppliedDanmakuOutcome {
        if let entry = entries[feed], Date().timeIntervalSince(entry.storedAt) < freshness {
            Diagnostics.shared.record(.info, "danmaku", "event=supplied-feed-cache-hit feed=\(feed) comments=\(entry.comments.count)")
            return .loaded(entry.comments)
        }
        if let task = inFlight[feed] { return await task.value }
        let task = Task { await fetch() }
        inFlight[feed] = task
        let result = await task.value
        inFlight[feed] = nil
        if let comments = result.comments, !comments.isEmpty {
            if entries.count >= 64 { entries.removeAll() }
            entries[feed] = Entry(comments: comments, storedAt: Date())
        }
        return result
    }
}
