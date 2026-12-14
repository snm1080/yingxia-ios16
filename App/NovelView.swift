import SwiftUI
import Perception
import TVCore

/// The shelf and source discovery are separate top-level pages; search starts a new route session.
struct NovelView: View {
    @State private var store = NovelStore.shared
    @State private var section = Section.shelf
    @Environment(\.openRoute) private var openRoute
    private enum Section: String, CaseIterable { case shelf, discover }

    var body: some View {
        WithPerceptionTracking {
            VStack(spacing: 0) {
                Picker(L10n.text("Novels"), selection: $section) {
                    Text(L10n.text("Bookshelf")).tag(Section.shelf)
                    Text(L10n.text("Discover")).tag(Section.discover)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, Layout.gutter).padding(.vertical, 12)
                .accessibilityIdentifier("novel.home.sections")
                if store.enabledSources.isEmpty && store.shelf.isEmpty {
                    NovelWelcome()
                } else if section == .shelf {
                    NovelShelfView()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                            if let source = store.currentExplore {
                                NovelExploreBrowse(source: source).id(source.key + source.revision)
                            } else if store.searchable.isEmpty {
                                EmptyResults(symbol: "books.vertical", title: L10n.text("No Book Sources"),
                                             message: L10n.text("Turn on book sources in Settings › Book Sources to read here."))
                            } else {
                                EmptyResults(symbol: "magnifyingglass", title: L10n.text("Search Books"),
                                             message: L10n.text("Your sources have no explore pages. Search for a title or an author."))
                            }
                        }
                        .padding(.vertical, Layout.gutter)
                        .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
                    }
                }
            }
            .background { Backdrop() }
            .tabTitle(L10n.text("Novels"))
            .toolbar {
                ToolbarItem {
                    if !store.searchable.isEmpty {
                        Button(action: openSearch) { Image(systemName: "magnifyingglass") }
                            .accessibilityLabel(L10n.text("Search"))
                            .accessibilityIdentifier("novel.search")
                    }
                }
            }
        }
    }

    private func openSearch() {
        let session = store.makeSearchSession()
        openRoute?(Route { AnyView(NovelSearchView(session: session)) })
    }
}

