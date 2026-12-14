import Foundation
import Darwin

/// A subscribed Legado book source file: one address that lists many sources.
public struct NovelSourceList: Codable, Hashable, Sendable, Identifiable {
    public var address: URL
    public var count: Int
    public var updated: Date
    /// The viewer's name for it (#1099); nil shows `NovelSources.title(of:)` of the address.
    public var name: String? = nil
    public var id: URL { address }
}

/// The Legado book source lists the viewer subscribed to, their sources, and which sources are switched on.
/// A list is added like any subscription (Add Subscription detects it) and feeds the Novels section.
public final class NovelSources: @unchecked Sendable {
    public static let shared = NovelSources()
    public static let maximumListBytes = 64_000_000
    /// Posted on the main queue when lists or switches change.
    public static let changedNotification = Notification.Name("NovelSources.changed")

    private let lock = NSLock()
    private var listed: [NovelSourceList]
    private var sourcesByList: [URL: [NovelSource]] = [:]
    private var sourceRevision: UInt64 = 0
    private var cachedSources: [NovelSource]?
    private var cachedSnapshot: Snapshot?
    public struct Snapshot: Sendable {
        public let revision: UInt64
        public let lists: [NovelSourceList]
        public let offers: [NovelSourceOffer]
        public let sources: [NovelSource]
        public let enabledKeys: Set<String>
    }
    /// Every import/removal invalidates older in-flight refreshes of this address.
    private var generations: [URL: UUID] = [:]
    private var migrating = false
    /// The viewer's own on/off choices, over the list's `enabled`.
    private var switches: [String: Bool]
    /// Lists a page of lists offered (see `NovelSourceIndex`), for Book Sources to add one by one.
    private var offered: [NovelSourceOffer]
    private static var listsFile: URL { NovelLibrary.root.appendingPathComponent("lists.json") }
    private static var switchesFile: URL { NovelLibrary.root.appendingPathComponent("switches.json") }
    private static var offersFile: URL { NovelLibrary.root.appendingPathComponent("offers.json") }
    private static var folder: URL { NovelLibrary.root.appendingPathComponent("Lists", isDirectory: true) }
    private static func file(_ url: URL) -> URL { folder.appendingPathComponent(PluginChecksum.sha256(Data(url.absoluteString.utf8)) + ".json") }

    init() {
        listed = (try? JSONDecoder().decode([NovelSourceList].self, from: Data(contentsOf: Self.listsFile))) ?? []
        switches = NovelLibrary.load("switches.json", as: [String: Bool].self) ?? [:]
        offered = (try? JSONDecoder().decode([NovelSourceOffer].self, from: Data(contentsOf: Self.offersFile))) ?? []
        // A complete list is 20 MB of JSON and takes a second or more to read on Apple TV, so the saved lists load off
        // the main thread; views fill in on `changedNotification`, and lookups that need a source wait (`loaded()`).
        let saved = listed.map(\.address)
        generations = Dictionary(uniqueKeysWithValues: saved.map { ($0, UUID()) })
        loading = Task.detached(priority: .userInitiated) { [weak self] in
            var read: [URL: [NovelSource]] = [:]
            for address in saved {
                if let data = try? Data(contentsOf: Self.file(address)) { read[address] = NovelSource.list(from: data) ?? [] }
            }
            guard let self else { return }
            self.lock.withLock {
                // A list added meanwhile is newer; a list removed meanwhile stays removed.
                for (address, sources) in read where self.sourcesByList[address] == nil && self.listed.contains(where: { $0.address == address }) {
                    self.sourcesByList[address] = sources
                }
                if !read.isEmpty { self.invalidateSnapshot(sourcesChanged: true) }
            }
            if !read.isEmpty { self.changed() }
        }
    }

    private var loading: Task<Void, Never>?
    /// Returns once the saved lists are read.
    public func loaded() async { await loading?.value }

    /// Fence old refresh results and drain the initial disk load before a backup touches these files.
    public func prepareForBackupMigration() async {
        lock.withLock {
            migrating = true
            for address in generations.keys { generations[address] = UUID() }
        }
        await loading?.value
        _ = await NovelLibrary.flushPersistence()
    }

