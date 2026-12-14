#if os(iOS) || os(tvOS)
import Foundation

@_silgen_name("TVPythonRequest")
private func pythonRequest(_ resources: UnsafePointer<CChar>, _ request: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?

/// Python sources on iOS and tvOS. One CPython embedded in the app (`ApplePython.c`) runs the same
/// `host.py` and `base/` as the Mac's sandboxed Python process. Each source keeps its own spider,
/// profile and media proxy; a spider answers one request at a time, and sources run side by side.
/// Requests stop cooperatively at source bytecode, sleeps and tracked network reads. Native work
/// keeps its real worker slot until it returns; searches wait for that fence before replacing a source.
public actor EmbeddedPythonHost {
    public static let shared = EmbeddedPythonHost()
    private var backupSuspended = false
    private var backupGeneration = 0
    private var hasStarted = false
    private var backupCommandTask: Task<String, Error>?
    private var backupCommandResult: Result<String, Error>?
    private var backupCommandName: String?
    /// Only builds that embedded `Scripts/build-apple-python.sh`'s output have Python.
    public static let available: Bool = {
        guard let frameworks = Bundle.main.privateFrameworksURL,
              Bundle.main.url(forResource: "host", withExtension: "py", subdirectory: "PythonHost") != nil else { return false }
        return FileManager.default.fileExists(atPath: frameworks.appendingPathComponent("Python.framework/Python").path)
    }()
    private let worker = SerializedPluginWorker(timeout: 150, width: EmbeddedJarHost.searchWidth, abandon: { resources, id in
        let command = "{\"command\":\"cancel\",\"request\":\"\(id)\"}"
        resources.withCString { resources in
            command.withCString { command in
                if let output = pythonRequest(resources, command) { free(output) }
            }
        }
    }) { resources, json in
        resources.withCString { resources in
            json.withCString { json in
                guard let output = pythonRequest(resources, json) else {
                    return .failure(TVError.unsupported("The Python runtime returned no response."))
                }
                defer { free(output) }
                return .success(String(cString: output))
            }
        }
    }

    public func request(site: Site, scriptURL: URL, params: [String: String], http: HTTPClient, origin: URL) async throws -> [String: JSONValue] {
        let generation = backupGeneration
        try checkBackupGeneration(generation)
        guard Self.available, let resources = Bundle.main.resourcePath else {
            throw TVError.unsupported(L10n.text("This source requires a Python runtime, which is not available on this platform."))
        }
        let data = try await PluginDownloads.shared.data(at: scriptURL, http: http)
        try Task.checkCancellation()
        try checkBackupGeneration(generation)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let identity = Data((scriptURL.absoluteString + "\n" + site.key + "\n" + site.api + "\n" + origin.absoluteString).utf8) + (try encoder.encode(site.raw))
        let profileKey = LocalSourceLibrary.profileIdentity(at: scriptURL) ?? PluginChecksum.sha256(identity)
        let local = try LocalSourceLibrary.localFile(at: scriptURL)
        let version = scriptURL.pathComponents.filter { $0 != "/" }.dropFirst().first
        let digest = local != nil ? version ?? PluginChecksum.sha256(data) : PluginChecksum.sha256(data)
        // A changed script at the same address is a new session; its profile (spider cache) stays.
        let session = profileKey + "-" + digest
        let root = Self.storageRoot
        let script = local ?? root.appendingPathComponent("Scripts/" + digest + ".py")
        let job = root.appendingPathComponent("Sessions/" + session, isDirectory: true)
        let localIdentity = Data(("python-local\n" + origin.absoluteString + "\n" + site.sourceKey).utf8)
        let localStore = root.appendingPathComponent("Profiles/" + PluginChecksum.sha256(localIdentity) + "/local.json")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: script.path) { try data.write(to: script, options: .atomic) }
        var ext = ""
        if let value = try site.pluginExtension(origin: origin) { ext = try value.string ?? String(decoding: encoder.encode(value), as: UTF8.self) }
        // A legacy `py_` source's ext is the script itself; the host then reads `?extend=` from it.
        if site.api.hasPrefix("py_") { ext = "" }
        let input: [String: JSONValue] = [
            "session": .string(session), "script": .string(script.path), "cache": .string(job.path),
            "backupGeneration": .number(Double(generation)),
            "sourceDirectory": .string(local != nil ? LocalSourceLibrary.storageRoot.appendingPathComponent(scriptURL.pathComponents.filter { $0 != "/" }[0] + "/versions/" + digest).path : ""),
            "profile": .string(root.appendingPathComponent("Profiles/" + profileKey).path),
            "localStore": .string(localStore.path),
            "api": .string(scriptURL.absoluteString), "key": .string(site.sourceKey), "ext": .string(ext),
            "timeoutSeconds": .number(params["wd"] != nil ? 25 : 140),
            "params": .object(params.mapValues(JSONValue.string)),
        ]
        let json = String(decoding: try encoder.encode(input), as: UTF8.self)
        let kind = EmbeddedJarHost.kind(params)
        let started = ContinuousClock.now
        Diagnostics.shared.record(.info, "jar.request", "source=\(site.key) python \(kind) begin")
        let response = try await run(resources: resources, json: json, search: params["wd"] != nil)
        let envelope = try await CatalogResponseParser.decode(Data(response.utf8))
        if let message = PluginFailure.message(envelope) {
            Diagnostics.shared.record(.error, "jar.request", "source=\(site.key) python \(kind) failed duration=\(started.duration(to: .now)) error=\(message)")
            throw TVError.unsupported(message)
        }
        guard let text = envelope["result"]?.string, !text.isEmpty else {
            throw TVError.unsupported(L10n.text("The plugin returned no content. Try another source."))
        }
        Diagnostics.shared.record(.info, "jar.request", "source=\(site.key) python \(kind) complete duration=\(started.duration(to: .now)) bytes=\(text.utf8.count)")
        return try await CatalogResponseParser.decode(Data(text.utf8), maximumBytes: params["wd"] == nil ? BoundedHTTPData.catalogBytes : BoundedHTTPData.searchBytes)
    }

    /// Parse syntax and discover entries before replacing a good imported version; no script code executes.
    public func validate(files: [String: String]) async throws -> [String] {
        try checkBackupGeneration(backupGeneration)
        guard Self.available, let resources = Bundle.main.resourcePath else {
            throw TVError.unsupported("Python 运行组件不可用，无法验证脚本")
        }
        let input: [String: JSONValue] = ["validatePython": .object(files.mapValues(JSONValue.string)),
                                         "backupGeneration": .number(Double(backupGeneration))]
        let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        let response = try await run(resources: resources, json: json, search: false)
        let value = try JSONDecoder().decode([String: JSONValue].self, from: Data(response.utf8))
        if let message = value["error"]?.string { throw TVError.unsupported(message) }
        let entries = value["entries"]?.array?.compactMap(\.string).sorted() ?? []
        guard !entries.isEmpty else { throw TVError.unsupported("没有定义 Spider 或 createSpider() 的 Python 入口") }
        return entries
    }

    /// Holds an already running Python proxy for the current player, including a long pause.
    /// A new owner replaces the previous owner; releasing an older source cannot unpin the new one.
    /// Only exact loopback Python proxy URLs reach the host, and this never creates a source session.
    @discardableResult
    public func setPlaybackPinned(url: URL, pinned: Bool) async -> Bool {
        guard !backupSuspended, Self.available, let resources = Bundle.main.resourcePath,
              url.scheme?.lowercased() == "http", ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port != nil, url.path == "/py-proxy" else { return false }
        do {
            let input: [String: JSONValue] = ["command": .string("playbackPin"), "url": .string(url.absoluteString), "pinned": .bool(pinned)]
            let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            let response = try await worker.immediate(resources: resources, json: json)
            let value = try JSONDecoder().decode([String: JSONValue].self, from: Data(response.utf8))
            return value["pinned"] == .bool(true)
        } catch {
            Diagnostics.shared.record(.debug, "python.proxy", "Playback proxy ownership could not be updated: \(error.localizedDescription)")
            return false
        }
    }

    private func run(resources: String, json: String, search: Bool) async throws -> String {
        guard !backupSuspended else { throw CancellationError() }
        hasStarted = true
        return try await worker.request(resources: resources, json: json, search: search, waitForExecutionOnCancel: true)
    }

    /// CPython cannot safely kill a source in native code. The host cancels and
    /// drains real scopes/proxies and refuses replacement while any owner lives.
    public func prepareForBackupRestore() async throws {
        if !backupSuspended { backupGeneration += 1 }
        backupSuspended = true
        guard hasStarted else { return }
        try await backupCommand("backupPrepare", acknowledgement: "prepared")
    }

    public func reloadAfterBackup() async throws {
        if hasStarted { try await backupCommand("backupResume", acknowledgement: "resumed") }
        backupSuspended = false
    }

    private func checkBackupGeneration(_ generation: Int) throws {
        guard !backupSuspended, generation == backupGeneration else { throw CancellationError() }
    }

    private func backupCommand(_ command: String, acknowledgement: String) async throws {
        guard let resources = Bundle.main.resourcePath else { throw TVError.unsupported("Python 运行目录不可用") }
        if backupCommandTask != nil, backupCommandName != command {
            // A timed-out C call may still own the GIL. Do not let a resume race
            // its later preparation and unexpectedly pause a fresh runtime.
            _ = try await waitForBackupCommand()
            backupCommandTask = nil; backupCommandResult = nil
        }
        if backupCommandTask == nil {
            let input: [String: JSONValue] = ["command": .string(command), "timeoutSeconds": .number(20),
                                             "backupGeneration": .number(Double(backupGeneration))]
            let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            let worker = worker
            let job = Task.detached { try await worker.immediate(resources: resources, json: json) }
            backupCommandTask = job; backupCommandName = command; backupCommandResult = nil
            Task { self.backupCommandResult = await job.result }
        }
        let response = try await waitForBackupCommand()
        backupCommandTask = nil; backupCommandResult = nil; backupCommandName = nil
        let value = try JSONDecoder().decode([String: JSONValue].self, from: Data(response.utf8))
        guard value[acknowledgement] == .bool(true) else {
            throw TVError.unsupported(value["error"]?.string ?? "Python 来源仍在结束任务，请稍后重试备份恢复。")
        }
    }

    private func waitForBackupCommand() async throws -> String {
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline {
            if let result = backupCommandResult { return try result.get() }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TVError.unsupported("Python 来源仍有原生任务运行，尚未开始恢复备份，请稍后重试。")
    }

    /// Scripts download again on demand, but profiles hold what spiders cache (sign-ins among it),
    /// so iOS keeps them out of purgeable Caches. tvOS only permits Caches.
    static let storageRoot: URL = {
        let manager = FileManager.default
        #if os(iOS)
        let root = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("com.tvbox.yingxia/EmbeddedPython", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return root
        #else
        return manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.tvbox.yingxia/EmbeddedPython", isDirectory: true)
        #endif
    }()
}
#endif
