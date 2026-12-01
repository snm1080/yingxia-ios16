#if os(iOS) || os(tvOS)
import CFNetwork
import Foundation

/// CatPawOpen (猫源) sources on iPhone, iPad and Apple TV. The app embeds nodejs-mobile (`Scripts/fetch-node-mobile.sh`)
/// and starts it once, the first time such a source is used: Node can't start twice in a process. It runs
/// `NodeHost/main.mjs`, the iOS twin of the Mac host's CatPawOpen mode, which starts each bundle once and
/// answers on a loopback port with a per-launch token.
public actor EmbeddedNodeHost {
    public static let shared = EmbeddedNodeHost()
    /// Only builds that embedded `Scripts/fetch-node-mobile.sh`'s output have Node.
    public static let available: Bool = {
        guard let frameworks = Bundle.main.privateFrameworksURL,
              Bundle.main.url(forResource: "main", withExtension: "mjs", subdirectory: "NodeHost") != nil else { return false }
        return FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("NodeMobile.framework/NodeMobile").path)
    }()
    private struct Control: Decodable { var port: Int?; var token: String?; var error: String? }
    private var control: Task<Control, Error>?
    private var relistening: Task<Control, Error>?

    /// The added subscriptions' bundle registry, in the shape of
    /// `CatPawDanmaku.configure`: the app rebuilds it whenever its document set
    /// changes, and `bundleBase` resolves a live entry's bundle identity
    /// through it. Keyed by a bundle's script address (the checksum address
    /// normalized), valued by the (bundle, origin) pair that subscription's
    /// own traffic names its worker with — both halves verbatim, because the
    /// pool key derives from the pair, and an identity that differs in any
    /// character names a different, blank-profile worker.
    ///
    /// A bundle imported into the local source library lives under a second
    /// naming system on top of this: its document and traffic run under a
    /// `sources.yingxia.invalid` asset address, while a live entry still
    /// names the outside address the record was imported from. The store
    /// therefore also hands over each local record's original input
    /// addresses (`localRecordInputs`, keyed by the document's origin), and
    /// every `.js` / `.js.md5` among them is registered as an alias key for
    /// the same pair. Build 72 adds the name a live entry itself declares
    /// (`LiveSource.bundle`, from the bundle's configuration) as a further
    /// alias — the only outside name that survives a file/ZIP import,
    /// whose recorded inputs are file addresses, not the outside one.
    private struct BundleOrigin {
        var bundleURL: URL
        var origin: URL
    }
    private static let bundleOriginLock = NSLock()
    nonisolated(unsafe) private static var bundleOrigins: [String: BundleOrigin] = [:]
    /// Build 73: aliases learned by content match in `bundleBase` (an
    /// outside bundle address proven to serve the very bytes a registered
    /// library bundle holds). Kept apart from `bundleOrigins` so the
    /// wholesale rebuild in `configureBundleOrigins` cannot unlearn them
    /// mid-session; a rebuild never changes what bytes a record holds.
    nonisolated(unsafe) private static var contentAliases: [String: BundleOrigin] = [:]

    /// Records which (bundle, origin) pair each added subscription's
    /// CatPawOpen bundle runs under. A bundle claimed by two subscriptions
    /// (mirrors of one source) keeps the first one's pair, the order the
    /// merged library shows; an alias key never displaces a registration
    /// already present either. The whole table is logged on every rebuild,
    /// so a diagnostics export shows exactly which names a bundle answers
    /// to.
    public static func configureBundleOrigins(_ subscriptions: [Subscription], localRecordInputs: [URL: [URL]] = [:]) {
        var map: [String: BundleOrigin] = [:]
        var pairs: [(document: Subscription, pair: BundleOrigin)] = []
        for document in subscriptions {
            var pair: BundleOrigin?
            for site in document.sites where site.raw["catPawOpen"] != nil {
                guard let bundle = try? site.scriptURL(origin: document.origin) else { continue }
                let resolved = pair ?? BundleOrigin(bundleURL: bundle, origin: document.origin)
                pair = resolved
                let key = bundleScriptURL(bundle).absoluteString
                if map[key] == nil { map[key] = resolved }
            }
            guard let pair else { continue }
            pairs.append((document, pair))
            for input in localRecordInputs[document.origin] ?? [] {
                let path = input.path.lowercased()
                guard path.hasSuffix(".js") || path.hasSuffix(".js.md5") else { continue }
                let alias = bundleScriptURL(input).absoluteString
                if map[alias] == nil { map[alias] = pair }
            }
        }
        // Build 72, a second pass: the identities a document's live
        // entries declare for their bundle (`LiveSource.bundle` — the
        // address that bundle's subscription was added with, written
        // into the bundle's own configuration). A live entry names its
        // bundle by that outside address, which for a library-held
        // bundle is none of the names above: not the record's asset
        // address, and not an original input either when the record was
        // imported from a file or a ZIP (its inputs are file addresses
        // then, and no alias is registered for it — the wake-up then
        // missed the registry entirely and named a blank-profile copy
        // of the bundle, whose server has no `/live` routes). The
        // declaration in the configuration is the one name that
        // survives every import route, so it is registered as an alias
        // for the same pair — in a second pass, after every primary and
        // input registration, so it never displaces one.
        for (document, pair) in pairs {
            for live in document.lives {
                guard let declared = live.bundle, let bundle = URL(string: declared) else { continue }
                let key = bundleScriptURL(bundle).absoluteString
                if map[key] == nil { map[key] = pair }
            }
        }
        bundleOriginLock.withLock { bundleOrigins = map }
        // Build 69: the same pairs feed the canonical-address identity
        // registry, so an address stored in canonical form (a live
        // entry, a favourite) can be resolved back to its bundle.
        for pair in map.values { WorkerAddress.noteBundle(bundle: pair.bundleURL, origin: pair.origin) }
        let listing = map.keys.sorted().map { key in
            let pair = map[key]!
            return "\(key) => \(pair.bundleURL.absoluteString) @ \(pair.origin.absoluteString)"
        }.joined(separator: " | ")
        Diagnostics.shared.record(.info, "live", "bundle origins registered: \(listing.isEmpty ? "(none)" : listing)")
    }

    private static func registeredBundle(for bundle: URL) -> BundleOrigin? {
        bundleOriginLock.withLock { bundleOrigins[bundle.absoluteString] ?? contentAliases[bundle.absoluteString] }
    }

    /// Build 73: the pair whose library-held bundle serves the same bytes
    /// as the script at `identity`, or nil. A live entry names its bundle
    /// by the outside address its subscription was shared with; a bundle
    /// imported into the local library from a file or a ZIP leaves no
    /// trace of that address in its record (its recorded inputs are file
    /// addresses, or none), so no alias registration can ever produce the
    /// key — the registry in build 72 held the bundle's own document (its
    /// asset address) and the entry's document (a lives-only subscription
    /// with no sites, hence no pair of its own), and the two never met.
    /// Content is the one bridge that survives every import route: fetch
    /// the named script once, compare its digest against the bytes each
    /// registered library bundle holds, and alias the identity to the
    /// matching pair for the rest of the session. Only library pairs are
    /// candidates — a remote subscription's bundle answers to its own
    /// address already, so a miss there is a genuinely different bundle.
    private static func contentMatchedBundle(for identity: URL, http: HTTPClient) async -> BundleOrigin? {
        guard ["http", "https"].contains(identity.scheme?.lowercased() ?? ""),
              identity.host?.lowercased() != "sources.yingxia.invalid",
              let (data, _) = try? await http.get(identity), !data.isEmpty else { return nil }
        let digest = PluginChecksum.sha256(data)
        let pairs = bundleOriginLock.withLock { Array(bundleOrigins.values) }
        for pair in pairs where pair.bundleURL.host?.lowercased() == "sources.yingxia.invalid" {
            guard let bytes = try? LocalSourceLibrary.data(at: pair.bundleURL), let bytes,
                  PluginChecksum.sha256(bytes) == digest else { continue }
            bundleOriginLock.withLock { contentAliases[identity.absoluteString] = pair }
            return pair
        }
        return nil
    }

    /// The script a bundle address names: its checksum file (`…/index.js.md5`)
    /// or the script itself.
    private static func bundleScriptURL(_ address: URL) -> URL {
        address.path.lowercased().hasSuffix(".js.md5") ? address.deletingPathExtension() : address
    }
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 150
        configuration.connectionProxyDictionary = [:]
        // Eight shared-worker searches need eight loopback connections; retain
        // additional room for playback/services instead of URLSession's default six.
        configuration.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: configuration)
    }()
    private let sourceControlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 150
        configuration.connectionProxyDictionary = [:]
        // Completion/cancel long polls must not occupy the data connections whose
        // actual handlers they are waiting for. At most eight sources own permits.
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration)
    }()

    /// Portable MacCat services share the existing in-process Node and authenticated loopback channel.
    public func mediaService(_ method: String, params: [String: JSONValue] = [:], operationID: String = UUID().uuidString) async throws -> JSONValue {
        guard Self.available else { throw TVError.unsupported("此安装包缺少媒体服务运行库") }
        let input: [String: JSONValue] = ["service": .string(method), "params": .object(params), "operationId": .string(operationID)]
        let body = try JSONEncoder().encode(input)
        let control = try await start()
        let serviceTimeout: TimeInterval = method == "playback.prepare" || method == "mt.register" ? 8 : method == "playback.release" ? 3 : 150
        return try await withTaskCancellationHandler {
            let answer: Data
            do { answer = try await send(body, to: control, timeout: serviceTimeout) }
            catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                answer = try await send(body, to: try await relisten(after: control), timeout: serviceTimeout)
            }
            try Task.checkCancellation()
            let envelope = try JSONDecoder().decode([String: JSONValue].self, from: answer)
            if let message = envelope["error"]?.string { throw TVError.unsupported(message) }
            return envelope["serviceResult"] ?? .null
        } onCancel: {
            Task { await self.cancelMediaOperation(operationID) }
        }
    }

    private func cancelMediaOperation(_ id: String) async {
        guard let control = try? await start(), let body = try? JSONEncoder().encode([
            "service": JSONValue.string("operation.cancel"), "params": .object(["id": .string(id)])
        ]) else { return }
        _ = try? await send(body, to: control)
    }

    public func request(site: Site, bundleURL: URL, params: [String: String], http: HTTPClient, origin: URL) async throws -> [String: JSONValue] {
        guard Self.available else {
            throw TVError.unsupported(L10n.text("This device can't run CatPawOpen sources."))
        }
        var params = params
        if let path = site.raw["catPawOpen"]?.string { params["catPawOpen"] = path }
        // Build 69: parameters travel back to the bundle (a play
        // parameter is the episode address the spider minted at detail
        // time). Stored addresses are canonical now, so any parameter
        // carrying one is made live again first — the spider receives
        // an address on the port its bundle listens on now, never a
        // form it cannot parse and never the port that died.
        WorkerAddress.noteBundle(bundle: bundleURL, origin: origin)
        for key in params.keys where params[key]?.contains(WorkerAddress.scheme + "://") == true {
            params[key] = await WorkerAddress.resolve(params[key]!, http: http)
        }
        // Search, play and detail resolves run under a source operation, so
        // cancelling the caller's task fires cancelAndWait into Node and the
        // bundle's handler is told to stop instead of running to completion
        // for an episode the viewer has already left.
        let operationID = params["wd"] != nil || params["play"] != nil || params["ids"] != nil ? UUID().uuidString : nil
        let body = try await callBody(bundleURL: bundleURL, origin: origin, params: params, operationID: operationID, http: http)
        let kind = EmbeddedJarHost.kind(params)
        let started = ContinuousClock.now
        Diagnostics.shared.record(.info, "jar.request", "source=\(site.key) node \(kind) begin")
        let control = try await self.start()
        let envelope: [String: JSONValue]
        do {
            let answer: Data
            do {
                if let operationID { answer = try await sendSource(body, to: control, operationID: operationID) }
                else { answer = try await send(body, to: control) }
            }
            catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                // iOS takes back a suspended app's listening sockets; Node then listens again on new ports.
                let fresh = try await relisten(after: control)
                if operationID != nil { answer = try await sendSource(body, to: fresh, operationID: UUID().uuidString) }
                else { answer = try await send(body, to: fresh) }
            }
            envelope = try JSONDecoder().decode([String: JSONValue].self, from: answer)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            Diagnostics.shared.record(.error, "jar.request", "source=\(site.key) node \(kind) failed duration=\(started.duration(to: .now)) error=\(error.localizedDescription)")
            throw error
        }
        if let message = PluginFailure.message(envelope) {
            Diagnostics.shared.record(.error, "jar.request", "source=\(site.key) node \(kind) failed duration=\(started.duration(to: .now)) error=\(message)")
            throw TVError.unsupported(message)
        }
        guard let text = envelope["result"]?.string, !text.isEmpty else {
            throw TVError.unsupported(L10n.text("The plugin returned no content. Try another source."))
        }
        Diagnostics.shared.record(.info, "jar.request", "source=\(site.key) node \(kind) complete duration=\(started.duration(to: .now)) bytes=\(text.utf8.count)")
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8))
        // Build 69: every worker address in the answer is canonicalized
        // under this bundle before the answer travels on — episode ids,
        // posters, feeds, stream addresses — so what gets stored and
        // displayed outlives the worker that minted it. Consumers
        // resolve at use (see WorkerAddress).
        return WorkerAddress.canonicalize(.object(decoded), bundle: bundleURL, origin: origin).object ?? decoded
    }

    /// The `/call` body for one bundle: downloads it, derives the profile identity the
    /// pool keys its workers on, and stages the local copy. Site requests and a bare
    /// wake-up (`bundleBase`) share it, so both always name the same worker.
    private func callBody(bundleURL: URL, origin: URL, params: [String: String], operationID: String?, http: HTTPClient) async throws -> Data {
        let data = try await PluginDownloads.shared.data(at: bundleURL, http: http)
        try Task.checkCancellation()
        // Each address keeps its own settings. The host reuses a small pool of idle bundles;
        // evicted workers restart with the same persisted profile on the next request.
        let key = LocalSourceLibrary.profileIdentity(at: bundleURL) ?? PluginChecksum.sha256(Data((bundleURL.absoluteString + "\n" + origin.absoluteString).utf8))
        let root = Self.storageRoot
        let bundle = try LocalSourceLibrary.localFile(at: bundleURL) ?? root.appendingPathComponent("Bundles/" + key + "-" + PluginChecksum.sha256(data) + ".js")
        try FileManager.default.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: bundle.path) { try data.write(to: bundle, options: .atomic) }
        var input: [String: JSONValue] = [
            "bundle": .string(bundle.path), "api": .string(bundleURL.absoluteString),
            "profile": .string(root.appendingPathComponent("Profiles/" + key).path),
            // Saved Quark/UC/Baidu sign-ins, which bundles with a config center take as their own.
            "cloudAccounts": .string(CloudDriveAccounts.fileURL.path),
            "proxy": Self.systemProxy(), "params": .object(params.mapValues(JSONValue.string)),
        ]
        if let operationID { input["operationId"] = .string(operationID) }
        return try JSONEncoder().encode(input)
    }

    /// The base a bundle listens on now (`http://127.0.0.1:<port>`), waking it first.
    /// The pool evicts idle workers and a restarted bundle listens on a new port, so
    /// the port written into a live entry dies with the old worker while the bundle
    /// itself is one wake-up away; a live fetch that names its bundle asks here and
    /// retries at the answer. The wake-up must name the worker the bundle's own
    /// traffic uses, and the pool key derives from the (bundle, origin) pair
    /// verbatim: a live entry's identity is the bundle's bare script address,
    /// while the subscription was fetched from — and its traffic still keys
    /// on — the address it was added with, checksum suffix and all; a bundle
    /// held in the local source library is wider still, its traffic running
    /// under a `sources.yingxia.invalid` asset address the entry never
    /// names. Asking under the entry's identity therefore wakes a different,
    /// blank-profile copy of the bundle (no panel-added spiders, no `/live`
    /// routes), so the identity is first resolved through the added
    /// subscriptions (`configureBundleOrigins`, alias keys included) and the
    /// wake-up goes out under the registered pair itself; an identity no
    /// subscription claims by name is then tried by content against the
    /// library-held bundles (build 73), and only an identity that matches
    /// nothing falls back to naming itself as its origin, as before. Nil
    /// when Node can't say; the caller keeps its written address.
    public func bundleBase(addedAddress: URL, http: HTTPClient) async -> URL? {
        guard Self.available else { return nil }
        // The added address may name the checksum file; the bundle is the script it checks.
        let identity = Self.bundleScriptURL(addedAddress)
        let bundleURL: URL
        let origin: URL
        if let registered = Self.registeredBundle(for: identity) {
            // Both halves of the registered pair, not the entry's bundle
            // address with the subscription's origin borrowed: the pool key
            // derives from the pair, so either half taken from the entry
            // still keys a different, blank-profile worker.
            bundleURL = registered.bundleURL
            origin = registered.origin
            Diagnostics.shared.record(.info, "live", "bundle base for \(identity.absoluteString) resolved via registered bundle \(registered.bundleURL.absoluteString) @ \(registered.origin.absoluteString)")
        } else if let matched = await Self.contentMatchedBundle(for: identity, http: http) {
            // Build 73: no subscription claims the identity by name, but
            // the script it serves is byte-identical to a library bundle's
            // — the entry names the same bundle by its outside address.
            // Wake that bundle's own worker, under its registered pair.
            bundleURL = matched.bundleURL
            origin = matched.origin
            Diagnostics.shared.record(.info, "live", "bundle base for \(identity.absoluteString) matched a library bundle by content; resolved via registered bundle \(matched.bundleURL.absoluteString) @ \(matched.origin.absoluteString)")
        } else {
            bundleURL = identity
            origin = addedAddress
            Diagnostics.shared.record(.info, "live", "bundle base for \(identity.absoluteString) matched no subscription; using the identity verbatim as origin")
        }
        guard let body = try? await callBody(bundleURL: bundleURL, origin: origin, params: ["catBase": "1"], operationID: nil, http: http),
              let control = try? await start() else { return nil }
        let answer: Data
        do { answer = try await send(body, to: control) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard let fresh = try? await relisten(after: control), let data = try? await send(body, to: fresh) else { return nil }
            answer = data
        } catch { return nil }
        guard let envelope = try? JSONDecoder().decode([String: JSONValue].self, from: answer),
              let text = envelope["result"]?.string, !text.isEmpty,
              let fields = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)),
              let address = fields["url"]?.string, let base = URL(string: address),
              base.scheme == "http", ["127.0.0.1", "localhost"].contains(base.host() ?? ""), base.port != nil else { return nil }
        Diagnostics.shared.record(.info, "node.start", "live entry woke its bundle at port \(base.port ?? 0)")
        return base
    }

    /// A bundle's media proxy address at the port the bundle listens on now. iOS takes back a suspended app's listening
    /// sockets and Node then listens again on new ports, so an episode that was playing when the screen went off can't
    /// reach its address any more (#485). Nil when the address is still current, or Node can't say.
    public func relocate(_ url: URL) async -> URL? {
        guard Self.available, let control = try? await start(),
              let body = try? JSONEncoder().encode(["relocate": url.absoluteString]) else { return nil }
        let answer: Data
        do { answer = try await send(body, to: control) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard let fresh = try? await relisten(after: control), let data = try? await send(body, to: fresh) else { return nil }
            answer = data
        } catch { return nil }
        guard let envelope = try? JSONDecoder().decode([String: JSONValue].self, from: answer),
              let address = envelope["result"]?.string, let moved = URL(string: address), moved.port != url.port else { return nil }
        Diagnostics.shared.record(.info, "node.start", "media proxy moved from port \(url.port ?? 0) to \(moved.port ?? 0)")
        return moved
    }

    /// The selected player's local proxy stays owned while paused; stop or replacement
    /// releases this lease. Old and rebound source ports resolve to the same worker.
    public func setPlaybackPinned(_ url: URL, pinned: Bool) async -> Bool {
        guard Self.available, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host?.lowercased() ?? ""),
              let control = try? await start(),
              let body = try? JSONEncoder().encode(["sourcePlayback": JSONValue.string(url.absoluteString), "pinned": .bool(pinned)]) else { return false }
        let answer: Data
        do { answer = try await send(body, to: control) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard let fresh = try? await relisten(after: control), let data = try? await send(body, to: fresh) else { return false }
            answer = data
        } catch { return false }
        let response = try? JSONDecoder().decode([String: JSONValue].self, from: answer)
        return response?["applied"] == .bool(true)
    }

    /// Terminates the pool worker for one bundle so the next request starts
    /// it fresh on its persisted profile. The pool has no other verb for
    /// this: eviction is idle-driven, and a worker serving a broken play is
    /// never idle soon enough. The bundle/profile pair sent here is the one
    /// `callBody` derives for the bundle's own traffic, so the verb names
    /// exactly the worker that traffic uses. True when a live worker was
    /// actually retired.
    public func restartWorker(bundleURL: URL, origin: URL, http: HTTPClient) async -> Bool {
        guard Self.available,
              let body = try? await callBody(bundleURL: bundleURL, origin: origin, params: [:], operationID: nil, http: http),
              let input = try? JSONDecoder().decode([String: JSONValue].self, from: body),
              let bundle = input["bundle"]?.string, let profile = input["profile"]?.string,
              let control = try? await start(),
              let verb = try? JSONEncoder().encode(["restartWorker": JSONValue.object(["bundle": .string(bundle), "profile": .string(profile)])]) else { return false }
        let answer: Data
        do { answer = try await send(verb, to: control) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard let fresh = try? await relisten(after: control), let data = try? await send(verb, to: fresh) else { return false }
            answer = data
        } catch { return false }
        let response = try? JSONDecoder().decode([String: JSONValue].self, from: answer)
        return response?["applied"] == .bool(true)
    }

    /// Forces the worker that owns a loopback port to rebind its bundle
    /// server, and reports the port it listens on now. The remedy is
    /// addressed by port, not by bundle identity: a bundle server whose
    /// listening socket died while its keep-alive control connections
    /// lived on keeps answering /call and minting addresses on the dead
    /// port, and the (bundle, profile) pair a site names does not
    /// necessarily key the worker that minted the address — builds 62/63
    /// retired a derived pair, reported success, and the dead address
    /// never changed. The host resolves the port through the same
    /// port-to-instance mapping `relocate` trusts, so the rebind lands
    /// on the worker that actually owns the address. `applied` is false
    /// when no live worker owns the port.
    public func relistenPort(_ port: Int) async -> (applied: Bool, port: Int?, previousPort: Int?) {
        guard Self.available, port > 0,
              let control = try? await start(),
              let verb = try? JSONEncoder().encode(["relistenPort": JSONValue.number(Double(port))]) else { return (false, nil, nil) }
        let answer: Data
        do { answer = try await send(verb, to: control) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard let fresh = try? await relisten(after: control), let data = try? await send(verb, to: fresh) else { return (false, nil, nil) }
            answer = data
        } catch { return (false, nil, nil) }
        let response = try? JSONDecoder().decode([String: JSONValue].self, from: answer)
        return (response?["applied"] == .bool(true), response?["port"]?.int, response?["previousPort"]?.int)
    }

    /// Removes one spider's persisted state from a bundle profile's
    /// databases, for a play failure that points at poisoned state: the
    /// spider resolves an address that answers no bytes, and a fresh
    /// worker on the same profile fails identically, so what the spider
    /// stored — and never refreshes — is the prime suspect. Only keys
    /// whose names carry one of the spider's own tokens are removed (the
    /// bundle's other spiders share these files), each changed file is
    /// first copied to a `.bak` sibling, and if the matched keys would
    /// take more than half a file, attribution is judged unsafe and the
    /// file is left untouched. Returns the removed key names,
    /// file-prefixed. Pure file work: no worker is woken, and the caller
    /// restarts the worker first so nothing can write the old state back
    /// over the cleanup.
    public func invalidateSpiderState(bundleURL: URL, origin: URL, tokens: [String]) async -> [String] {
        guard Self.available else { return [] }
        let key = LocalSourceLibrary.profileIdentity(at: bundleURL) ?? PluginChecksum.sha256(Data((bundleURL.absoluteString + "\n" + origin.absoluteString).utf8))
        let profile = Self.storageRoot.appendingPathComponent("Profiles/" + key, isDirectory: true)
        let wanted = Set(tokens.map { $0.lowercased() }.filter { $0.count >= 3 })
        guard !wanted.isEmpty else {
            Diagnostics.shared.record(.warning, "player", "site-state invalidation skipped: no usable token")
            return []
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: profile, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".db.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            Diagnostics.shared.record(.warning, "player", "site-state invalidation found no db file in profile \(key.prefix(8))")
            return []
        }
        var removed: [String] = []
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let matched = object.keys.filter { name in wanted.contains { name.lowercased().contains($0) } }
            guard !matched.isEmpty else { continue }
            guard matched.count * 2 <= object.count else {
                Diagnostics.shared.record(.warning, "player", "site-state invalidation skipped \(file.lastPathComponent): \(matched.count) of \(object.count) keys matched — attribution unsafe")
                continue
            }
            let backup = file.appendingPathExtension("bak")
            do {
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: file, to: backup)
                var next = object
                for name in matched { next[name] = nil }
                let rewritten = try JSONSerialization.data(withJSONObject: next, options: [.sortedKeys])
                try rewritten.write(to: file, options: .atomic)
                removed += matched.sorted().map { "\(file.lastPathComponent): \($0)" }
                Diagnostics.shared.record(.info, "player", "site-state invalidated \(file.lastPathComponent) keys=\(matched.sorted().joined(separator: ",")) backup=\(backup.lastPathComponent)")
            } catch {
                Diagnostics.shared.record(.warning, "player", "site-state invalidation failed for \(file.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if removed.isEmpty {
            Diagnostics.shared.record(.warning, "player", "site-state invalidation matched no keys tokens=\(wanted.sorted().joined(separator: ","))")
        }
        return removed
    }

    private func send(_ body: Data, to control: Control, timeout: TimeInterval = 150, controlOnly: Bool = false) async throws -> Data {
        guard let port = control.port, let token = control.token else {
            throw TVError.unsupported(control.error ?? L10n.text("The CatPawOpen runtime stopped. Quit and reopen the app to use these sources."))
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/call")!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "x-yingxia-token")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = body
        let transport = controlOnly ? sourceControlSession : session
        return try await transport.data(for: request).0
    }

    /// A cancelled URLSession request closes its socket before Node's source handler
    /// necessarily exits. Keep the caller's real admission slot until Node acknowledges
    /// that handler/HTTP cleanup finished. Detached cleanup does not inherit cancellation.
    private func sendSource(_ body: Data, to control: Control, operationID: String) async throws -> Data {
        try Task.checkCancellation()
        var input = try JSONDecoder().decode([String: JSONValue].self, from: body)
        input["operationId"] = .string(operationID)
        let tagged = try JSONEncoder().encode(input)
        return try await withTaskCancellationHandler {
            do {
                let answer = try await send(tagged, to: control)
                try await Task.detached { try await self.waitForSourceCompletion(operationID, control: control, cancel: false) }.value
                try Task.checkCancellation()
                return answer
            } catch {
                await cancelSource(operationID, control: control)
                throw error
            }
        } onCancel: {
            Task.detached { await self.cancelSource(operationID, control: control) }
        }
    }

    private func cancelSource(_ id: String, control: Control) async {
        _ = try? await Task.detached { try await self.waitForSourceCompletion(id, control: control, cancel: true) }.value
    }

    private func waitForSourceCompletion(_ id: String, control: Control, cancel: Bool) async throws {
        let input: [String: JSONValue] = ["sourceOperation": .string(cancel ? "cancelAndWait" : "wait"), "operationId": .string(id)]
        let body = try JSONEncoder().encode(input)
        var current = control
        while true {
            do {
                let answer = try await send(body, to: current, controlOnly: true)
                let envelope = try JSONDecoder().decode([String: JSONValue].self, from: answer)
                if envelope["completed"] == .bool(true) { return }
            } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                if let fresh = try? await relisten(after: current) { current = fresh }
            } catch {
                // A long-poll transport deadline says nothing about the actual source
                // worker. Retry this single waiter while retaining its admission slot.
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Starts Node at most once; a failed start stays failed until the app relaunches.
    private func start() async throws -> Control {
        if let control { return try await control.value }
        let task = Task.detached { try await Self.launch() }
        control = task
        return try await task.value
    }

    /// The control port found refusing: requests that fail together share one relisten.
    private func relisten(after stale: Control) async throws -> Control {
        if let current = try await control?.value, current.port != stale.port { return current }
        let task = relistening ?? Task.detached { try await Self.relisten(from: stale) }
        relistening = task
        defer { relistening = nil }
        let fresh = try await task.value
        control = Task { fresh }
        return fresh
    }

    private static func relisten(from stale: Control) async throws -> Control {
        let file = storageRoot.appendingPathComponent("control.json")
        func current() -> Control? {
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Control.self, from: $0) }
        }
        if let control = current(), control.port != stale.port { return control }
        Diagnostics.shared.record(.warning, "node.start", "port \(stale.port ?? 0) refused; asking Node to listen again")
        let handle = try FileHandle(forWritingTo: relistenFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if let control = current(), control.port != stale.port {
                Diagnostics.shared.record(.info, "node.start", "listening again on port \(control.port ?? 0)")
                return control
            }
        }
        Diagnostics.shared.record(.error, "node.start", "Node did not listen again within 5 s")
        return Control(error: L10n.text("The CatPawOpen runtime stopped. Quit and reopen the app to use these sources."))
    }

    /// The HTTP proxy set in Settings > Wi-Fi, which Node's own sockets would bypass. A proxy set by a PAC file
    /// isn't followed; a VPN-style proxy app needs nothing, since iOS routes Node's sockets through it.
    private static func systemProxy() -> JSONValue {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return .null }
        for scheme in ["HTTPS", "HTTP"] {
            guard settings[scheme + "Enable"] as? Int == 1, let host = settings[scheme + "Proxy"] as? String, !host.isEmpty,
                  let port = settings[scheme + "Port"] as? Int else { continue }
            let exceptions = (settings["ExceptionsList"] as? [String] ?? []).map(JSONValue.string)
            return .object(["host": .string(host), "port": .number(Double(port)), "exceptions": .array(exceptions)])
        }
        return .null
    }

    private static func launch() async throws -> Control {
        typealias NodeStart = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        guard let main = Bundle.main.url(forResource: "main", withExtension: "mjs", subdirectory: "NodeHost"),
              let library = Bundle.main.privateFrameworksURL?.appendingPathComponent("NodeMobile.framework/NodeMobile"),
              let handle = dlopen(library.path, RTLD_NOW), let symbol = dlsym(handle, "node_start") else {
            let reason = dlerror().map { String(cString: $0) } ?? "missing files"
            Diagnostics.shared.record(.error, "node.start", reason)
            return Control(error: L10n.text("This device can't run CatPawOpen sources."))
        }
        let nodeStart = unsafeBitCast(symbol, to: NodeStart.self)
        let file = storageRoot.appendingPathComponent("control.json")
        try? FileManager.default.removeItem(at: file)
        // Node watches this file; it has to exist first.
        FileManager.default.createFile(atPath: relistenFile.path, contents: nil)
        // Node 26 decrypts RSA PKCS#1 v1.5 (瓜子 signs in with it) through OpenSSL's implicit rejection, so it
        // needs no --security-revert, which it would refuse as an unknown CVE.
        let arguments = ["node", main.path, file.path, relistenFile.path]
        let thread = Thread {
            // node_start expects its arguments in one contiguous block that lives as long as Node.
            let strings = arguments.map { Array($0.utf8CString) }
            let block = UnsafeMutablePointer<CChar>.allocate(capacity: strings.reduce(0) { $0 + $1.count })
            var argv: [UnsafeMutablePointer<CChar>?] = []
            var offset = 0
            for string in strings {
                (block + offset).initialize(from: string, count: string.count)
                argv.append(block + offset)
                offset += string.count
            }
            argv.append(nil)
            let status = argv.withUnsafeMutableBufferPointer { nodeStart(Int32(arguments.count), $0.baseAddress) }
            Diagnostics.shared.record(.error, "node.start", "Node exited with status \(status)")
            let stopped = ["error": L10n.text("The CatPawOpen runtime stopped. Quit and reopen the app to use these sources.")]
            try? JSONEncoder().encode(stopped).write(to: file, options: .atomic)
        }
        thread.name = "nodejs"
        thread.stackSize = 2 << 20
        thread.start()
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: file), let control = try? JSONDecoder().decode(Control.self, from: data) {
                Diagnostics.shared.record(.info, "node.start", control.error == nil ? "ready" : "stopped")
                return control
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Diagnostics.shared.record(.error, "node.start", "Node did not start within 30 s")
        return Control(error: L10n.text("The CatPawOpen runtime stopped. Quit and reopen the app to use these sources."))
    }

    private static let relistenFile = storageRoot.appendingPathComponent("relisten")

    /// Bundles download again on demand, but profiles hold their settings (sign-ins among them), so they stay
    /// out of purgeable Caches. Apple TV apps can only write to Caches.
    static let storageRoot: URL = {
        let manager = FileManager.default
        #if os(tvOS)
        let directory = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let directory = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        let root = manager.urls(for: directory, in: .userDomainMask)[0].appendingPathComponent("com.tvbox.yingxia/EmbeddedNode", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return root
    }()
}
#endif
