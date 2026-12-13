import Foundation

/// Build 69（中改）: a bundle worker's loopback address in canonical form.
///
/// A CatPawOpen worker listens on a port the host assigns per generation;
/// when the pool evicts it, the next generation listens elsewhere, so every
/// address a spider mints — episode ids, posters, danmaku feeds, live
/// entries — dies with the worker that wrote it. Builds 59–68 repaired
/// those deaths one consumer at a time (relocate, self-heal, escalate,
/// rebasing). This type removes the port from the address instead:
///
/// - at ingest, a worker address is rewritten to
///   `yingxia-worker://<token><path>?<query>`, where the token names the
///   bundle that minted it (its added address + subscription origin,
///   registered here), never a port;
/// - at use, the canonical address is resolved against the bundle's
///   current base — asked of the host, waking the bundle when it has no
///   live worker — and the written address is only ever handed on when
///   resolution cannot answer (fail-soft: the failure shape is then the
///   one a dead port produces today, and the rescue layers behind the
///   consumer keep their say).
///
/// The rewriting is textual (an authority substitution), so it reaches
/// addresses embedded inside larger strings — a `vod_play_url` row, a
/// query parameter — exactly where spiders put them. Playlist *bodies*
/// are out of scope by the build-69 spot check: the ysp-family spiders
/// mint segment addresses per request against the serving worker, so
/// they are never stale at mint time, and a worker dying mid-playlist is
/// the session rescue's existing brief.
public enum WorkerAddress {
    public static let scheme = "yingxia-worker"
    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    /// The bundle a canonical token names: the address it was added with
    /// (script or checksum form) and its subscription's origin — the pair
    /// `EmbeddedNodeHost.bundleBase` resolves through the added
    /// subscriptions, so a resolution names the worker the bundle's own
    /// traffic uses.
    public struct Identity: Sendable {
        public let bundle: URL
        public let origin: URL
        public init(bundle: URL, origin: URL) { self.bundle = bundle; self.origin = origin }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var identities: [String: Identity] = [:]
    /// The last base each token resolved to, kept briefly so a grid of
    /// posters or a panel of logos does not wake the host once per cell.
    /// Twenty seconds is well inside one worker generation's still
    /// moments; a resolution that lands on a base this cache outlived
    /// fails exactly like a dead port does today, one layer up.
    nonisolated(unsafe) private static var bases: [String: (base: URL, at: Date)] = [:]
    private static let baseLifetime: TimeInterval = 20
    /// Build 91: info-level address lines repeat per poster/logo cell —
    /// 6,814 in one export, each formatted on the caller's thread. The
    /// same line inside the window is counted, not re-logged; the next
    /// emission carries the suppressed count, so a port change or a new
    /// path still shows at once and volume stays visible. Warnings
    /// (resolve-fallback) are never throttled.
    nonisolated(unsafe) private static var logThrottle: [String: (at: Date, suppressed: Int)] = [:]
    private static let logThrottleWindow: TimeInterval = 30
    private static func logInfo(_ message: String) {
        let now = Date()
        let emit: String? = lock.withLock {
            if logThrottle.count > 512 {
                logThrottle = logThrottle.filter { now.timeIntervalSince($0.value.at) < logThrottleWindow }
            }
            if let last = logThrottle[message], now.timeIntervalSince(last.at) < logThrottleWindow {
                logThrottle[message] = (last.at, last.suppressed + 1)
                return nil
            }
            let suppressed = logThrottle[message]?.suppressed ?? 0
            logThrottle[message] = (now, 0)
            return suppressed > 0 ? message + " suppressed=\(suppressed)" : message
        }
        if let emit { Diagnostics.shared.record(.info, "address", emit) }
    }

    // MARK: Identity registry

    /// Records the (bundle, origin) pair a token names and returns the
    /// token. The first registration wins, mirroring
    /// `EmbeddedNodeHost.configureBundleOrigins`.
    @discardableResult
    public static func noteBundle(bundle: URL, origin: URL) -> String {
        let token = token(for: bundle, origin: origin)
        lock.withLock { if identities[token] == nil { identities[token] = Identity(bundle: bundle, origin: origin) } }
        return token
    }

    public static func identity(for token: String) -> Identity? {
        lock.withLock { identities[token] }
    }

    private static func token(for bundle: URL, origin: URL) -> String {
        let script = bundle.path.lowercased().hasSuffix(".js.md5") ? bundle.deletingPathExtension() : bundle
        return String(PluginChecksum.sha256(Data((script.absoluteString + "\n" + origin.absoluteString).utf8)).prefix(32))
    }

    // MARK: Classification

    /// An http(s) address on a loopback host with an explicit port — the
    /// shape every in-process worker (Node bundle, Python proxy, JAR
    /// proxy) mints.
    public static func isLoopbackWorker(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host?.lowercased(), loopbackHosts.contains(host), url.port != nil else { return false }
        return true
    }

    public static func isCanonical(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host != nil
    }

    public static func isCanonical(_ text: String) -> Bool {
        text.range(of: scheme + "://", options: .caseInsensitive) != nil
    }

