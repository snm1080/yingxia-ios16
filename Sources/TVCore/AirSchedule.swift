import Foundation
import CryptoKit

/// Calendar days have no source-specific release time. All date calculations use the local zone.
public enum AirDate {
    public static func calendar(timeZone: TimeZone = .current) -> Calendar {
        var value = Calendar(identifier: .gregorian); value.timeZone = timeZone; return value
    }
    public static func date(_ value: String, timeZone: TimeZone = .current, hour: Int = 12) -> Date? {
        guard value.utf8.count == 10, value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else { return nil }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...9999).contains(parts[0]) else { return nil }
        let cal = calendar(timeZone: timeZone)
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour)
        guard let date = cal.date(from: components) else { return nil }
        let actual = cal.dateComponents([.year, .month, .day], from: date)
        guard actual.year == parts[0], actual.month == parts[1], actual.day == parts[2] else { return nil }
        return date
    }
    public static func string(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let parts = calendar(timeZone: timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1, parts.month ?? 1, parts.day ?? 1)
    }
    public static func offset(_ day: String, days: Int, timeZone: TimeZone = .current) -> String? {
        guard let start = date(day, timeZone: timeZone),
              let next = calendar(timeZone: timeZone).date(byAdding: .day, value: days, to: start) else { return nil }
        return string(next, timeZone: timeZone)
    }
    public static func week(centeredOn day: String, timeZone: TimeZone = .current) -> [String] {
        (-3...3).compactMap { offset(day, days: $0, timeZone: timeZone) }
    }
}

public struct AirSchedule: Codable, Hashable, Sendable {
    public struct Episode: Codable, Hashable, Sendable, Identifiable {
        public let number: Int
        public let name: String
        public let airDate: String?
        public var id: Int { number }
    }
    public struct Day: Hashable, Sendable, Identifiable {
        public let date: String
        public let episodes: [Episode]
        public var id: String { date }
    }
    public let showID: Int
    public let season: Int
    public let seasonName: String
    public let seasons: [Int]
    public let total: Int
    public let episodes: [Episode]
    public let networks: [String]
    public let status: String?
    public let fetched: Date

    public init?(details: TMDBMatch.Details, fetched: Date) {
        guard details.mediaType == .tv, details.id > 0, let current = details.season,
              (0...999).contains(current.number) else { return nil }
        var unique: [Int: Episode] = [:]
        for value in current.episodes where (1...100_000).contains(value.number) && unique[value.number] == nil {
            unique[value.number] = Episode(number: value.number, name: value.name,
                                          airDate: value.airDate.flatMap { AirDate.date($0) == nil ? nil : $0 })
        }
        if let next = details.nextEpisode, next.season == current.number,
           (1...100_000).contains(next.number), AirDate.date(next.date) != nil {
            unique[next.number] = Episode(number: next.number, name: unique[next.number]?.name ?? "", airDate: next.date)
        }
        showID = details.id; season = current.number; seasonName = current.name
        seasons = Array(Set(details.seasons.map(\.number).filter { (0...999).contains($0) })).sorted()
        total = max(unique.count, min(100_000, details.seasons.first { $0.number == current.number }?.episodeCount ?? 0))
        episodes = unique.values.sorted { $0.number < $1.number }
        networks = details.networks; status = details.status; self.fetched = fetched
    }
    public var days: [Day] {
        let dated = episodes.filter { episode in episode.airDate.flatMap { AirDate.date($0) } != nil }
        let grouped = Dictionary(grouping: dated, by: { $0.airDate! })
        return grouped.map { Day(date: $0.key, episodes: $0.value.sorted { $0.number < $1.number }) }.sorted { $0.date < $1.date }
    }
    public func aired(on day: String = AirDate.string()) -> Int {
        days.filter { $0.date <= day }.reduce(0) { $0 + $1.episodes.count }
    }
    public func next(on day: String = AirDate.string()) -> Day? { days.first { $0.date >= day } }
}