/// Nothing to read yet: sources come from a Legado list added as a subscription.
private struct NovelWelcome: View {
    #if os(tvOS)
    private let icon: CGFloat = 132, titleSize: CGFloat = 46, text: CGFloat = 28, width: CGFloat = 960
    #else
    private let icon: CGFloat = 84, titleSize: CGFloat = 24, text: CGFloat = 15, width: CGFloat = 440
    #endif
    var body: some View {
        WithPerceptionTracking {
        VStack(spacing: 20) {
            Image(systemName: "text.book.closed.fill")
                .font(.system(size: icon * 0.42, weight: .bold)).foregroundStyle(Brand.accent)
                .frame(width: icon, height: icon).background(Brand.accent.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            Text(L10n.text("Read Novels")).font(.system(size: titleSize, weight: .bold))
            Text(L10n.text("Turn on book sources in Settings › Book Sources to read here."))
                .font(.system(size: text)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: width)
            // Also the page's only focusable control on Apple TV, so Back works when the section opens directly.
            RouteLink { NovelSourcesView() } label: { Label(L10n.text("Book Sources"), systemImage: "books.vertical") }
                .controlButton(prominent: true).padding(.top, 10)
                .accessibilityIdentifier("novel.welcome.sources")
        }
        .padding(Layout.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tvFocusSection()
    
        }
    }
}

// MARK: - Explore

/// One source's explore lists (`exploreUrl`): its categories as chips, the chosen one as a grid.
struct NovelExploreBrowse: View {
    let source: NovelSource
    @State private var store = NovelStore.shared
    @State private var kinds: [NovelExploreKind]?
    @State private var failure: String?
    @State private var showingLists = false
    @State private var showingSources = false

    private var lists: [NovelExploreKind] {
        var seen = Set<String>()
        return (kinds ?? []).filter { !$0.url.isEmpty && seen.insert($0.id).inserted }
    }
    private var selected: String { store.exploreSelections[source.key] ?? "" }
    private var current: NovelExploreKind? { lists.first { $0.id == selected } ?? lists.first }
    private func select(_ id: String) { store.selectExplore(id, source: source.key) }

    var body: some View {
        WithPerceptionTracking {
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            header
            if let current {
                NovelBookGrid(id: source.key + current.id) { page in
                    try await NovelBooks.shared.explore(source.key, url: current.url, page: page)
                }
            } else if let failure {
                EmptyResults(symbol: "exclamationmark.triangle", title: L10n.text("Unable to Load"), message: failure, action: L10n.text("Try Again")) {
                    Task { await load() }
                }
            } else if kinds == nil {
                ProgressView().frame(maxWidth: .infinity).padding(40)
            } else {
                EmptyResults(symbol: "magnifyingglass", title: L10n.text("Search Books"), message: L10n.text("This source has no explore lists. Search it instead."))
            }
        }
        .task { if kinds == nil { await load() } }
        .sheet(isPresented: $showingLists) {
            NovelExploreListPicker(title: "发现榜单", items: lists.map { .init(id: $0.id, title: $0.title) }, selected: current?.id ?? "", select: select)
        }
        .sheet(isPresented: $showingSources) {
            WithPerceptionTracking {
                NovelExploreListPicker(title: L10n.text("Book Sources"), items: store.explorable.map { .init(id: $0.key, title: $0.name) }, selected: source.key) {
                    store.exploreSource = $0
                }
            }
        }
    
        }
    }

    private func load() async {
        failure = nil
        do {
            let result = try await NovelBooks.shared.exploreKinds(source.key)
            try Task.checkCancellation()
            kinds = result
        } catch is CancellationError {} catch { failure = error.novelMessage }
    }

    @ViewBuilder private var header: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: Layout.headerSpacing) {
            ChipRow {
                HStack(spacing: 10) {
                    ForEach(store.explorable) { item in WithPerceptionTracking {
                        Chip(title: item.name, selected: item.key == source.key) { store.exploreSource = item.key }
                     } }
                }
            }
            if lists.count > 1 {
                ChipRow {
                    HStack(spacing: 10) {
                        ForEach(lists) { kind in WithPerceptionTracking { Chip(title: kind.title, selected: kind.id == current?.id) { select(kind.id) }  } }
                    }
                }
            }
        }
        .padding(.horizontal, Layout.gutter)
        .tvFocusSection()
        #else
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("Browse Books")).font(.system(size: DiscoverLayout.heading, weight: .semibold)).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Button { showingSources = true } label: {
                    HStack(spacing: 6) {
                        Text(source.name).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).frame(height: SourceStrip.controlSize)
                    .glassOrFill(.regular.interactive(), Color.primary.opacity(0.06), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).tint(.primary)
                .accessibilityIdentifier("novel.explore.source")
                Spacer(minLength: 0)
                if lists.count > 1 {
                    Button { showingLists = true } label: {
                        Label("榜单", systemImage: "list.bullet")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).frame(height: SourceStrip.controlSize)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(current?.title ?? "")
                    .accessibilityIdentifier("novel.explore.lists")
                }
            }
            if lists.count > 1 {
                SourceStrip(items: lists.map { .init(id: $0.id, name: $0.title) }, selection: current?.id ?? "", select: select)
                    // Plain chips: glass ones in the scrolling page made SwiftUI rework their glass every frame, a
                    // dropped frame in five while scrolling; plain chips avoid that work.
                    .environment(\.glassControls, false)
            }
        }
        .padding(.horizontal, DiscoverLayout.gutter)
        #endif
    }
}