    // MARK: Canonicalize (ingest)

    private static let loopbackAuthority = try! NSRegularExpression(
        pattern: "https?://(?:127\\.0\\.0\\.1|localhost|\\[::1\\]):\\d+", options: [.caseInsensitive])

    /// A worker address rewritten under its bundle's token; any other
    /// address is returned as it stands. Canonical form belongs to the
    /// embedded-Node platforms (iOS/tvOS); elsewhere the address is
    /// returned untouched, since no resolver exists there.
    public static func canonicalURL(_ url: URL, bundle: URL, origin: URL) -> URL {
        #if os(iOS) || os(tvOS)
        guard isLoopbackWorker(url) else { return url }
        let token = noteBundle(bundle: bundle, origin: origin)
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.scheme = scheme; parts.host = token; parts.port = nil; parts.user = nil; parts.password = nil
        guard let canonical = parts.url else { return url }
        logInfo("event=canonicalized path=\(url.path) port=\(url.port ?? 0)")
        return canonical
        #else
        return url
        #endif
    }

    /// Every loopback worker authority inside a string — standalone or
    /// embedded in a delimited field — rewritten to the bundle's
    /// canonical authority. Path, query and the surrounding text are the
    /// spider's own and stay byte-identical.
    public static func canonicalize(_ text: String, bundle: URL, origin: URL) -> String {
        #if os(iOS) || os(tvOS)
        guard text.contains("127.0.0.1") || text.contains("[::1]") || text.lowercased().contains("localhost") else { return text }
        let token = noteBundle(bundle: bundle, origin: origin)
        let result = loopbackAuthority.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\(scheme)://\(token)")
        if result != text {
            logInfo("event=canonicalized bytes=\(text.utf8.count)")
        }
        return result
        #else
        return text
        #endif
    }

    /// A whole spider answer, field by field: the funnel's exit rewrite,
    /// so fields nobody enumerated are covered with the ones that were.
    public static func canonicalize(_ value: JSONValue, bundle: URL, origin: URL) -> JSONValue {
        switch value {
        case .string(let text): return .string(canonicalize(text, bundle: bundle, origin: origin))
        case .array(let items): return .array(items.map { canonicalize($0, bundle: bundle, origin: origin) })
        case .object(let fields): return .object(fields.mapValues { canonicalize($0, bundle: bundle, origin: origin) })
        default: return value
        }
    }

    // MARK: Port-insensitive matching (stored records)

    /// The key two writings of one worker address share: canonical
    /// addresses are already port-free; a raw loopback address loses its
    /// port; anything else (a remote address, a plain episode id) keys
    /// as itself. History and favourites match on this, never on the
    /// written port.
    public static func matchingKey(_ url: URL) -> String {
        // A canonical writing and a raw writing of one address share a
        // key: the token names the bundle, the port named the worker,
        // and a comparison between generations of a record (a history
        // entry saved by an earlier build against a fresh listing) must
        // not care about either. The callers' own scopes (a history
        // context's source, a favourite's group and name) carry the
        // bundle distinction where it matters.
        if isCanonical(url) {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
            parts.host = "portless"
            return parts.url?.absoluteString ?? url.absoluteString
        }
        if isLoopbackWorker(url) {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
            parts.scheme = scheme; parts.host = "portless"; parts.port = nil; parts.user = nil; parts.password = nil
            return parts.url?.absoluteString ?? url.absoluteString
        }
        return url.absoluteString
    }

    private static let canonicalToken = try! NSRegularExpression(
        pattern: "yingxia-worker://[0-9a-f]{32}", options: [.caseInsensitive])

    public static func matchingKey(_ text: String) -> String {
        var result = text
        if isCanonical(result) {
            result = canonicalToken.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "\(scheme)://portless")
        }
        guard result.contains("127.0.0.1") || result.contains("[::1]") || result.lowercased().contains("localhost") else { return result }
        return loopbackAuthority.stringByReplacingMatches(
            in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "\(scheme)://portless")
    }

    // MARK: Resolve (at use)

    /// The bundle's current base for a token. The host's relocate maps
    /// an address by the port that wrote it, so the probe is built on
    /// the last base this token resolved to — a real port in the host's
    /// ledger: a moved answer means the worker lives elsewhere now
    /// (`woke == false`), and no answer while the cache is fresh means
    /// the base stands. Only a cold or unverifiable cache earns the
    /// wake-up through `bundleBase` (`woke == true`); when even that
    /// cannot answer, a stale cached base is the floor — a port that
    /// was live this session is a better hand-off than the canonical
    /// form no fetcher can open.
    private static func liveBase(token: String, probePath: String, probeQuery: String?, http: HTTPClient) async -> (base: URL, woke: Bool)? {
        let cached = lock.withLock { bases[token] }
        if let cached, Date().timeIntervalSince(cached.at) < baseLifetime {
            return (cached.base, false)
        }
        guard let identity = identity(for: token) else { return nil }
        #if os(iOS) || os(tvOS)
        if let cached, var probe = URLComponents(url: cached.base, resolvingAgainstBaseURL: false) {
            probe.percentEncodedPath = probePath.isEmpty ? "/" : probePath
            probe.percentEncodedQuery = probeQuery
            if let probeURL = probe.url, let moved = await EmbeddedNodeHost.shared.relocate(probeURL),
               let base = base(of: moved) {
                lock.withLock { bases[token] = (base, Date()) }
                return (base, false)
            }
        }
        if let base = await EmbeddedNodeHost.shared.bundleBase(addedAddress: identity.bundle, http: http) {
            lock.withLock { bases[token] = (base, Date()) }
            return (base, true)
        }
        if let cached { return (cached.base, false) }
        #endif
        return nil
    }

