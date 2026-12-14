import SwiftUI
import Perception
import TVCore

/// The Manga section's state: installed Venera sources, the shelf (favorites, reading history) and reader settings.
@MainActor @Perceptible final class MangaStore {
    static let shared = MangaStore()

    private(set) var sources: [MangaInstalledSource] = MangaSources.shared.installed
    /// Hidden sources remain installed with their profiles, library and reading history intact.
    private(set) var hiddenSourceKeys = Set<String>()
    var visibleSources: [MangaInstalledSource] { sources.filter { !hiddenSourceKeys.contains($0.key) } }
    private(set) var repositories: [URL] = MangaSources.shared.repositories
    private(set) var repositoryEntries: [String: [MangaRepositoryEntry]] = [:]
    private(set) var repositoryErrors: [String: [String: String]] = [:]
    private(set) var preparingRepositories: Set<String> = []
    private(set) var favorites: [MangaLibrary.Favorite] = MangaLibrary.load("favorites.json", as: [MangaLibrary.Favorite].self) ?? []
    private(set) var history: [MangaLibrary.Progress] = MangaLibrary.load("history.json", as: [MangaLibrary.Progress].self) ?? []
    private(set) var migrationGeneration = UUID()
    private(set) var migrating = false
    /// Shown on the page that started it: a message from a source (UI.showMessage).
    var notice: String?
    /// Until when a site makes requests wait (拷贝漫画's "too many requests").
    var throttledUntil: Date?
    /// The source the Browse page shows.
    var selectedSource: String? {
        didSet { UserDefaults.standard.set(selectedSource, forKey: "manga.source") }
    }
    var readerMode: MangaReaderMode {
        didSet { UserDefaults.standard.set(readerMode.rawValue, forKey: "manga.readerMode") }
    }
    /// Comics whose reading direction differs from the default, by comic.
    private var modes: [String: String] = UserDefaults.standard.dictionary(forKey: "manga.readerModes") as? [String: String] ?? [:]

    private init() {
        selectedSource = UserDefaults.standard.string(forKey: "manga.source")
        #if os(tvOS)
        readerMode = MangaReaderMode(rawValue: UserDefaults.standard.string(forKey: "manga.readerMode") ?? "") ?? .rightToLeft
        #else
        readerMode = MangaReaderMode(rawValue: UserDefaults.standard.string(forKey: "manga.readerMode") ?? "") ?? .vertical
        #endif
        NotificationCenter.default.addObserver(forName: MangaRuntime.throttleNotification, object: nil, queue: .main) { note in
            let seconds = note.userInfo?["seconds"] as? Double ?? 0
            MainActor.assumeIsolated { MangaStore.shared.throttledUntil = Date().addingTimeInterval(seconds) }
        }
        NotificationCenter.default.addObserver(forName: MangaRuntime.noticeNotification, object: nil, queue: .main) { note in
            let text = note.userInfo?["text"] as? String
            MainActor.assumeIsolated { MangaStore.shared.notice = text }
        }
        if selectedSource == nil || !sources.contains(where: { $0.key == selectedSource }) { selectedSource = sources.first?.key }
        reloadSources()
        Task { @MainActor in
            for repository in repositories {
                if repositoryEntries[repository.absoluteString]?.isEmpty != false { try? await refreshRepository(repository) }
                else { try? await prepareRepository(repository) }
            }
        }
    }

    var currentSource: MangaInstalledSource? { visibleSources.first { $0.key == selectedSource } ?? visibleSources.first }

    func applyHiddenSources(_ hidden: HiddenSources) {
        hiddenSourceKeys = Set(sources.filter { hidden.contains(LocalSearchManga.site($0), origin: LocalSearchManga.origin) }.map(\.key))
    }

    func reloadSources() {
        sources = MangaSources.shared.installed
        repositories = MangaSources.shared.repositories
        repositoryEntries = Dictionary(uniqueKeysWithValues: repositories.map { ($0.absoluteString, MangaSources.shared.cachedEntries(of: $0)) })
        repositoryErrors = Dictionary(uniqueKeysWithValues: repositories.map { ($0.absoluteString, MangaSources.shared.preparationErrors(of: $0)) })
        if selectedSource == nil || !sources.contains(where: { $0.key == selectedSource }) { selectedSource = sources.first?.key }
    }

