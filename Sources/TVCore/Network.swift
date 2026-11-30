import Foundation

/// The bundle-backed live sources behind the channels a playlist fetch
/// returned, keyed by channel id. A live channel carries no reference back
/// to its source, so when a bundle live stream dies mid-playback the player
/// can only re-resolve it if the fetch that listed it left this behind:
/// the identity the entry was added under and the source to fetch again.
/// Only bundle-backed entries are recorded — they are the ones whose
/// worker can be woken and whose addresses a fresh fetch renews.
///
/// Build 63: a second key that leaves the address out. `Channel.id`
/// embeds the full URL — the worker's ephemeral port included — so a
/// channel whose address was written under an earlier port (a persisted
/// favourite or history entry, a list fetched before the worker moved,
/// any entry opened again after a restart) never matched the id the
/// listing fetch recorded, and the build-62 arming silently missed the
/// entry-form open path entirely (a verified A-class death on an entry
/// channel reached its terminal with no re-resolve armed). The path key
/// (route path + group + name) is stable across ports, so a channel
/// listed by a bundle live source arms however it is opened.
public enum LiveBundleSources {
    public struct Entry: Sendable {
        public let identity: String
        public let source: LiveSource
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: Entry] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated(unsafe) private static var pathEntries: [String: Entry] = [:]
    nonisolated(unsafe) private static var pathOrder: [String] = []

    private static func pathKey(for channel: Channel) -> String {
        channel.url.path + "|" + channel.group + "|" + channel.name
    }

    public static func record(_ channels: [Channel], identity: String, source: LiveSource) {
        lock.lock(); defer { lock.unlock() }
        let entry = Entry(identity: identity, source: source)
        for channel in channels {
            if entries[channel.id] == nil { order.append(channel.id) }
            entries[channel.id] = entry
            let key = pathKey(for: channel)
            if pathEntries[key] == nil { pathOrder.append(key) }
            pathEntries[key] = entry
        }
        while entries.count > 256, let oldest = order.first {
            order.removeFirst()
            if !order.contains(oldest) { entries[oldest] = nil }
        }
        while pathEntries.count > 256, let oldest = pathOrder.first {
            pathOrder.removeFirst()
            if !pathOrder.contains(oldest) { pathEntries[oldest] = nil }
        }
    }
    public static func entry(for channelID: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[channelID]
    }
    /// The source behind a channel being opened, by exact id first and
    /// then by the port-independent path key — the lookup the playback
    /// session arms its live re-resolve with, so a listed channel arms
    /// from any entry point, not only from the list that recorded it.
    public static func entry(for channel: Channel) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[channel.id] ?? pathEntries[pathKey(for: channel)]
    }
}

