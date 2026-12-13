import Foundation

/// One utility worker per file. The lock only protects snapshots/revisions, never encoding,
/// cache locks or disk I/O. At most one running and one latest pending snapshot are retained.
final class PlaybackHistoryPersistence: @unchecked Sendable {
    struct Result: Sendable { let revision: UInt64; let error: String? }
    private struct Save: Sendable {
        let revision: UInt64
        let entries: [PlaybackHistoryEntry]
        let cache: MediaCache
        let completed: @Sendable (Result) -> Void
    }
    private final class WeakWriter {
        weak var value: PlaybackHistoryPersistence?
        init(_ value: PlaybackHistoryPersistence) { self.value = value }
    }
    @MainActor private static var writers: [URL: WeakWriter] = [:]
    @MainActor static func writer(for file: URL) -> PlaybackHistoryPersistence {
        let key = file.standardizedFileURL
        if let writer = writers[key]?.value { return writer }
        writers = writers.filter { $0.value.value != nil }
        let writer = PlaybackHistoryPersistence(file: key)
        writers[key] = WeakWriter(writer)
        return writer
    }

    private let file: URL
    // Build 98: utility, not background (background stretched the drain
    // to 108-170 ms wall in build 97), plus a coalesce delay below so
    // the 5 s playback save does not re-encode ~600 entries every tick.
    private let queue = DispatchQueue(label: "yingxia.history.persistence", qos: .utility)
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var latest: Save?
    private var pending: Save?
    private var running = false
    private var draining = false
    private var result = Result(revision: 0, error: nil)
    private var waiters: [CheckedContinuation<Result, Never>] = []
    // Accessed only on the utility queue, including initial cache prioritization.
    private var prioritized: [ObjectIdentifier: Set<String>] = [:]
    private init(file: URL) { self.file = file }

    /// An instance opened during an asynchronous save must see the newest in-process state.
    var latestEntries: [PlaybackHistoryEntry]? { lock.withLock { latest?.entries } }
    var latestRevision: UInt64 { lock.withLock { revision } }
    func prioritize(_ entries: [PlaybackHistoryEntry], cache: MediaCache) {
        queue.async { self.updatePriority(self.latestEntries ?? entries, cache: cache) }
    }
    @discardableResult func enqueue(_ entries: [PlaybackHistoryEntry], cache: MediaCache,
                                   completed: @escaping @Sendable (Result) -> Void) -> UInt64 {
        let (submittedRevision, start): (UInt64, Bool) = lock.withLock {
            revision &+= 1
            let save = Save(revision: revision, entries: entries, cache: cache, completed: completed)
            latest = save; pending = save
            let start = !running; running = true
            return (revision, start)
        }
        // Coalesce: the playback save enqueues every 5 s; waiting 2 s
        // lets a burst of enqueues collapse into one encode+write of
        // the latest snapshot. flush() bypasses the delay.
        if start { queue.asyncAfter(deadline: .now() + 2) { self.drain() } }
        return submittedRevision
    }
    /// Waits until the shared file writer is idle, including newer saves submitted while waiting.
    /// A failed idle snapshot is retried once per explicit flush; no unbounded retry loop.
    func flush() async -> Result {
        await withCheckedContinuation { continuation in
            let start = lock.withLock {
                if !running, result.error == nil { continuation.resume(returning: result); return false }
                waiters.append(continuation)
                if running {
                    // A coalesce-delayed drain may be pending; start it
                    // now instead of waiting out the delay.
                    return !draining
                }
                guard let latest else { return false }
                pending = latest; running = true
                return true
            }
            if start { queue.async { self.drain() } }
        }
    }
    // Accessed only on the persistence queue.
    private var lastPrioritySignature: String?
    private func updatePriority(_ entries: [PlaybackHistoryEntry], cache: MediaCache) {
        // Build 98: during playback only the head entry's position
        // changes; the scope set is identical, so skip rebuilding it
        // (600 identity builds) on every drain.
        let signature = "\(entries.count)|\(entries.first?.context.videoID ?? "")|\(entries.first?.context.episodeID ?? "")|\(entries.last?.context.videoID ?? "")"
        guard signature != lastPrioritySignature else { return }
        lastPrioritySignature = signature
        let scopes = Set(entries.flatMap { entry in
            [entry.context.id] + (entry.context.poster.map { [PosterResource.artworkScope($0)] } ?? [])
        })
        let key = ObjectIdentifier(cache)
        guard prioritized[key] != scopes else { return }
        cache.prioritize(scopes)
        prioritized[key] = scopes
    }
    // Build 97: worst single drain (full-entries JSON encode + atomic
    // write, every 5 s during playback) per diagnostic window. A CPU
    // burst candidate for the tick spikes that survived CloudSync off.
    private static let drainLock = NSLock()
    nonisolated(unsafe) private static var drainWindowMaxMs = 0.0
    public static func consumeDrainWindowMaxMs() -> String {
        let value = drainLock.withLock { () -> Double in
            defer { drainWindowMaxMs = 0 }
            return drainWindowMaxMs
        }
        return String(format: "%.1f", value)
    }
    // Build 100: build 99's per-entry encode cache did not move
    // persistDrainMaxMs (~64 ms), so split the drain into priority,
    // encode/assembly and atomic write, with cache hits/misses and
    // file size, to see which part actually costs.
    nonisolated(unsafe) private static var breakdownMaxMs = (priority: 0.0, encode: 0.0, write: 0.0)
    nonisolated(unsafe) private static var breakdownLast = (hits: 0, misses: 0, bytes: 0)
    public static func consumeBreakdownWindow() -> String {
        drainLock.withLock {
            defer {
                breakdownMaxMs = (0, 0, 0)
                breakdownLast = (0, 0, 0)
            }
            return String(format: "persistPriorityMaxMs=%.1f persistEncodeMaxMs=%.1f persistWriteMaxMs=%.1f persistCacheHits=%d persistCacheMisses=%d persistBytes=%d",
                          breakdownMaxMs.priority, breakdownMaxMs.encode, breakdownMaxMs.write,
                          breakdownLast.hits, breakdownLast.misses, breakdownLast.bytes)
        }
    }

