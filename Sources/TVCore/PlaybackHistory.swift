import Foundation
import Perception

/// Settings → Watch Now: History and Continue Watching add the file's size and picture quality to an episode's
/// number, read from its file name ("第1集 · 5.4GB · 2160p", #595). Off by default.
public enum HistoryFileDetails {
    public static let key = "showsHistoryFileDetails"
}

public enum PlaybackResumeMode: Sendable { case resume, beginning }

/// Reading uses zero-based page indices, never the video's seconds fields. Optional on the
/// context so existing video histories and backups decode without a migration.
public struct ReadingHistoryProgress: Codable, Hashable, Sendable {
    public let page: Int
    public let totalPages: Int
    public init(page: Int, totalPages: Int) { self.page = page; self.totalPages = totalPages }
    public var isValid: Bool { totalPages > 0 && page >= 0 && page < totalPages }
}

/// Catalog identity only: an expiring stream URL or its authorization headers must
/// never become the address used to resume a saved episode.
public struct PlaybackHistoryContext: Codable, Hashable, Sendable {
    public let origin: URL
    public let sourceKey: String
    public let sourceName: String
    public let videoID: String
    public let videoName: String
    public private(set) var poster: URL?
    public let episodeID: String
    public let episodeName: String
    public let episodeFlag: String
    public var year: String?
    /// Only validated public official pages are retained, never signed stream addresses.
    public var officialPage: URL?
    public var posterHeaders: [String: String]?
    /// A home work identity or confirmed TMDB match supplied this image, rather than a push placeholder.
    public var posterIsConfirmed: Bool?
    public var posterConfirmedAt: Date?
    /// The subscription selected when playback began. Empty means the standalone library.
    /// Older records infer their owner from their catalog origin without rewriting or deleting them.
    public var historyScope: String?
    public var readingProgress: ReadingHistoryProgress?
    public var libraryScope: String? {
        if let historyScope { return historyScope.isEmpty ? nil : historyScope }
        return LocalMediaLibrary.isLocalSource(sourceKey) || sourceKey == CloudFiles.sourceKey ? nil : origin.absoluteString
    }
    public var historyIdentity: String {
        let source = Self.sourceIdentity(origin)
        let catalog = source == origin ? id : EpisodeSkipSettings.scope(origin: source, source: sourceKey, video: videoID)
        let parts = [libraryScope ?? "", catalog, episodeFlag, episodeID]
        return parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }
    public var id: String { EpisodeSkipSettings.scope(origin: origin, source: sourceKey, video: videoID) }
    /// The title automatic danmaku matching searches and compares by. For
    /// channel-shaped works this is the programme name inside the episode
    /// name; for everything else it is the video name itself. Playback,
    /// history and display keep using `videoName` untouched.
    public var danmakuMatchTitle: String { CatalogDanmakuMatcher.matchTitle(videoName: videoName, episodeName: episodeName) }

    /// App-owned code updates use new version paths. The record ID remains the provider identity;
    /// keep the original origin on each context for resolving relative assets and recovering covers.
    public static func sourceIdentity(_ origin: URL) -> URL {
        guard origin.scheme?.lowercased() == "https", origin.host()?.lowercased() == "sources.yingxia.invalid" else { return origin }
        let parts = origin.pathComponents.filter { $0 != "/" }
        guard let record = parts.first, record.count == 64, record.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              (parts.count == 2 && parts[1] == "subscription") ||
              (parts.count >= 3 && parts[1].count == 64 && parts[1].allSatisfy({ $0.isASCII && $0.isHexDigit })) else { return origin }
        return URL(string: "https://sources.yingxia.invalid/\(record)/subscription")!
    }

    /// A title's reading/playback history follows its provider across imported code updates.
    /// The caller filters the selected subscription before matching list and detail video IDs.
    public func matchesVideo(origin: URL, sourceKey: String, videoIDs: Set<String>) -> Bool {
        Self.sourceIdentity(self.origin) == Self.sourceIdentity(origin) && self.sourceKey == sourceKey && videoIDs.contains(videoID)
    }