/// A long source list opens with the active item in view; the list is already loaded before presentation.
private struct NovelExploreListPicker: View {
    struct Item: Identifiable { let id: String; let title: String }
    let title: String
    let items: [Item]
    let selected: String
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(items) { kind in
                    Button {
                        select(kind.id)
                        dismiss()
                    } label: {
                        HStack {
                            Text(kind.title).foregroundStyle(.primary)
                            Spacer()
                            if kind.id == selected { Image(systemName: "checkmark").foregroundStyle(Brand.accent) }
                        }
                    }
                    .id(kind.id)
                    .accessibilityAddTraits(kind.id == selected ? .isSelected : [])
                    #if os(iOS)
                    .background {
                        // Inside a cell so the observer can find List's native scroll view.
                        if kind.id == items.first?.id {
                            IPTVPanelInitialReveal(target: items.contains(where: { $0.id == selected }) ? selected : nil) {
                                proxy.scrollTo($0, anchor: .center)
                            }
                        }
                    }
                    #endif
                }
                #if !os(iOS)
                .task {
                    await Task.yield()
                    guard !Task.isCancelled, items.contains(where: { $0.id == selected }) else { return }
                    proxy.scrollTo(selected, anchor: .center)
                }
                #endif
            }
            .navigationTitle(title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Close")) { dismiss() } } }
        }
    }
}

/// An endless grid of books, a page at a time.
struct NovelBookGrid: View {
    var id: String
    let load: (Int) async throws -> [NovelBook]
    @State private var books: [NovelBook] = []
    @State private var page = 0
    @State private var finished = false
    @State private var loading = false
    @State private var failure: String?
    @State private var requestID = UUID()

    var body: some View {
        WithPerceptionTracking {
        VStack(spacing: 0) {
            LazyVGrid(columns: NovelLayout.columns, alignment: .leading, spacing: Layout.gridRowSpacing) {
                ForEach(books) { book in WithPerceptionTracking {
                    NovelBookLink(book: book)
                        .onAppear { if book.id == books.last?.id { Task { await more() } } }
                 } }
            }
            .padding(.horizontal, Layout.gutter)
            if books.isEmpty, loading, failure == nil { ProgressView().padding(.top, 60) }
            footer
        }
        .task(id: id) { await reset() }
    
        }
    }

    @ViewBuilder private var footer: some View {
        if let failure {
            EmptyResults(symbol: "exclamationmark.triangle", title: books.isEmpty ? L10n.text("Unable to Load") : L10n.text("Unable to Load More"),
                         message: failure, action: L10n.text("Try Again")) { Task { await more() } }
        } else if books.isEmpty, finished {
            EmptyResults(symbol: "books.vertical", title: L10n.text("No Books"))
        } else if loading, !books.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(24)
        } else if !finished, !books.isEmpty {
            // Apple TV has no scrolling past the end to trigger the next page: a button does it.
            Button(L10n.text("Load More")) { Task { await more() } }.controlButton().frame(maxWidth: .infinity).padding(24)
        }
    }

    private func reset() async {
        guard !Task.isCancelled else { return }
        requestID = UUID()
        books = []; page = 0; finished = false; failure = nil; loading = false
        await more()
    }

    private func more() async {
        guard !Task.isCancelled, !loading, !finished else { return }
        let request = requestID, selection = id
        loading = true; failure = nil
        defer { if requestID == request, id == selection { loading = false } }
        do {
            let found = try await load(page + 1)
            guard !Task.isCancelled, requestID == request, id == selection else { return }
            let known = Set(books.map(\.id))
            let fresh = found.filter { !known.contains($0.id) }
            books += fresh
            page += 1
            // A list without pages answers every page with the same books.
            finished = fresh.isEmpty
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, requestID == request, id == selection { failure = error.novelMessage }
        }
    }
}

// MARK: - Search

/// Each route retains its own session, including work still running while a detail is on top.
struct NovelSearchView: View {
    @State private var store = NovelStore.shared
    #if os(iOS)
    @Environment(\.localDockInset) private var localDockInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif
    let session: NovelSearchSession