public struct HTTPClient: Sendable {
    public static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
    // Subscription hosts often send a landing page to browser user agents.
    public static let subscriptionUserAgent = "okhttp/3.12.13"
    public let session: URLSession
    let mirrors: GitHubMirrors
    public init(session: URLSession = .shared) { self.init(session: session, mirrors: .shared) }
    init(session: URLSession, mirrors: GitHubMirrors) { self.session = session; self.mirrors = mirrors }
    public func get(_ url: URL, headers: [String: String] = [:], cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> (Data, URL) {
        if let data = try LocalSourceLibrary.data(at: url) { return (data, url) }
        if let data = try ImportedFiles.data(at: url) { return (data, url) }
        return try await mirrors.fetch(url, timeout: 25) { [session] address, timeout in
            var request = URLRequest(url: address, cachePolicy: cachePolicy, timeoutInterval: timeout)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw TVError.invalidConfiguration }
            guard (200..<300).contains(http.statusCode) else { throw TVError.http(http.statusCode) }
            guard data.count <= 20_000_000 else { throw TVError.unsupported(L10n.text("The playlist exceeds 20 MB. Use a smaller subscription.")) }
            // A mirror's address isn't the file's origin: relative paths resolve against the original.
            return (data, address == url ? response.url ?? url : url)
        }
    }
    public func subscription(_ url: URL) async throws -> Subscription {
        let (data, finalURL) = try await get(url, headers: ["User-Agent": Self.subscriptionUserAgent])
        if let bundle = CatPawOpen.bundle(data, at: finalURL) { return try await CatPawOpen.subscription(bundle: bundle, origin: finalURL, http: self).canonicalizingLiveAddresses() }
        return try await Subscription.parse(data, origin: finalURL).sniffingScripts(http: self).canonicalizingLiveAddresses()
    }
    public func channels(_ source: LiveSource) async throws -> [Channel] {
        if let platform = source.platform { return try await LiveCatalog.channels(platform) }
        var url = source.url
        #if os(iOS) || os(tvOS)
        // Build 69: a bundle entry's stored address is canonical now;
        // resolve it to the base the bundle listens on before fetching.
        // A raw loopback address keeps the relocate courtesy below.
        if WorkerAddress.isCanonical(url) { url = await WorkerAddress.resolve(url, http: self) }
        if url.scheme == "http", ["127.0.0.1", "localhost"].contains(url.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(url) { url = relocated }
        #endif
        let (data, finalURL) = try await liveData(url, source: source)
        guard let text = String(data: data, encoding: .utf8) else { throw TVError.unsupported(L10n.text("Live playlists must use UTF-8 encoding.")) }
        let listed = try Playlist.parse(text, origin: finalURL, headers: source.headers)
        if let identity = source.bundle { LiveBundleSources.record(listed, identity: identity, source: source) }
        return listed
    }

    /// A live fetch (playlist or guide) that can outlive its written address. Relocation
    /// (in the callers) covers a bundle that moved within its own lifetime; when the
    /// worker itself was evicted, its port is simply dead and only the bundle's identity
    /// can bring it back. An entry that names its bundle gets a wake-up: on a refused
    /// connection or a 404, ask the host for the base the bundle listens on now and
    /// retry with this address's path and query on that base. The wake-up resolves
    /// the identity through the added subscriptions (`EmbeddedNodeHost.bundleBase`),
    /// so it names the worker the bundle's own traffic uses; should that round
    /// still fail, one more round goes out under the identity's other written form
    /// (a bundle is as often added by its checksum address, `…/index.js.md5`, as by
    /// the script's own), in case the registry missed a subscription the other
    /// form would have named. Every other failure — and a wake-up that yields no
    /// base in either form — surfaces the original error, so an entry without a
    /// usable bundle behaves exactly as before.
    public func liveData(_ url: URL, source: LiveSource) async throws -> (Data, URL) {
        try await liveData(url, source: source, bundleIdentity: source.bundle)
    }

    /// As above, with the wake-up identity named by the caller. The identity belongs
    /// to whichever configuration the address came from, which is not always the
    /// source's own: a guide fetched under the viewer's global EPG template wakes
    /// the global setting's bundle, not the (identity-less, for this purpose) source's.
    public func liveData(_ url: URL, source: LiveSource, bundleIdentity: String?) async throws -> (Data, URL) {
        #if os(iOS) || os(tvOS)
        guard let identity = bundleIdentity, url.scheme == "http",
              ["127.0.0.1", "localhost"].contains(url.host ?? "") else {
            return try await get(url, headers: source.headers)
        }
        do { return try await get(url, headers: source.headers) }
        catch {
            // Two failures say the written address is not reaching this bundle's
            // routes: the port refuses outright (the worker was evicted), or a
            // listener answers 404 (something is on the port, but it has not —
            // or no longer — registered these routes; the classic shape of
            // entering the live section cold, before any /call traffic has woken
            // the bundle). Both earn the same wake-up; every other error, and a
            // wake-up that yields no base, surfaces the original error.
            let trigger: String
            if let urlError = error as? URLError, urlError.code == .cannotConnectToHost {
                trigger = "connect refused"
            } else if let tvError = error as? TVError, case .http(404) = tvError {
                trigger = "http 404"
            } else { throw error }
            Diagnostics.shared.record(.warning, "live", "self-heal triggered (\(trigger)) for \(url.path) at port \(url.port ?? 0); waking its bundle")
            guard let added = URL(string: identity) else { throw error }
            let alternate = alternateIdentityForm(of: added)
            let first = await heal(identity: added, url: url, source: source, alternate: false)
            if let data = first.data { return data }
            if first.error == nil, alternate == nil {
                Diagnostics.shared.record(.warning, "live", "self-heal wake-up gave no base for \(url.path); surfacing the original error")
                throw error
            }
            if first.error == nil {
                Diagnostics.shared.record(.warning, "live", "self-heal wake-up gave no base for \(url.path)")
            }
            guard let alternate else { throw first.error ?? error }
            Diagnostics.shared.record(.info, "live", "self-heal trying alternate identity form \(alternate.absoluteString) for \(url.path)")
            let second = await heal(identity: alternate, url: url, source: source, alternate: true)
            if let data = second.data { return data }
            if second.error == nil {
                Diagnostics.shared.record(.warning, "live", "self-heal alternate-form wake-up gave no base for \(url.path)")
            }
            throw second.error ?? first.error ?? error
        }
        #else
        return try await get(url, headers: source.headers)
        #endif
    }
}

extension URL {
    /// This address carried onto another base's scheme, host and port; path and query stay.
    func rebased(on base: URL) -> URL? {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = base.scheme
        components.host = base.host
        components.port = base.port
        return components.url
    }
}

#if os(iOS) || os(tvOS)
extension HTTPClient {
    /// One wake-up round for a dead live address: ask the host where the bundle
    /// named by `identity` listens now, and fetch the address rebased onto the
    /// answer. Even when the answer is the port already written, the wake itself
    /// restarted the worker (and its route registration), so the retry is still
    /// worth its one attempt. `data` is the fetch when it lands; `error` is what
    /// the retry died with; both are nil when the wake-up yielded no base to try.
    fileprivate func heal(identity: URL, url: URL, source: LiveSource, alternate: Bool) async -> (data: (Data, URL)?, error: Error?) {
        guard let base = await EmbeddedNodeHost.shared.bundleBase(addedAddress: identity, http: self),
              let rebased = url.rebased(on: base) else { return (nil, nil) }
        let form = alternate ? " (alternate identity form)" : ""
        Diagnostics.shared.record(.info, "live", "self-heal retrying \(rebased.path) at port \(rebased.port ?? 0)\(rebased.port == url.port ? " (unchanged port, after wake)" : "")\(form)")
        do {
            let result = try await get(rebased, headers: source.headers)
            Diagnostics.shared.record(.info, "live", "self-heal recovered \(rebased.path) at port \(rebased.port ?? 0)\(form)")
            return (result, nil)
        } catch {
            Diagnostics.shared.record(.warning, "live", "self-heal retry failed for \(rebased.path): \(error.localizedDescription)\(form)")
            return (nil, error)
        }
    }

    /// The identity's other written form: the checksum address (`…/index.js.md5`)
    /// for a script address, the script address for a checksum one; nil when the
    /// identity is neither.
    fileprivate func alternateIdentityForm(of url: URL) -> URL? {
        let path = url.path.lowercased()
        if path.hasSuffix(".js.md5") { return url.deletingPathExtension() }
        if path.hasSuffix(".js") { return URL(string: url.absoluteString + ".md5") }
        return nil
    }
}
#endif
