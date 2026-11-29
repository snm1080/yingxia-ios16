import Foundation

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
        if let bundle = CatPawOpen.bundle(data, at: finalURL) { return try await CatPawOpen.subscription(bundle: bundle, origin: finalURL, http: self) }
        return try await Subscription.parse(data, origin: finalURL).sniffingScripts(http: self)
    }
    public func channels(_ source: LiveSource) async throws -> [Channel] {
        if let platform = source.platform { return try await LiveCatalog.channels(platform) }
        var url = source.url
        #if os(iOS) || os(tvOS)
        // A bundle-hosted playlist's written address names the port the bundle
        // listened on when the entry was saved; relocate it before fetching,
        // the same courtesy playback extends to episode addresses (#485).
        if url.scheme == "http", ["127.0.0.1", "localhost"].contains(url.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(url) { url = relocated }
        #endif
        let (data, finalURL) = try await liveData(url, source: source)
        guard let text = String(data: data, encoding: .utf8) else { throw TVError.unsupported(L10n.text("Live playlists must use UTF-8 encoding.")) }
        return try Playlist.parse(text, origin: finalURL, headers: source.headers)
    }

    /// A live fetch (playlist or guide) that can outlive its written address. Relocation
    /// (in the callers) covers a bundle that moved within its own lifetime; when the
    /// worker itself was evicted, its port is simply dead and only the bundle's identity
    /// can bring it back. An entry that names its bundle gets one wake-up: on a refused
    /// connection, ask the host for the base the bundle listens on now and retry once
    /// with this address's path and query on that base. Every other failure — and any
    /// failure of the wake-up itself — surfaces the original error, so an entry without
    /// a usable bundle behaves exactly as before.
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
            guard let added = URL(string: identity),
                  let base = await EmbeddedNodeHost.shared.bundleBase(addedAddress: added, http: self),
                  let rebased = url.rebased(on: base) else {
                Diagnostics.shared.record(.warning, "live", "self-heal wake-up gave no base for \(url.path); surfacing the original error")
                throw error
            }
            // Even when the answer is the port already written, the wake itself
            // restarted the worker (and its route registration), so the retry is
            // still worth its one attempt.
            Diagnostics.shared.record(.info, "live", "self-heal retrying \(rebased.path) at port \(rebased.port ?? 0)\(rebased.port == url.port ? " (unchanged port, after wake)" : "")")
            do {
                let result = try await get(rebased, headers: source.headers)
                Diagnostics.shared.record(.info, "live", "self-heal recovered \(rebased.path) at port \(rebased.port ?? 0)")
                return result
            } catch {
                Diagnostics.shared.record(.warning, "live", "self-heal retry failed for \(rebased.path): \(error.localizedDescription)")
                throw error
            }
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
