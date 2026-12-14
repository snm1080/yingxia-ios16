import Foundation

/// Reading history changes on the UI actor. Keep the latest value immediately readable,
/// while one utility worker encodes/writes at most one active and one pending value per file.
final class ReadingLibraryPersistence: @unchecked Sendable {
    private struct Snapshot: Sendable {
        let revision: UInt64
        let value: any Sendable
        let encode: @Sendable () throws -> Data
    }
    private struct FileState {
        var latest: Snapshot
        var pending: Snapshot?
        var failed = false
    }
    private let queue = DispatchQueue(label: "yingxia.reading.persistence", qos: .utility)
    private let lock = NSLock()
    private var files: [URL: FileState] = [:]
    private var order: [URL] = []
    private var revision: UInt64 = 0
    private var running = false
    private var suspended = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func latest<T>(at file: URL, as type: T.Type) -> T? {
        lock.withLock { files[file.standardizedFileURL]?.latest.value as? T }
    }

    func save<T: Encodable & Sendable>(_ value: T, to file: URL) {
        let file = file.standardizedFileURL
        let start = lock.withLock {
            guard !suspended else { return false }
            revision &+= 1
            let snapshot = Snapshot(revision: revision, value: value, encode: { try JSONEncoder().encode(value) })
            files[file] = FileState(latest: snapshot, pending: snapshot)
            if !order.contains(file) { order.append(file) }
            let start = !running
            running = true
            return start
        }
        if start { queue.async { self.drain() } }
    }

    /// Flush includes newer mutations arriving before the worker becomes idle.
    /// Explicitly flushing a failed idle snapshot retries it once, without a retry loop.
    func flush() async -> Bool {
        await withCheckedContinuation { continuation in
            let start = lock.withLock {
                if !running {
                    for (file, state) in files where state.failed {
                        files[file]?.pending = state.latest
                        if !order.contains(file) { order.append(file) }
                    }
                }
                guard running || !order.isEmpty else { continuation.resume(returning: true); return false }
                waiters.append(continuation)
                let start = !running
                running = true
                return start
            }
            if start { queue.async { self.drain() } }
        }
    }

    /// Called before backup collection/replacement. Late reader callbacks cannot queue writes
    /// while the files are owned by migration. A failed drain leaves the latest value available.
    func prepareForBackupRestore() async -> Bool {
        lock.withLock { suspended = true }
        let saved = await flush()
        if !saved { lock.withLock { suspended = false } }
        return saved
    }

    /// Only a successful preparation establishes a restore boundary. After a failed drain,
    /// keep the in-memory value and retry state even if the coordinator runs its reload cleanup.
    func finishBackupRestore() {
        lock.withLock {
            guard suspended, !running else { return }
            files.removeAll(); order.removeAll()
            suspended = false
        }
    }

    private func drain() {
        while true {
            let next: (URL, Snapshot)? = lock.withLock {
                guard !order.isEmpty else { return nil }
                let file = order.removeFirst()
                guard let snapshot = files[file]?.pending else { return nil }
                files[file]?.pending = nil
                return (file, snapshot)
            }
            guard let (file, snapshot) = next else {
                let completed: ([CheckedContinuation<Bool, Never>], Bool)? = lock.withLock {
                    guard order.isEmpty else { return nil }
                    running = false
                    let values = waiters; waiters.removeAll()
                    return (values, !files.values.contains(where: \.failed))
                }
                guard let (waiters, saved) = completed else { continue }
                for waiter in waiters { waiter.resume(returning: saved) }
                return
            }
            let failed: Bool
            do {
                let data = try snapshot.encode()
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                failed = false
            } catch { failed = true }
            lock.withLock {
                // A retired failure must not mark a newer pending value as failed.
                if files[file]?.latest.revision == snapshot.revision { files[file]?.failed = failed }
            }
        }
    }
}
