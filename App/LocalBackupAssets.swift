import Foundation
import CryptoKit
import Darwin
#if canImport(TVCore)
import TVCore
#endif

/// The only filesystem destinations a ZIP restore may write. No runtime root,
/// general Caches directory, downloaded video, or external document grant is exposed.
enum LocalBackupAssets {
    struct Environment: Sendable {
        let container: URL
        var support: URL { container.appendingPathComponent("Library/Application Support") }
        var documents: URL { container.appendingPathComponent("Documents") }
        var caches: URL { container.appendingPathComponent("Library/Caches") }
        static var current: Self { Self(container: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) }
    }
    private struct Root {
        let id: String
        let url: URL
        let owners: Set<LocalBackupCategory>
        let accepts: (String) -> Bool
    }
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case let .invalid(message): return "备份文件无效：" + message }
        }
    }
    private static func roots(_ environment: Environment) -> [Root] {
        func support(_ id: String, _ path: String, _ owners: Set<LocalBackupCategory>,
                     _ accepts: @escaping (String) -> Bool = { _ in true }) -> Root {
            Root(id: id, url: environment.support.appendingPathComponent(path), owners: owners, accepts: accepts)
        }
        return [
            support("sources", "LocalSources", [.sources, .python], { path in
                let parts = path.split(separator: "/"); return parts.count >= 4 && hex64(String(parts[0])) && parts[1] == "versions" && hex64(String(parts[2]))
            }),
            support("importedSources", "ImportedFiles", [.sources, .python], { !$0.contains("/") && !$0.hasPrefix(".") }),
            support("html", "HTMLHome", [.html], { !$0.contains("/") && $0.hasSuffix(".html") && !$0.hasSuffix(".execution.html") }),
            support("manga", "com.tvbox.yingxia/Manga", [.manga], { path in
                ["sources.json", "repositories.json", "repository-entries.json", "favorites.json", "history.json"].contains(path)
                    || (path.hasPrefix("Sources/") && path.hasSuffix(".js") && path.split(separator: "/").count == 2)
                    || (path.hasPrefix("Repositories/") && path.hasSuffix(".json") && path.split(separator: "/").count == 2 && hex64(String(path.dropFirst(13).dropLast(5))))
            }),
            support("reading", "com.tvbox.yingxia/Novels", [.reading], { path in
                ["shelf.json", "lists.json", "switches.json", "offers.json", "reader-background.jpg"].contains(path)
                    || (path.hasPrefix("Lists/") && path.hasSuffix(".json") && path.split(separator: "/").count == 2
                        && hex64(String(path.dropFirst(6).dropLast(5))))
            }),
            support("readingProfiles", "com.tvbox.yingxia/Novels/Profiles", [.accounts], { !$0.contains("/") && $0.hasSuffix(".json") }),
            support("mangaData", "com.tvbox.yingxia/Manga/SourceData", [.accounts], { $0.hasSuffix(".json") }),
            support("mangaProfiles", "com.tvbox.yingxia/Manga/Profiles", [.accounts], profilePath),
            support("musicExtensions", "com.tvbox.yingxia/MusicExtensions", [.music], { !$0.contains("/") && $0.hasSuffix(".js") }),
            support("lxSources", "com.tvbox.yingxia/LXSources", [.music], { !$0.contains("/") && $0.hasSuffix(".js") }),
            support("musicState", "", [.music], { $0 == "music-library.json" }),
            support("musicDownloads", "Downloads/Music", [.music]),
            support("fonts", "PlayerFonts", [.settings, .onlineSubtitles, .danmaku], { !$0.contains("/") && ["ttf", "otf"].contains(($0 as NSString).pathExtension.lowercased()) }),
            support("tmdb", "", [.tmdb], { $0 == "tmdb-choices.json" }),
            support("subtitles", "com.tvbox.yingxia/EmbeddedNode/MediaServices/subtitles", [.onlineSubtitles], { !$0.contains("/") && ($0 == "downloads.json" || ["srt", "ass", "ssa", "vtt"].contains(($0 as NSString).pathExtension.lowercased())) }),
            support("danmaku", "com.tvbox.yingxia/EmbeddedNode/MediaServices/danmaku-cache", [.danmaku], { !$0.contains("/") && $0.hasSuffix(".xml") && hex64(String($0.dropLast(4))) }),
            Root(id: "localMedia", url: environment.documents.appendingPathComponent("LocalMedia"), owners: [.localMedia], accepts: { _ in true }),
            support("localMediaLibrary", "LocalMediaLibrary", [.localMedia], { !$0.contains("/") && $0.hasSuffix(".json") }),
            support("pushMediaLibrary", "PushMediaLibrary", [.localMedia], { !$0.contains("/") && $0.hasSuffix(".json") }),
            support("cloudAccounts", "com.tvbox.yingxia/CloudDrive", [.accounts], { ["accounts.json", "alist.json"].contains($0) }),
            support("bilibili", "com.tvbox.yingxia/Bilibili", [.accounts], { $0 == "account.json" }),
            support("douyin", "com.tvbox.yingxia/Douyin", [.accounts], { $0 == "account.json" }),
            support("telegram", "com.tvbox.yingxia/EmbeddedNode/MediaServices/telegram", [.telegram], { $0 == "session.json" }),
            support("nodeProfiles", "com.tvbox.yingxia/EmbeddedNode/Profiles", [.accounts], profilePath),
            support("pythonProfiles", "com.tvbox.yingxia/EmbeddedPython/Profiles", [.accounts], profilePath),
            Root(id: "scriptProfiles", url: environment.caches.appendingPathComponent("com.tvbox.yingxia/Scripts/Profiles"), owners: [.accounts], accepts: { profilePath($0) && $0.hasSuffix("/preferences.json") }),
            support("models", "LocalASR/models", [.offlineModels], { path in
                let parts = path.split(separator: "/"); return parts.count == 2 && !parts[0].hasPrefix(".") && !parts[1].hasPrefix(".")
            })
        ]
    }
    private static func profilePath(_ path: String) -> Bool {
        !path.split(separator: "/").contains(where: { $0 == "__pycache__" || $0.hasPrefix(".download-") || $0.hasPrefix(".replaced-") })
            && !["pyc", "pyo", "pid", "lock", "sock"].contains((path as NSString).pathExtension.lowercased())
    }
    static func hex64(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0") && !path.contains(":")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    private static func owner(_ root: Root, categories: Set<LocalBackupCategory>) -> LocalBackupCategory? {
        if root.id == "fonts" { return [.settings, .onlineSubtitles, .danmaku].first(where: categories.contains) }
        return root.owners.intersection(categories).sorted { $0.rawValue < $1.rawValue }.first
    }
    static func value(_ key: String, settings: [String: Data]) throws -> Any? {
        guard let data = settings[key] else { return nil }
        guard let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              object.count == 1, let value = object["value"] else { throw Failure.invalid("设置结构错误") }
        return value
    }
    private static func object(_ key: String, settings: [String: Data]) throws -> Any? {
        guard let value = try value(key, settings: settings) else { return nil }
        if let bytes = value as? Data { return try JSONSerialization.jsonObject(with: bytes) }
        return value
    }
    private static func readObject(_ file: URL) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: file, options: .mappedIfSafe))
    }
    private static func web(_ value: Any?) -> Bool {
        guard let string = value as? String, let url = URL(string: string) else { return false }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
    }
    /// All selected file bytes are copied immediately; a journal never points at
    /// live mutable storage. Remote script bodies are included only in private undo.
    static func collect(categories: Set<LocalBackupCategory>, settings: [String: Data], payload: LocalBackupPayload,
                        into directory: URL, environment: Environment, portable: Bool,
                        localDanmakuIDs: Set<String> = []) throws -> [LocalBackupPackage.Asset] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var result: [LocalBackupPackage.Asset] = []
        let sourceRecords = try (payload.sourceRecords ?? []).map { data -> [String: Any] in
            guard let record = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalid("来源索引错误") }
            return record
        }
        let subscriptions = payload.subscriptions.isEmpty ? [] : (try JSONSerialization.jsonObject(with: payload.subscriptions) as? [[String: Any]] ?? [])
        let groups = payload.sourceGroups.isEmpty ? [:] : (try JSONSerialization.jsonObject(with: payload.sourceGroups) as? [String: String] ?? [:])
        for root in roots(environment) {
            guard let category = owner(root, categories: categories) else { continue }
            try Task.checkCancellation()
            var explicitlySelected: [String: LocalBackupCategory]?
            if root.id == "sources" {
                explicitlySelected = [:]
                for record in sourceRecords {
                    guard let id = record["id"] as? String, let version = record["version"] as? String, hex64(id), hex64(version),
                          let group = record["group"] as? String, ["python", "subscription"].contains(group) else { throw Failure.invalid("来源标识错误") }
                    let assigned: LocalBackupCategory = group == "python" ? .python : .sources
                    guard categories.contains(assigned) else { continue }
                    let inputs = record["input"] as? [String] ?? []
                    if portable && !inputs.isEmpty && inputs.allSatisfy({ web($0) }) { continue }
                    let prefix = id + "/versions/" + version + "/"
                    let manifestFile = try safeFile(root: root.url, path: prefix + "manifest.json", environment: environment)
                    if !FileManager.default.fileExists(atPath: manifestFile.path), !inputs.isEmpty && inputs.allSatisfy({ web($0) }) { continue }
                    guard let manifest = try readObject(manifestFile) as? [String: Any],
                          let hashes = manifest["sha256"] as? [String: String], !hashes.isEmpty,
                          manifest["version"] as? String == version, manifest["engine"] as? String == record["format"] as? String else { throw Failure.invalid("来源文件清单错误") }
                    let signature = hashes.keys.sorted().map { $0 + "\0" + hashes[$0]! }.joined(separator: "\n")
                    guard SHA256.hash(data: Data(signature.utf8)).map({ String(format: "%02x", $0) }).joined() == version else { throw Failure.invalid("来源版本校验失败") }
                    explicitlySelected?[prefix + "manifest.json"] = assigned
                    for (path, expected) in hashes {
                        guard safePath(path), hex64(expected) else { throw Failure.invalid("来源路径错误") }
                        let actual = try LocalBackupPackage.digest(file: safeFile(root: root.url, path: prefix + path, environment: environment))
                        guard actual.sha256 == expected else { throw Failure.invalid("来源文件校验失败") }
                        explicitlySelected?[prefix + path] = assigned
                    }
                }
            } else if root.id == "importedSources" {
                explicitlySelected = [:]
                for entry in subscriptions {
                    guard let address = entry["address"] as? String, let url = URL(string: address), url.host == "files.yingxia.invalid" else { continue }
                    let assigned: LocalBackupCategory = groups[address] == "python" ? .python : .sources
                    guard categories.contains(assigned), url.pathComponents.count == 2, safePath(url.lastPathComponent) else { continue }
                    explicitlySelected?[url.lastPathComponent] = assigned
                }
            } else if root.id == "html", portable {
                let library = try object("local.htmlHome.v1", settings: settings) as? [String: Any]
                explicitlySelected = Dictionary((library?["sources"] as? [[String: Any]] ?? []).compactMap { row -> (String, LocalBackupCategory)? in
                    guard let name = row["filename"] as? String else { return nil }; return (name, category)
                }, uniquingKeysWith: { first, _ in first })
            } else if root.id == "musicState" || root.id == "tmdb" {
                let path = root.id == "musicState" ? "music-library.json" : "tmdb-choices.json"
                explicitlySelected = FileManager.default.fileExists(atPath: root.url.appendingPathComponent(path).path) ? [path: category] : [:]
            } else if ["musicExtensions", "lxSources"].contains(root.id), portable {
                let key = root.id == "musicExtensions" ? "musicExtensions" : "musicLXSources"
                let rows = try object(key, settings: settings) as? [[String: Any]] ?? []
                explicitlySelected = Dictionary(rows.compactMap { row -> (String, LocalBackupCategory)? in
                    guard !web(row["origin"]), let id = row["id"] as? String else { return nil }; return (id + ".js", category)
                }, uniquingKeysWith: { first, _ in first })
            } else if root.id == "models" {
                explicitlySelected = [:]
                for name in try children(root.url, environment: environment) where !name.hasPrefix(".") {
                    let path = name + "/manifest.json", file = try safeFile(root: root.url, path: path, environment: environment)
                    guard FileManager.default.fileExists(atPath: file.path), let model = try readObject(file) as? [String: Any],
                          model["id"] as? String == name, let files = model["files"] as? [[String: Any]], !files.isEmpty else { continue }
                    explicitlySelected?[path] = category
                    for item in files {
                        guard let filename = item["name"] as? String, safePath(filename), !filename.contains("/"),
                              let hash = item["sha256"] as? String, let bytes = item["bytes"] as? NSNumber else { throw Failure.invalid("语音包清单错误") }
                        let modelPath = name + "/" + filename
                        let actual = try LocalBackupPackage.digest(file: safeFile(root: root.url, path: modelPath, environment: environment))
                        guard actual.bytes == bytes.uint64Value, actual.sha256 == hash else { throw Failure.invalid("语音包文件校验失败") }
                        explicitlySelected?[modelPath] = category
                    }
                }
            } else if root.id == "danmaku", portable {
                explicitlySelected = Dictionary(localDanmakuIDs.filter(hex64).map { ($0 + ".xml", category) }, uniquingKeysWith: { first, _ in first })
                // Purged caches are optional; their absence does not invalidate history.
                explicitlySelected = explicitlySelected?.filter { FileManager.default.fileExists(atPath: root.url.appendingPathComponent($0.key).path) }
            }
            var names = try explicitlySelected.map { Array($0.keys) } ?? files(in: root.url, environment: environment)
            if root.id == "manga", portable {
                let index = root.url.appendingPathComponent("sources.json")
                let rows = FileManager.default.fileExists(atPath: index.path) ? try readObject(index) as? [[String: Any]] ?? [] : []
                let local = Set(rows.filter { !web($0["origin"]) }.compactMap { $0["key"] as? String }.map { "Sources/" + $0 + ".js" })
                names.removeAll { $0.hasPrefix("Sources/") && !local.contains($0) }
            }
            for path in names.sorted() where root.accepts(path) {
                guard safePath(path) else { throw Failure.invalid("备份路径错误") }
                let source = try safeFile(root: root.url, path: path, environment: environment)
                let archivePath = "assets/" + root.id + "/" + path
                let target = try safeFile(root: directory, path: archivePath, environment: nil, createParents: true)
                try copy(source, to: target)
                if root.id == "telegram" { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path) }
                let digest = try LocalBackupPackage.digest(file: target)
                result.append(.init(category: explicitlySelected?[path] ?? category, root: root.id, path: path,
                                    archivePath: archivePath, bytes: digest.bytes, sha256: digest.sha256))
            }
        }
        return result
    }
    /// Resolves all destination parents before mutation, rejecting symlinks even
    /// when they resolve back into the app, and validates staged content hashes.
    static func validate(_ package: LocalBackupPackage, environment: Environment) throws {
        let registry = Dictionary(uniqueKeysWithValues: roots(environment).map { ($0.id, $0) })
        var seen = Set<String>()
        for asset in package.manifest.files {
            guard let root = registry[asset.root], root.owners.contains(asset.category), package.manifest.categories.contains(asset.category),
                  safePath(asset.path), root.accepts(asset.path), safePath(asset.archivePath),
                  seen.insert((asset.root + "/" + asset.path).precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw Failure.invalid("不支持的文件位置或类别") }
            _ = try safeFile(root: root.url, path: asset.path, environment: environment)
            let source = try safeFile(root: package.directory, path: asset.archivePath, environment: nil)
            let digest = try LocalBackupPackage.digest(file: source)
            guard digest.bytes == asset.bytes, digest.sha256 == asset.sha256 else { throw Failure.invalid("文件摘要不一致") }
            if asset.root == "telegram" {
                guard package.manifest.telegramSessionIncluded, asset.bytes <= 8192 else { throw Failure.invalid("TG 登录信息格式错误") }
                try validateTelegramSession(Data(contentsOf: source))
            }
            if isIndex(asset) {
                let object = try readObject(source)
                guard object is [String: Any] || object is [Any] else { throw Failure.invalid("索引文件不是对象或列表") }
                try validateIndex(object, asset: asset)
            }
        }
        try validateSourceFiles(package)
        try validateModels(package)
        try validateCatalogFiles(package)
    }
    private static func isIndex(_ asset: LocalBackupPackage.Asset) -> Bool {
        asset.path.hasSuffix(".json") && !["sources", "models", "nodeProfiles", "pythonProfiles", "mangaProfiles", "readingProfiles", "scriptProfiles", "telegram"].contains(asset.root)
            && !(asset.root == "reading" && asset.path.hasPrefix("Lists/"))
    }
    private static func validateTelegramSession(_ data: Data) throws {
        struct Session: Decodable {
            let version: Int
            let session: String
            let displayName: String
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["version", "session", "displayName"],
              let value = try? JSONDecoder().decode(Session.self, from: data), value.version == 1,
              value.session.utf8.count <= 4096, value.session.first == "1",
              let bytes = Data(base64Encoded: String(value.session.dropFirst())), bytes.count >= 262,
              value.displayName.unicodeScalars.count <= 200 else { throw Failure.invalid("TG 登录信息格式错误") }
        func isIPAddress(_ address: String) -> Bool {
            guard !address.utf8.contains(0) else { return false }
            func isIPv4(_ value: String) -> Bool {
                let parts = value.split(separator: ".", omittingEmptySubsequences: false)
                return parts.count == 4 && parts.allSatisfy { part in
                    (1...3).contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) }
                        && (part.count == 1 || part.first != "0") && (Int(part) ?? 256) <= 255
                }
            }
            if !address.contains(":") { return isIPv4(address) }
            let parts = address.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                // Node net.isIP allows an IPv6 zone containing these ASCII bytes.
                guard !parts[1].isEmpty, parts[1].utf8.allSatisfy({
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58].contains($0)
                }) else { return false }
            }
            let host = String(parts[0])
            // Darwin accepts leading-zero IPv4 segments; Node's IP grammar does not,
            // including the dotted suffix of an IPv4-mapped IPv6 address.
            if host.contains("."), !isIPv4(String(host.split(separator: ":", omittingEmptySubsequences: false).last ?? "")) { return false }
            var ipv6 = in6_addr()
            return host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1
        }
        let portOffset: Int, addressCount = Int(bytes[1]) << 8 | Int(bytes[2])
        // Follow the pinned StringSession parser's branch order. Decoded byte
        // count alone is ambiguous: a 14-byte text address also produces 275 bytes.
        if value.session.utf8.count - 1 == 352 {
            guard bytes.count == 263 else { throw Failure.invalid("TG 登录信息格式错误") }
            portOffset = 5
        } else if addressCount > 100 {
            guard bytes.count == 275 else { throw Failure.invalid("TG 登录信息格式错误") }
            let groups = stride(from: 1, to: 17, by: 2).map { index in
                let value = Int(bytes[index]) << 8 | Int(bytes[index + 1])
                return value == 0 ? "" : String(value, radix: 16)
            }
            let address = groups.joined(separator: ":").replacingOccurrences(of: ":{2,}", with: "::", options: .regularExpression)
            guard isIPAddress(address) else { throw Failure.invalid("TG 登录信息格式错误") }
            portOffset = 17
        } else {
            guard (1...100).contains(addressCount), bytes.count == 261 + addressCount,
                  let address = String(data: bytes[3..<(3 + addressCount)], encoding: .utf8),
                  isIPAddress(address) else {
                throw Failure.invalid("TG 登录信息格式错误")
            }
            portOffset = 3 + addressCount
        }
        guard bytes[0] > 0, bytes[portOffset] != 0 || bytes[portOffset + 1] != 0 else {
            throw Failure.invalid("TG 登录信息格式错误")
        }
    }
    private static func validateIndex(_ object: Any, asset: LocalBackupPackage.Asset) throws {
        if asset.root == "manga" && asset.path == "sources.json" {
            guard let rows = object as? [[String: Any]], Set(rows.compactMap { $0["key"] as? String }).count == rows.count,
                  rows.allSatisfy({ row in guard let key = row["key"] as? String else { return false }; return safePath(key) && !key.contains("/") && row["name"] is String && row["revision"] is String }) else { throw Failure.invalid("漫画来源索引错误") }
        }
        if asset.root == "subtitles" && asset.path == "downloads.json" {
            guard let object = object as? [String: Any], let rows = object["assets"] as? [String: [String: Any]],
                  rows.values.allSatisfy({ row in guard let path = row["file"] as? String else { return false }; return safePath(path) && !path.contains("/") }) else { throw Failure.invalid("字幕文件索引错误") }
        }
        if asset.root == "musicDownloads" && asset.path == "music-downloads.json", let rows = object as? [[String: Any]] {
            for row in rows { if let path = row["filename"] as? String, !safePath(path) { throw Failure.invalid("音乐文件索引错误") } }
        }
    }
    private static func validateSourceFiles(_ package: LocalBackupPackage) throws {
        let assets = Dictionary(uniqueKeysWithValues: package.manifest.files.filter { $0.root == "sources" }.map { ($0.path, $0) })
        var expected = Set<String>()
        for data in package.manifest.payload.sourceRecords ?? [] {
            guard let record = try JSONSerialization.jsonObject(with: data) as? [String: Any], let id = record["id"] as? String,
                  let version = record["version"] as? String, hex64(id), hex64(version) else { throw Failure.invalid("来源索引错误") }
            let prefix = id + "/versions/" + version + "/", manifestPath = prefix + "manifest.json"
            guard let manifestAsset = assets[manifestPath] else {
                let inputs = record["input"] as? [String] ?? []
                guard !inputs.isEmpty && inputs.allSatisfy({ web($0) }) else { throw Failure.invalid("本地来源缺少文件") }
                continue
            }
            guard manifestAsset.category == (record["group"] as? String == "python" ? .python : .sources) else { throw Failure.invalid("来源文件分组错误") }
            let object = try readObject(package.directory.appendingPathComponent(manifestAsset.archivePath)) as? [String: Any]
            guard let hashes = object?["sha256"] as? [String: String], !hashes.isEmpty,
                  object?["version"] as? String == version, object?["engine"] as? String == record["format"] as? String else { throw Failure.invalid("来源版本清单错误") }
            let signature = hashes.keys.sorted().map { $0 + "\0" + hashes[$0]! }.joined(separator: "\n")
            guard SHA256.hash(data: Data(signature.utf8)).map({ String(format: "%02x", $0) }).joined() == version else { throw Failure.invalid("来源版本摘要错误") }
            expected.insert(manifestPath)
            for (path, hash) in hashes {
                guard safePath(path), let asset = assets[prefix + path], asset.sha256 == hash,
                      asset.category == manifestAsset.category else { throw Failure.invalid("来源依赖缺失或摘要错误") }
                expected.insert(prefix + path)
            }
            if let entry = record["entry"] as? String, hashes[entry] == nil { throw Failure.invalid("来源入口缺失") }
        }
        guard expected == Set(assets.keys) else { throw Failure.invalid("来源包含清单以外的文件") }
    }
    private static func validateModels(_ package: LocalBackupPackage) throws {
        let assets = Dictionary(uniqueKeysWithValues: package.manifest.files.filter { $0.root == "models" }.map { ($0.path, $0) })
        var expected = Set<String>()
        for asset in assets.values where asset.path.hasSuffix("/manifest.json") {
            let model = try readObject(package.directory.appendingPathComponent(asset.archivePath)) as? [String: Any]
            let id = String(asset.path.split(separator: "/")[0])
            guard model?["id"] as? String == id, let files = model?["files"] as? [[String: Any]], !files.isEmpty else { throw Failure.invalid("语音包清单错误") }
            expected.insert(asset.path)
            for file in files {
                guard let name = file["name"] as? String, safePath(name), !name.contains("/"), name != "manifest.json",
                      let bytes = file["bytes"] as? NSNumber, let hash = file["sha256"] as? String,
                      let actual = assets[id + "/" + name], actual.bytes == bytes.uint64Value, actual.sha256 == hash else { throw Failure.invalid("语音包内容不完整") }
                guard expected.insert(id + "/" + name).inserted else { throw Failure.invalid("语音包文件重复") }
            }
        }
        guard expected == Set(assets.keys) else { throw Failure.invalid("语音包存在未声明文件") }
    }
    private static func validateCatalogFiles(_ package: LocalBackupPackage) throws {
        let manifest = package.manifest
        let files = Set(manifest.files.map { $0.root + "/" + $0.path })
        if manifest.categories.contains(.html), let library = try object("local.htmlHome.v1", settings: manifest.settings) as? [String: Any] {
            for row in library["sources"] as? [[String: Any]] ?? [] {
                if let name = row["filename"] as? String, !files.contains("html/" + name) { throw Failure.invalid("本地 HTML 首页文件缺失") }
            }
        }
        if manifest.categories.contains(.music) {
            for (key, root) in [("musicExtensions", "musicExtensions"), ("musicLXSources", "lxSources")] {
                for row in try object(key, settings: manifest.settings) as? [[String: Any]] ?? [] where !web(row["origin"]) {
                    guard let id = row["id"] as? String, files.contains(root + "/" + id + ".js") else { throw Failure.invalid("本地音源脚本缺失") }
                }
            }
        }
        if let index = manifest.files.first(where: { $0.root == "manga" && $0.path == "sources.json" }),
           let rows = try readObject(package.directory.appendingPathComponent(index.archivePath)) as? [[String: Any]] {
            for row in rows where !web(row["origin"]) {
                guard let key = row["key"] as? String, files.contains("manga/Sources/" + key + ".js") else { throw Failure.invalid("本地漫画脚本缺失") }
            }
        }
    }
    static func apply(_ package: LocalBackupPackage, categories: Set<LocalBackupCategory>, replacing: Bool,
                      pruning: [LocalBackupPackage.Asset], environment: Environment, exactFiles: Bool = false) throws {
        let registry = Dictionary(uniqueKeysWithValues: roots(environment).map { ($0.id, $0) })
        var changedParents = Set<URL>()
        func changed(_ file: URL) {
            var parent = file.deletingLastPathComponent().standardizedFileURL
            let container = environment.container.standardizedFileURL
            while parent.path.hasPrefix(container.path + "/") {
                changedParents.insert(parent); parent.deleteLastPathComponent()
            }
            changedParents.insert(container)
        }
        // Validate both sides before the first remove or write.
        try validate(package, environment: environment)
        for asset in pruning where categories.contains(asset.category) {
            guard let root = registry[asset.root], root.owners.contains(asset.category), root.accepts(asset.path) else { throw Failure.invalid("恢复日志位置错误") }
            _ = try safeFile(root: root.url, path: asset.path, environment: environment)
        }
        let incoming = package.manifest.files.filter { categories.contains($0.category) }
        if replacing {
            let keep = Set(incoming.map { $0.root + "/" + $0.path })
            for asset in pruning where categories.contains(asset.category) && !keep.contains(asset.root + "/" + asset.path) {
                if asset.root == "fonts" && !categories.contains(.settings) && !exactFiles { continue }
                if asset.root == "telegram" && !package.manifest.telegramSessionIncluded && !exactFiles { continue }
                guard let root = registry[asset.root] else { continue }
                let file = try safeFile(root: root.url, path: asset.path, environment: environment)
                if try attributes(file) != nil { try FileManager.default.removeItem(at: file); changed(file) }
            }
        }
        for asset in incoming {
            try Task.checkCancellation()
            guard let root = registry[asset.root] else { throw Failure.invalid("恢复位置错误") }
            let destination = try safeFile(root: root.url, path: asset.path, environment: environment, createParents: true)
            let source = try safeFile(root: package.directory, path: asset.archivePath, environment: nil)
            let exists = try attributes(destination) != nil
            let shouldTransform = isIndex(asset) && (asset.root == "localMediaLibrary" || asset.root == "pushMediaLibrary")
            if exists && (!replacing || (asset.root == "fonts" && !categories.contains(.settings) && !exactFiles)) {
                guard isIndex(asset) else { continue }
                let old = try readObject(destination), value = try readObject(source)
                let relocated = relocate(value, from: package.manifest.containerPath, to: environment)
                let merged = mergeJSON(old, relocated)
                try writeJSON(merged, to: destination)
            } else if shouldTransform {
                try writeJSON(relocate(try readObject(source), from: package.manifest.containerPath, to: environment), to: destination)
            } else { try copy(source, to: destination, replacing: exists) }
            if asset.root == "telegram" { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path) }
            changed(destination)
        }
        for parent in changedParents.sorted(by: { $0.path.count > $1.path.count }) { try synchronize(parent) }
    }
    /// Fonts are shared dependencies of settings, subtitle style and danmaku.
    /// A full backup stores them once; partial restore adopts their selected owner.
    static func selectingAssets(_ package: LocalBackupPackage, categories: Set<LocalBackupCategory>) -> LocalBackupPackage {
        guard let owner = [LocalBackupCategory.settings, .onlineSubtitles, .danmaku].first(where: categories.contains) else { return package }
        var manifest = package.manifest
        manifest.files = manifest.files.map { asset in
            guard asset.root == "fonts" else { return asset }
            var asset = asset; asset.category = owner; return asset
        }
        return LocalBackupPackage(manifest: manifest, directory: package.directory)
    }
    /// Only app-owned durable resource paths are eligible. An old tmp path,
    /// Preferences path, or signed HTTP URL is never rebased into this device.
    static func relocate(_ value: Any, from oldContainer: String?, to environment: Environment) -> Any {
        guard let oldContainer else { return value }
        let old = Environment(container: URL(fileURLWithPath: oldContainer))
        let oldRoots = roots(old), newRoots = roots(environment)
        return zip(oldRoots, newRoots).reduce(value) { result, pair in
            // The two single-file support roots must not authorize all Application Support.
            guard !["musicState", "tmdb"].contains(pair.0.id) else { return result }
            return LocalBackupSelectionPolicy.relocate(result, from: pair.0.url.path, to: pair.1.url.path)
        }
    }
    private static func mergeJSON(_ old: Any, _ incoming: Any) -> Any {
        if let left = old as? [String: Any], let right = incoming as? [String: Any] {
            return left.merging(right) { current, new in mergeJSON(current, new) }
        }
        if let left = old as? [Any], let right = incoming as? [Any] {
            func key(_ value: Any) -> String? {
                if let row = value as? [String: Any] {
                    for name in ["id", "key", "address", "url", "sourceKey"] { if let item = row[name] as? String { return name + ":" + item } }
                    if let book = row["book"] as? [String: Any], let name = book["name"] as? String {
                        func normalized(_ value: String) -> String { value.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol } }
                        return "book:" + normalized(name) + "@" + normalized(book["author"] as? String ?? "") + ((book["isAudio"] as? Bool == true) ? "|audio" : "")
                    }
                    for name in ["comic", "track", "collection"] {
                        guard let item = row[name] as? [String: Any], let id = item["id"] as? String else { continue }
                        if name == "comic", let source = item["sourceKey"] as? String { return name + ":" + source + "@" + id }
                        return name + ":" + id
                    }
                }
                if let value = value as? String { return value }
                return nil
            }
            var seen = Set(left.compactMap(key))
            return left + right.filter { key($0).map { seen.insert($0).inserted } ?? true }
        }
        return old
    }
    private static func writeJSON(_ object: Any, to destination: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
        try data.write(to: destination, options: .atomic)
        try synchronize(destination)
    }
    private static func children(_ root: URL, environment: Environment) throws -> [String] {
        try checkParents(root, boundary: environment.container)
        guard let type = try attributes(root) else { return [] }
        guard type == .typeDirectory else { throw Failure.invalid("需要实际目录") }
        return try FileManager.default.contentsOfDirectory(atPath: root.path)
    }
    private static func files(in root: URL, environment: Environment) throws -> [String] {
        guard !(try children(root, environment: environment)).isEmpty else { return [] }
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        var result: [String] = [], failure: Error?
        guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
            errorHandler: { _, error in failure = error; return false }) else { throw Failure.invalid("无法读取目录") }
        for case let file as URL in iterator {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if values.isSymbolicLink == true { continue }
            if values.isRegularFile == true {
                let resolved = file.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(root.path + "/") else { throw Failure.invalid("文件目录越界") }
                result.append(String(resolved.dropFirst(root.path.count + 1)))
            }
        }
        if let failure { throw failure }
        return result
    }
    static func safeFile(root: URL, path: String, environment: Environment?, createParents: Bool = false) throws -> URL {
        guard safePath(path) else { throw Failure.invalid("文件路径越界") }
        let root = root.standardizedFileURL
        try checkParents(root, boundary: environment?.container ?? root)
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") else { throw Failure.invalid("文件路径越界") }
        var directory = root
        if createParents { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        try checkParents(root, boundary: environment?.container ?? root)
        for component in path.split(separator: "/").dropLast() {
            directory.appendPathComponent(String(component), isDirectory: true)
            if let type = try attributes(directory) {
                guard type == .typeDirectory else { throw Failure.invalid("恢复路径包含链接或文件") }
            } else if createParents { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        }
        if let type = try attributes(file), type != .typeRegular { throw Failure.invalid("恢复文件包含链接或目录") }
        return file
    }
    private static func checkParents(_ url: URL, boundary: URL) throws {
        let boundary = boundary.standardizedFileURL
        guard url.path == boundary.path || url.path.hasPrefix(boundary.path + "/") else { throw Failure.invalid("存储位置越界") }
        var current = url
        while true {
            if let type = try attributes(current), type != .typeDirectory { throw Failure.invalid("存储目录包含链接") }
            if current == boundary { break }
            current.deleteLastPathComponent()
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let trusted = boundary.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == trusted || resolved.hasPrefix(trusted + "/") else { throw Failure.invalid("存储目录越界") }
    }
    private static func attributes(_ url: URL) throws -> FileAttributeType? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return nil }
    }
    private static func copy(_ source: URL, to destination: URL, replacing: Bool = false) throws {
        let descriptor = source.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: source.path]) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.invalid("源文件不是普通文件") }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".migration-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let cloned = temporary.path.withCString { fclonefileat(descriptor, AT_FDCWD, $0, 0) } == 0
        if !cloned {
            let outputDescriptor = temporary.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
            guard outputDescriptor >= 0 else { throw Failure.invalid("无法创建恢复文件") }
            let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
            defer { try? output.close() }
            while try autoreleasepool(invoking: { () throws -> Bool in
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty else { return false }
                try output.write(contentsOf: data)
                return true
            }) { }
            try output.synchronize()
        }
        var current = stat()
        guard fstat(descriptor, &current) == 0, current.st_size == info.st_size,
              current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw Failure.invalid("复制时文件已改变") }
        try synchronize(temporary)
        if !replacing, try attributes(destination) != nil { throw Failure.invalid("备份文件重复") }
        guard temporary.path.withCString({ from in destination.path.withCString { to in Darwin.rename(from, to) } }) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
    static func synchronize(_ file: URL) throws {
        let descriptor = file.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}

