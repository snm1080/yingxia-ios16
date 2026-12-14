#if os(iOS)
import SwiftUI
import Perception
import TVCore

@MainActor @Perceptible private final class TelegramBrowseModel {
    struct Feed: Hashable {
        let libraryGeneration: UUID
        let accountGeneration: UUID
        let channelIDs: [String]
        let query: String
    }

    struct Row: Identifiable {
        let channel: TelegramChannelRecord
        let post: TelegramPublicPreview.Post
        var id: String { channel.id + "/" + String(post.id) }
    }

    private struct Request: Sendable {
        let channel: TelegramChannelRecord
        let before: Int?
    }

    struct Failure {
        let message: String
        let before: Int?
    }

    private(set) var feed: Feed?
    private(set) var errors: [String: Failure] = [:]
    private(set) var loading = false
    private(set) var pageRevision = UUID()
    private var posts: [String: [TelegramPublicPreview.Post]] = [:]
    private var cursors: [String: Int] = [:]
    private var generation = UUID()
    @PerceptionIgnored private var active = false
    @PerceptionIgnored private var requestTask: Task<Void, Never>?

    func rows(_ channels: [TelegramChannelRecord]) -> [Row] {
        let order = Dictionary(uniqueKeysWithValues: channels.enumerated().map { ($0.element.id, $0.offset) })
        return channels.flatMap { channel in (posts[channel.id] ?? []).map { Row(channel: channel, post: $0) } }
            .sorted { left, right in
                if left.post.date != right.post.date { return left.post.date > right.post.date }
                if left.channel.id == right.channel.id { return left.post.id > right.post.id }
                return order[left.channel.id, default: 0] < order[right.channel.id, default: 0]
            }
    }

    var hasOlderPages: Bool { cursors.keys.contains { errors[$0] == nil } }

    func activate(_ channels: [TelegramChannelRecord], feed: Feed) async {
        guard !Task.isCancelled else { return }
        active = true
        guard accepts(feed) else { return }
        if self.feed != feed {
            cancelRequests()
            self.feed = feed
            posts = [:]
            cursors = [:]
            errors = [:]
        }
        guard !loading else { return }
        let pending = channels.filter { posts[$0.id] == nil && errors[$0.id] == nil }
        await fetch(pending.map { Request(channel: $0, before: nil) }, feed: feed)
    }

    func refresh(_ channels: [TelegramChannelRecord], feed: Feed) async {
        guard self.feed == feed else { return }
        await fetch(channels.map { Request(channel: $0, before: nil) }, feed: feed)
    }

    func loadMore(_ channels: [TelegramChannelRecord], feed: Feed, revision: UUID) async {
        guard self.feed == feed, revision == pageRevision, !loading else { return }
        let pending = channels.compactMap { channel -> Request? in
            guard errors[channel.id] == nil, let before = cursors[channel.id] else { return nil }
            return Request(channel: channel, before: before)
        }
        await fetch(pending, feed: feed)
    }

    func retry(_ channel: TelegramChannelRecord, feed: Feed) async {
        guard self.feed == feed, !loading, let failure = errors[channel.id] else { return }
        await fetch([Request(channel: channel, before: failure.before)], feed: feed)
    }

    func cancel() {
        active = false
        cancelRequests()
    }

    private func cancelRequests() {
        generation = UUID()
        requestTask?.cancel()
        requestTask = nil
        loading = false
        pageRevision = UUID()
    }

    private func accepts(_ feed: Feed) -> Bool {
        let library = TelegramLibrary.shared
        return active && !Task.isCancelled
            && library.accepts(feed.libraryGeneration)
            && library.accountRevision == feed.accountGeneration
    }

    private func fetch(_ requests: [Request], feed: Feed) async {
        guard !requests.isEmpty, accepts(feed) else { return }
        requestTask?.cancel()
        let current = UUID()
        generation = current
        loading = true
        let task = Task { await performFetch(requests, feed: feed, generation: current) }
        requestTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performFetch(_ requests: [Request], feed: Feed, generation current: UUID) async {
        defer {
            if generation == current {
                requestTask = nil
                loading = false
                pageRevision = UUID()
            }
        }
        guard generation == current, accepts(feed) else { return }
        await withTaskGroup(of: (Request, Result<TelegramPublicPreview.Page, Error>).self) { group in
            var remaining = requests.makeIterator()
            func enqueue(_ request: Request) {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let page = try await TelegramSource.preview(channel: request.channel.channel, before: request.before, query: feed.query)
                        return (request, .success(page))
                    } catch {
                        return (request, .failure(error))
                    }
                }
            }
            for _ in 0..<min(3, requests.count) {
                if let request = remaining.next() { enqueue(request) }
            }
            for await (request, result) in group {
                guard generation == current, accepts(feed) else {
                    group.cancelAll()
                    break
                }
                let id = request.channel.id
                switch result {
                case .success(let page):
                    let existing = request.before == nil ? [] : posts[id, default: []]
                    var seen = Set(existing.map(\.id))
                    posts[id] = existing + page.posts.filter { seen.insert($0.id).inserted }
                    cursors[id] = page.before.flatMap { next in
                        next > 0 && (request.before.map { next < $0 } ?? true) ? next : nil
                    }
                    errors[id] = nil
                    TelegramLibrary.shared.updateActualTitle(id, title: page.title, generation: feed.libraryGeneration)
                case .failure(let error):
                    if !(error is CancellationError) {
                        errors[id] = Failure(message: error.localizedDescription, before: request.before)
                    }
                }
                if let request = remaining.next() { enqueue(request) }
            }
        }
    }
}