    private static func base(of url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host != nil else { return nil }
        parts.path = ""; parts.query = nil; parts.fragment = nil
        return parts.url
    }

    /// A canonical address resolved to the address the bundle serves
    /// now; a raw loopback address relocated the way consumers have
    /// always done; anything else returned untouched. When resolution
    /// cannot answer, the written address is returned as it stands —
    /// the fail-soft shape every consumer already survives.
    public static func resolve(_ url: URL, http: HTTPClient) async -> URL {
        if isCanonical(url) {
            guard let token = url.host else { return url }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            guard let (base, woke) = await liveBase(token: token, probePath: components?.percentEncodedPath ?? url.path,
                                                    probeQuery: components?.percentEncodedQuery, http: http),
                  let resolved = url.rebased(on: base) else {
                Diagnostics.shared.record(.warning, "address", "event=resolve-fallback kind=url path=\(url.path)")
                return url
            }
            logInfo("event=resolved via=\(woke ? "wake" : "live") path=\(url.path) port=\(resolved.port ?? 0)")
            return resolved
        }
        if isLoopbackWorker(url) {
            #if os(iOS) || os(tvOS)
            if let moved = await EmbeddedNodeHost.shared.relocate(url) {
                logInfo("event=resolved via=relocate path=\(url.path) port=\(moved.port ?? 0)")
                return moved
            }
            #endif
            return url
        }
        return url
    }

    private static let canonicalAuthority = try! NSRegularExpression(
        pattern: "yingxia-worker://([0-9a-f]{32})", options: [.caseInsensitive])

    /// Canonical authorities inside a string (a play parameter on its
    /// way back to its spider, a stored episode address) replaced by
    /// the live base each token names. An occurrence whose token cannot
    /// be resolved is left written as it stands.
    public static func resolve(_ text: String, http: HTTPClient) async -> String {
        guard isCanonical(text) else { return text }
        let full = NSRange(text.startIndex..., in: text)
        var tokens: [String: (path: String, query: String?)] = [:]
        for match in canonicalAuthority.matches(in: text, range: full) {
            guard let tokenRange = Range(match.range(at: 1), in: text) else { continue }
            let token = String(text[tokenRange])
            if tokens[token] == nil { tokens[token] = probeParts(after: match, in: text) }
        }
        var result = text
        for (token, probe) in tokens {
            guard let (base, woke) = await liveBase(token: token, probePath: probe.path, probeQuery: probe.query, http: http) else {
                Diagnostics.shared.record(.warning, "address", "event=resolve-fallback kind=text token=\(token.prefix(8))")
                continue
            }
            result = result.replacingOccurrences(of: "\(scheme)://\(token)", with: base.absoluteString)
            logInfo("event=resolved via=\(woke ? "wake" : "live") token=\(token.prefix(8)) port=\(base.port ?? 0)")
        }
        return result
    }

    /// The path and query that follow a canonical authority in a string,
    /// for the relocate probe: everything up to the first delimiter a
    /// spider field can contain.
    private static func probeParts(after match: NSTextCheckingResult, in text: String) -> (path: String, query: String?) {
        guard let range = Range(match.range, in: text) else { return ("/", nil) }
        let tail = text[range.upperBound...].prefix { !"#$ \t\"'<>".contains($0) }
        let parts = tail.split(separator: "?", maxSplits: 1).map(String.init)
        return (parts.first.map { $0.isEmpty ? "/" : $0 } ?? "/", parts.count > 1 ? parts[1] : nil)
    }

    /// A whole spider answer with its canonical addresses made live
    /// again — the play path's view of a result, whose addresses are
    /// consumed immediately (and whose Node-side normalizer speaks only
    /// http). Long-lived fields (a danmaku feed, subtitle files) are
    /// parsed from the canonical form instead and resolve at their own
    /// point of use.
    public static func resolve(_ value: JSONValue, http: HTTPClient) async -> JSONValue {
        switch value {
        case .string(let text): return .string(await resolve(text, http: http))
        case .array(let items):
            var resolved: [JSONValue] = []
            for item in items { resolved.append(await resolve(item, http: http)) }
            return .array(resolved)
        case .object(let fields):
            var resolved: [String: JSONValue] = [:]
            for (key, field) in fields { resolved[key] = await resolve(field, http: http) }
            return .object(resolved)
        default: return value
        }
    }
}
