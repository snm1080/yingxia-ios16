import Foundation
import TVCore

/// A covered detail can keep displaying its last controls during a transition
/// without subscribing its layout to the player's periodic progress writes.
@MainActor final class LocalDetailHistoryDisplay {
    private var lastVisible: [PlaybackHistoryEntry] = []

    func entries(visible: Bool, read: () -> [PlaybackHistoryEntry]) -> [PlaybackHistoryEntry] {
        if visible { lastVisible = read() }
        return lastVisible
    }
}

/// Layout repeatedly asks for the same history. Keep exact value snapshots so
/// progress/artwork edits invalidate immediately, while unchanged array storage
/// can return without filtering every row or resolving its imported origin again.
@MainActor final class LocalHistoryProjection {
    private struct Visibility: Equatable {
        let entries: [PlaybackHistoryEntry]
        let scope: String?
        let sourcesRevision: UInt64
        let telegram: [TelegramChannelRecord]
    }
    private struct Query: Hashable {
        let origin: URL
        let sourceKey: String
        let videoIDs: Set<String>
    }
    private var visibility: Visibility?
    private var visibleEntries: [PlaybackHistoryEntry] = []
    private var queryEntries: [PlaybackHistoryEntry] = []
    private var queries: [Query: [PlaybackHistoryEntry]] = [:]

    func visible(entries: [PlaybackHistoryEntry], scope: String?, sourcesRevision: UInt64,
                 telegram: [TelegramChannelRecord], build: () -> [PlaybackHistoryEntry]) -> [PlaybackHistoryEntry] {
        let snapshot = Visibility(entries: entries, scope: scope, sourcesRevision: sourcesRevision, telegram: telegram)
        if visibility == snapshot { return visibleEntries }
        let result = build()
        visibility = snapshot
        visibleEntries = result
        return result
    }

    func matching(_ entries: [PlaybackHistoryEntry], origin: URL, sourceKey: String,
                  videoIDs: Set<String>) -> [PlaybackHistoryEntry] {
        if queryEntries != entries {
            queryEntries = entries
            queries.removeAll(keepingCapacity: true)
        }
        let query = Query(origin: origin, sourceKey: sourceKey, videoIDs: videoIDs)
        if let cached = queries[query] { return cached }
        let identity = PlaybackHistoryContext.sourceIdentity(origin)
        var origins: [URL: URL] = [:]
        let result = entries.filter { entry in
            let context = entry.context
            guard context.sourceKey == sourceKey, videoIDs.contains(context.videoID) else { return false }
            if let known = origins[context.origin] { return known == identity }
            let source = PlaybackHistoryContext.sourceIdentity(context.origin)
            origins[context.origin] = source
            return source == identity
        }
        if queries.count >= 8 { queries.removeAll(keepingCapacity: true) }
        queries[query] = result
        return result
    }
}