    public init(origin: URL, sourceKey: String, sourceName: String, videoID: String, videoName: String,
                poster: URL? = nil, episodeID: String, episodeName: String, episodeFlag: String) {
        self.origin = origin; self.sourceKey = sourceKey; self.sourceName = sourceName
        self.videoID = videoID; self.videoName = videoName
        self.poster = Self.displayPoster(poster, excluding: [origin.absoluteString, videoID, episodeID])
        self.episodeID = episodeID; self.episodeName = episodeName; self.episodeFlag = episodeFlag
    }

    /// The presentation gate only passes http(s) addresses, but a worker's own artwork (a live
    /// spider's channel logos among them) arrives in canonical form since build 69 — the gate
    /// nilled it here, so history kept no cover for those plays at all and the history card's
    /// own fetch point had nothing left to show. A canonical poster is kept as it stands (the
    /// loader resolves it at fetch, as on the catalog cards since build 73); the gate itself and
    /// its media-address exclusions still decide everything else.
    private static func displayPoster(_ poster: URL?, excluding mediaAddresses: [String]) -> URL? {
        PosterPresentation.imageURL(poster, excluding: mediaAddresses)
            ?? poster.flatMap { WorkerAddress.isCanonical($0) && !mediaAddresses.contains($0.absoluteString) ? $0 : nil }
    }

    public init(origin: URL, site: Site, video: Video, episode: Episode) {
        self.init(origin: site.origin(or: origin), sourceKey: site.sourceKey, sourceName: site.name, videoID: video.id,
                  videoName: video.name, poster: video.poster, episodeID: episode.id,
                  episodeName: episode.name, episodeFlag: episode.flag)
        year = video.year
        posterHeaders = video.posterHeaders.isEmpty ? nil : video.posterHeaders
        officialPage = OfficialVideoPage.validated(episode.address)
        if let artwork = PushMediaLibrary.shared.record(origin: self.origin, sourceKey: sourceKey, videoID: videoID)?.artwork {
            self = replacingPoster(artwork.poster, headers: artwork.headers, confirmed: artwork.isConfirmed ?? true,
                                   confirmedAt: artwork.confirmedAt ?? .distantPast)
        }
    }

    public func replacingPoster(_ poster: URL?, headers: [String: String] = [:], confirmed: Bool = false,
                                confirmedAt: Date? = nil) -> Self {
        var result = self
        result.poster = Self.displayPoster(poster, excluding: [origin.absoluteString, videoID, episodeID])
        let clean = result.poster == nil ? [:] : PosterPresentation.imageHeaders(headers)
        result.posterHeaders = clean.isEmpty ? nil : clean
        result.posterIsConfirmed = confirmed || confirmedAt != nil ? confirmed : nil
        result.posterConfirmedAt = confirmedAt ?? (confirmed && result.poster != nil ? Date() : nil)
        return result
    }
    public var artworkDecisionDate: Date? { posterConfirmedAt ?? (posterIsConfirmed == true ? .distantPast : nil) }

    /// A legacy record may contain the share as its title. Keep the stored identity intact and
    /// expose a readable label without printing credentials or a signed URL below the poster.
    public var displayTitle: String {
        func readable(_ value: String) -> String? {
            let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty,
                  title.range(of: "^(?:[a-z][a-z0-9+.-]*://|magnet:|ed2k:|thunder:|//)", options: [.regularExpression, .caseInsensitive]) == nil,
                  !["推送", "push", "播放", "play", "video", "视频"].contains(title.lowercased()) else { return nil }
            return title
        }
        if let title = readable(videoName) { return title }
        if let title = readable(episodeName), title.range(of: "^第?\\d+[集期话]?$", options: .regularExpression) == nil { return title }
        return sourceKey.localizedCaseInsensitiveContains("push") || sourceName.contains("推送") ? "推送视频" : "未命名视频"
    }

