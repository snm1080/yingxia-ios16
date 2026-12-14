import Foundation
import TVCore

/// Playback keeps the complete video in memory immediately. Its disposable disk
/// copy uses one worker and at most one latest pending snapshot, even during a
/// burst of episode selections. Encoding and cache pruning never hold this lock.
final class PlaybackCatalogCacheWriter: @unchecked Sendable {
    private struct Save: Sendable {
        let video: Video
        let scope: String
        let ticket: MediaCache.Ticket
        let generation: UInt64
    }
    private let cache: MediaCache
    private let queue = DispatchQueue(label: "yingxia.playback.catalog-cache", qos: .utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var pending: Save?
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(cache: MediaCache = .shared) { self.cache = cache }

    func enqueue(_ video: Video, scope: String) {
        // Capture before dispatch: clearing/deleting the cache must invalidate
        // work that is already queued, not give it a fresh ticket on the worker.
        let ticket = cache.ticket()
        let start = lock.withLock {
            pending = Save(video: video, scope: scope, ticket: ticket, generation: generation)
            let start = !running
            running = true
            return start
        }
        if start { queue.async { self.drain() } }
    }

    /// Cancel queued/encoding work. An in-progress disk write is drained by
    /// flush before backup restore replaces files or clears cache ownership.
    func cancelPending() {
        lock.withLock { generation &+= 1; pending = nil }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            let idle = lock.withLock {
                guard running else { return true }
                waiters.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }

    private func drain() {
        while true {
            let (save, finished): (Save?, [CheckedContinuation<Void, Never>]) = lock.withLock {
                if let save = pending { pending = nil; return (save, []) }
                running = false
                let finished = waiters
                waiters.removeAll()
                return (nil, finished)
            }
            guard let save else {
                for waiter in finished { waiter.resume() }
                return
            }
            guard lock.withLock({ save.generation == generation }),
                  let data = try? JSONEncoder().encode(save.video),
                  lock.withLock({ save.generation == generation }) else { continue }
            cache.store(data, for: "detail", kind: .catalog, scope: save.scope,
                        ttl: 6 * 3600, ticket: save.ticket)
        }
    }
}