    func prepareForBackupMigration() {
        migrating = true
        migrationGeneration = UUID()
    }
    func accepts(_ generation: UUID) -> Bool { !migrating && migrationGeneration == generation }

    /// Source indexes have already been reloaded. Restore the retained shelf
    /// and reader choices without refreshing repositories or executing scripts.
    func reloadAfterBackup() {
        favorites = MangaLibrary.load("favorites.json", as: [MangaLibrary.Favorite].self) ?? []
        history = MangaLibrary.load("history.json", as: [MangaLibrary.Progress].self) ?? []
        modes = UserDefaults.standard.dictionary(forKey: "manga.readerModes") as? [String: String] ?? [:]
        selectedSource = UserDefaults.standard.string(forKey: "manga.source")
        #if os(tvOS)
        readerMode = MangaReaderMode(rawValue: UserDefaults.standard.string(forKey: "manga.readerMode") ?? "") ?? .rightToLeft
        #else
        readerMode = MangaReaderMode(rawValue: UserDefaults.standard.string(forKey: "manga.readerMode") ?? "") ?? .vertical
        #endif
        preparingRepositories.removeAll(); notice = nil; throttledUntil = nil
        reloadSources()
        migrating = false
    }

    func name(of key: String) -> String { sources.first { $0.key == key }?.name ?? key }

    /// Preserve repository order and list each source once when lists overlap.
    var listedSources: [MangaRepositoryEntry] {
        var seen: Set<String> = []
        return repositories.flatMap { repositoryEntries[$0.absoluteString] ?? [] }.filter { seen.insert($0.id).inserted }
    }

    // MARK: Shelf

    func isFavorite(_ comic: MangaComic) -> Bool { favorites.contains { $0.id == comic.identity } }
    func toggleFavorite(_ comic: MangaComic) {
        if isFavorite(comic) { favorites.removeAll { $0.id == comic.identity } }
        else { favorites.insert(MangaLibrary.Favorite(comic: comic), at: 0) }
        MangaLibrary.save(favorites, as: "favorites.json")
    }

    func progress(_ comic: MangaComic) -> MangaLibrary.Progress? { history.first { $0.id == comic.identity } }
    func record(_ progress: MangaLibrary.Progress) {
        guard !migrating else { return }
        history.removeAll { $0.id == progress.id }
        history.insert(progress, at: 0)
        if history.count > 300 { history.removeLast(history.count - 300) }
        MangaLibrary.save(history, as: "history.json")
        // A favorite's cover and title follow what the source last showed.
        if let index = favorites.firstIndex(where: { $0.id == progress.id }) { favorites[index].comic = progress.comic; MangaLibrary.save(favorites, as: "favorites.json") }
    }
    func forget(_ progress: MangaLibrary.Progress) {
        forget(ids: [progress.id])
    }
    func forget(ids: Set<String>) {
        history.removeAll { ids.contains($0.id) }
        MangaLibrary.save(history, as: "history.json")
    }
    func clearHistory() { history = []; MangaLibrary.save(history, as: "history.json") }

    func mode(for comic: MangaComic) -> MangaReaderMode { modes[comic.identity].flatMap(MangaReaderMode.init(rawValue:)) ?? readerMode }
    func setMode(_ mode: MangaReaderMode, for comic: MangaComic) {
        modes[comic.identity] = mode == readerMode ? nil : mode.rawValue
        UserDefaults.standard.set(modes, forKey: "manga.readerModes")
    }

    // MARK: Sources

