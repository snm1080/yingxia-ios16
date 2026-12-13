import Foundation

/// iCloud key-value storage. Without the iCloud entitlement (a sideloaded
/// build) the system store keeps values on this device only, so nothing breaks; it just doesn't sync.
@MainActor public protocol CloudValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: CloudValueStore {}

/// One synced item: its value, or nil once it was removed, and when that last changed on any device.
public struct CloudSyncRecord<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: Value?
    public var stamp: Date
    public init(value: Value?, stamp: Date) { self.value = value; self.stamp = stamp }
}

/// A live item after a merge, with when it last changed, for stores that order by it.
public struct CloudSyncItem<Value: Sendable>: Sendable {
    public let id: String
    public let value: Value
    public let stamp: Date
    public init(id: String, value: Value, stamp: Date) { self.id = id; self.value = value; self.stamp = stamp }
}

/// Every item a device knows, removed ones included, so a removal travels to other devices like an
/// addition does. Each item's newest change wins.
public struct CloudSyncLedger<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var records: [String: CloudSyncRecord<Value>] = [:]
    public init() {}

    /// Stamps what changed on this device since the ledger last saw it. A change is always stamped
    /// after the one it replaces, so a device whose clock runs behind still wins with its newer edit.
    @discardableResult public mutating func note(_ current: [String: Value], now: Date) -> Bool {
        var changed = false
        for (id, value) in current where records[id]?.value != value {
            records[id] = CloudSyncRecord(value: value, stamp: Self.after(records[id]?.stamp, now))
            changed = true
        }
        for (id, record) in records where record.value != nil && current[id] == nil {
            records[id] = CloudSyncRecord(value: nil, stamp: Self.after(record.stamp, now))
            changed = true
        }
        return changed
    }

    /// Takes each item's newer change from another device's ledger. True when a value changed here.
    @discardableResult public mutating func merge(_ other: Self) -> Bool {
        var changed = false
        for (id, theirs) in other.records {
            if let mine = records[id], mine.stamp >= theirs.stamp { continue }
            if records[id]?.value != theirs.value { changed = true }
            records[id] = theirs
        }
        return changed
    }

    /// Forgets removals older than `date`; every device has long since seen them.
    public mutating func prune(before date: Date) {
        // Build 97: avoid rebuilding the whole dictionary on every flush
        // when no tombstone has expired (the common case).
        guard records.values.contains(where: { $0.value == nil && $0.stamp < date }) else { return }
        records = records.filter { $0.value.value != nil || $0.value.stamp >= date }
    }

    public var live: [CloudSyncItem<Value>] {
        records.compactMap { id, record in record.value.map { CloudSyncItem(id: id, value: $0, stamp: record.stamp) } }
    }

    public var values: [String: Value] { records.compactMapValues(\.value) }

    private static func after(_ previous: Date?, _ now: Date) -> Date {
        guard let previous, previous >= now else { return now }
        return previous.addingTimeInterval(0.001)
    }
}

@MainActor private protocol CloudSyncChannel: AnyObject {
    var delay: Duration { get }
    func flush(_ cloud: any CloudValueStore, now: Date)
    /// Background-transition flush: computes synchronously (the app is
    /// leaving the foreground, so no frames are at stake) so the write
    /// lands before suspension.
    func flushSynchronously(_ cloud: any CloudValueStore, now: Date)
    /// iCloud's account changed: what this device holds is the other account's, so the next flush takes the
    /// cloud's copy as this account's whole truth instead of merging the two.
    func adoptAccount()
}