    // Build 99: per-entry encoded cache. During playback only the head
    // entry changes every 5 s; re-encoding ~600 entries cost ~64 ms of
    // utility-queue CPU per drain. The assembled bytes are the same JSON
    // array JSONEncoder would produce (default date strategy per entry).
    private var encodedCache: [PlaybackHistoryEntry: Data] = [:]
    private func encodeIncrementally(_ entries: [PlaybackHistoryEntry]) throws -> (data: Data, hits: Int, misses: Int) {
        if encodedCache.count > entries.count * 2 + 64 { encodedCache.removeAll(keepingCapacity: true) }
        let encoder = JSONEncoder()
        var data = Data()
        data.reserveCapacity(entries.count * 512)
        data.append(UInt8(ascii: "["))
        var hits = 0, misses = 0
        for (index, entry) in entries.enumerated() {
            if index > 0 { data.append(UInt8(ascii: ",")) }
            if let cached = encodedCache[entry] {
                hits += 1
                data.append(cached)
            } else {
                misses += 1
                let encoded = try encoder.encode(entry)
                encodedCache[entry] = encoded
                data.append(encoded)
            }
        }
        data.append(UInt8(ascii: "]"))
        return (data, hits, misses)
    }

    private func drain() {
        // The coalesce timer and a flush can both dispatch drain; only
        // one runs, the other finds pending already taken.
        let proceed = lock.withLock { () -> Bool in
            if draining { return false }
            draining = true
            return true
        }
        guard proceed else { return }
        defer { lock.withLock { draining = false } }
        while true {
            let save: Save? = lock.withLock {
                guard let save = pending else { return nil }
                pending = nil
                return save
            }
            guard let save else {
                let finished: ([CheckedContinuation<Result, Never>], Result)? = lock.withLock {
                    // A newer mutation may arrive between taking the snapshot and this lock.
                    guard pending == nil else { return nil }
                    running = false
                    let values = waiters; waiters.removeAll()
                    return (values, result)
                }
                guard let (waiters, result) = finished else { continue }
                for waiter in waiters { waiter.resume(returning: result) }
                return
            }
            let drainStarted = ProcessInfo.processInfo.systemUptime
            defer {
                let ms = (ProcessInfo.processInfo.systemUptime - drainStarted) * 1000
                Self.drainLock.withLock { Self.drainWindowMaxMs = max(Self.drainWindowMaxMs, ms) }
            }
            let priorityStarted = ProcessInfo.processInfo.systemUptime
            updatePriority(save.entries, cache: save.cache)
            let priorityMs = (ProcessInfo.processInfo.systemUptime - priorityStarted) * 1000
            var encodeMs = 0.0, writeMs = 0.0, hits = 0, misses = 0, bytes = 0
            let outcome: Result
            do {
                let encodeStarted = ProcessInfo.processInfo.systemUptime
                let encoded = try encodeIncrementally(save.entries)
                encodeMs = (ProcessInfo.processInfo.systemUptime - encodeStarted) * 1000
                hits = encoded.hits; misses = encoded.misses; bytes = encoded.data.count
                let writeStarted = ProcessInfo.processInfo.systemUptime
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoded.data.write(to: file, options: .atomic)
                writeMs = (ProcessInfo.processInfo.systemUptime - writeStarted) * 1000
                outcome = Result(revision: save.revision, error: nil)
            } catch { outcome = Result(revision: save.revision, error: error.localizedDescription) }
            Self.drainLock.withLock {
                Self.breakdownMaxMs.priority = max(Self.breakdownMaxMs.priority, priorityMs)
                Self.breakdownMaxMs.encode = max(Self.breakdownMaxMs.encode, encodeMs)
                Self.breakdownMaxMs.write = max(Self.breakdownMaxMs.write, writeMs)
                Self.breakdownLast = (hits, misses, bytes)
            }
            lock.withLock { result = outcome }
            save.completed(outcome)
        }
    }
}