    var body: some View {
        WithPerceptionTracking {
            @AppBindable var session = session
            ScrollViewReader { proxy in
                WithPerceptionTracking {
                    ScrollView {
                        WithPerceptionTracking {
                            VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                                if session.submitted.isEmpty {
                                    history
                                    NovelSearchDiscovery(onSelect: submit)
                                } else {
                                    NovelSearchProgress(session: session).padding(.horizontal, Layout.gutter)
                                    NovelSearchResults(session: session)
                                }
                            }
                            .padding(.vertical, Layout.gutter)
                            .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
                            .id("novel.search.top")
                        }
                    }
                    #if os(iOS)
                    .overlay(alignment: .bottomTrailing) {
                        WithPerceptionTracking {
                            if !session.submitted.isEmpty {
                                Button {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                                        proxy.scrollTo("novel.search.top", anchor: .top)
                                    }
                                } label: {
                                    Image(systemName: "arrow.up").frame(width: 44, height: 44)
                                }
                                .font(.headline).buttonStyle(.plain)
                                .accessibilityLabel("回到顶部")
                                .accessibilityIdentifier("novel.search.top")
                                .padding(6).background(.regularMaterial, in: Circle())
                                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                                .localDockHitRegion().padding(16).padding(.bottom, localDockInset).localDockHitRegions()
                            }
                        }
                    }
                    #endif
                    .appOnChange(of: session.submitted) { _, _ in proxy.scrollTo("novel.search.top", anchor: .top) }
                }
            }
            .background { Backdrop() }
            .catalogSearchable(text: $session.query, prompt: L10n.text("Title or author"))
            .onSubmit(of: .search) { submit(session.query) }
            .screenTitle(L10n.text("Search Books"))
            .toolbar { ToolbarItem { scopeMenu } }
            .appOnChange(of: store.searchGroup) { _, _ in
                if !session.submitted.isEmpty { session.submit(session.submitted, sources: store.searchScope, force: true) }
            }
        }
    }

    private func submit(_ text: String) {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        #if os(iOS)
        dismissAppKeyboard()
        #endif
        store.rememberSearch(keyword)
        session.submit(keyword, sources: store.searchScope)
    }

    @ViewBuilder private var history: some View {
        if !store.searchHistory.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("搜索历史", systemImage: "clock").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("清空") { store.clearSearchHistory() }.font(.subheadline).buttonStyle(.borderless)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(store.searchHistory, id: \.self) { keyword in
                            Button { submit(keyword) } label: {
                                Text(keyword).lineLimit(1).padding(.horizontal, 14).padding(.vertical, 10)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(.horizontal, Layout.gutter)
        }
    }

    private var scopeMenu: some View {
        Menu {
            Picker(L10n.text("Search In"), selection: Binding(get: { store.searchGroup ?? "" }, set: { store.searchGroup = $0.isEmpty ? nil : $0 })) {
                Text(L10n.text("All Sources (%lld)", store.searchable.count)).tag("")
                ForEach(store.searchGroups, id: \.name) { group in WithPerceptionTracking { Text("\(group.name) (\(group.count))").tag(group.name) } }
            }
            .pickerStyle(.inline)
        } label: {
            Label(store.searchGroup ?? L10n.text("All Sources"), systemImage: "line.3.horizontal.decrease.circle")
        }
        .accessibilityLabel(L10n.text("Search In"))
        .accessibilityIdentifier("novel.search.scope")
    }
}

/// Source failures and progress ticks do not re-evaluate the retained result cards.
private struct NovelSearchProgress: View {
    let session: NovelSearchSession
    var body: some View {
        WithPerceptionTracking {
            if session.running || session.failed > 0 {
                HStack(spacing: 10) {
                    if session.running { ProgressView().controlSize(.small) }
                    Text(session.running ? L10n.text("Searched %lld of %lld sources", session.searched, session.total)
                         : L10n.text("%lld sources didn't answer", session.failed))
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                    if session.running {
                        Button(L10n.text("Stop")) { session.stop() }
                            .buttonStyle(.borderless).font(.footnote.weight(.semibold))
                            .accessibilityIdentifier("novel.search.stop")
                    }
                }
            }
        }
    }
}

private struct NovelSearchResults: View {
    let session: NovelSearchSession
    var body: some View {
        WithPerceptionTracking {
            LazyVGrid(columns: NovelLayout.columns, alignment: .leading, spacing: Layout.gridRowSpacing) {
                ForEach(session.hits) { hit in
                    NovelSearchResultCard(hit: hit).equatable()
                }
            }
            .padding(.horizontal, Layout.gutter)
            if session.hits.isEmpty, !session.running {
                EmptyResults(symbol: "books.vertical", title: L10n.text("No Results"),
                             message: L10n.text("No source found “%@”. Try a shorter title, or the author's name.", session.submitted))
            }
        }
    }
}

