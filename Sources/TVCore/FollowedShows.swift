import Foundation
import Perception

/// A TMDB work identity with manual viewing progress. Source playback history stays independent.
public struct FollowedShow: Codable, Hashable, Sendable, Identifiable {
    public let tmdbID: Int
    public var name: String
    public var originalName: String
    public var year: Int?
    public var overview: String
    public var poster: URL?
    public var backdrop: URL?
    /// The source detail chosen when following; absent in older/TMDB-only records.
    public var source: FavoriteVideo?
    /// nil follows the latest normal season; an explicit choice keeps that season selected.
    public var seasonNumber: Int?
    public var watchedBySeason: [Int: Set<Int>]
    public var reminderEnabled: Bool
    public var id: String { "tv:\(tmdbID)" }
    public var key: String { id }

    public init(item: TMDBCatalog.Item, source: FavoriteVideo? = nil) {
        tmdbID = item.id; name = item.name; originalName = item.originalName; year = item.year
        overview = item.overview; poster = item.poster; backdrop = item.backdrop
        self.source = source
        seasonNumber = nil; watchedBySeason = [:]; reminderEnabled = false
    }
    public var catalogItem: TMDBCatalog.Item {
        .init(id: tmdbID, mediaType: .tv, name: name, originalName: originalName, year: year,
              overview: overview, poster: poster, backdrop: backdrop, rating: nil, genreIDs: [])
    }
    public func hasWatched(season: Int, episode: Int) -> Bool { watchedBySeason[season]?.contains(episode) == true }
    public var isValid: Bool {
        tmdbID > 0 && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        name.utf8.count <= 4096 && (seasonNumber.map { (0...999).contains($0) } ?? true) &&
        watchedBySeason.allSatisfy { (0...999).contains($0.key) && $0.value.allSatisfy { (1...100_000).contains($0) } }
    }
}

@MainActor @Perceptible public final class FollowedShows {
    public nonisolated static let storageKey = "local.followedShows.v1"
    public nonisolated static let changed = Notification.Name("LocalFollowedShowsChanged")
    public private(set) var items: [FollowedShow] = []
    public private(set) var persistenceError: String?
    @PerceptionIgnored public var onChange: (@MainActor () -> Void)?
    @PerceptionIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults; reload() }
    public func contains(_ id: Int) -> Bool { items.contains { $0.tmdbID == id } }
    public func show(_ id: Int) -> FollowedShow? { items.first { $0.tmdbID == id } }
    public var syncValues: [String: FollowedShow] { Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) }) }

    public func follow(_ item: TMDBCatalog.Item, source: FavoriteVideo? = nil) {
        guard item.mediaType == .tv else { return }
        var value = FollowedShow(item: item, source: source)
        guard value.isValid else { return }
        var next = items
        if let index = next.firstIndex(where: { $0.tmdbID == item.id }) {
            let old = next[index]
            value.seasonNumber = old.seasonNumber; value.watchedBySeason = old.watchedBySeason
            value.reminderEnabled = old.reminderEnabled
            value.source = source ?? old.source
            next[index] = value
        } else { next.insert(value, at: 0) }
        commit(next)
    }
    public func unfollow(_ id: Int) { commit(items.filter { $0.tmdbID != id }) }
    public func setSeason(id: Int, season: Int?) {
        guard season.map({ (0...999).contains($0) }) ?? true else { return }
        update(id) { $0.seasonNumber = season }
    }
    public func setWatched(id: Int, season: Int, episodes: Set<Int>) {
        guard (0...999).contains(season), episodes.allSatisfy({ (1...100_000).contains($0) }) else { return }
        update(id) { $0.watchedBySeason[season] = episodes }
    }
    public func setReminder(id: Int, enabled: Bool) { update(id) { $0.reminderEnabled = enabled } }

    public func reload() {
        defer { NotificationCenter.default.post(name: Self.changed, object: self) }
        guard let data = defaults.data(forKey: Self.storageKey) else {
            items = []; persistenceError = nil; return
        }
        do {
            let decoded = try JSONDecoder().decode([FollowedShow].self, from: data)
            items = Self.uniqueValid(decoded); persistenceError = nil
        } catch { persistenceError = "追剧记录读取失败，原有存档已保留。" }
    }
    public func adopt(_ synced: [CloudSyncItem<FollowedShow>]) {
        let rank = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.key, $0.offset) })
        let values = synced.filter { $0.id == $0.value.key }.sorted {
            if $0.stamp != $1.stamp { return $0.stamp > $1.stamp }
            return (rank[$0.id] ?? Int.max, $0.id) < (rank[$1.id] ?? Int.max, $1.id)
        }.map(\.value)
        commit(Self.uniqueValid(values), notifySync: false)
    }
    public nonisolated static func validateBackup(_ data: Data) throws {
        guard data.count <= 16 * 1024 * 1024 else { throw ValidationFailure.invalidRecord }
        let values = try JSONDecoder().decode([FollowedShow].self, from: data)
        var seen = Set<Int>()
        guard values.count <= 10_000, values.allSatisfy({ $0.isValid && seen.insert($0.tmdbID).inserted }) else {
            throw ValidationFailure.invalidRecord
        }
    }
    private enum ValidationFailure: Error { case invalidRecord }
    private nonisolated static func uniqueValid(_ values: [FollowedShow]) -> [FollowedShow] {
        var seen = Set<Int>()
        return values.filter { $0.isValid && seen.insert($0.tmdbID).inserted }
    }
    private func update(_ id: Int, change: (inout FollowedShow) -> Void) {
        guard let index = items.firstIndex(where: { $0.tmdbID == id }) else { return }
        var next = items; change(&next[index]); commit(next)
    }
    private func commit(_ next: [FollowedShow], notifySync: Bool = true) {
        guard next != items else { return }
        do {
            let data = try JSONEncoder().encode(next)
            defaults.set(data, forKey: Self.storageKey)
            items = next; persistenceError = nil
            if notifySync { onChange?() }
            NotificationCenter.default.post(name: Self.changed, object: self)
        } catch { persistenceError = "追剧记录保存失败，请重试。" }
    }
}
