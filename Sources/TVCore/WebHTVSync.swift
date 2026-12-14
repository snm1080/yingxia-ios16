import Foundation

/// Viewing-record sync with a WebHTV sync server (the phone/car protocol,
/// schema `webhtv.playback.v1`): this device reports playback progress to
/// `POST /webhook` and pulls other devices' records from
/// `GET /api/playback/sync`. The server runs in single-space mode and stamps
/// served records with the pulling device's own key, so no identity
/// resolution is needed here. Inert until enabled with a server address in
/// Settings.
@MainActor public final class WebHTVSync {
    public static let shared = WebHTVSync()
    public static let enabledKey = "webhtv.sync.enabled"
    public static let addressKey = "webhtv.sync.address"
    public static let tokenKey = "webhtv.sync.token"
    private static let deviceKeyKey = "webhtv.sync.deviceKey"
    private static let cursorKey = "webhtv.sync.cursor"
    private static let cursorAddressKey = "webhtv.sync.cursorAddress"
    private static let tombstonesKey = "webhtv.sync.tombstones"

    private let defaults: UserDefaults
    private var episodeAddresses: [String: String] = [:]
    private var sessionIDs: [String: String] = [:]
    private var lastReport: [String: Date] = [:]
    private var pulling = false
    /// Last pull outcome for the settings row; nil until the first attempt.
    public private(set) var lastPullMessage: String?
    /// Build 95: worst single `report` main-actor duration this window,
    /// read by the player.frames diagnostic. (Build 94 data already
    /// bounded report inside saveHistoryMaxMs at <1 ms; this isolates it.)
    private var reportWindowMaxMs = 0.0

    public func consumeReportWindowMaxMs() -> String {
        defer { reportWindowMaxMs = 0 }
        return String(format: "%.1f", reportWindowMaxMs)
    }

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    public var isConfigured: Bool { isEnabled && baseURL != nil }