struct TelegramBrowserView: View {
    let channelID: String?
    private let library = TelegramLibrary.shared
    @State private var model = TelegramBrowseModel()
    @State private var category: String?
    @State private var draft = ""
    @State private var query = ""
    @AppStorage("local.telegram.twoColumnPosters") private var twoColumns = false
    @Environment(\.localDockInset) private var dockInset
    @Environment(\.isLocalPageActive) private var pageActive
    @Environment(\.openLocalHomeSources) private var openHomeSources
    @Environment(\.openRoute) private var openRoute

    private struct LoadKey: Hashable {
        let feed: TelegramBrowseModel.Feed
        let active: Bool
    }

    private var channels: [TelegramChannelRecord] { library.channels(selected: channelID) }
    private var visibleChannels: [TelegramChannelRecord] {
        guard channelID == nil, let category, channels.contains(where: { $0.id == category }) else { return channels }
        return channels.filter { $0.id == category }
    }
    private var title: String { channelID == nil ? "TG视频" : channels.first?.title ?? "TG视频" }
    private var feed: TelegramBrowseModel.Feed {
        .init(libraryGeneration: library.migrationGeneration, accountGeneration: library.accountRevision,
              channelIDs: visibleChannels.map(\.id), query: query)
    }

    var body: some View {
        WithPerceptionTracking {
            let request = feed
            let records = visibleChannels
            let active = pageActive
            ScrollView {
                WithPerceptionTracking {
                    LazyVStack(alignment: .leading, spacing: Layout.gridRowSpacing) {
                        if records.isEmpty {
                            emptyChannels
                        } else if model.feed == request {
                            results(records, feed: request)
                        } else {
                            ProgressView("正在读取频道").frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                    }
                    .padding(16).padding(.bottom, dockInset)
                }
            }
            .id(request)
            .safeAreaInset(edge: .top, spacing: 0) { header(records, feed: request) }
            .localGlassBackdrop()
            .toolbar(.hidden, for: .navigationBar)
            .task(id: LoadKey(feed: request, active: active)) {
                guard !Task.isCancelled else { return }
                guard active else { model.cancel(); return }
                await model.activate(records, feed: request)
            }
            .refreshable { await refresh(records, feed: request) }
            .onDisappear { model.cancel() }
            .appOnChange(of: channelID) { _, _ in
                category = nil
                draft = ""
                query = ""
            }
            .appOnChange(of: channels.map(\.id)) { _, ids in
                if let category, !ids.contains(category) { self.category = nil }
            }
        }
    }

    private func header(_ records: [TelegramChannelRecord], feed request: TelegramBrowseModel.Feed) -> some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Button { openHomeSources?() } label: {
                        HStack(spacing: 4) {
                            Text(title).font(.headline).lineLimit(2)
                            if openHomeSources != nil { Image(systemName: "chevron.down").font(.caption2.weight(.semibold)) }
                        }
                        .frame(minWidth: 64, idealWidth: 100, maxWidth: 132, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择 TG 频道，" + title)
                    .accessibilityIdentifier("telegram.sources")
                    Button { twoColumns.toggle() } label: {
                        Image(systemName: twoColumns ? "square.grid.2x2" : "square.grid.3x3")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(twoColumns ? "切换为三列" : "切换为两列")
                    .accessibilityValue(twoColumns ? "两列" : "三列")
                    .accessibilityIdentifier("telegram.layout")
                    searchField
                    Menu {
                        Button {
                            Task { await refresh(records, feed: request) }
                        } label: {
                            Label("刷新频道", systemImage: "arrow.clockwise")
                        }
                        .disabled(records.isEmpty)
                        Button {
                            openRoute?(Route { AnyView(TelegramSettingsView()) })
                        } label: {
                            Label("TG视频设置", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        Image(systemName: "ellipsis").rotationEffect(.degrees(90))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("TG视频更多操作")
                    .accessibilityIdentifier("telegram.menu")
                }
                if channelID == nil, !channels.isEmpty { categories }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.regularMaterial)
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
            TextField("搜索视频", text: $draft)
                .font(.subheadline).submitLabel(.search)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .onSubmit {
                    query = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismissAppKeyboard()
                }
                .appOnChange(of: draft) { _, value in if value.isEmpty { query = "" } }
                .accessibilityIdentifier("telegram.search")
            if !draft.isEmpty {
                Button { draft = ""; query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(minWidth: 28, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除 TG 视频搜索")
            }
        }
        .padding(.horizontal, 9).frame(minWidth: 98, maxWidth: .infinity, minHeight: 44)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private var categories: some View {
        ChipRow {
            HStack(spacing: 8) {
                Chip(title: "全部", selected: category == nil) { category = nil }
                    .accessibilityIdentifier("telegram.category.all")
                ForEach(channels) { record in
                    WithPerceptionTracking {
                        Chip(title: record.title, selected: category == record.id) { category = record.id }
                            .accessibilityIdentifier("telegram.category." + record.id)
                    }
                }
            }
        }
    }

    private func refresh(_ records: [TelegramChannelRecord], feed request: TelegramBrowseModel.Feed) async {
        guard pageActive, feed == request else { return }
        await model.refresh(records, feed: request)
    }

    private var emptyChannels: some View {
        VStack(spacing: 14) {
            Image(systemName: "paperplane.fill").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(channelID == nil ? "尚未订阅频道" : "此频道已取消订阅").font(.headline)
            RouteLink { TelegramSettingsView() } label: { Text("管理 TG视频") }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    private func results(_ records: [TelegramChannelRecord], feed request: TelegramBrowseModel.Feed) -> some View {
        WithPerceptionTracking {
            let rows = model.rows(records)
            if !rows.isEmpty { grid(rows, showsChannel: channelID == nil && category == nil) }
            ForEach(records) { record in
                WithPerceptionTracking {
                    if let failure = model.errors[record.id] { errorRow(record, error: failure.message, feed: request) }
                }
            }
            if model.loading || model.hasOlderPages {
                pagination(records, feed: request, hasRows: !rows.isEmpty)
            } else if rows.isEmpty && model.errors.isEmpty {
                Text(request.query.isEmpty ? "频道中暂无可浏览的视频" : "没有匹配的视频")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding()
            }
        }
    }

    private func grid(_ rows: [TelegramBrowseModel.Row], showsChannel: Bool) -> some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: Layout.gridSpacing, alignment: .top),
                            count: twoColumns ? 2 : 3)
        return LazyVGrid(columns: columns, spacing: Layout.gridRowSpacing) {
            ForEach(rows) { row in
                let video = TelegramSource.video(row.post, channel: row.channel.channel)
                RouteLink {
                    let site = TelegramSource.site(row.channel.channel, title: row.channel.title)
                    VideoDetailView(video: video, client: CatalogClient(site: site, origin: row.channel.address))
                } label: {
                    WithPerceptionTracking {
                        LocalSitePosterCard(video: video, landscape: twoColumns, sourceBadge: showsChannel ? row.channel.title : nil)
                    }
                }
                .cardButton()
            }
        }
        .accessibilityIdentifier("telegram.results")
    }

    private func errorRow(_ record: TelegramChannelRecord, error: String, feed request: TelegramBrowseModel.Feed) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(record.title).font(.subheadline.weight(.semibold))
            Text(error).font(.footnote).foregroundStyle(.secondary)
            Button("重试") {
                Task {
                    guard pageActive, feed == request else { return }
                    await model.retry(record, feed: request)
                }
            }
            .disabled(model.loading)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).localGlassSurface(cornerRadius: 14)
    }

    private func pagination(_ records: [TelegramChannelRecord], feed request: TelegramBrowseModel.Feed, hasRows: Bool) -> some View {
        let revision = model.pageRevision
        let active = pageActive
        return ZStack {
            Color.clear.frame(height: 58).accessibilityHidden(true)
            if model.loading {
                ProgressView(hasRows ? "正在加载更多" : "正在读取频道").controlSize(.small)
                    .accessibilityIdentifier("telegram.pagination.loading")
            }
        }
        .frame(maxWidth: .infinity)
        .onScrolledIntoView(threshold: 0.1) { visible in
            guard visible, active, request == feed else { return }
            Task { await model.loadMore(records, feed: request, revision: revision) }
        }
        .id(revision)
    }
}
#endif