    /// Names survive list reordering. Never silently resume a different episode
    /// just because a source now gives it the saved numeric index.
    public func episode(in episodes: [Episode]) -> Episode? {
        let matches = episodes.filter { $0.flag == episodeFlag && $0.name == episodeName }
        // Build 69: the saved id and a fresh listing's id may be two
        // writings of one worker address (canonical, or loopback under
        // different ports); the exact match compares port-free.
        if let exact = matches.first(where: { WorkerAddress.matchingKey($0.id) == WorkerAddress.matchingKey(episodeID) }) { return exact }
        return matches.count == 1 ? matches.first : nil
    }
}

public struct PlaybackHistoryEntry: Identifiable, Codable, Hashable, Sendable {
    public let context: PlaybackHistoryContext
    public let position: Double
    public let duration: Double
    public let updatedAt: Date
    public var id: String { context.historyIdentity }
    public var completed: Bool {
        if let reading = context.readingProgress { return reading.isValid && reading.page == reading.totalPages - 1 }
        return duration > 0 && position >= duration - 1
    }
    public var resumePosition: Double { completed ? 0 : position }
    public func position(for mode: PlaybackResumeMode) -> Double { mode == .beginning ? 0 : resumePosition }
    public var progress: Double {
        if let reading = context.readingProgress { return reading.isValid ? Double(reading.page + 1) / Double(reading.totalPages) : 0 }
        return duration > 0 ? min(1, max(0, position / duration)) : 0
    }

    /// Where to start an episode again: the saved position when it is the episode this entry is about, so
    /// picking it from a list picks up where it stopped. Any other episode starts at 0, and so does an entry
    /// finished or barely started.
    public func resumePosition(for episode: Episode) -> Double? {
        guard context.episode(in: [episode]) != nil, resumePosition > 1 else { return nil }
        return resumePosition
    }

    /// What Continue plays on the video's page: the episode watched last, or, once that one is finished, the next
    /// one on its line. Nil when the details no longer list it or a finished episode was the line's last, so
    /// Play starts the line instead.
    public func continuation(in episodes: [Episode]) -> Episode? {
        completed ? EpisodePlaylist(episodes).next(after: context) : context.episode(in: episodes)
    }

    public init(context: PlaybackHistoryContext, position: Double, duration: Double, updatedAt: Date) {
        self.context = context
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
    }

    public static func resumeTarget(_ position: Double, duration: Double) -> Double? {
        guard position.isFinite, position >= 0, duration.isFinite, duration > 0 else { return nil }
        return min(position, max(0, duration - 0.25))
    }
}

extension PlaybackHistoryEntry {
    /// Watching saves the title, matching the detail page and the title-only favorites library.
    public func favoriteItem() -> FavoriteItem {
        if context.sourceKey == CloudFiles.sourceKey {
            return .cloud(FavoriteCloudFile(driveKey: context.episodeFlag, folderID: context.videoID, folderName: context.videoName, fileID: context.episodeID, fileName: context.episodeName, size: 0))
        }
        let video = FavoriteVideo(origin: context.origin, sourceKey: context.sourceKey, sourceName: context.sourceName, videoID: context.videoID, videoName: context.videoName, poster: context.poster, posterHeaders: context.posterHeaders ?? [:], year: context.year)
        return .video(video)
    }
}

