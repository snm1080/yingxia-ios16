import SwiftUI
import Perception
import TVCore

#if os(iOS)
/// The global-search page offers titles for an empty or newly edited query; selecting one searches the
/// existing subscription/source catalog through the parent's submit callback.
struct GlobalSearchDiscoveryView: View {
    let history: [String]
    let draft: String
    let select: (String) -> Void
    let removeHistory: (String) -> Void
    let clearHistory: () -> Void
    @Environment(\.isLocalPageActive) private var pageActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = GlobalSearchDiscoveryModel(trendingDefaults: .standard)
    @State private var expandedHistory = false
    @State private var feed: TMDBCatalog.SearchFeed = .popular
    @State private var revision = 0
    @State private var refreshRequested = false

    private struct Request: Equatable {
        let active: Bool
        let feed: TMDBCatalog.SearchFeed
        let identity: String
        let revision: Int
    }
    private struct SuggestionRequest: Equatable {
        let active: Bool
        let keyword: String
        let revision: Int
    }
    private var keyword: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var active: Bool { pageActive && scenePhase == .active }
    private var request: Request {
        .init(active: active, feed: feed, identity: GlobalSearchDiscoveryModel.serviceIdentity, revision: revision)
    }
    private var loading: Bool { model.movies.loading || model.series.loading || model.trendingLoading }