/// Atomic journal publication is independent of Store so the real filesystem
/// commit/recovery protocol can be exercised without launching the application.
struct LocalBackupJournal: Sendable {
    struct Record: Codable, Sendable {
        let touched: [LocalBackupPackage.Asset]
        let undoName: String
        let previousUndoName: String?
    }
    let root: URL
    var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    var pointer: URL { root.appendingPathComponent("undo-current.json") }
    var hasPending: Bool { FileManager.default.fileExists(atPath: pending.path) }
    func undoDirectory() throws -> URL {
        let name = try JSONDecoder().decode(String.self, from: Data(contentsOf: pointer))
        try validateName(name)
        let directory = root.appendingPathComponent(name, isDirectory: true)
        let file = try LocalBackupAssets.safeFile(root: directory, path: "manifest.json", environment: nil)
        guard FileManager.default.fileExists(atPath: file.path) else { throw LocalBackupAssets.Failure.invalid("撤销日志不存在") }
        return directory
    }
    /// The caller has already made an immutable file snapshot in staging.
    /// Both manifests and every file/directory are synced before the final rename.
    func publish(_ snapshot: LocalBackupPackage, touched: [LocalBackupPackage.Asset]) throws -> LocalBackupPackage {
        guard !hasPending else { throw LocalBackupAssets.Failure.invalid("恢复日志尚未处理") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = "undo-" + UUID().uuidString
        let record = Record(touched: touched, undoName: name, previousUndoName: (try? undoDirectory())?.lastPathComponent)
        let manifest = snapshot.directory.appendingPathComponent("manifest.json")
        try JSONEncoder().encode(snapshot.manifest).write(to: manifest, options: .atomic)
        let transaction = snapshot.directory.appendingPathComponent("transaction.json")
        try JSONEncoder().encode(record).write(to: transaction, options: .atomic)
        if let files = FileManager.default.enumerator(at: snapshot.directory, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
            var directories: [URL] = []
            for case let file as URL in files {
                let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true else { throw LocalBackupAssets.Failure.invalid("日志包含链接") }
                if values.isDirectory == true { directories.append(file) }
                else { try LocalBackupAssets.synchronize(file) }
            }
            for directory in directories.reversed() { try LocalBackupAssets.synchronize(directory) }
        }
        try LocalBackupAssets.synchronize(snapshot.directory)
        try FileManager.default.moveItem(at: snapshot.directory, to: pending)
        try LocalBackupAssets.synchronize(root)
        return LocalBackupPackage(manifest: snapshot.manifest, directory: pending)
    }
    func record() throws -> Record {
        let file = try LocalBackupAssets.safeFile(root: pending, path: "transaction.json", environment: nil)
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        try validateName(record.undoName)
        if let previous = record.previousUndoName { try validateName(previous) }
        return record
    }
    /// Pointer publication precedes the commit rename. Pending always wins on
    /// startup, so a crash before the rename rolls back; after it, undo is complete.
    func commit() throws {
        let record = try record()
        let destination = root.appendingPathComponent(record.undoName, isDirectory: true)
        try writePointer(record.undoName)
        try FileManager.default.moveItem(at: pending, to: destination)
        // The rename is the commit boundary. A failed directory flush cannot
        // safely make the caller attempt rollback from a no-longer-pending path.
        try? LocalBackupAssets.synchronize(root)
        if let previous = record.previousUndoName { try? FileManager.default.removeItem(at: root.appendingPathComponent(previous)) }
    }
    /// Called only after original data/settings have been restored and synced.
    func finishRollback() throws {
        let record = try record()
        if let previous = record.previousUndoName { try writePointer(previous) }
        else if FileManager.default.fileExists(atPath: pointer.path) { try FileManager.default.removeItem(at: pointer) }
        // Retire recovery authority atomically before recursive cleanup. If the
        // process dies while removing a large model snapshot, startup must never
        // try to recover from a half-deleted before-image.
        let discarded = root.appendingPathComponent(".discard-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: pending, to: discarded)
        try? LocalBackupAssets.synchronize(root)
        try? FileManager.default.removeItem(at: discarded)
    }
    func consumeUndo() throws {
        let directory = try undoDirectory()
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.removeItem(at: directory)
        try LocalBackupAssets.synchronize(root)
    }
    private func writePointer(_ name: String) throws {
        try validateName(name)
        _ = try LocalBackupAssets.safeFile(root: root, path: "undo-current.json", environment: nil)
        try JSONEncoder().encode(name).write(to: pointer, options: .atomic)
        try LocalBackupAssets.synchronize(pointer); try LocalBackupAssets.synchronize(root)
    }
    private func validateName(_ name: String) throws {
        guard name.hasPrefix("undo-"), UUID(uuidString: String(name.dropFirst(5))) != nil else { throw LocalBackupAssets.Failure.invalid("撤销日志索引错误") }
    }
}