    /// The server base address as entered, normalized: a pasted webhook or
    /// sync endpoint URL is trimmed back to the base it hangs off.
    public var baseURL: URL? {
        var text = (defaults.string(forKey: Self.addressKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        for suffix in ["/api/playback/sync", "/webhook"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
            while text.hasSuffix("/") { text.removeLast() }
        }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host() != nil else { return nil }
        return url
    }

    private var token: String {
        (defaults.string(forKey: Self.tokenKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// This device's persistent key: sent as the record configKey and as the
    /// pull's X-WebHTV-Config-Key, so the server stamps records back with a
    /// key this device recognizes.
    public var deviceKey: String {
        if let saved = defaults.string(forKey: Self.deviceKeyKey), !saved.isEmpty { return saved }
        let key = UUID().uuidString.lowercased()
        defaults.set(key, forKey: Self.deviceKeyKey)
        return key
    }

    // MARK: - Reporting

    /// The catalog knows the episode's spider address; the history context
    /// deliberately does not store it. Remember it for the session so the
    /// webhook record can carry `episodeUrl` (the phone/car writer matches
    /// episodes by it).
    public func noteEpisodeAddress(_ address: String, for context: PlaybackHistoryContext) {
        guard !address.isEmpty else { return }
        if episodeAddresses.count > 64 { episodeAddresses.removeAll() }
        episodeAddresses[context.historyIdentity] = address
    }

    /// Called beside every history save. Progress reports throttle to one
    /// per 30 s per episode; completion always reports. All sources report —
    /// peers skip site keys they do not know.
    public func report(context: PlaybackHistoryContext, position: Double, duration: Double, completed: Bool) {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            reportWindowMaxMs = max(reportWindowMaxMs,
                                    (ProcessInfo.processInfo.systemUptime - started) * 1000)
        }
        guard DiagToggles.sync, isConfigured, context.readingProgress == nil else { return }
        let position = completed && duration > 0 ? duration : position
        guard position >= 1, duration > 0, position.isFinite, duration.isFinite else { return }
        let key = Self.historyKey(sourceKey: context.sourceKey, videoID: context.videoID)
            + "|" + context.episodeFlag + "|" + context.episodeName
        let now = Date()
        if !completed, let last = lastReport[key], now.timeIntervalSince(last) < 30 { return }
        lastReport[key] = now
        let record = makeRecord(event: completed ? "playback.ended" : "playback.progress",
                                context: context, position: min(position, duration),
                                duration: duration, completed: completed, now: now)
        post(record)
    }

    /// Local deletions report as tombstones: one per title, or a single
    /// scope=all record for a full clear. Remote deletions land through
    /// `adopt`, which never reaches this path, so they cannot echo back.
    public func reportDeleted(_ entries: [PlaybackHistoryEntry], all: Bool) {
        guard DiagToggles.sync, isConfigured, !entries.isEmpty else { return }
        let now = Date()
        if all {
            var record = baseRecord(event: "playback.deleted", now: now)
            record.scope = "all"
            record.deletedAt = Self.milliseconds(now)
            post(record)
            return
        }
        var latest: [String: PlaybackHistoryEntry] = [:]
        for entry in entries {
            let key = Self.historyKey(sourceKey: entry.context.sourceKey, videoID: entry.context.videoID)
            if latest[key].map({ $0.updatedAt < entry.updatedAt }) ?? true { latest[key] = entry }
        }
        for entry in latest.values {
            var record = makeRecord(event: "playback.deleted", context: entry.context,
                                    position: entry.position, duration: entry.duration,
                                    completed: entry.completed, now: now)
            record.scope = "item"
            record.deletedAt = Self.milliseconds(now)
            post(record)
        }
    }

    private func makeRecord(event: String, context: PlaybackHistoryContext,
                            position: Double, duration: Double, completed: Bool, now: Date) -> Record {
        var record = baseRecord(event: event, now: now)
        let key = Self.historyKey(sourceKey: context.sourceKey, videoID: context.videoID)
        record.historyKey = key
        record.siteKey = context.sourceKey
        record.siteName = context.sourceName
        record.vodId = context.videoID
        record.vodName = context.videoName
        record.vodPic = context.poster?.absoluteString ?? ""
        record.flag = context.episodeFlag
        record.episodeName = context.episodeName
        record.episodeUrl = episodeAddresses[context.historyIdentity] ?? context.episodeID
        record.episodeIndex = Self.episodeIndex(context.episodeID)
        record.sessionId = sessionID(for: key)
        record.state = completed ? "ended" : "playing"
        record.positionMs = Self.milliseconds(position)
        record.durationMs = Self.milliseconds(duration)
        record.progress = duration > 0 ? min(1, max(0, position / duration)) : 0
        record.completed = completed
        return record
    }

    private func baseRecord(event: String, now: Date) -> Record {
        var record = Record()
        record.event = event
        record.eventId = UUID().uuidString.lowercased()
        record.timestamp = Self.milliseconds(now)
        record.cid = 0
        record.configKey = deviceKey
        record.configName = "Yingxia"
        record.clientKey = deviceKey
        record.client = "yingxia"
        record.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        record.dedupeKey = record.eventId
        return record
    }

    private func sessionID(for key: String) -> String {
        if let saved = sessionIDs[key] { return saved }
        let id = UUID().uuidString.lowercased()
        if sessionIDs.count > 64 { sessionIDs.removeAll() }
        sessionIDs[key] = id
        return id
    }

    private func post(_ record: Record) {
        guard let base = baseURL, let body = try? JSONEncoder().encode(record) else { return }
        var request = URLRequest(url: base.appending(path: "webhook"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-WebHTV-Token") }
        request.httpBody = body
        Task.detached(priority: .utility) {
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(attempt == 1 ? 2 : 5)) }
                guard let (_, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse else { continue }
                if (200..<300).contains(http.statusCode) { return }
                if http.statusCode < 500 { return }
            }
        }
    }

    // MARK: - Pulling

    /// Pulls every page since the saved cursor and merges it into `history`.
    /// `scope` is the current subscription's history scope (nil for the
    /// standalone library); `origin` resolves a site key to the origin its
    /// synthesized entries must carry to be visible and resumable.
    public func pull(history: PlaybackHistory, scope: String?, origin: @escaping (String) -> URL?) {
        guard DiagToggles.sync, isConfigured, let base = baseURL, !pulling else { return }
        pulling = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pulling = false }
            do {
                var cursor = self.cursor(for: base)
                var pages = 0, upserts = 0, deletions = 0
                // Auto-page through any backlog (100 records a page) until
                // an empty page or a nextSince that stops advancing; the
                // 50-page cap only guards against a misbehaving server.
                // The cursor is saved per applied page, so a mid-loop
                // failure keeps the pages already merged and never
                // advances past unapplied records.
                for _ in 0..<50 {
                    let page = try await self.fetch(base: base, since: cursor)
                    pages += 1
                    upserts += page.upserts.count
                    deletions += page.deletions.count
                    self.apply(page, history: history, scope: scope, origin: origin)
                    if page.upserts.isEmpty && page.deletions.isEmpty {
                        if let next = page.nextSince, !next.isEmpty, next != cursor {
                            self.saveCursor(next, for: base)
                        }
                        break
                    }
                    guard let next = page.nextSince, !next.isEmpty, next != cursor else { break }
                    cursor = next
                    self.saveCursor(cursor, for: base)
                }
                self.lastPullMessage = upserts + deletions > 0
                    ? "已同步 \(upserts) 条记录、\(deletions) 条删除（\(pages) 页）" : nil
            } catch {
                self.lastPullMessage = error.localizedDescription
            }
        }
    }

    private func fetch(base: URL, since: String) async throws -> Page {
        var request = URLRequest(url: base.appending(path: "api/playback/sync"), timeoutInterval: 20)
        request.setValue(deviceKey, forHTTPHeaderField: "X-WebHTV-Config-Key")
        request.setValue(since, forHTTPHeaderField: "X-WebHTV-Since")
        request.setValue("100", forHTTPHeaderField: "X-WebHTV-Limit")
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-WebHTV-Token") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Page.self, from: data)
    }

    private func cursor(for base: URL) -> String {
        guard defaults.string(forKey: Self.cursorAddressKey) == base.absoluteString else { return "0" }
        return defaults.string(forKey: Self.cursorKey) ?? "0"
    }

    private func saveCursor(_ cursor: String, for base: URL) {
        defaults.set(cursor, forKey: Self.cursorKey)
        defaults.set(base.absoluteString, forKey: Self.cursorAddressKey)
    }

    // MARK: - Applying

    private func apply(_ page: Page, history: PlaybackHistory, scope: String?, origin: (String) -> URL?) {
        var entries = history.entries
        var tombstones = loadTombstones()
        var changed = false

        // Deletions first: a newer upsert in the same page can still restore.
        for deletion in page.deletions {
            let deletedAt = deletion.deletedAt ?? deletion.timestamp ?? 0
            guard deletedAt > 0 else { continue }
            tombstones.removeAll { $0.matches(deletion) && $0.deletedAt <= deletedAt }
            tombstones.append(Tombstone(record: deletion, deletedAt: deletedAt))
            let before = entries.count
            entries.removeAll { entry in
                entry.context.libraryScope == scope
                    && Self.milliseconds(entry.updatedAt) <= deletedAt
                    && deletion.covers(sourceKey: entry.context.sourceKey, videoID: entry.context.videoID)
            }
            changed = changed || entries.count != before
        }

        for record in page.upserts {
            guard let siteKey = record.siteKey, !siteKey.isEmpty,
                  let videoID = record.vodId, !videoID.isEmpty,
                  let timestamp = record.timestamp ?? record.updatedAt, timestamp > 0,
                  let positionMs = record.positionMs, positionMs > 0,
                  let durationMs = record.durationMs, durationMs > 0 else { continue }
            if tombstones.contains(where: { $0.deletedAt >= timestamp && $0.covers(sourceKey: siteKey, videoID: videoID) }) { continue }
            let flag = record.flag ?? ""
            let episodeName = record.episodeName ?? ""
            let updatedAt = Date(timeIntervalSince1970: Double(timestamp) / 1000)
            let position = min(Double(positionMs) / 1000, Double(durationMs) / 1000)
            let duration = Double(durationMs) / 1000
            // Match the stored episode by flag + name (how resume finds it),
            // updating in place so a synthesized row and a locally played
            // row for one episode never duplicate.
            if let index = entries.firstIndex(where: {
                $0.context.libraryScope == scope && $0.context.sourceKey == siteKey
                    && $0.context.videoID == videoID && $0.context.episodeFlag == flag
                    && $0.context.episodeName == episodeName
            }) {
                guard entries[index].updatedAt < updatedAt else { continue }
                entries[index] = PlaybackHistoryEntry(context: entries[index].context,
                                                      position: position, duration: duration,
                                                      updatedAt: updatedAt)
                changed = true
            } else {
                guard let origin = origin(siteKey) else { continue }
                var context = PlaybackHistoryContext(
                    origin: origin, sourceKey: siteKey,
                    sourceName: record.siteName.flatMap { $0.isEmpty ? nil : $0 } ?? siteKey,
                    videoID: videoID,
                    videoName: record.vodName.flatMap { $0.isEmpty ? nil : $0 } ?? videoID,
                    poster: record.vodPic.flatMap { $0.isEmpty ? nil : URL(string: $0) },
                    episodeID: "", episodeName: episodeName, episodeFlag: flag)
                context.historyScope = scope ?? ""
                entries.append(PlaybackHistoryEntry(context: context, position: position,
                                                    duration: duration, updatedAt: updatedAt))
                changed = true
            }
        }

        saveTombstones(tombstones)
        // adopt() replaces the whole list: always feed it the full merged
        // entries, never just the remote subset. It does not fire onChange,
        // so applied records neither echo to the webhook nor to iCloud.
        if changed { history.adopt(entries) }
    }

    private func loadTombstones() -> [Tombstone] {
        defaults.data(forKey: Self.tombstonesKey)
            .flatMap { try? JSONDecoder().decode([Tombstone].self, from: $0) } ?? []
    }

    private func saveTombstones(_ tombstones: [Tombstone]) {
        let kept = Array(tombstones.suffix(500))
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: Self.tombstonesKey) }
    }