    public func reloadAfterBackupMigration() async throws {
        do {
            let snapshot = try await Task.detached {
                func read<T: Decodable>(_ file: URL, _ type: T.Type, empty: T) throws -> T {
                    guard FileManager.default.fileExists(atPath: file.path) else { return empty }
                    return try JSONDecoder().decode(type, from: Data(contentsOf: file))
                }
                let lists = try read(Self.listsFile, [NovelSourceList].self, empty: [])
                let switches = try read(Self.switchesFile, [String: Bool].self, empty: [:])
                let offers = try read(Self.offersFile, [NovelSourceOffer].self, empty: [])
                var sources: [URL: [NovelSource]] = [:]
                for list in lists {
                    if let data = try? Data(contentsOf: Self.file(list.address)) { sources[list.address] = NovelSource.list(from: data) ?? [] }
                }
                return (lists, switches, offers, sources)
            }.value
            lock.withLock {
                listed = snapshot.0; switches = snapshot.1; offered = snapshot.2; sourcesByList = snapshot.3
                generations = Dictionary(snapshot.0.map { ($0.address, UUID()) }, uniquingKeysWith: { first, _ in first })
                invalidateSnapshot(sourcesChanged: true)
                migrating = false
            }
            changed()
        } catch {
            lock.withLock { migrating = false }
            throw error
        }
    }

    public var lists: [NovelSourceList] { lock.withLock { listed } }
    public var isEmpty: Bool { lock.withLock { listed.isEmpty } }

    /// Every source of every list, in list order; a key listed twice keeps its first copy.
    public var all: [NovelSource] {
        lock.withLock { allSources() }
    }
    public func sources(in list: URL) -> [NovelSource] { lock.withLock { sourcesByList[list] ?? [] } }
    public var enabled: [NovelSource] {
        let value = snapshot()
        return value.sources.filter { value.enabledKeys.contains($0.key) }
    }
    public func source(_ key: String) -> NovelSource? { all.first { $0.key == key } }

    /// A single consistent read for UI adoption; unchanged notifications and reentry share it.
    public func snapshot() -> Snapshot {
        lock.withLock {
            if let cachedSnapshot { return cachedSnapshot }
            let sources = allSources()
            let enabled = Set(sources.lazy.filter { self.switches[$0.key] ?? !$0.disabledByList }.map(\.key))
            let snapshot = Snapshot(revision: sourceRevision, lists: listed, offers: offered, sources: sources, enabledKeys: enabled)
            cachedSnapshot = snapshot
            return snapshot
        }
    }

    /// The following two helpers are only called while holding lock.
    private func allSources() -> [NovelSource] {
        if let cachedSources { return cachedSources }
        var seen = Set<String>()
        let sources = listed.flatMap { sourcesByList[$0.address] ?? [] }.filter { seen.insert($0.key).inserted }
        cachedSources = sources
        return sources
    }
    private func invalidateSnapshot(sourcesChanged: Bool = false) {
        sourceRevision &+= 1
        cachedSnapshot = nil
        if sourcesChanged { cachedSources = nil }
    }

    public func isEnabled(_ source: NovelSource) -> Bool { lock.withLock { switches[source.key] ?? !source.disabledByList } }
    public func setEnabled(_ enabled: Bool, for keys: [String]) {
        let updated = lock.withLock { () -> Bool in
            guard !migrating, keys.contains(where: { switches[$0] != enabled }) else { return false }
            for key in keys { switches[key] = enabled }
            // Only switches changed. Encoding runs on the existing bounded reading writer,
            // which the backup boundary drains before collecting or replacing these files.
            NovelLibrary.save(switches, as: "switches.json")
            invalidateSnapshot()
            return true
        }
        if updated { changed() }
    }

    // MARK: Lists

    /// Adds (or replaces) a list from data already downloaded from `address`. Throws when it isn't one. A list added again
    /// keeps the name the viewer gave it, unless `name` gives another.
    @discardableResult
    public func add(_ address: URL, data: Data, name: String? = nil) throws -> NovelSourceList {
        try add(address, data: data, name: name, expectedGeneration: nil)
    }

