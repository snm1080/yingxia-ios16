import Foundation

/// Resolved channels are copied by catalog/history views. Keep the source's remaining choices with the
/// resolved URL, so choosing a quality still runs its parser and stream preparation when needed.
public enum PlaybackQualityRegistry {
    private struct Entry: Sendable { let client: CatalogClient; let plan: PlaybackPlan; let selected: Int; let isLive: Bool }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [URL: Entry] = [:]
    nonisolated(unsafe) private static var order: [URL] = []

    static func register(_ url: URL, client: CatalogClient, plan: PlaybackPlan, selected: Int, isLive: Bool = false) {
        guard plan.choices.count > 1 || isLive && plan.sourceEpisode != nil else { return }
        lock.withLock {
            entries[url] = Entry(client: client, plan: plan, selected: selected, isLive: isLive)
            order.removeAll { $0 == url }; order.append(url)
            while order.count > 256 { entries[order.removeFirst()] = nil }
        }
    }
    public static func qualities(for url: URL) -> [StreamQuality] {
        guard let entry = lock.withLock({ entries[url] }), entry.plan.choices.count > 1 else { return [] }
        return entry.plan.choices.compactMap { choice in
            URL(string: choice.address).map { StreamQuality(id: choice.id, label: choice.name, url: $0) }
        }
    }
    public static func selected(for url: URL) -> Int? { lock.withLock { entries[url]?.selected } }
    public static func canRefreshLive(_ url: URL) -> Bool {
        lock.withLock { entries[url].map { $0.isLive && $0.plan.sourceEpisode != nil } ?? false }
    }
    public static func resolve(for url: URL, quality: Int?) async throws -> Channel? {
        guard let entry = lock.withLock({ entries[url] }),
              let choice = quality.flatMap({ id in entry.plan.choices.first { $0.id == id } }) ?? entry.plan.choices.first else { return nil }
        if entry.isLive, let episode = entry.plan.sourceEpisode {
            // A catalog room is already a CDN URL by the time it reaches the
            // player. Re-run its original play request, including one-choice
            // providers, rather than resolving an expired cached plan again.
            let fresh = try await entry.client.preparePlayback(episode)
            try Task.checkCancellation()
            let named = fresh.choices.filter { $0.name == choice.name }
            let current: PlaybackChoice?
            if named.count == 1 { current = named[0] }
            else if fresh.choices.count == 1, entry.plan.choices.count == 1 { current = fresh.choices[0] }
            else { current = nil }
            guard let current else { throw TVError.unsupported("直播清晰度已变化，请重新选择线路。") }
            return try await entry.client.resolvePlayback(fresh, choice: current)
        }
        return try await entry.client.resolvePlayback(entry.plan, choice: choice)
    }
}
