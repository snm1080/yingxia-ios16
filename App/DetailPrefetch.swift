import Foundation
import TVCore

/// Build 109: detail prefetch. A spider detail can take seconds cold
/// (dou's Hongguo detail probes every season), so a list page warms the
/// detail-v2 cache for its first entries in the background and opening
/// one of them is instant. Opening a title whose prefetch is still in
/// flight joins that same task instead of issuing a second request.
///
/// Prefetch is best-effort: failures are silent (the detail page retries
/// on its own when joined, or fetches fresh when it opens later), and at
/// most two prefetches run at once at utility priority so browsing and
/// playback keep the source and the CPU. A joined prefetch is promoted
/// past the queue — the viewer is waiting on it now.
@MainActor
final class DetailPrefetch {
    static let shared = DetailPrefetch()

    /// How many list entries one list page warms.
    nonisolated static let listLimit = 6
    /// How many prefetches run at once; the rest queue in list order.
    private nonisolated static let concurrency = 2

    private struct Entry {
        let token: UUID
        let task: Task<Video, Error>
    }
    private struct Waiter {
        let key: String
        let continuation: CheckedContinuation<Void, Never>
    }

    /// In-flight (queued or running) prefetches by detail-cache scope,
    /// which is origin + sourceKey + videoID — the same identity the
    /// cache and history use, so joining needs no second key scheme.
    private var inFlight: [String: Entry] = [:]
    private var running = 0
    private var waiters: [Waiter] = []

    private init() {}

    /// Warms the first entries of a list. Folders and plugin actions have
    /// no detail to fetch, titles already in flight are left alone, and
    /// only type 3/4 sources read the detail cache at all. The cache
    /// check itself runs inside each task, off the main thread: decoding
    /// up to six cached details during a list render would jank it.
    /// One summary line per list that queued anything; never per title.
    func prefetch(client: CatalogClient, videos: [Video]) {
        guard client.site.type == 3 || client.site.type == 4 else { return }
        var queued = 0, skipped = 0
        for video in videos.prefix(Self.listLimit) {
            let key = client.detailCacheScope(video.id)
            guard !video.isFolder, video.action == nil, inFlight[key] == nil else {
                skipped += 1
                continue
            }
            queued += 1
            start(client: client, id: video.id, key: key)
        }
        if queued > 0 {
            Diagnostics.shared.record(.info, "catalog",
                "detail prefetch queued=\(queued) skipped=\(skipped) source=\(client.site.key)")
        }
    }

    /// The in-flight prefetch for this title, if any, promoted past the
    /// queue. The caller awaits the returned task; cancelling the caller
    /// does not cancel the prefetch, which still fills the cache.
    func join(client: CatalogClient, id: String) -> Task<Video, Error>? {
        let key = client.detailCacheScope(id)
        guard let entry = inFlight[key] else { return nil }
        promote(key)
        return entry.task
    }

    private func start(client: CatalogClient, id: String, key: String) {
        let token = UUID()
        let task = Task.detached(priority: .utility) { [weak self] () async throws -> Video in
            guard let self else { return try await client.detail(id) }
            // Already cached (browsed or played earlier): nothing to fetch.
            if let cached = client.cachedDetail(id) {
                await self.finish(key, token: token)
                return cached
            }
            await self.acquire(key)
            do {
                let video = try await client.detail(id)
                client.storeDetailCache(video)
                await self.release()
                await self.finish(key, token: token)
                return video
            } catch {
                await self.release()
                await self.finish(key, token: token)
                throw error
            }
        }
        inFlight[key] = Entry(token: token, task: task)
    }

    private func finish(_ key: String, token: UUID) {
        if inFlight[key]?.token == token { inFlight[key] = nil }
    }

    // MARK: - Concurrency gate

    private func acquire(_ key: String) async {
        if running < Self.concurrency, waiters.isEmpty {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append(Waiter(key: key, continuation: $0)) }
    }

    private func release() {
        running -= 1
        while running < Self.concurrency, !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            running += 1
            waiter.continuation.resume()
        }
    }

    /// A joined title jumps the queue even past the concurrency cap: the
    /// viewer tapped it, so it is no longer background work. The cap
    /// reasserts itself as tasks release.
    private func promote(_ key: String) {
        guard let index = waiters.firstIndex(where: { $0.key == key }) else { return }
        let waiter = waiters.remove(at: index)
        running += 1
        waiter.continuation.resume()
    }
}
