import Foundation
import Perception

/// Title discovery is independent of resource searches: only an explicit title
/// selection in the view submits a query to the subscription/source search model.
@MainActor @Perceptible public final class GlobalSearchDiscoveryModel {
    public struct Shelf: Sendable {
        public fileprivate(set) var items: [TMDBCatalog.Item] = []
        public fileprivate(set) var loading = false
        public fileprivate(set) var failed = false
        fileprivate var loaded = false
    }

    public typealias CatalogReader = @Sendable (TMDBCatalog.SearchKind, TMDBCatalog.SearchFeed, Bool) async throws -> [TMDBCatalog.Item]
    public typealias WordsReader = @Sendable () async -> [String]
    public typealias SuggestionReader = @Sendable (String) async -> [String]

    public private(set) var feed: TMDBCatalog.SearchFeed = .popular
    public private(set) var movies = Shelf()
    public private(set) var series = Shelf()
    public private(set) var trending: [String] = []
    public private(set) var trendingLoading = false
    public private(set) var trendingFailed = false
    public private(set) var suggestions: [String] = []
    public private(set) var suggesting = false

    private struct Snapshot {
        let movies: Shelf
        let series: Shelf
    }
    private enum Reply: Sendable {
        case shelf(TMDBCatalog.SearchKind, [TMDBCatalog.Item]?)
        case words([String])
    }
    private struct TrendingSnapshot: Codable {
        let titles: [String]
        let fetchedAt: Date
    }
    private static let trendingKey = "search.douban.trending.v1"
    private let trendingDefaults: UserDefaults?
    private let now: () -> Date
    @PerceptionIgnored private var cache: [TMDBCatalog.SearchFeed: Snapshot] = [:]
    @PerceptionIgnored private var identity: String?
    @PerceptionIgnored private var generation = 0
    @PerceptionIgnored private var suggestionGeneration = 0
    @PerceptionIgnored private var trendingFetchedAt: Date?

    public init(trendingDefaults: UserDefaults? = nil, now: @escaping () -> Date = Date.init) {
        self.trendingDefaults = trendingDefaults
        self.now = now
        if let data = trendingDefaults?.data(forKey: Self.trendingKey),
           let saved = try? JSONDecoder().decode(TrendingSnapshot.self, from: data) {
            trending = Self.titles(saved.titles)
            if !trending.isEmpty { trendingFetchedAt = saved.fetchedAt }
        }
    }

    private var trendingFreshFor: TimeInterval {
        guard let trendingFetchedAt else { return 0 }
        let age = now().timeIntervalSince(trendingFetchedAt)
        return age < 0 ? 0 : max(0, 3600 - age)
    }

    public var nextTrendingRefreshDelay: TimeInterval {
        trendingFailed ? 300 : trendingFreshFor
    }

    public nonisolated static var serviceIdentity: String {
        TMDBServiceSettings.identity + "|" + TMDBMatch.language
    }

    /// Each shelf publishes as soon as its reader finishes. The three enum feed
    /// keys keep the in-memory cache bounded, and failures retain usable content.
    public func load(feed: TMDBCatalog.SearchFeed = .popular,
                     identity: String = GlobalSearchDiscoveryModel.serviceIdentity,
                     refresh: Bool = false,
                     catalog: @escaping CatalogReader = { kind, feed, refresh in
                         try await TMDBCatalog.search(kind: kind, feed: feed, refresh: refresh).items
                     },
                     hotWords: @escaping WordsReader = { await SearchSuggestions.trending() }) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let own = generation
        if self.identity != identity {
            self.identity = identity
            cache = [:]; movies = Shelf(); series = Shelf()
        }
        if self.feed != feed {
            movies = cache[feed]?.movies ?? Shelf()
            series = cache[feed]?.series ?? Shelf()
        }
        self.feed = feed
        let needsMovies = refresh || !movies.loaded
        let needsSeries = refresh || !series.loaded
        let needsWords = refresh || trendingFailed || trendingFreshFor == 0
        movies.loading = needsMovies; series.loading = needsSeries; trendingLoading = needsWords
        if needsMovies { movies.failed = false }
        if needsSeries { series.failed = false }
        if needsWords { trendingFailed = false }
        defer {
            if own == generation {
                movies.loading = false; series.loading = false; trendingLoading = false
            }
        }
        await withTaskGroup(of: Reply.self) { group in
            for kind in [TMDBCatalog.SearchKind.movie, .tv] where kind == .movie ? needsMovies : needsSeries {
                group.addTask {
                    do { return .shelf(kind, try await catalog(kind, feed, refresh)) }
                    catch { return .shelf(kind, nil) }
                }
            }
            if needsWords { group.addTask { .words(await hotWords()) } }
            for await reply in group {
                guard own == generation, !Task.isCancelled else { continue }
                switch reply {
                case let .shelf(kind, items):
                    var shelf = kind == .movie ? movies : series
                    shelf.loading = false
                    if let items {
                        var seen = Set<String>()
                        shelf.items = Array(items.filter {
                            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0.key).inserted
                        }.prefix(10))
                        shelf.loaded = true; shelf.failed = false
                    } else { shelf.failed = true }
                    if kind == .movie { movies = shelf } else { series = shelf }
                    cache[feed] = Snapshot(movies: movies, series: series)
                case let .words(words):
                    let values = Self.titles(words)
                    trendingLoading = false; trendingFailed = values.isEmpty
                    if !values.isEmpty {
                        let saved = TrendingSnapshot(titles: values, fetchedAt: now())
                        trending = values
                        trendingFetchedAt = saved.fetchedAt
                        if let trendingDefaults, let data = try? JSONEncoder().encode(saved) {
                            trendingDefaults.set(data, forKey: Self.trendingKey)
                        }
                    }
                }
            }
        }
    }

    /// A new draft cancels the debounce in the view's task and fences even readers
    /// that return after cancellation. Suggestions never write source history.
    public func suggest(_ draft: String, using read: @escaping SuggestionReader = { await SearchSuggestions.titles(for: $0) }) async {
        // SwiftUI may schedule an obsolete task after its replacement. It must not
        // advance the generation or clear suggestions published by the new task.
        guard !Task.isCancelled else { return }
        suggestionGeneration += 1
        let own = suggestionGeneration
        let query = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        suggestions = []; suggesting = false
        guard !query.isEmpty, !Task.isCancelled else { return }
        suggesting = true
        defer { if own == suggestionGeneration { suggesting = false } }
        do { try await Task.sleep(for: .milliseconds(250)) }
        catch { return }
        guard own == suggestionGeneration, !Task.isCancelled else { return }
        let values = await read(query)
        guard own == suggestionGeneration, !Task.isCancelled else { return }
        suggestions = Self.titles(values)
    }

    public func cancelSuggestions() {
        suggestionGeneration += 1; suggesting = false; suggestions = []
    }

    /// Keep successful session caches when leaving the tab, while rejecting all
    /// pending results and settling the indicators for a later return.
    public func cancel() {
        generation += 1
        movies.loading = false; series.loading = false; trendingLoading = false
        cancelSuggestions()
    }

    public func invalidate() {
        cancel()
        cache = [:]; identity = nil; movies = Shelf(); series = Shelf()
        trendingFetchedAt = nil; trendingFailed = false
    }

    private static func titles(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return Array(values.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(8))
    }
}