/// Pure notification plan, shared by reconciliation and focused date/progress checks.
public struct FollowingReminder: Hashable, Sendable, Identifiable {
    public static let prefix = "yingxia.following."
    public let showID: Int
    public let showName: String
    public let season: Int
    public let episode: Int
    public let date: Date
    public var id: String { Self.prefix + "\(showID).\(season).\(episode)" }

    public static func planned(shows: [FollowedShow], schedules: [String: AirSchedule], now: Date = Date(),
                               timeZone: TimeZone = .current, limit: Int = 48) -> [Self] {
        var result: [Self] = []
        var seen = Set<String>()
        for show in shows where show.reminderEnabled {
            guard let schedule = schedules[show.id], schedule.showID == show.tmdbID,
                  show.seasonNumber == nil || show.seasonNumber == schedule.season else { continue }
            for episode in schedule.episodes {
                guard !show.hasWatched(season: schedule.season, episode: episode.number),
                      let raw = episode.airDate, let date = AirDate.date(raw, timeZone: timeZone, hour: 9), date > now else { continue }
                let value = Self(showID: show.tmdbID, showName: show.name, season: schedule.season, episode: episode.number, date: date)
                if seen.insert(value.id).inserted { result.append(value) }
            }
        }
        result.sort { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
        return Array(result.prefix(max(0, limit)))
    }
}

/// All callers share a queue capped at four requests. Each waiter receives the same cached
/// fallback on failure; cancelling the last waiter cancels both queued and in-flight work.
public actor AirSchedules {
    public static let shared = AirSchedules()
    public nonisolated static let changed = Notification.Name("LocalAirSchedulesChanged")
    public typealias Fetch = @Sendable (Int, Int?, String) async throws -> TMDBMatch.Details
    public nonisolated static var context: String { Backend.current.context }
    private struct Backend: Sendable {
        let context: String
        let language: String
        let fetch: Fetch
        static var current: Self {
            let configuration = TMDBServiceSettings.load()
            let base = TMDBMatch.base
            let language = TMDBMatch.language
            return Self(context: configuration.serviceIdentity + "|" + base.absoluteString + "|" + language,
                        language: language, fetch: { id, season, language in
                try await TMDBMatch.details(.tv, id: id, season: season, language: language,
                                            configuration: configuration, builtinBase: base)
            })
        }
    }
    private struct Pending {
        let generation: UUID
        let id: Int
        let season: Int?
        let language: String
        let fetch: Fetch
        let now: Date
        var waiters: [UUID: CheckedContinuation<AirSchedule?, Never>]
        var task: Task<Void, Never>?
    }
    private var cache: [String: AirSchedule] = [:]
    private var retryAfter: [String: Date] = [:]
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var active = 0
    private let file: URL?
    private let lifetime: TimeInterval
    private let retryDelay: TimeInterval
    private let fetch: Fetch?

    public init(file: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("com.tvbox.yingxia/following-schedules-v1.json"),
                lifetime: TimeInterval = 12 * 3600, retryDelay: TimeInterval = 5 * 60,
                fetch: Fetch? = nil) {
        self.file = file; self.lifetime = lifetime; self.retryDelay = retryDelay; self.fetch = fetch
        if let file, let data = try? Data(contentsOf: file), data.count <= 16 * 1024 * 1024,
           let values = try? JSONDecoder().decode([String: AirSchedule].self, from: data) {
            cache = values.filter { $0.value.showID > 0 && $0.value.episodes.count <= 100_000 }
        }
    }
    public func cached(id: Int, season: Int? = nil, context: String? = nil, language: String? = nil) -> AirSchedule? {
        let backend = Backend.current
        return cache[key(id, season, (context ?? backend.context) + "|" + (language ?? backend.language))]
    }
    public func schedule(id: Int, season: Int? = nil, force: Bool = false, now: Date = Date(),
                         context: String? = nil, language: String? = nil) async -> AirSchedule? {
        guard id > 0, season.map({ (0...999).contains($0) }) ?? true, !Task.isCancelled else { return nil }
        let backend = Backend.current
        let language = language ?? backend.language
        let key = key(id, season, (context ?? backend.context) + "|" + language)
        let old = cache[key]
        // A caller holding an old context may read its cache, but cannot route a new request
        // through today's settings and label that response with yesterday's backend identity.
        if fetch == nil, let context, context != backend.context { return old }
        if !force, let old, (0..<lifetime).contains(now.timeIntervalSince(old.fetched)) { return old }
        if !force, let retry = retryAfter[key], now < retry, retry.timeIntervalSince(now) <= retryDelay { return old }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: old); return }
                if pending[key] != nil { pending[key]?.waiters[waiter] = continuation }
                else {
                    pending[key] = Pending(generation: UUID(), id: id, season: season, language: language, fetch: fetch ?? backend.fetch,
                                           now: now, waiters: [waiter: continuation], task: nil)
                    queue.append(key); pump()
                }
            }
        } onCancel: { Task { await self.cancel(key, waiter: waiter) } }
    }
    public func schedules(_ shows: [FollowedShow], force: Bool = false) async -> [String: AirSchedule] {
        await withTaskGroup(of: (String, AirSchedule?).self) { group in
            for show in shows {
                group.addTask { (show.id, await self.schedule(id: show.tmdbID, season: show.seasonNumber, force: force)) }
            }
            var result: [String: AirSchedule] = [:]
            for await (id, schedule) in group { if let schedule { result[id] = schedule } }
            return result
        }
    }
    private func key(_ id: Int, _ season: Int?, _ context: String) -> String {
        let digest = SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(digest)|\(id)|\(season.map(String.init) ?? "latest")"
    }
    private func pump() {
        while active < 4, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let work = pending[key], work.task == nil else { continue }
            active += 1
            let fetch = work.fetch
            pending[key]?.task = Task {
                var value: AirSchedule?
                do {
                    let initial = try await fetch(work.id, work.season, work.language)
                    try Task.checkCancellation()
                    guard initial.id == work.id, initial.mediaType == .tv else { throw URLError(.cannotParseResponse) }
                    let selected = work.season ?? initial.seasons.map(\.number).filter { (1...999).contains($0) }.max()
                    if let selected {
                        let details = initial.season?.number == selected ? initial : try await fetch(work.id, selected, work.language)
                        try Task.checkCancellation()
                        if details.id == work.id, details.season?.number == selected { value = AirSchedule(details: details, fetched: work.now) }
                    }
                } catch { /* A failure is a stale-cache result for every registered waiter. */ }
                self.finish(key, generation: work.generation, value: value, cancelled: Task.isCancelled)
            }
        }
    }
    private func finish(_ key: String, generation: UUID, value: AirSchedule?, cancelled: Bool) {
        active -= 1
        guard let work = pending[key], work.generation == generation else { pump(); return }
        pending.removeValue(forKey: key)
        if !cancelled {
            if let value { cache[key] = value; retryAfter.removeValue(forKey: key); persist() }
            else { retryAfter[key] = work.now.addingTimeInterval(retryDelay) }
        }
        let result = cancelled ? cache[key] : (value ?? cache[key])
        for continuation in work.waiters.values { continuation.resume(returning: result) }
        if value != nil && !cancelled {
            Task { @MainActor in NotificationCenter.default.post(name: Self.changed, object: nil) }
        }
        pump()
    }
    private func cancel(_ key: String, waiter: UUID) {
        guard var work = pending[key], let continuation = work.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: cache[key])
        if work.waiters.isEmpty {
            work.task?.cancel(); pending.removeValue(forKey: key); queue.removeAll { $0 == key }
        } else { pending[key] = work }
    }
    private func persist() {
        // Keep the most recently fetched 256 season/backend entries; schedule data is disposable.
        if cache.count > 256 {
            cache = Dictionary(uniqueKeysWithValues: cache.sorted { $0.value.fetched > $1.value.fetched }.prefix(256).map { ($0.key, $0.value) })
        }
        guard let file, let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