/// One kind of data (favorites, history, …): what it holds on this device, how to take what other
/// devices changed, and the ledger that tells the two apart. The ledger is kept in a file, since
/// tvOS aborts apps whose defaults grow large.
///
/// Build 95: the flush computation (building the current dictionary,
/// decoding/merging the ledger, encoding and writing it back) used to run
/// synchronously on the main actor. The history channel flushes every
/// ~30 s during playback, and with hundreds of entries that measured
/// 100–250 ms of main-thread block — the periodic tick spike behind the
/// remaining catch-up frame drops. The main actor now only snapshots
/// value state and applies the result; the ledger lives on a serial
/// utility queue.
@MainActor private final class SyncChannel<Value: Codable & Equatable & Sendable>: CloudSyncChannel {
    let key: String
    let file: URL
    let delay: Duration
    /// Captures a value snapshot on the main actor and returns the
    /// computation that turns it into the current dictionary off-main.
    let snapshotCurrent: @MainActor () -> @Sendable () -> [String: Value]
    let apply: @MainActor ([CloudSyncItem<Value>]) -> Void
    /// Owned by `queue` after init.
    nonisolated(unsafe) var ledger: CloudSyncLedger<Value>
    // Build 96 dropped this queue to background QoS; build 96 data
    // showed that only stretched the burst (cloudSyncComputeMaxMs
    // 607–898 ms every ~30 s, tick spike in the following window,
    // dropped back up). Build 97 makes the burst itself rare (history
    // delay 30 s → 300 s) and lighter (identity cache, cached remote
    // decode below), so utility QoS again: a shorter burst contends
    // for less wall time than a stretched one.
    private let queue = DispatchQueue(label: "yingxia.cloudsync.channel", qos: .utility)
    /// Build 97: the cloud copy usually does not change between flushes
    /// (only this device's position updates do), yet every flush decoded
    /// the whole remote ledger (decompress + JSON decode of hundreds of
    /// entries). Cache the decode keyed by the exact cloud bytes.
    /// Owned by `queue`.
    nonisolated(unsafe) private var cachedRemoteData: Data?
    nonisolated(unsafe) private var cachedRemoteLedger: CloudSyncLedger<Value>?
    /// Set by `adoptAccount()`: the ledger now describes another account's past, so the next flush starts from
    /// the new account's copy.
    var adoptingAccount = false
    private var sequence: UInt64 = 0
    private var lastAppliedSequence: UInt64 = 0