    func install(_ address: URL) async throws {
        try await MangaSources.shared.install(from: address)
        reloadSources()
    }
    @discardableResult
    func install(_ entry: MangaRepositoryEntry) async throws -> MangaInstalledSource {
        let source = try await MangaSources.shared.install(entry)
        reloadSources()
        return source
    }
    @discardableResult
    func importRepository(_ url: URL) async throws -> Int {
        preparingRepositories.insert(url.absoluteString)
        defer { preparingRepositories.remove(url.absoluteString); reloadSources() }
        let entries = try await MangaSources.shared.importRepository(url)
        return entries.count
    }
    func importRepositoryFile(_ data: Data, filename: String, origin: URL?) async throws -> URL {
        defer { reloadSources() }
        return try await MangaSources.shared.importRepositoryFile(data, filename: filename, origin: origin)
    }
    func refreshRepository(_ url: URL) async throws {
        preparingRepositories.insert(url.absoluteString)
        defer { preparingRepositories.remove(url.absoluteString); reloadSources() }
        _ = try await MangaSources.shared.refreshRepository(url)
    }
    func prepareRepository(_ url: URL) async throws {
        guard !preparingRepositories.contains(url.absoluteString) else { return }
        preparingRepositories.insert(url.absoluteString)
        defer { preparingRepositories.remove(url.absoluteString); reloadSources() }
        try await MangaSources.shared.prepareRepository(url)
    }
    func deleteRepository(_ url: URL) throws {
        try MangaSources.shared.deleteRepository(url)
        reloadSources()
    }
    func remove(_ key: String) async {
        await MangaSources.shared.remove(key)
        reloadSources()
    }
    func addRepository(_ url: URL) { MangaSources.shared.addRepository(url); reloadSources() }
    func removeRepository(_ url: URL) { MangaSources.shared.removeRepository(url); reloadSources() }
    func move(_ offsets: IndexSet, _ destination: Int) { MangaSources.shared.move(fromOffsets: offsets, toOffset: destination); reloadSources() }
}

extension MangaReaderMode {
    var title: String {
        switch self {
        case .vertical: L10n.text("Vertical Scroll")
        case .leftToRight: L10n.text("Left to Right")
        case .rightToLeft: L10n.text("Right to Left")
        }
    }
    var symbol: String {
        switch self {
        case .vertical: "arrow.down.to.line.compact"
        case .leftToRight: "arrow.right.to.line.compact"
        case .rightToLeft: "arrow.left.to.line.compact"
        }
    }
}

/// Covers from a source, requested as the source asks (MangaImages), decoded once and kept in memory.
@MainActor final class MangaCoverCache {
    static let shared = MangaCoverCache()
    private struct Entry { let image: CGImage; let cost: Int; var access: UInt64 }
    private var entries: [String: Entry] = [:]
    private var bytes = 0
    private var access: UInt64 = 0
    #if canImport(UIKit)
    private final class WarningObserver: @unchecked Sendable {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }
    private var memoryWarning: WarningObserver?
    init() {
        memoryWarning = WarningObserver(NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        })
    }
    #endif
    func image(_ key: String) -> CGImage? {
        guard var entry = entries[key] else { return nil }
        access &+= 1; entry.access = access; entries[key] = entry
        return entry.image
    }
    func store(_ image: CGImage, _ key: String) {
        remove(key)
        let cost = image.bytesPerRow * image.height + key.utf8.count
        guard cost <= 80 << 20 else { return }
        while entries.count >= 300 || bytes > (80 << 20) - cost {
            guard let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key else { break }
            remove(oldest)
        }
        access &+= 1; entries[key] = Entry(image: image, cost: cost, access: access); bytes += cost
    }
    func releaseSearchThumbnails() {
        for key in entries.keys.filter({ $0.hasSuffix("\nsearch-360") }) { remove(key) }
    }
    func removeAll() { entries = [:]; bytes = 0 }
    private func remove(_ key: String) { if let old = entries.removeValue(forKey: key) { bytes -= old.cost } }
}