/// Adding an alternative to one title leaves all the other card subtrees alone.
private struct NovelSearchResultCard: View, Equatable {
    let hit: NovelSearchHit
    var body: some View {
        let count = hit.books.count
        let sources = count == 1 ? NovelStore.shared.name(of: hit.book.sourceKey) : L10n.text("%lld sources", count)
        let caption = hit.book.author.isEmpty ? sources : hit.book.author + " · " + sources
        NovelBookLink(book: hit.book, alternatives: hit.books, caption: caption)
    }
}

// MARK: - Shelf

struct NovelShelfView: View {
    @State private var store = NovelStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLocalPageActive) private var pageActive
    @State private var onScreen = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pendingRemoval: Set<String> = []
    var body: some View {
        WithPerceptionTracking {
        ScrollView {
            if store.refreshingShelf {
                ProgressView("正在检查最新章节…").font(.footnote).padding(.top, 12)
            }
            if let message = store.shelfRefreshMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, Layout.gutter)
            }
            if let error = store.removalError {
                Text("移除失败：\(error)").font(.footnote).foregroundStyle(.secondary)
            }
            if store.shelf.isEmpty {
                EmptyResults(symbol: "books.vertical", title: L10n.text("Bookshelf"), message: "还没有收藏的小说，前往发现或搜索添加。")
                    .padding(.top, 60)
            }
            if !store.shelf.isEmpty {
                HStack {
                    if selecting {
                        Button(selected.count == store.shelf.count ? "取消全选" : "全选") {
                            selected = selected.count == store.shelf.count ? [] : Set(store.shelf.map(\.id))
                        }
                        Spacer()
                        Button("移除（\(selected.count)）", role: .destructive) { pendingRemoval = selected }
                            .disabled(selected.isEmpty || !store.removing.isEmpty)
                    } else { Spacer() }
                    Button {
                        selecting.toggle()
                        selected = []
                    } label: {
                        Label(selecting ? "完成" : "选择", systemImage: selecting ? "checkmark.circle.fill" : "checklist")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, Layout.gutter)
            }
            LazyVGrid(columns: NovelLayout.columns, alignment: .leading, spacing: Layout.gridRowSpacing) {
                ForEach(store.shelf) { entry in WithPerceptionTracking {
                    if selecting {
                        Button {
                            if selected.contains(entry.id) { selected.remove(entry.id) } else { selected.insert(entry.id) }
                        } label: {
                            NovelCard(book: entry.book, caption: NovelProgressText.short(entry))
                                .overlay(alignment: .topTrailing) {
                                    Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(.white).padding(5).background(.black.opacity(0.6), in: Circle()).padding(4)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected : [])
                    } else {
                        NovelBookLink(book: entry.book, caption: NovelProgressText.short(entry))
                            .contextMenu {
                                Button(L10n.text("Remove from Bookshelf"), systemImage: "trash", role: .destructive) { pendingRemoval = [entry.id] }
                            }
                    }
                 } }
            }
            .padding(Layout.gutter)
            .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
        }
        .background { Backdrop() }
        .appOnChange(of: store.shelf.map(\.id)) { _, ids in
            selected.formIntersection(ids)
            if ids.isEmpty { selecting = false }
        }
        .confirmationDialog("从书架移除 \(pendingRemoval.count) 本书？",
                            isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { ids in
            Button(L10n.text("Remove from Bookshelf"), role: .destructive) { Task { await store.remove(ids) } }
        } message: { _ in Text("所选书籍的阅读记录、书签和已保存章节也会移除。") }
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .task(id: "\(onScreen)|\(pageActive)|\(scenePhase == .active)|\(store.migrationGeneration)") {
            guard onScreen, pageActive, scenePhase == .active else { return }
            await store.refreshShelf()
        }
        .refreshable { await store.refreshShelf(force: true) }
    
        }
    }
}