    init(key: String, file: URL, delay: Duration,
         snapshotCurrent: @escaping @MainActor () -> @Sendable () -> [String: Value],
         apply: @escaping @MainActor ([CloudSyncItem<Value>]) -> Void) {
        self.key = key; self.file = file; self.delay = delay
        self.snapshotCurrent = snapshotCurrent; self.apply = apply
        ledger = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CloudSyncLedger<Value>.self, from: $0) } ?? CloudSyncLedger()
    }

    private struct Outcome: Sendable {
        var sequence: UInt64
        var liveToApply: [CloudSyncItem<Value>]?
        var pushData: Data?
        var overLimitBytes: Int?
        var saveError: String?
    }

    func flush(_ cloud: any CloudValueStore, now: Date) {
        let (seq, compute, cloudData, adopting) = snapshot(cloud)
        queue.async { [weak self] in
            guard let self else { return }
            let outcome = self.compute(sequence: seq, current: compute, cloudData: cloudData,
                                       adopting: adopting, now: now)
            Task { @MainActor [weak self] in self?.finish(outcome, cloud: cloud) }
        }
    }

    func flushSynchronously(_ cloud: any CloudValueStore, now: Date) {
        let (seq, compute, cloudData, adopting) = snapshot(cloud)
        // Waits out any in-flight async compute on the serial queue; its
        // outcome carries an older sequence and is dropped in `finish`.
        let outcome = queue.sync {
            computeOutcome(sequence: seq, current: compute, cloudData: cloudData,
                           adopting: adopting, now: now)
        }
        finish(outcome, cloud: cloud)
    }

    private func snapshot(_ cloud: any CloudValueStore)
        -> (UInt64, @Sendable () -> [String: Value], Data?, Bool) {
        let started = ProcessInfo.processInfo.systemUptime
        defer { CloudSync.noteMainThreadMs((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        sequence &+= 1
        let adopting = adoptingAccount
        adoptingAccount = false
        return (sequence, snapshotCurrent(), cloud.data(forKey: key), adopting)
    }

    /// Runs on `queue`: the whole note/merge/prune/encode/write, off-main.
    nonisolated private func compute(sequence seq: UInt64,
                                     current: @Sendable () -> [String: Value],
                                     cloudData: Data?, adopting: Bool, now: Date) -> Outcome {
        computeOutcome(sequence: seq, current: current, cloudData: cloudData,
                       adopting: adopting, now: now)
    }

    nonisolated private func computeOutcome(sequence seq: UInt64,
                                            current: @Sendable () -> [String: Value],
                                            cloudData: Data?, adopting: Bool, now: Date) -> Outcome {
        let started = ProcessInfo.processInfo.systemUptime
        defer { CloudSync.noteComputeMs((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        var outcome = Outcome(sequence: seq)
        let cutoff = now.addingTimeInterval(-CloudSync.removalLifetime)
        if adopting {
            adoptOutcome(&outcome, current: current, cloudData: cloudData, cutoff: cutoff, now: now)
            return outcome
        }
        let noted = ledger.note(current(), now: now)
        var remote: CloudSyncLedger<Value>
        if let cloudData, cloudData == cachedRemoteData, let cached = cachedRemoteLedger {
            remote = cached
        } else {
            remote = cloudData.flatMap { CloudSync.decode(CloudSyncLedger<Value>.self, from: $0) } ?? CloudSyncLedger()
            cachedRemoteData = cloudData
            cachedRemoteLedger = remote
        }
        remote.prune(before: cutoff)
        let incoming = ledger.merge(remote)
        ledger.prune(before: cutoff)
        // Build 96: encode the ledger once; the file save and the cloud
        // push (compressed form of the same JSON) share it instead of
        // encoding hundreds of entries twice per flush.
        let encoded = (noted || incoming || ledger != remote) ? try? JSONEncoder().encode(ledger) : nil
        if noted || incoming { outcome.saveError = save(encoded) }
        if incoming { outcome.liveToApply = ledger.live }
        guard ledger != remote else { return outcome }
        pushOutcome(&outcome, json: encoded)
        return outcome
    }

    /// Another iCloud account: its items are the ones to show, and this device's items for the old account must
    /// not travel into it. Runs on `queue`.
    nonisolated private func adoptOutcome(_ outcome: inout Outcome,
                                          current: @Sendable () -> [String: Value],
                                          cloudData: Data?, cutoff: Date, now: Date) {
        // A copy this build cannot read is left alone rather than overwritten with the old account's items.
        guard let data = cloudData else {
            // A key the new account has never had starts from what the device holds, so switching to an
            // account that has never synced keeps the subscriptions, favorites and history instead of
            // emptying them.
            ledger = CloudSyncLedger()
            guard ledger.note(current(), now: now) else { return }
            let encoded = try? JSONEncoder().encode(ledger)
            outcome.saveError = save(encoded)
            pushOutcome(&outcome, json: encoded)
            return
        }
        guard var remote = CloudSync.decode(CloudSyncLedger<Value>.self, from: data) else { return }
        remote.prune(before: cutoff)
        ledger = remote
        outcome.saveError = save(try? JSONEncoder().encode(ledger))
        outcome.liveToApply = ledger.live
    }

    nonisolated private func pushOutcome(_ outcome: inout Outcome, json: Data?) {
        guard let json, let data = try? (json as NSData).compressed(using: .lzfse) as Data else { return }
        guard data.count <= CloudSync.valueLimit else {
            outcome.overLimitBytes = data.count
            return
        }
        outcome.pushData = data
    }

    nonisolated private func save(_ encoded: Data?) -> String? {
        do {
            guard let encoded else { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: file, options: .atomic)
            return nil
        } catch {
            return "\(error)"
        }
    }

    private func finish(_ outcome: Outcome, cloud: any CloudValueStore) {
        let started = ProcessInfo.processInfo.systemUptime
        defer { CloudSync.noteMainThreadMs((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        // A synchronous background flush may have overtaken this outcome;
        // the ledger on the queue already includes both computations.
        guard outcome.sequence > lastAppliedSequence else { return }
        lastAppliedSequence = outcome.sequence
        if let saveError = outcome.saveError {
            Diagnostics.shared.record(.error, "icloud", "save \(key) failed: \(saveError)")
        }
        if let bytes = outcome.overLimitBytes {
            Diagnostics.shared.record(.warning, "icloud", "\(key) is \(bytes) bytes, over the \(CloudSync.valueLimit) byte limit; not synced")
        }
        if let live = outcome.liveToApply { apply(live) }
        if let data = outcome.pushData { cloud.set(data, forKey: key) }
    }

    func adoptAccount() { adoptingAccount = true }
}

/// Keeps favorites, Continue Watching, subscriptions and source choices the same on every device signed
/// in to the same iCloud account, through iCloud key-value storage (1 MB in all, which works on Apple TV
/// too). Stores report changes with `changed(_:)`; a pause gathers a burst of them into one write.
@MainActor public final class CloudSync {
    nonisolated public static let enabledKey = "iCloudSync.enabled"
    /// iCloud allows 1 MB per app; every kind together has to fit.
    nonisolated static let valueLimit = 256 * 1024
    nonisolated static let removalLifetime: TimeInterval = 90 * 24 * 3600

    private let cloud: any CloudValueStore
    private let directory: URL
    private let defaults: UserDefaults
    private var channels: [String: any CloudSyncChannel] = [:]
    private var order: [String] = []
    private var pending: [String: Task<Void, Never>] = [:]
    private var observer: (any NSObjectProtocol)?
    /// `start()` ran: the saved subscriptions are loaded and the notifications are heard.
    private var started = false
    private var backupSuspended = false

    public init(cloud: any CloudValueStore = NSUbiquitousKeyValueStore.default, directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.cloud = cloud; self.defaults = defaults
        #if os(tvOS)
        let base = URL.cachesDirectory
        #else
        let base = URL.applicationSupportDirectory
        #endif
        self.directory = directory ?? base.appending(path: "icloud-sync")
    }

    /// On unless the viewer turned it off in Settings.
    public var isEnabled: Bool { !backupSuspended && (defaults.object(forKey: Self.enabledKey) as? Bool ?? true) }
    /// A local restore must settle or roll back before any partial library is
    /// received or uploaded. This never changes the user's iCloud preference.
    public func suspendForLocalRestore(_ suspended: Bool) {
        backupSuspended = suspended
        if suspended { cancelPending() }
        else if started { start() }
    }

    /// `current` is what this device holds now, by id; `apply` replaces it with the merged result.
    /// `delay` is how long a change waits for the next one before it goes up.
    /// For small kinds: the dictionary is built on the main actor.
    public func register<Value: Codable & Equatable & Sendable>(_ key: String, delay: Duration = .seconds(3),
                                                                current: @escaping @MainActor () -> [String: Value],
                                                                apply: @escaping @MainActor ([CloudSyncItem<Value>]) -> Void) {
        register(key, delay: delay, snapshot: { current() }, current: { $0 }, apply: apply)
    }

    /// For kinds whose current dictionary is expensive to build (history:
    /// hundreds of entries, an identity encode each): `snapshot` captures
    /// value state on the main actor, `current` builds the dictionary from
    /// it on the channel's background queue.
    public func register<Value: Codable & Equatable & Sendable, Snapshot: Sendable>(
        _ key: String, delay: Duration = .seconds(3),
        snapshot: @escaping @MainActor () -> Snapshot,
        current: @escaping @Sendable (Snapshot) -> [String: Value],
        apply: @escaping @MainActor ([CloudSyncItem<Value>]) -> Void) {
        let cloudKey = "sync." + key
        if channels[cloudKey] == nil { order.append(cloudKey) }
        channels[cloudKey] = SyncChannel(key: cloudKey, file: directory.appending(path: key + ".json"),
                                         delay: delay,
                                         snapshotCurrent: { let snap = snapshot(); return { current(snap) } },
                                         apply: apply)
    }

    /// Listens for other devices' changes and merges everything once.
    public func start() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                                              object: nil, queue: .main) { [weak self] note in
                let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
                MainActor.assumeIsolated { self?.receive(reason: reason, keys: keys) }
            }
        }
        started = true
        guard isEnabled else { return }
        cloud.synchronize()
        flush()
    }

    /// The app is back in front: asks iCloud for what changed while it was away, as Apple advises. What that
    /// brings arrives as a notification that `receive` merges, an account change included — a viewer switch on
    /// an Apple TV, whose sessions run for days (#584) — so nothing is merged here, and coming back costs no
    /// merge of every kind on the main thread. Before `start()` it does nothing: the first merge waits for the
    /// saved subscriptions to load.
    public func refresh() {
        guard started, isEnabled else { return }
        cloud.synchronize()
    }

    /// Something changed on this device; it goes up after its kind's pause.
    public func changed(_ key: String) {
        let key = "sync." + key
        guard isEnabled, pending[key] == nil, let delay = channels[key]?.delay else { return }
        pending[key] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.pending[key] = nil
            self.flush([key])
        }
    }

    /// Sends what is waiting now, as the app goes to the background.
    /// Synchronous: the write must land before suspension, and no frames
    /// are being rendered on the way out.
    public func flushPending() {
        let keys = Set(pending.keys)
        cancelPending()
        guard isEnabled, !keys.isEmpty else { return }
        for key in order where keys.contains(key) {
            channels[key]?.flushSynchronously(cloud, now: Date())
        }
    }

    // MARK: - Main-thread cost instrumentation (build 95)

    nonisolated private static let mainThreadLock = NSLock()
    nonisolated(unsafe) private static var mainThreadWindowMaxMs = 0.0
    nonisolated(unsafe) private static var computeWindowMaxMs = 0.0

    /// Build 96: worst background flush computation since the last
    /// consume, across every channel. The player.frames diagnostic
    /// reads it per 10 s window to correlate CPU bursts with tick
    /// spikes (main-actor slices alone measured ~0 while spikes
    /// remained, pointing at scheduling contention, not blocking).
    nonisolated static func noteComputeMs(_ ms: Double) {
        mainThreadLock.withLock { computeWindowMaxMs = max(computeWindowMaxMs, ms) }
    }

    nonisolated public static func consumeComputeWindowMaxMs() -> String {
        let value = mainThreadLock.withLock { () -> Double in
            defer { computeWindowMaxMs = 0 }
            return computeWindowMaxMs
        }
        return String(format: "%.1f", value)
    }

    nonisolated static func noteMainThreadMs(_ ms: Double) {
        mainThreadLock.withLock { mainThreadWindowMaxMs = max(mainThreadWindowMaxMs, ms) }
    }

    /// Worst single main-actor slice (snapshot or apply) since the last
    /// consume; the player.frames diagnostic reads it per 10 s window.
    nonisolated public static func consumeWindowMaxMs() -> String {
        let value = mainThreadLock.withLock { () -> Double in
            defer { mainThreadWindowMaxMs = 0 }
            return mainThreadWindowMaxMs
        }
        return String(format: "%.1f", value)
    }

    private func cancelPending() {
        for task in pending.values { task.cancel() }
        pending = [:]
    }

    /// Merges the given cloud keys (every kind when nil) both ways.
    func flush(_ keys: Set<String>? = nil, now: Date = Date()) {
        guard isEnabled else { return }
        for key in order where keys?.contains(key) ?? true { channels[key]?.flush(cloud, now: now) }
    }

    /// Turned back on: whatever changed meanwhile on either side merges. Turned off: nothing more is sent.
    public func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled { start() } else { cancelPending() }
    }

    func receive(reason: Int?, keys: [String]?) {
        guard !backupSuspended else { return }
        switch reason {
        case NSUbiquitousKeyValueStoreAccountChange:
            // Another iCloud account: its copy is the one to show, and nothing here counts as its past.
            for channel in channels.values { channel.adoptAccount() }
            flush()
        case NSUbiquitousKeyValueStoreQuotaViolationChange:
            Diagnostics.shared.record(.warning, "icloud", "iCloud key-value storage is over its quota")
        default:
            // The initial sync brings a whole account's store, so it is not limited to the keys it named.
            flush(reason == NSUbiquitousKeyValueStoreInitialSyncChange ? nil : keys.map(Set.init))
        }
    }

    /// An ordered list as each item's place, so two devices' additions merge instead of one list replacing the other.
    nonisolated public static func ranks(_ keys: [String]) -> [String: Int] {
        Dictionary(keys.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
    }

    /// The list back from places; two items given the same place on different devices put the newer one first.
    nonisolated public static func ordered(_ items: [CloudSyncItem<Int>]) -> [String] {
        items.sorted { ($0.value, $1.stamp, $0.id) < ($1.value, $0.stamp, $1.id) }.map(\.id)
    }

    nonisolated static func encode<Value>(_ ledger: CloudSyncLedger<Value>) -> Data? {
        guard let json = try? JSONEncoder().encode(ledger) else { return nil }
        return try? (json as NSData).compressed(using: .lzfse) as Data
    }

    nonisolated static func decode<Value>(_ type: CloudSyncLedger<Value>.Type, from data: Data) -> CloudSyncLedger<Value>? {
        guard let json = try? (data as NSData).decompressed(using: .lzfse) as Data else { return nil }
        return try? JSONDecoder().decode(type, from: json)
    }
}