struct MangaCover: View {
    @Environment(\.usesSearchPosterThumbnails) private var usesSearchPosterThumbnails
    #if os(iOS)
    @Environment(\.isLocalPageActive) private var localPageActive
    #endif
    let source: String
    let url: String
    @State private var image: CGImage?
    @State private var imageKey = ""
    @State private var failed = false
    @State private var mounted = false
    @State private var viewportVisible = false
    private var key: String { source + "\n" + url + (usesSearchPosterThumbnails ? "\nsearch-360" : "") }
    private var pageActive: Bool {
        #if os(iOS)
        localPageActive
        #else
        true
        #endif
    }
    private var loadActive: Bool { !usesSearchPosterThumbnails || (pageActive && mounted && viewportVisible) }
    private struct Request: Equatable { let key: String; let active: Bool }
    private var displayedImage: CGImage? {
        guard loadActive else { return nil }
        return imageKey == key ? image : MangaCoverCache.shared.image(key)
    }
    var body: some View {
        WithPerceptionTracking {
            #if os(tvOS)
            // One image cropped to the frame and never clipped, as PosterImage draws Watch Now's and Discover's covers: the
            // card button lifts the first image in its label and draws the glass rim around it. A clipped stack never grew.
            GeometryReader { proxy in
                WithPerceptionTracking {
                    Image(decorative: PosterImage.cover(displayedImage, proxy.size), scale: 1).resizable()
                        .overlay {
                            WithPerceptionTracking {
                                if displayedImage == nil { Image(systemName: failed ? "photo" : "book.closed").font(.title2).foregroundStyle(.white.opacity(0.5)) }
                            }
                        }
                        .preference(key: CardCoverHeightKey.self, value: proxy.size.height)
                }
            }
            .task(id: Request(key: key, active: loadActive)) { await load() }
            #else
            ZStack {
                Rectangle().fill(Color(white: 0.2))
                if let image = displayedImage {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: failed ? "photo" : "book.closed").font(.title2).foregroundStyle(.white.opacity(0.5))
                }
            }
            .clipped()
            .background {
                #if os(iOS)
                if usesSearchPosterThumbnails {
                    SearchPosterViewportObserver(enabled: pageActive && mounted) { visible in
                        if viewportVisible != visible { viewportVisible = visible }
                    }.allowsHitTesting(false)
                }
                #endif
            }
            .task(id: Request(key: key, active: loadActive)) { await load() }
            .onAppear { if usesSearchPosterThumbnails { mounted = true } }
            .onDisappear { if usesSearchPosterThumbnails { mounted = false; image = nil; imageKey = "" } }
            #endif
        }
    }

    private func load() async {
            guard loadActive else { image = nil; imageKey = ""; return }
            if let cached = MangaCoverCache.shared.image(key) { image = cached; imageKey = key; return }
            image = nil; imageKey = ""; failed = false
            guard !url.isEmpty else { failed = true; return }
            do {
                let data = try await MangaImages.shared.data(source: source, url: url, kind: .cover)
                try Task.checkCancellation()
                let thumbnail = usesSearchPosterThumbnails
                let decode = Task.detached(priority: .utility) {
                    guard !Task.isCancelled else { return nil as CGImage? }
                    return thumbnail ? MangaImages.coverBitmap(data, maxPixels: 360) : MangaImages.bitmap(data, width: 480)
                }
                let decoded = await withTaskCancellationHandler { await decode.value } onCancel: { decode.cancel() }
                guard !Task.isCancelled else { return }
                if let decoded { MangaCoverCache.shared.store(decoded, key); image = decoded; imageKey = key } else { failed = true }
            } catch { if !Task.isCancelled { failed = true } }
    }
}

/// A cover with its title under it, for grids and shelves.
private struct MangaLandscapePostersKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var mangaLandscapePosters: Bool {
        get { self[MangaLandscapePostersKey.self] }
        set { self[MangaLandscapePostersKey.self] = newValue }
    }
}

