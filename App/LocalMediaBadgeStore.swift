import Foundation
import CryptoKit

struct LocalMediaBadgeSource: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let address: String
    let data: Data
    static let builtin = Self(id: "builtin", name: "内置徽章", address: "", data: Data())
    var isBuiltin: Bool { id == Self.builtin.id }
    private static let builtinData = Bundle.main.url(forResource: "maccat-media-badges", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
    private static let rulesCache = RulesCache()
    var rules: PlayerBadgeRules? {
        (isBuiltin ? Self.builtinData : data).flatMap { Self.rulesCache.rules(for: $0) }
    }

    /// Settings redraws and freshly decoded sources share compiled catalogs.
    /// Key by bytes so replacing a source at the same address cannot reuse its
    /// previous rules; the system can discard these disposable entries.
    private final class RulesCache: @unchecked Sendable {
        private final class Entry {
            let rules: PlayerBadgeRules?
            init(_ data: Data) { rules = try? PlayerBadgeRules(data: data) }
        }
        private let lock = NSLock()
        private let entries: NSCache<NSData, Entry> = {
            let cache = NSCache<NSData, Entry>()
            cache.countLimit = 32
            cache.totalCostLimit = 24 * 1024 * 1024
            return cache
        }()
        func rules(for data: Data) -> PlayerBadgeRules? {
            guard !data.isEmpty else { return nil }
            lock.lock(); defer { lock.unlock() }
            let key = data as NSData
            if let entry = entries.object(forKey: key) { return entry.rules }
            let entry = Entry(data)
            entries.setObject(entry, forKey: key, cost: data.count + (entry.rules?.rules.count ?? 0) * 1024)
            return entry.rules
        }
    }
}

struct LocalMediaBadgeStore: Codable, Sendable {
    static let key = "local.mediaBadges.v1"
    static let enabledKey = "local.mediaBadges.enabled"
    static let changed = Notification.Name("LocalMediaBadgesChanged")
    private struct HydrationKey: Hashable { let defaults: ObjectIdentifier; let sourceID: String }
    @MainActor private static var hydrating: [HydrationKey: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private(set) var sources: [LocalMediaBadgeSource] = [.builtin]
    private(set) var activeID = "builtin"
    var active: LocalMediaBadgeSource { sources.first { $0.id == activeID } ?? .builtin }
    static func load(defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), var value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        value.sources.removeAll { $0.isBuiltin }
        value.sources.insert(.builtin, at: 0)
        if !value.sources.contains(where: { $0.id == value.activeID }) { value.activeID = "builtin" }
        return value
    }
    func save(defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
    mutating func apply(_ id: String) {
        if sources.contains(where: { $0.id == id }) { activeID = id }
    }
    mutating func remove(_ id: String) {
        guard id != "builtin" else { return }
        sources.removeAll { $0.id == id }
        if activeID == id { activeID = "builtin" }
    }
    /// Parse before mutating, so a failed refresh preserves the previously saved catalog.
    mutating func add(address: String, data: Data) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try Self.remoteURL(address)
        guard data.count <= 4 * 1024 * 1024 else { throw BadgeError.invalidAddress }
        let rules = try PlayerBadgeRules(data: data)
        guard !rules.rules.isEmpty, rules.rules.count <= 2000,
              Set(rules.rules.map(\.row.id)).count == rules.rules.count else { throw BadgeError.emptyCatalog }
        let id = SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
        guard sources.count < 31 || sources.contains(where: { $0.id == id }) else { throw BadgeError.tooMany }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let supplied = ((object?["name"] as? String) ?? (object?["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = url.deletingPathExtension().lastPathComponent
        let name = String((supplied.isEmpty ? (filename.isEmpty ? url.host! : filename) : supplied).prefix(80))
        let source = LocalMediaBadgeSource(id: id, name: name, address: address, data: data)
        if let index = sources.firstIndex(where: { $0.id == id }) { sources[index] = source }
        else { sources.append(source) }
    }

    /// A restored remote source has an empty data payload. Fetch only from an
    /// explicit settings/player task; load() and rules remain synchronous.
    @discardableResult @MainActor static func refreshMissingAfterBackup(defaults: UserDefaults = .standard,
                                                                       activeOnly: Bool = false) async -> [String: String] {
        let initial = load(defaults: defaults)
        let candidates = initial.sources.filter { !$0.isBuiltin && $0.data.isEmpty && (!activeOnly || $0.id == initial.activeID) }
        var failures: [String: String] = [:]
        for source in candidates {
            if Task.isCancelled { return failures }
            do { try await hydrate(source, defaults: defaults) }
            catch is CancellationError { return failures }
            catch {
                if load(defaults: defaults).sources.contains(source) {
                    failures[source.id] = "无法载入徽章方案，请检查网络或地址后重试。"
                }
            }
        }
        return failures
    }

    @MainActor private static func hydrate(_ source: LocalMediaBadgeSource, defaults: UserDefaults) async throws {
        let key = HydrationKey(defaults: ObjectIdentifier(defaults), sourceID: source.id)
        // A new page must wait for an earlier page's cancellation to finish.
        // Simply skipping an in-flight source loses the new page's only load.
        while hydrating[key] != nil {
            try Task.checkCancellation()
            let waiter = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if !Task.isCancelled, hydrating[key] != nil {
                        hydrating[key]?[waiter] = continuation
                    } else { continuation.resume() }
                }
            } onCancel: {
                Task { @MainActor in hydrating[key]?.removeValue(forKey: waiter)?.resume() }
            }
        }
        try Task.checkCancellation()
        hydrating[key] = [:]
        defer {
            if let waiters = hydrating.removeValue(forKey: key) {
                for continuation in waiters.values { continuation.resume() }
            }
        }
        guard load(defaults: defaults).sources.contains(source) else { return }
        let data = try await download(address: source.address)
        try Task.checkCancellation()
        // Reuse import validation, then reload the current store after the
        // await. Preserve any intervening order/selection and other edits.
        var checked = Self()
        try checked.add(address: source.address, data: data)
        guard checked.sources.last?.id == source.id else { throw BadgeError.invalidAddress }
        var current = load(defaults: defaults)
        guard let index = current.sources.firstIndex(where: { $0 == source }) else { return }
        current.sources[index] = LocalMediaBadgeSource(id: source.id, name: source.name, address: source.address, data: data)
        try current.save(defaults: defaults)
    }

    /// Keep the existing 4 MiB source limit at the transport boundary as well.
    static func download(address: String) async throws -> Data {
        let url = try remoteURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
        let (bytes, response) = try await URLSession.shared.bytes(for: URLRequest(url: url, timeoutInterval: 30))
        defer { bytes.task.cancel() }
        let limit = 4 * 1024 * 1024
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        guard response.expectedContentLength <= limit else { throw BadgeError.invalidAddress }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw BadgeError.invalidAddress }
            if data.count.isMultiple(of: 65_536) { try Task.checkCancellation() }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private static func remoteURL(_ address: String) throws -> URL {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.fragment == nil,
              !address.contains(where: { $0.isNewline || $0 == "\0" }) else { throw BadgeError.invalidAddress }
        return url
    }
    enum BadgeError: LocalizedError {
        case invalidAddress, emptyCatalog, tooMany
        var errorDescription: String? {
            switch self {
            case .invalidAddress: "请填写 HTTP / HTTPS 徽章 JSON 地址，文件不得超过 4 MB。"
            case .emptyCatalog: "该地址没有可用的媒体徽章规则。"
            case .tooMany: "最多可保存 30 个自定义徽章方案。"
            }
        }
    }
}