    var body: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 24) {
                if keyword.isEmpty {
                    if !history.isEmpty { recentSearches }
                    hotWords
                    recommendations
                } else { suggestedTitles }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("search.discovery")
            .task(id: request) {
                let current = request
                guard current.active else { model.cancel(); return }
                let refresh = refreshRequested
                refreshRequested = false
                await model.load(feed: current.feed, identity: current.identity, refresh: refresh)
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(model.nextTrendingRefreshDelay)) }
                    catch { return }
                    await model.load(feed: current.feed, identity: current.identity)
                }
            }
            .task(id: SuggestionRequest(active: active, keyword: keyword, revision: revision)) {
                guard active else { model.cancelSuggestions(); return }
                await model.suggest(keyword)
            }
            .onDisappear { model.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: TMDBServiceSettings.changed)) { _ in
                model.invalidate(); revision += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: LocalBackupReload.changed)) { note in
                guard LocalBackupReload.includes(note, [.globalSearch, .tmdb]) else { return }
                model.invalidate(); revision += 1
            }
        }
    }

    private var recentSearches: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("最近搜索", systemImage: "clock").font(.headline)
                Spacer(minLength: 0)
                if history.count > 6 {
                    Button(expandedHistory ? "收起" : "展开") { expandedHistory.toggle() }
                        .font(.subheadline).frame(minHeight: 44)
                        .accessibilityIdentifier("search.history.expand")
                }
                Button(action: clearHistory) {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("清除搜索历史")
                    .accessibilityIdentifier("search.history.clear")
            }
            DiscoverMetadataFlow(spacing: 8) {
                ForEach(Array(history.prefix(expandedHistory ? 20 : 6)), id: \.self) { title in
                    WithPerceptionTracking {
                        HStack(spacing: 0) {
                            Button { select(title) } label: {
                                Text(title).lineLimit(1).padding(.leading, 14).padding(.trailing, 4).frame(minHeight: 44)
                            }
                            Button { removeHistory(title) } label: {
                                Image(systemName: "xmark").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                            }.accessibilityLabel("删除搜索记录 \(title)")
                        }.font(.subheadline).buttonStyle(.plain)
                            .background(Color.primary.opacity(0.055), in: Capsule())
                    }
                }
            }
        }
    }

    private var hotWords: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("热门搜索", systemImage: "flame").font(.headline)
                    Spacer()
                    if model.trendingLoading { ProgressView().frame(width: 44, height: 44) }
                }.frame(minHeight: 44)
                if !model.trending.isEmpty {
                    DiscoverMetadataFlow(spacing: 8) {
                        ForEach(Array(model.trending.enumerated()), id: \.element) { index, title in
                            WithPerceptionTracking {
                                Button { select(title) } label: {
                                    HStack(spacing: 7) {
                                        Text("\(index + 1)").font(.caption.weight(.bold)).monospacedDigit()
                                            .foregroundStyle(index < 3 ? Brand.accent : Color.secondary)
                                        Text(title).font(.subheadline).lineLimit(1)
                                    }.padding(.horizontal, 13).frame(minHeight: 44)
                                        .background(Color.primary.opacity(0.055), in: Capsule())
                                }.buttonStyle(.plain)
                                    .accessibilityIdentifier("search.trending.\(index)")
                            }
                        }
                    }
                }
                if model.trendingFailed { retryRow("热门词暂时无法更新") }
            }
        }
    }

    private var recommendations: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("发现好片").font(.title3.weight(.bold))
                    Spacer()
                    Button(action: refreshDiscovery) {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(loading)
                        .accessibilityLabel("刷新热门词和推荐")
                        .accessibilityIdentifier("search.discovery.refresh")
                }
                HStack(spacing: 4) {
                    ForEach([TMDBCatalog.SearchFeed.popular, .day, .week], id: \.self) { value in
                        WithPerceptionTracking {
                            Button { feed = value } label: {
                                Text(feedTitle(value)).font(.subheadline.weight(feed == value ? .semibold : .regular))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .foregroundStyle(feed == value ? Brand.accent : Color.secondary)
                                    .background(feed == value ? Brand.accent.opacity(0.12) : .clear,
                                                in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(feed == value ? [.isSelected] : [])
                                .accessibilityIdentifier("search.discovery.feed.\(value.rawValue)")
                        }
                    }
                }.padding(4).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
                shelf(model.movies, title: "电影", symbol: "film")
                shelf(model.series, title: "剧集", symbol: "tv")
            }
        }
    }

    private func shelf(_ shelf: GlobalSearchDiscoveryModel.Shelf, title: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: symbol).font(.headline)
                Spacer()
                if shelf.loading { ProgressView().frame(width: 44, height: 44) }
                else if shelf.failed && !shelf.items.isEmpty {
                    Button("重试", action: refreshDiscovery).font(.subheadline).frame(minHeight: 44).disabled(loading)
                        .accessibilityLabel("\(title)推荐更新失败，重试")
                }
            }.frame(minHeight: 44)
            // Keep both shelf footprints while an uncached feed loads. Removing
            // them shrinks the parent vertical scroll content and UIKit clamps
            // its offset, moving the feed controls to the top of the viewport.
            Group {
                if !shelf.items.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        WithPerceptionTracking {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(shelf.items, id: \.key) { item in
                                    WithPerceptionTracking {
                                        Button { select(item.name) } label: {
                                            DiscoverTile(item: item, showsRating: true).frame(width: 110)
                                        }.buttonStyle(.plain)
                                            .accessibilityHint("搜索各站点中的这部作品")
                                            .accessibilityIdentifier("search.discovery.item.\(item.key)")
                                    }
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                } else if shelf.failed {
                    retryRow("\(title)推荐暂时无法更新")
                } else if !shelf.loading {
                    Text("暂无推荐").font(.subheadline).foregroundStyle(.secondary).frame(minHeight: 44)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: 110 * 1.5 + DiscoverLayout.captionHeight + 8, alignment: .top)
        }
    }

    private var suggestedTitles: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 8) {
                if model.suggesting {
                    HStack { Spacer(); ProgressView().frame(width: 44, height: 44) }
                }
                suggestionRow(keyword, symbol: "magnifyingglass", hint: "搜索当前关键词")
                ForEach(model.suggestions.filter { $0.caseInsensitiveCompare(keyword) != .orderedSame }, id: \.self) { title in
                    WithPerceptionTracking { suggestionRow(title, symbol: "arrow.turn.down.right", hint: nil) }
                }
                if !model.suggesting && model.suggestions.isEmpty {
                    Text("点击上方关键词或键盘搜索，查找各站点资源。")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            .accessibilityIdentifier("search.suggestions")
        }
    }

    private func suggestionRow(_ title: String, symbol: String, hint: String?) -> some View {
        Button { select(title) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body).lineLimit(2)
                    if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 48)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(hint == nil ? "搜索 \(title)" : "搜索当前关键词 \(title)")
    }

    private func retryRow(_ message: String) -> some View {
        HStack(spacing: 12) {
            Text(message).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("重试", action: refreshDiscovery).font(.subheadline).frame(minHeight: 44).disabled(loading)
        }
    }

    private func refreshDiscovery() { refreshRequested = true; revision += 1 }
    private func feedTitle(_ value: TMDBCatalog.SearchFeed) -> String {
        switch value { case .popular: "热门"; case .day: "今日"; case .week: "本周" }
    }
}
#endif