struct MangaCard: View {
    @Environment(\.mangaLandscapePosters) private var landscapePosters
    let comic: MangaComic
    var caption: String? = nil
    var showsSource = false
    var body: some View {
        WithPerceptionTracking {
            #if os(tvOS)
            // Watch Now's and Discover's card (WatchNowTVCover): a 2:3 cover the focus lift grows, and one line of title and
            // one of detail under it that move down with it.
            let detail = caption ?? (showsSource ? MangaStore.shared.name(of: comic.sourceKey) : comic.subtitle)
            VStack(spacing: 5) {
                Color.clear.aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay { WithPerceptionTracking { MangaCover(source: comic.sourceKey, url: comic.cover) } }
                VStack(spacing: 0) {
                    Text(comic.title).font(.system(size: 26))
                    Text(detail.isEmpty ? " " : detail).font(.system(size: 22, weight: .medium)).foregroundStyle(.white.opacity(0.5))
                }
                .lineLimit(1).cardCaption()
            }
            .accessibilityElement(children: .combine)
            #else
            VStack(alignment: .leading, spacing: 8) {
                Color.clear.aspectRatio(landscapePosters ? 16.0 / 9.0 : 3.0 / 4.0, contentMode: .fit)
                    .overlay { WithPerceptionTracking { MangaCover(source: comic.sourceKey, url: comic.cover) } }
                    .posterClip(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(comic.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        .lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                    let detail = caption ?? (showsSource ? MangaStore.shared.name(of: comic.sourceKey) : comic.subtitle)
                    Text(detail.isEmpty ? " " : detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .cardCaption()
            }
            .accessibilityElement(children: .combine)
            #endif
        }
    }
}

/// Opens a comic's page.
struct MangaComicLink: View {
    let comic: MangaComic
    var caption: String? = nil
    var showsSource = false
    var body: some View {
        WithPerceptionTracking {
            RouteLink { WithPerceptionTracking { MangaDetailView(comic: comic) } } label: { WithPerceptionTracking { MangaCard(comic: comic, caption: caption, showsSource: showsSource) } }
                .cardButton()
        }
    }
}

enum MangaLayout {
    #if os(tvOS)
    static let cardWidth: CGFloat = 220
    static let columns = [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 40, alignment: .top)]
    #elseif os(macOS)
    static let cardWidth: CGFloat = 150
    static let columns = [GridItem(.adaptive(minimum: 140, maximum: 180), spacing: 18, alignment: .top)]
    #else
    static let cardWidth: CGFloat = 112
    static let columns = [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 12, alignment: .top)]
    #endif
}

/// A titled row of covers that scrolls sideways. On iPhone and the Mac its heading is Watch Now's: the whole line opens
/// the full list (`route`), with a chevron; on Apple TV a See All button does.
struct MangaShelfRow: View {
    @Environment(\.mangaLandscapePosters) private var landscapePosters
    let title: String
    let comics: [MangaComic]
    var captions: [String: String] = [:]
    var showsSource = false
    var route: Route? = nil
    @Environment(\.openRoute) private var openRoute

    #if os(tvOS)
    private let gutter = Layout.gutter
    #else
    private let gutter = DiscoverLayout.gutter
    #endif

    var body: some View {
        WithPerceptionTracking {
            #if os(tvOS)
            // Watch Now's rail: its heading, covers that lift, and See All waiting at the start of the row.
            WatchNowTVRail(title: title, seeAll: route.map { WatchNowTVSeeAll(height: WatchNowTVCover.height, route: $0) }, gutter: gutter) {
                WithPerceptionTracking {
                    ForEach(comics) { comic in
                        WithPerceptionTracking {
                            MangaComicLink(comic: comic, caption: captions[comic.identity], showsSource: showsSource)
                                .frame(width: MangaLayout.cardWidth)
                        }
                    }
                }
            }
            #else
            VStack(alignment: .leading, spacing: 0) {
                WatchNowPhoneHeading(title: title, route: route)
                row
            }
            #endif
        }
    }

    private var row: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            WithPerceptionTracking {
                LazyHStack(alignment: .top, spacing: Layout.cardSpacing) {
                    WithPerceptionTracking {
                        ForEach(comics) { comic in
                            WithPerceptionTracking {
                                MangaComicLink(comic: comic, caption: captions[comic.identity], showsSource: showsSource)
                                    .frame(width: landscapePosters ? max(180, MangaLayout.cardWidth) : MangaLayout.cardWidth)
                            }
                        }
                    }
                }
                .padding(.horizontal, gutter)
                #if os(tvOS)
                .padding(.vertical, 24)
                #endif
            }
        }
        .appScrollClipDisabled()
    }
}