    private func add(_ address: URL, data: Data, name: String?, expectedGeneration: UUID?) throws -> NovelSourceList {
        guard let sources = NovelSource.list(from: data), !sources.isEmpty else {
            throw TVError.unsupported(L10n.text("This address is not a Legado book source list."))
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let destination = Self.file(address)
        let staged = Self.folder.appendingPathComponent(UUID().uuidString + ".pending")
        defer { try? FileManager.default.removeItem(at: staged) }
        try data.write(to: staged, options: .atomic)
        try Task.checkCancellation()
        let metadataStage = NovelLibrary.root.appendingPathComponent(UUID().uuidString + ".pending")
        let previous = Self.folder.appendingPathComponent(UUID().uuidString + ".previous")
        defer { try? FileManager.default.removeItem(at: metadataStage); try? FileManager.default.removeItem(at: previous) }
        var list = NovelSourceList(address: address, count: sources.count, updated: Date(), name: Self.cleaned(name))
        try lock.withLock {
            guard !migrating else { throw CancellationError() }
            if let expectedGeneration, generations[address] != expectedGeneration { throw CancellationError() }
            if list.name == nil { list.name = listed.first { $0.address == address }?.name }
            var replacement = listed
            if let index = replacement.firstIndex(where: { $0.address == address }) { replacement[index] = list }
            else { replacement.append(list) }
            // Validate/write both files before changing either live file or observable state.
            try JSONEncoder().encode(replacement).write(to: metadataStage, options: .atomic)
            let hadPrevious = FileManager.default.fileExists(atPath: destination.path)
            if hadPrevious { try FileManager.default.linkItem(at: destination, to: previous) }
            try Task.checkCancellation()
            guard Darwin.rename(staged.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            guard Darwin.rename(metadataStage.path, Self.listsFile.path) == 0 else {
                if hadPrevious { _ = Darwin.rename(previous.path, destination.path) }
                else { try? FileManager.default.removeItem(at: destination) }
                throw CocoaError(.fileWriteUnknown)
            }
            // This pair of atomic replacements is the commit point. Cancelled parsing/staging
            // and failed metadata writes leave the last valid list and source data in place.
            sourcesByList[address] = sources
            listed = replacement
            generations[address] = UUID()
            invalidateSnapshot(sourcesChanged: true)
        }
        changed()
        Diagnostics.shared.record(.info, "novel.list", "host=\(address.host() ?? "-") sources=\(sources.count)")
        return list
    }

    /// The lists the last page of lists offered; adding a list leaves it here, shown as added.
    public var offers: [NovelSourceOffer] { lock.withLock { offered } }
    /// Replaces the offered lists (an empty array clears them).
    public func offer(_ offers: [NovelSourceOffer]) {
        lock.withLock { guard !migrating else { return }; offered = offers; invalidateSnapshot(); save() }
        changed()
    }

    /// Downloads a list again.
    @discardableResult
    public func refresh(_ address: URL, name: String? = nil, addingNew: Bool = false) async throws -> NovelSourceList {
        let generation = try lock.withLock { () throws -> UUID in
            guard !migrating else { throw CancellationError() }
            guard addingNew || listed.contains(where: { $0.address == address }) else { throw CancellationError() }
            if let current = generations[address] { return current }
            let current = UUID(); generations[address] = current; return current
        }
        let (data, _) = try await HTTPClient().get(address, headers: ["User-Agent": HTTPClient.subscriptionUserAgent], maximumBytes: Self.maximumListBytes)
        try Task.checkCancellation()
        return try add(address, data: data, name: name, expectedGeneration: generation)
    }

    /// Names a list (#1099); an empty name goes back to the one its address gives. Only the list's row changes, so no
    /// `changedNotification`, which would make the Novels section work out every source again.
    public func rename(_ address: URL, to name: String) {
        lock.withLock {
            guard !migrating else { return }
            guard let index = listed.firstIndex(where: { $0.address == address }), listed[index].name != Self.cleaned(name) else { return }
            listed[index].name = Self.cleaned(name)
            invalidateSnapshot()
            save()
        }
    }

    private static func cleaned(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    public func remove(_ address: URL) {
        let removed = lock.withLock { () -> Bool in
            guard !migrating else { return false }
            generations[address] = UUID()
            listed.removeAll { $0.address == address }
            sourcesByList[address] = nil
            invalidateSnapshot(sourcesChanged: true)
            save()
            return true
        }
        guard removed else { return }
        try? FileManager.default.removeItem(at: Self.file(address))
        changed()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: NovelLibrary.root, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(listed) { try? data.write(to: Self.listsFile, options: .atomic) }
        NovelLibrary.save(switches, as: "switches.json")
        if let data = try? JSONEncoder().encode(offered) { try? data.write(to: Self.offersFile, options: .atomic) }
    }

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changedNotification, object: nil) }
    }

    /// A list's name for rows: the one the viewer gave it, else what its address gives.
    public static func title(of list: NovelSourceList) -> String { list.name ?? title(of: list.address) }

    /// A list's name from its address: its file name, or its host.
    public static func title(of url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        if !name.isEmpty, name != "/", name.count <= 40 { return (url.host().map { $0 + " · " } ?? "") + name }
        return url.host() ?? url.absoluteString
    }

    /// The address a Legado import link carries (`legado://import/bookSource?src=…`, `yuedu://booksource/importonline?src=…`),
    /// or nil when `url` isn't one.
    public static func importAddress(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "legado" || scheme == "yuedu",
              let src = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "src" })?.value else { return nil }
        return URL(string: src)
    }
}