    // MARK: - Shapes

    /// The phone/car writer rebuilds the key with its own local cid, so the
    /// cid segment here is inert; 0 keeps the shape they parse.
    static func historyKey(sourceKey: String, videoID: String) -> String {
        "\(sourceKey)@@@\(videoID)@@@0"
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func milliseconds(_ seconds: Double) -> Int64 {
        Int64((seconds * 1000).rounded())
    }

    /// Catalog episode ids are "group-index" positions; the record's
    /// episodeIndex is the zero-based index within its line.
    private static func episodeIndex(_ episodeID: String) -> Int? {
        let parts = episodeID.split(separator: "-")
        guard parts.count == 2, let index = Int(parts[1]) else { return nil }
        return index
    }

    struct Page: Decodable {
        var nextSince: String?
        var upserts: [Record] = []
        var deletions: [Record] = []

        private enum CodingKeys: String, CodingKey { case nextSince, upserts, deletions }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let text = try? container.decodeIfPresent(String.self, forKey: .nextSince) {
                nextSince = text
            } else {
                nextSince = try container.decodeIfPresent(Int64.self, forKey: .nextSince).map(String.init)
            }
            upserts = try container.decodeIfPresent([Record].self, forKey: .upserts) ?? []
            deletions = try container.decodeIfPresent([Record].self, forKey: .deletions) ?? []
        }
    }