/// A shelf that leads nowhere else: its comics as a grid.
struct MangaShelfPage: View {
    let title: String
    let comics: [MangaComic]
    var body: some View {
        WithPerceptionTracking {
            ScrollView {
                WithPerceptionTracking {
                    LazyVGrid(columns: MangaLayout.columns, alignment: .leading, spacing: Layout.gridRowSpacing) {
                        WithPerceptionTracking {
                            ForEach(comics) { perceptionArgument0 in WithPerceptionTracking { MangaComicLink(comic: perceptionArgument0) } }
                        }
                    }
                    .padding(Layout.gutter)
                    .frame(maxWidth: Layout.maxWidth).frame(maxWidth: .infinity)
                }
            }
            .background { WithPerceptionTracking { Backdrop() } }
            .screenTitle(title)
        }
    }
}

/// An endless grid of comics: a search, a category, a ranking or an explore list, a page at a time.
struct MangaComicGrid: View {
    @Environment(\.mangaLandscapePosters) private var landscapePosters
    let load: (MangaCursor?) async throws -> MangaPage
    var id: String
    @State private var comics: [MangaComic] = []
    @State private var next: MangaCursor?
    @State private var finished = false
    @State private var loading = false
    @State private var failure: String?
    @State private var requestID = UUID()

    var body: some View {
        WithPerceptionTracking {
            VStack(spacing: 0) {
                LazyVGrid(columns: landscapePosters ? [GridItem(.adaptive(minimum: 156, maximum: 240), spacing: 12, alignment: .top)] : MangaLayout.columns,
                          alignment: .leading, spacing: Layout.gridRowSpacing) {
                    WithPerceptionTracking {
                        ForEach(comics) { comic in
                            WithPerceptionTracking {
                                MangaComicLink(comic: comic)
                                    .onAppear { if comic.id == comics.last?.id { Task { await more() } } }
                            }
                        }
                    }
                }
                .padding(.horizontal, Layout.gutter)
                if comics.isEmpty, loading, failure == nil { ProgressView().padding(.top, 60) }
                footer
            }
            .task(id: id) { await reset() }
        }
    }

    @ViewBuilder private var footer: some View {
        if let failure {
            EmptyResults(symbol: "exclamationmark.triangle", title: comics.isEmpty ? L10n.text("Unable to Load") : L10n.text("Unable to Load More"),
                         message: failure, action: L10n.text("Try Again")) { Task { await more() } }
        } else if comics.isEmpty, finished {
            EmptyResults(symbol: "books.vertical", title: L10n.text("No Comics"))
        } else if loading, !comics.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(24)
        } else if !finished, !comics.isEmpty {
            // Apple TV has no scrolling past the end to trigger the next page: a button does it.
            Button(L10n.text("Load More")) { Task { await more() } }.controlButton().frame(maxWidth: .infinity).padding(24)
        }
    }

    private func reset() async {
        guard !Task.isCancelled else { return }
        requestID = UUID()
        comics = []; next = nil; finished = false; failure = nil; loading = false
        await more()
    }

    private func more() async {
        guard !Task.isCancelled, !loading, !finished else { return }
        let request = requestID, selection = id
        loading = true; failure = nil
        defer { if requestID == request, id == selection { loading = false } }
        do {
            let page = try await load(comics.isEmpty ? nil : next)
            guard !Task.isCancelled, requestID == request, id == selection else { return }
            let known = Set(comics.map(\.id))
            let fresh = page.comics.filter { !known.contains($0.id) }
            if let first = fresh.first { await MangaImages.shared.prepareCovers(source: first.sourceKey, urls: fresh.map(\.cover)) }
            guard !Task.isCancelled, requestID == request, id == selection else { return }
            comics += fresh
            next = page.next
            finished = page.next == nil || fresh.isEmpty
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, requestID == request, id == selection { failure = error.mangaMessage }
        }
    }
}