/// Shared by the library and player, bounded per subscription and atomically persisted outside
/// UserDefaults so a growing history does not hit its size limit.
@MainActor @Perceptible public final class PlaybackHistory {
    public static let shared = PlaybackHistory()
    nonisolated public static let limit = 600
    public private(set) var entries: [PlaybackHistoryEntry] = []
    public private(set) var persistenceError: String?
    public var isEnabled = true
    @PerceptionIgnored private let persistence: PlaybackHistoryPersistence
    @PerceptionIgnored private var persistenceRevision: UInt64 = 0
    @PerceptionIgnored private var entriesRevision: UInt64 = 0
    private struct Artwork: Sendable {
        let context: PlaybackHistoryContext
        let poster: URL?
        let headers: [String: String]
        let confirmed: Bool
        let confirmedAt: Date
    }
    @PerceptionIgnored private var confirmedArtwork: [Artwork] = []
    /// Build 94: the periodic playback save used to run `record` on the main
    /// actor every 5 s. Its full-entries scans recompute each entry's
    /// identity (a JSON encode per entry, several passes), which measured
    /// ~80 ms of main-thread block per save and dropped frames. The async
    /// path snapshots value state on the main actor, computes the new
    /// entries on a serial utility queue, and applies on the main actor
    /// only if nothing else mutated the entries meanwhile.
    private struct RecordRequest: Sendable {
        let context: PlaybackHistoryContext
        let position: Double
        let duration: Double
        let now: Date
    }
    // Build 98: utility, not background — background QoS stretched the
    // 5 s record scan to 400-560 ms wall time (build 97), spreading CPU
    // contention across the whole window instead of a short burst.
    @PerceptionIgnored private let recordQueue = DispatchQueue(label: "yingxia.history.record", qos: .utility)
    /// Build 98: entries assignments per diagnostic window (each one
    /// invalidates every history observer).
    nonisolated private static let entriesAssignLock = NSLock()
    nonisolated(unsafe) private static var entriesAssignCount = 0
    nonisolated static func noteEntriesAssign() {
        entriesAssignLock.withLock { entriesAssignCount += 1 }
    }
    nonisolated public static func consumeEntriesAssignCount() -> Int {
        entriesAssignLock.withLock { defer { entriesAssignCount = 0 }; return entriesAssignCount }
    }
    // Build 97: worst record computation per diagnostic window (the 5 s
    // playback save's off-main scan), a CPU-burst candidate alongside
    // persistence drain and the Node proxy.
    nonisolated private static let recordComputeLock = NSLock()
    nonisolated(unsafe) private static var recordComputeWindowMaxMs = 0.0
    nonisolated static func noteRecordComputeMs(_ ms: Double) {
        recordComputeLock.withLock { recordComputeWindowMaxMs = max(recordComputeWindowMaxMs, ms) }
    }
    nonisolated public static func consumePersistDrainWindowMaxMs() -> String {
        PlaybackHistoryPersistence.consumeDrainWindowMaxMs()
    }
    nonisolated public static func consumePersistBreakdownWindow() -> String {
        PlaybackHistoryPersistence.consumeBreakdownWindow()
    }
    nonisolated public static func consumeRecordComputeWindowMaxMs() -> String {
        let value = recordComputeLock.withLock { () -> Double in
            defer { recordComputeWindowMaxMs = 0 }
            return recordComputeWindowMaxMs
        }
        return String(format: "%.1f", value)
    }
    /// Build 105: position-only saves (the 5 s progress tick) no longer
    /// assign `entries` every time — each assignment invalidates every
    /// history observer behind the player, and build 104 steady state
    /// showed exactly 2 tick spikes (>50 ms) per 10 s window, matching
    /// the 5 s save cadence. Position-only results persist immediately
    /// and publish to observers at most every 30 s; any structural
    /// change (new episode, removal, adopt, artwork) publishes at once.
    @PerceptionIgnored private var pendingPositionEntries: [PlaybackHistoryEntry]?
    @PerceptionIgnored private var lastEntriesPublish = Date.distantPast
    @PerceptionIgnored private var recordInFlight = false
    @PerceptionIgnored private var queuedRecords: [RecordRequest] = []
    @PerceptionIgnored private var recordWaiters: [CheckedContinuation<Void, Never>] = []
    private let cache: MediaCache
    /// Store updates this when the selected subscription changes during playback. Nil leaves explicit
    /// contexts alone (imports); an empty string records in the standalone library.
    public var recordingScope: String?
    /// Called after the history changes here (not after `adopt`), for iCloud sync.
    @PerceptionIgnored public var onChange: (@MainActor () -> Void)?
    /// Called with the entries a local removal took out (never for `adopt`),
    /// for WebHTV sync tombstone reporting. `all` is a full clear.
    @PerceptionIgnored public var onRemove: (@MainActor ([PlaybackHistoryEntry], Bool) -> Void)?