    /// One `webhtv.playback.v1` record, full-preset field set. Optional
    /// throughout so peer records missing a field still decode.
    struct Record: Codable {
        var schema: String? = "webhtv.playback.v1"
        var event: String?
        var eventId: String?
        var timestamp: Int64?
        var updatedAt: Int64?
        var scope: String?
        var deletedAt: Int64?
        var sessionId: String?
        var dedupeKey: String?
        var cid: Int?
        var configKey: String?
        var configName: String?
        var historyKey: String?
        var siteKey: String?
        var siteName: String?
        var vodId: String?
        var vodName: String?
        var vodPic: String?
        var flag: String?
        var sourceBindingKey: String?
        var episodeName: String?
        var episodeUrl: String?
        var episodeIndex: Int?
        var mediaType: String?
        var tmdbId: Int?
        var seasonNumber: Int?
        var tmdbEpisodeNumber: Int?
        var state: String?
        var positionMs: Int64?
        var durationMs: Int64?
        var progress: Double?
        var speed: Double?
        var speedOverride: Bool?
        var completed: Bool?
        var appVersion: String?
        var client: String?
        var clientKey: String?

        /// Whether a deletion record covers one stored title.
        func covers(sourceKey: String, videoID: String) -> Bool {
            switch scope {
            case "all": return true
            case "site": return siteKey == sourceKey
            case "season": return false // Yingxia contexts carry no TMDB season identity
            default: return siteKey == sourceKey && vodId == videoID
            }
        }
    }

    struct Tombstone: Codable {
        var scope: String
        var siteKey: String
        var videoID: String
        var deletedAt: Int64

        init(record: Record, deletedAt: Int64) {
            scope = record.scope ?? "item"
            siteKey = record.siteKey ?? ""
            videoID = record.vodId ?? ""
            self.deletedAt = deletedAt
        }

        func matches(_ record: Record) -> Bool {
            scope == (record.scope ?? "item") && siteKey == (record.siteKey ?? "")
                && videoID == (record.vodId ?? "")
        }

        func covers(sourceKey: String, videoID: String) -> Bool {
            switch scope {
            case "all": return true
            case "site": return siteKey == sourceKey
            case "season": return false
            default: return siteKey == sourceKey && self.videoID == videoID
            }
        }
    }
}