/// A source's message, shown briefly at the bottom of the page.
struct MangaNoticeBanner: ViewModifier {
    @State private var store = MangaStore.shared
    #if os(iOS)
    @Environment(\.localDockInset) private var localDockInset
    #endif
    func body(content: Content) -> some View {
        WithPerceptionTracking {
            content.overlay(alignment: .bottom) {
                WithPerceptionTracking {
                    if let notice = store.notice {
                        Text(notice).font(.callout).multilineTextAlignment(.center).lineLimit(4)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .glassSurface(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .padding(24)
                            #if os(iOS)
                            .padding(.bottom, localDockInset)
                            #endif
                            .allowsHitTesting(false)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .task(id: notice) {
                                try? await Task.sleep(for: .seconds(4))
                                withAnimation { store.notice = nil }
                            }
                    }
                }
            }
            .animation(.appSmooth, value: store.notice)
        }
    }
}

extension View {
    /// A capsule button for tags and quick links: the glass chip on Apple TV, a glass capsule elsewhere.
    @ViewBuilder func mangaPill() -> some View {
        #if os(tvOS)
        glassPill()
        #else
        buttonStyle(MangaPillStyle())
        #endif
    }
}

#if !os(tvOS)
/// A Liquid Glass capsule, as Watch Now's source and filter chips.
private struct MangaPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        WithPerceptionTracking {
            configuration.label
                .font(.subheadline).lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12).frame(minHeight: 32)
                .glassOrFill(.regular.interactive(), Color.primary.opacity(0.07), in: Capsule())
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.6 : 1)
        }
    }
}
#endif

extension Error {
    /// What a comic source's failure tells the reader: the site's "too many requests" answer (拷贝漫画's 210) in words.
    var mangaMessage: String {
        if let problem = self as? MangaSiteProblem { return problem.message }
        let text = localizedDescription
        if text.contains("status code: 210") || text.contains("Status Code 210") { return L10n.text("The site is limiting requests right now. Wait a minute, then try again.") }
        let lower = text.lowercased()
        if lower.contains("not logged in") || lower.contains("login required") || lower.contains("please login") || lower.contains("please log in")
            || ["未登录", "请登录", "未登入", "請登入", "需要登录"].contains(where: text.contains) {
            return L10n.text("This source needs you to sign in. Sign in under Settings › Comic Sources.") + "\n" + L10n.text("The source said: %@", text)
        }
        return text
    }
}

/// While a site makes requests wait (拷贝漫画's 210), how long is left, under a page's spinner.
struct MangaWaitNote: View {
    @State private var store = MangaStore.shared
    var body: some View {
        WithPerceptionTracking {
            if let until = store.throttledUntil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    WithPerceptionTracking {
                        let left = Int(until.timeIntervalSince(context.date).rounded(.up))
                        if left > 0 {
                            Text(L10n.text("The site asked to slow down. Continuing in %d s…", left))
                                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).monospacedDigit()
                        }
                    }
                }
            }
        }
    }
}

extension MangaSiteProblem {
    /// What happened, in words, then what the source itself said.
    var message: String {
        let reason: String = switch kind {
        case .regionBlocked: L10n.text("%@ blocks visitors from your region (HTTP %lld). The app can't get around this; try another source.", host, status)
        case .browserCheck: L10n.text("%@ asks for a browser check (HTTP %lld) that the app can't pass. Pick another domain in this source's settings, or try another source.", host, status)
        case .rateLimited: L10n.text("%@ is limiting requests right now (HTTP %lld). Wait a minute, then try again.", host, status)
        case .signInNeeded: L10n.text("%@ needs you to sign in (HTTP %lld). Sign in under Settings › Comic Sources.", host, status)
        case .notFound: L10n.text("%@ couldn't find this page (HTTP %lld). The source may be out of date; check for an update in Settings › Comic Sources.", host, status)
        case .serverError: L10n.text("%@ is having problems (HTTP %lld). Try again later.", host, status)
        case .refused: L10n.text("%@ refused the request (HTTP %lld).", host, status)
        case .unreachable: L10n.text("Couldn't reach %@. The site may be down or blocked on your network.", host)
        }
        return detail.isEmpty ? reason : reason + "\n" + L10n.text("The source said: %@", detail)
    }
}