    public init(file: URL? = nil, cache: MediaCache = .shared, defaults: UserDefaults = .standard) {
        self.cache = cache
        #if os(tvOS)
        let directory = URL.cachesDirectory
        #else
        let directory = URL.applicationSupportDirectory
        #endif
        let file = file ?? directory.appending(path: "playback-history-v1.json")
        persistence = PlaybackHistoryPersistence.writer(for: file)
        if let latest = persistence.latestEntries {
            entries = latest
            entriesRevision = persistence.latestRevision
        } else if let data = try? Data(contentsOf: file), data.count <= 32 * 1024 * 1024,
           let decoded = try? JSONDecoder().decode([PlaybackHistoryEntry].self, from: data) {
            var seen = Set<String>()
            entries = Self.bounded(decoded.filter { Self.valid($0) }.sorted { $0.updatedAt > $1.updatedAt }
                .filter { seen.insert($0.id).inserted })
        }
        persistence.prioritize(entries, cache: cache)
    }

    public func record(_ originalContext: PlaybackHistoryContext, position: Double, duration: Double, now: Date = Date()) {
        flushPendingPositionEntries()
        refreshPendingEntries()
        guard let next = Self.recordedEntries(entries, confirmedArtwork: confirmedArtwork,
                                              recordingScope: recordingScope, isEnabled: isEnabled,
                                              context: originalContext, position: position,
                                              duration: duration, now: now) else { return }
        entries = next
        persist()
        onChange?()
    }

    /// The playback save path: same result as `record`, computed off the
    /// main actor. Requests run in order on a serial queue; a queued
    /// request for the same episode is superseded by a newer one (the 5 s
    /// progress tick), while a different episode's save (including a
    /// completion) is never dropped. `flushPersistence` waits for the
    /// queue to drain, so the background/exit save is not lost.
    public func recordAsync(_ context: PlaybackHistoryContext, position: Double, duration: Double, now: Date = Date()) {
        let request = RecordRequest(context: context, position: position, duration: duration, now: now)
        if recordInFlight {
            if let last = queuedRecords.last, last.context.historyIdentity == context.historyIdentity {
                queuedRecords[queuedRecords.count - 1] = request
            } else {
                queuedRecords.append(request)
            }
            return
        }
        startRecord(request)
    }

    private func startRecord(_ request: RecordRequest) {
        recordInFlight = true
        refreshPendingEntries()
        let snapshot = pendingPositionEntries ?? entries
        let revision = entriesRevision
        let artwork = confirmedArtwork
        let scope = recordingScope
        let enabled = isEnabled
        recordQueue.async { [weak self] in
            let computeStarted = ProcessInfo.processInfo.systemUptime
            let next = PlaybackHistory.recordedEntries(snapshot, confirmedArtwork: artwork,
                                            recordingScope: scope, isEnabled: enabled,
                                            context: request.context, position: request.position,
                                            duration: request.duration, now: request.now)
            PlaybackHistory.noteRecordComputeMs((ProcessInfo.processInfo.systemUptime - computeStarted) * 1000)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recordInFlight = false
                if self.entriesRevision == revision {
                    if let next {
                        if Self.isPositionOnly(next, versus: self.entries),
                           Date().timeIntervalSince(self.lastEntriesPublish) < 30 {
                            self.pendingPositionEntries = next
                            self.persist(next)
                        } else {
                            self.pendingPositionEntries = nil
                            self.entries = next
                            self.lastEntriesPublish = Date()
                            self.persist()
                            self.onChange?()
                        }
                    }
                } else if self.queuedRecords.first?.context.historyIdentity != request.context.historyIdentity {
                    // Entries changed while computing (a removal, an adopt, a
                    // synchronous record): recompute against the fresh state
                    // instead of applying a stale snapshot over it. A queued
                    // newer save of the same episode supersedes this one.
                    self.queuedRecords.insert(request, at: 0)
                }
                if !self.queuedRecords.isEmpty {
                    self.startRecord(self.queuedRecords.removeFirst())
                } else {
                    let waiters = self.recordWaiters
                    self.recordWaiters = []
                    for waiter in waiters { waiter.resume() }
                }
            }
        }
    }

    static func isPositionOnly(_ next: [PlaybackHistoryEntry], versus current: [PlaybackHistoryEntry]) -> Bool {
        guard next.count == current.count else { return false }
        return zip(next, current).allSatisfy { $0.context == $1.context }
    }

    /// Publish a coalesced position-only save before any structural
    /// mutation or read that must see the latest progress.
    func flushPendingPositionEntries() {
        guard let pending = pendingPositionEntries else { return }
        pendingPositionEntries = nil
        entries = pending
        lastEntriesPublish = Date()
        onChange?()
    }

    /// Pure form of `record`: the entries after recording, or nil for no
    /// change. Runs on any queue; every input is a value snapshot.
    nonisolated private static func recordedEntries(_ entries: [PlaybackHistoryEntry], confirmedArtwork: [Artwork],
                                        recordingScope: String?, isEnabled: Bool,
                                        context originalContext: PlaybackHistoryContext,
                                        position: Double, duration: Double, now: Date) -> [PlaybackHistoryEntry]? {
        guard isEnabled else { return nil }
        guard position.isFinite, position >= 0, duration.isFinite, duration >= 0 else { return nil }
        if let reading = originalContext.readingProgress {
            guard reading.isValid else { return nil }
        } else if position < 1 { return nil }
        var context = originalContext
        if context.poster != nil, PosterPresentation.imageURL(context.poster, excluding: [context.videoID, context.episodeID]) == nil {
            context = context.replacingPoster(nil, confirmedAt: context.posterConfirmedAt)
        }
        if let recordingScope { context.historyScope = recordingScope }
        if let known = confirmedArtwork.last(where: { $0.context.id == context.id && $0.context.libraryScope == context.libraryScope }),
           context.artworkDecisionDate == nil || known.confirmedAt > (context.artworkDecisionDate ?? .distantPast) {
            context = context.replacingPoster(known.poster, headers: known.headers, confirmed: known.confirmed, confirmedAt: known.confirmedAt)
        }
        // Build 98: cheap field prefilter before any identity string is
        // built. entry.id embeds scope+flag+episode; equality implies the
        // plain fields match, so most of the ~600 entries reject on
        // string compares alone instead of scope-cache key building.
        let identity = context.historyIdentity
        func sameEpisode(_ candidate: PlaybackHistoryContext) -> Bool {
            candidate.episodeID == context.episodeID && candidate.episodeFlag == context.episodeFlag
                && candidate.videoID == context.videoID && candidate.sourceKey == context.sourceKey
                && candidate.historyIdentity == identity
        }
        if let old = latestArtworkDecision(in: entries, for: context),
           context.artworkDecisionDate == nil || (old.artworkDecisionDate ?? .distantPast) > (context.artworkDecisionDate ?? .distantPast) {
            context = context.replacingPoster(old.poster, headers: old.posterHeaders ?? [:], confirmed: old.posterIsConfirmed == true,
                                             confirmedAt: old.artworkDecisionDate)
        } else if context.poster == nil, context.artworkDecisionDate == nil,
                  let old = entries.first(where: { sameEpisode($0.context) }),
                  let image = PosterPresentation.imageURL(old.context.poster) {
            context = context.replacingPoster(image, headers: old.context.posterHeaders ?? [:])
        }
        let entry = PlaybackHistoryEntry(context: context, position: context.readingProgress == nil ? (duration > 0 ? min(position, duration) : position) : 0,
                                         duration: context.readingProgress == nil ? duration : 0, updatedAt: now)
        guard Self.valid(entry) else { return nil }
        let oldIndex = entries.firstIndex(where: { sameEpisode($0.context) })
        if let oldIndex, entries[oldIndex].context == context,
           abs(entries[oldIndex].position - entry.position) < 0.25, entries[oldIndex].duration == duration { return nil }
        var next = entries
        if let oldIndex { next.remove(at: oldIndex) }
        // A duplicate id deeper in the list (should not exist; adopt and
        // record both dedupe) would survive the single removal above.
        if next.contains(where: { sameEpisode($0.context) }) {
            next.removeAll { sameEpisode($0.context) }
        }
        next.insert(entry, at: 0)
        return Self.bounded(next)
    }

    /// Existing rows and a session that has not reached its first progress tick share the same
    /// confirmed cover. A later tick may still carry the provider placeholder; it cannot undo this.
    /// Recovery callers compare the old poster so an asynchronous cache read cannot overwrite a new choice.
    public func updateArtwork(for reference: PlaybackHistoryContext, poster: URL, headers: [String: String] = [:],
                              onlyIfUnchanged: Bool = false, decidedAt: Date = Date()) {
        guard let poster = PosterPresentation.imageURL(poster, excluding: [reference.videoID, reference.episodeID]) else { return }
        decideArtwork(for: reference, poster: poster, headers: headers, confirmed: true, onlyIfUnchanged: onlyIfUnchanged, decidedAt: decidedAt)
    }
    /// A rejected match is a newer decision even when the fallback has no image. Old sessions and
    /// optional cache writes cannot turn that explicit choice back into the former TMDB cover.
    public func resetArtwork(for reference: PlaybackHistoryContext, poster: URL? = nil, headers: [String: String] = [:],
                             onlyIfUnchanged: Bool = false, decidedAt: Date = Date()) {
        decideArtwork(for: reference, poster: poster, headers: headers, confirmed: false, onlyIfUnchanged: onlyIfUnchanged, decidedAt: decidedAt)
    }
    private func latestArtworkDecision(for reference: PlaybackHistoryContext) -> PlaybackHistoryContext? {
        Self.latestArtworkDecision(in: entries, for: reference)
    }
    nonisolated private static func latestArtworkDecision(in entries: [PlaybackHistoryEntry],
                                              for reference: PlaybackHistoryContext) -> PlaybackHistoryContext? {
        // Cheap prefilter first: artworkDecisionDate and plain fields
        // reject nearly every entry before the scope identity is built.
        entries.lazy.map(\.context).filter {
            $0.artworkDecisionDate != nil && $0.videoID == reference.videoID
                && $0.sourceKey == reference.sourceKey
                && $0.id == reference.id && $0.libraryScope == reference.libraryScope
        }.max { ($0.artworkDecisionDate ?? .distantPast) < ($1.artworkDecisionDate ?? .distantPast) }
    }
    private func decideArtwork(for reference: PlaybackHistoryContext, poster: URL?, headers: [String: String],
                               confirmed: Bool, onlyIfUnchanged: Bool, decidedAt: Date) {
        refreshPendingEntries()
        if onlyIfUnchanged {
            guard let current = entries.first(where: { $0.id == reference.historyIdentity }),
                  current.context.poster == reference.poster,
                  current.context.posterIsConfirmed == reference.posterIsConfirmed,
                  current.context.posterConfirmedAt == reference.posterConfirmedAt else { return }
        }
        if let known = confirmedArtwork.last(where: { $0.context.id == reference.id && $0.context.libraryScope == reference.libraryScope }),
           known.confirmedAt > decidedAt { return }
        if let latest = latestArtworkDecision(for: reference)?.artworkDecisionDate, latest > decidedAt { return }
        confirmedArtwork.removeAll { $0.context.id == reference.id && $0.context.libraryScope == reference.libraryScope }
        confirmedArtwork.append(Artwork(context: reference, poster: poster, headers: headers, confirmed: confirmed, confirmedAt: decidedAt))
        if confirmedArtwork.count > 32 { confirmedArtwork.removeFirst(confirmedArtwork.count - 32) }
        var changed = false
        entries = entries.map { entry in
            guard entry.context.id == reference.id, entry.context.libraryScope == reference.libraryScope else { return entry }
            let updated = entry.context.replacingPoster(poster, headers: headers, confirmed: confirmed, confirmedAt: decidedAt)
            guard entry.context != updated else { return entry }
            changed = true
            return PlaybackHistoryEntry(context: updated, position: entry.position, duration: entry.duration, updatedAt: entry.updatedAt)
        }
        if changed { persist(); onChange?() }
    }

    /// Another device's merged history. Removing progress leaves the independent cache and skip preferences intact.
    public func adopt(_ synced: [PlaybackHistoryEntry]) {
        flushPendingPositionEntries()
        var seen = Set<String>()
        let next = Self.bounded(synced.filter { Self.valid($0) }.sorted { $0.updatedAt > $1.updatedAt }
            .filter { seen.insert($0.id).inserted })
        entries = next
        persist()
    }

    public func remove(_ id: String) { remove(Set([id])) }
    public func remove(_ ids: Set<String>) {
        flushPendingPositionEntries()
        refreshPendingEntries()
        let removed = entries.filter { ids.contains($0.id) }
        entries.removeAll { ids.contains($0.id) }; persist(); onChange?()
        if !removed.isEmpty { onRemove?(removed, false) }
    }
    public func entries(in scope: String?) -> [PlaybackHistoryEntry] { entries.filter { $0.context.libraryScope == scope } }
    /// Attach old catalog origins to their imported subscription identities once. Progress, dates and
    /// every unmatched record survive the migration, including subscriptions that are disabled.
    public func migrateLegacyScopes(_ scopes: [URL: String]) {
        refreshPendingEntries()
        var changed = false
        entries = entries.map { entry in
            guard entry.context.historyScope == nil,
                  let owner = scopes[entry.context.origin] ?? scopes[PlaybackHistoryContext.sourceIdentity(entry.context.origin)] else { return entry }
            var context = entry.context; context.historyScope = owner; changed = true
            return PlaybackHistoryEntry(context: context, position: entry.position, duration: entry.duration, updatedAt: entry.updatedAt)
        }
        if changed { persist() }
    }
    public func clear(scope: String?) {
        flushPendingPositionEntries()
        refreshPendingEntries()
        remove(Set(entries(in: scope).map(\.id)))
    }
    public func clear() {
        flushPendingPositionEntries()
        refreshPendingEntries()
        let removed = entries
        entries.removeAll(); persist(); onChange?()
        if !removed.isEmpty { onRemove?(removed, true) }
    }
    nonisolated private static func bounded(_ values: [PlaybackHistoryEntry]) -> [PlaybackHistoryEntry] {
        // Per-scope counts cannot exceed the total; under the limit the
        // filter below is an identity pass over every entry.
        if values.count <= limit { return values }
        var counts: [String: Int] = [:]
        return values.filter { entry in
            let scope = entry.context.libraryScope ?? ""
            counts[scope, default: 0] += 1
            return counts[scope, default: 0] <= limit
        }
    }
    nonisolated private static func valid(_ entry: PlaybackHistoryEntry) -> Bool {
        !entry.context.sourceKey.isEmpty && !entry.context.videoID.isEmpty &&
        (entry.context.readingProgress?.isValid ?? true) &&
        entry.position.isFinite && entry.position >= 0 && entry.duration.isFinite && entry.duration >= 0 &&
        entry.updatedAt.timeIntervalSince1970.isFinite
    }

    private func persist(_ override: [PlaybackHistoryEntry]? = nil) {
        Self.noteEntriesAssign()
        persistenceRevision = persistence.enqueue(override ?? entries, cache: cache) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.persistenceRevision == result.revision,
                      self.persistence.latestRevision == result.revision else { return }
                self.persistenceError = result.error
            }
        }
        entriesRevision = persistenceRevision
    }

    private func refreshPendingEntries() {
        let revision = persistence.latestRevision
        guard revision != entriesRevision, let latest = persistence.latestEntries else { return }
        entries = latest
        entriesRevision = revision
    }

    /// Close/background/restore callers can await durable latest state without blocking rendering.
    /// Entries change immediately; `persistenceError` is updated when this drain completes.
    @discardableResult public func flushPersistence() async -> Bool {
        // A queued async record must land (and enqueue its save) before the
        // drain below can promise the latest state is durable.
        while recordInFlight || !queuedRecords.isEmpty {
            await withCheckedContinuation { recordWaiters.append($0) }
        }
        flushPendingPositionEntries()
        while true {
            let result = await persistence.flush()
            // A newer mutation may arrive before the main actor resumes after the drain.
            guard persistence.latestRevision == result.revision else { continue }
            persistenceError = result.error
            return result.error == nil
        }
    }
}
