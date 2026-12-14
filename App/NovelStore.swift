import SwiftUI
import Perception
import TVCore

/// The Novels section's state: subscribed Legado book source lists, the bookshelf and the reader's settings.
@MainActor @Perceptible final class NovelStore {
    static let shared = NovelStore()

    private(set) var lists: [NovelSourceList] = NovelSources.shared.lists
    /// Lists a page of lists offered, to add one by one in Book Sources.
    private(set) var offers: [NovelSourceOffer] = NovelSources.shared.offers
    private(set) var sources: [NovelSource] = NovelSources.shared.all
    private(set) var enabledKeys: Set<String> = Set(NovelSources.shared.enabled.map(\.key))
    private(set) var shelf: [NovelLibrary.ShelfBook] = NovelLibrary.load("shelf.json", as: [NovelLibrary.ShelfBook].self) ?? []
    private(set) var exploreSelections = UserDefaults.standard.dictionary(forKey: "novel.exploreSelections") as? [String: String] ?? [:]
    func selectExplore(_ id: String, source: String) {
        guard !migrating else { return }
        exploreSelections[source] = id
        persist(exploreSelections, forKey: "novel.exploreSelections")
    }
    private(set) var searchHistory = UserDefaults.standard.stringArray(forKey: "novel.searchHistory") ?? []
    private(set) var migrationGeneration = UUID()
    private(set) var migrating = false
    private(set) var refreshingShelf = false
    private(set) var shelfRefreshMessage: String?
    private(set) var removalError: String?
    private(set) var removing: Set<String> = []
    @PerceptionIgnored private var downloads: [String: NovelOfflineDownload] = [:]
    @PerceptionIgnored private var shelfChecks: [String: Date] = [:]
    @PerceptionIgnored private var shelfRefreshID = UUID()
    @PerceptionIgnored private var shelfRefreshWaiters: [CheckedContinuation<Void, Never>] = []
    @PerceptionIgnored private var searches: [WeakSearch] = []
    @PerceptionIgnored private var sourceSnapshotRevision: UInt64?
    @PerceptionIgnored private var sourceGroupNames: [String: (revision: String, groups: [String])] = [:]
    private final class WeakSearch {
        weak var value: NovelSearchSession?
        init(_ value: NovelSearchSession) { self.value = value }
    }

    func makeSearchSession() -> NovelSearchSession {
        let session = NovelSearchSession()
        searches.removeAll { $0.value == nil }
        searches.append(WeakSearch(session))
        return session
    }

    func rememberSearch(_ keyword: String) {
        guard !migrating else { return }
        searchHistory.removeAll { $0 == keyword }
        searchHistory.insert(keyword, at: 0)
        searchHistory = Array(searchHistory.prefix(20))
        persist(searchHistory, forKey: "novel.searchHistory")
    }

    func clearSearchHistory() {
        guard !migrating else { return }
        searchHistory = []
        UserDefaults.standard.removeObject(forKey: "novel.searchHistory")
    }

    func prepareForBackupMigration() {
        migrating = true
        for download in downloads.values { download.reset() }
        removing.removeAll()
        migrationGeneration = UUID()
        shelfRefreshID = UUID(); refreshingShelf = false; shelfChecks = [:]; shelfRefreshMessage = nil
        releaseShelfRefreshWaiters()
        for search in searches { search.value?.reset() }
        searches.removeAll { $0.value == nil }
        backgroundRequest = UUID()
        backgroundImage = nil; backgroundLoaded = false
    }

    func accepts(_ generation: UUID) -> Bool { !migrating && migrationGeneration == generation }

    /// Notifications and surviving view bindings must not overwrite restored defaults before adoption.
    private func persist(_ value: Any?, forKey key: String) {
        guard !migrating else { return }
        UserDefaults.standard.set(value, forKey: key)
    }
    /// The group search is limited to (nil: every source that is on). Big lists hold thousands of sources.
    var searchGroup: String? {
        didSet { persist(searchGroup, forKey: "novel.searchGroup"); recomputeScope() }
    }
    /// The source whose explore page the section shows.
    var exploreSource: String? {
        didSet { persist(exploreSource, forKey: "novel.exploreSource"); recomputeExplore() }
    }

    // Reader settings.
    var fontSize: Double { didSet { persist(fontSize, forKey: "novel.fontSize") } }
    /// Line pitch as a multiple of the font size.
    var lineHeight: Double { didSet { persist(lineHeight, forKey: "novel.lineHeight") } }
    /// Space at the sides of the page, in points.
    var margin: Double { didSet { persist(margin, forKey: "novel.margin") } }
    var font: NovelFontChoice { didSet { persist(font.rawValue, forKey: "novel.font") } }
    var theme: NovelTheme { didSet { persist(theme.rawValue, forKey: "novel.theme") } }
    var appearance: NovelAppearance { didSet { persist(appearance.rawValue, forKey: "novel.appearance") } }
    var pageTurn: NovelPageTurn { didSet { persist(pageTurn.rawValue, forKey: "novel.pageTurn") } }
    /// Space after each paragraph as a multiple of the font size (#1430).
    var paragraphSpacing: Double { didSet { persist(paragraphSpacing, forKey: "novel.paragraphSpacing") } }
    /// Space above and below the text, in points, on top of the bands for the title and the page count (#1430).
    var verticalMargin: Double { didSet { persist(verticalMargin, forKey: "novel.verticalMargin") } }
    /// iPhone and iPad: pages turn with a curl as in Books (仿真翻页, #1437/#1452) instead of sliding.
    var curl: Bool { didSet { persist(curl, forKey: "novel.curl") } }
    /// The script chapters are shown in (#1007).
    var script: NovelScript { didSet { persist(script.rawValue, forKey: "novel.script") } }
    /// How strongly the background picture shows through the page colour (#1265).
    var backgroundOpacity: Double { didSet { persist(backgroundOpacity, forKey: "novel.backgroundOpacity") } }
    /// The picture behind the page, decoded off the main thread when the reader first opens; nil when none is set.
    private(set) var backgroundImage: CGImage?
    @PerceptionIgnored private var backgroundLoaded = false
    @PerceptionIgnored private var backgroundRequest = UUID()

    static let lineHeightRange: ClosedRange<Double> = 1.3...2.4
    static let paragraphSpacingRange: ClosedRange<Double> = 0...1.6
    static let backgroundOpacityRange: ClosedRange<Double> = 0.1...1
    #if os(tvOS)
    static let fontRange: ClosedRange<Double> = 26...56
    private static let defaultFont = 36.0
    static let marginRange: ClosedRange<Double> = 60...260
    private static let defaultMargin = 140.0
    static let verticalMarginRange: ClosedRange<Double> = 0...200
    #elseif os(macOS)
    static let fontRange: ClosedRange<Double> = 13...36
    private static let defaultFont = 19.0
    static let marginRange: ClosedRange<Double> = 24...140
    private static let defaultMargin = 64.0
    static let verticalMarginRange: ClosedRange<Double> = 0...160
    #else
    static let fontRange: ClosedRange<Double> = 13...34
    private static let defaultFont = 19.0
    static let marginRange: ClosedRange<Double> = 10...56
    private static let defaultMargin = 26.0
    static let verticalMarginRange: ClosedRange<Double> = 0...80
    #endif

    /// Reads the saved background picture once, off the main thread.
    func loadBackground() async {
        guard !backgroundLoaded, !migrating, !Task.isCancelled else { return }
        let request = UUID()
        backgroundRequest = request
        backgroundLoaded = true
        let generation = migrationGeneration
        let image = await Task.detached(priority: .userInitiated) { NovelBackgroundImage.load() }.value
        guard accepts(generation), backgroundRequest == request else { return }
        guard !Task.isCancelled else { backgroundLoaded = false; return }
        backgroundImage = image
    }

    /// Keeps a downscaled copy of a picked picture and shows it; false when the data isn't an image.
    func setBackground(_ data: Data) async -> Bool {
        guard !migrating, !Task.isCancelled else { return false }
        let request = UUID()
        backgroundRequest = request
        let generation = migrationGeneration
        let work = Task.detached(priority: .userInitiated) { () -> (Data, CGImage)? in
            guard !Task.isCancelled, let jpeg = NovelBackgroundImage.prepare(data), !Task.isCancelled,
                  let image = NovelBackgroundImage.decode(jpeg), !Task.isCancelled else { return nil }
            return (jpeg, image)
        }
        let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, accepts(generation), backgroundRequest == request, let (jpeg, image) = prepared,
              (try? NovelBackgroundImage.save(jpeg)) != nil else { return false }
        backgroundLoaded = true
        backgroundImage = image
        return true
    }

    func removeBackground() {
        guard !migrating else { return }
        backgroundRequest = UUID()
        NovelBackgroundImage.remove()
        backgroundLoaded = true
        backgroundImage = nil
    }

    private init() {
        let defaults = UserDefaults.standard
        exploreSource = defaults.string(forKey: "novel.exploreSource")
        searchGroup = defaults.string(forKey: "novel.searchGroup")
        let size = defaults.double(forKey: "novel.fontSize")
        fontSize = Self.fontRange.contains(size) ? size : Self.defaultFont
        let height = defaults.double(forKey: "novel.lineHeight")
        lineHeight = Self.lineHeightRange.contains(height) ? height : 1.75
        let margin = defaults.double(forKey: "novel.margin")
        self.margin = Self.marginRange.contains(margin) ? margin : Self.defaultMargin
        font = NovelFontChoice(rawValue: defaults.string(forKey: "novel.font") ?? "") ?? .songti
        theme = NovelTheme(rawValue: defaults.string(forKey: "novel.theme") ?? "") ?? .sepia
        appearance = NovelAppearance(rawValue: defaults.string(forKey: "novel.appearance") ?? "") ?? .automatic
        pageTurn = NovelPageTurn(rawValue: defaults.string(forKey: "novel.pageTurn") ?? "") ?? .pages
        let paragraph = defaults.object(forKey: "novel.paragraphSpacing") as? Double ?? NovelTypeStyle.standardParagraphSpacing
        paragraphSpacing = Self.paragraphSpacingRange.contains(paragraph) ? paragraph : NovelTypeStyle.standardParagraphSpacing
        verticalMargin = min(Self.verticalMarginRange.upperBound, max(0, defaults.double(forKey: "novel.verticalMargin")))
        curl = defaults.bool(forKey: "novel.curl")
        script = NovelScript(rawValue: defaults.string(forKey: "novel.script") ?? "") ?? .original
        let opacity = defaults.object(forKey: "novel.backgroundOpacity") as? Double ?? 0.35
        backgroundOpacity = Self.backgroundOpacityRange.contains(opacity) ? opacity : 0.35
        recompute()
        NotificationCenter.default.addObserver(forName: NovelSources.changedNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NovelStore.shared.reloadSources() }
        }
    }

    /// The archive has replaced the on-disk data and UserDefaults. Call after the core sources reload.
    func reloadAfterBackupMigration() {
        migrating = true
        let defaults = UserDefaults.standard
        exploreSource = defaults.string(forKey: "novel.exploreSource")
        searchGroup = defaults.string(forKey: "novel.searchGroup")
        let size = defaults.double(forKey: "novel.fontSize")
        fontSize = Self.fontRange.contains(size) ? size : Self.defaultFont
        let height = defaults.double(forKey: "novel.lineHeight")
        lineHeight = Self.lineHeightRange.contains(height) ? height : 1.75
        let margin = defaults.double(forKey: "novel.margin")
        self.margin = Self.marginRange.contains(margin) ? margin : Self.defaultMargin
        font = NovelFontChoice(rawValue: defaults.string(forKey: "novel.font") ?? "") ?? .songti
        theme = NovelTheme(rawValue: defaults.string(forKey: "novel.theme") ?? "") ?? .sepia
        appearance = NovelAppearance(rawValue: defaults.string(forKey: "novel.appearance") ?? "") ?? .automatic
        pageTurn = NovelPageTurn(rawValue: defaults.string(forKey: "novel.pageTurn") ?? "") ?? .pages
        let paragraph = defaults.object(forKey: "novel.paragraphSpacing") as? Double ?? NovelTypeStyle.standardParagraphSpacing
        paragraphSpacing = Self.paragraphSpacingRange.contains(paragraph) ? paragraph : NovelTypeStyle.standardParagraphSpacing
        verticalMargin = min(Self.verticalMarginRange.upperBound, max(0, defaults.double(forKey: "novel.verticalMargin")))
        curl = defaults.bool(forKey: "novel.curl")
        script = NovelScript(rawValue: defaults.string(forKey: "novel.script") ?? "") ?? .original
        let opacity = defaults.object(forKey: "novel.backgroundOpacity") as? Double ?? 0.35
        backgroundOpacity = Self.backgroundOpacityRange.contains(opacity) ? opacity : 0.35
        searchHistory = defaults.stringArray(forKey: "novel.searchHistory") ?? []
        exploreSelections = defaults.dictionary(forKey: "novel.exploreSelections") as? [String: String] ?? [:]
        shelf = NovelLibrary.load("shelf.json", as: [NovelLibrary.ShelfBook].self) ?? []
        backgroundRequest = UUID()
        backgroundImage = nil; backgroundLoaded = false
        // Adopt restored settings first, then validate them against the restored source snapshot.
        reloadSourceSnapshot()
        migrating = false
        persist(exploreSource, forKey: "novel.exploreSource")
        persist(searchGroup, forKey: "novel.searchGroup")
    }

    func reloadSources() {
        guard !migrating else { return }
        reloadSourceSnapshot()
    }

    private func reloadSourceSnapshot() {
        let snapshot = NovelSources.shared.snapshot()
        guard sourceSnapshotRevision != snapshot.revision else { return }
        sourceSnapshotRevision = snapshot.revision
        lists = snapshot.lists
        offers = snapshot.offers
        sources = snapshot.sources
        enabledKeys = snapshot.enabledKeys
        let keys = Set(sources.map(\.key))
        sourceGroupNames = sourceGroupNames.filter { keys.contains($0.key) }
        recompute()
        if let key = exploreSource, !explorable.contains(where: { $0.key == key }) { exploreSource = nil }
        if let group = searchGroup, !searchGroups.contains(where: { $0.name == group }) { searchGroup = nil }
    }

    /// Lists hold thousands of sources, and views read these while scrolling, so they are worked out once per change
    /// instead of on every read.
    private func recompute() {
        enabledSources = sources.filter { enabledKeys.contains($0.key) }
        searchable = enabledSources.filter(\.searchable)
        explorable = enabledSources.filter(\.explorable)
        var counts: [String: Int] = [:]
        for source in searchable { for group in groups(for: source) { counts[group, default: 0] += 1 } }
        searchGroups = counts.map { (name: $0.key, count: $0.value) }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        names = Dictionary(sources.map { ($0.key, $0.name) }, uniquingKeysWith: { first, _ in first })
        recomputeScope()
        recomputeExplore()
    }
    private func recomputeScope() {
        searchScope = searchGroup.map { group in searchable.filter { groups(for: $0).contains(group) } } ?? searchable
    }
    private func groups(for source: NovelSource) -> [String] {
        if let cached = sourceGroupNames[source.key], cached.revision == source.revision { return cached.groups }
        let groups = source.groups
        sourceGroupNames[source.key] = (source.revision, groups)
        return groups
    }
    private func recomputeExplore() {
        currentExplore = explorable.first { $0.key == exploreSource } ?? explorable.first
    }

    private(set) var enabledSources: [NovelSource] = []
    private(set) var searchable: [NovelSource] = []
    private(set) var explorable: [NovelSource] = []
    /// The sources a search asks: the switched-on ones, in the chosen group.
    private(set) var searchScope: [NovelSource] = []
    /// The groups of the searchable sources, biggest first.
    private(set) var searchGroups: [(name: String, count: Int)] = []
    private(set) var currentExplore: NovelSource?
    @PerceptionIgnored private var names: [String: String] = [:]
    func name(of key: String) -> String { names[key] ?? URL(string: key)?.host() ?? key }

    // MARK: Lists and sources

    func addList(_ url: URL, data: Data, name: String? = nil) throws {
        try NovelSources.shared.add(url, data: data, name: name)
        reloadSources()
    }
    func removeList(_ url: URL) { NovelSources.shared.remove(url); reloadSources() }
    /// A list's name in rows and titles: the viewer's own (#1099), else what its address gives.
    func title(of url: URL) -> String { lists.first { $0.address == url }.map(NovelSources.title(of:)) ?? NovelSources.title(of: url) }
    func renameList(_ url: URL, to name: String) {
        NovelSources.shared.rename(url, to: name)
        lists = NovelSources.shared.lists
    }
    func offer(_ offers: [NovelSourceOffer]) { NovelSources.shared.offer(offers); reloadSources() }
    /// Downloads an offered list and adds it.
    func add(_ offer: NovelSourceOffer) async throws {
        // The page's label for it, unless it only repeats the address's.
        try await NovelSources.shared.refresh(offer.address, name: offer.name == NovelSources.title(of: offer.address) ? nil : offer.name, addingNew: true)
        reloadSources()
    }
    /// Downloads every list again; one that fails keeps its last copy.
    func refreshLists() async {
        for list in lists { _ = try? await NovelSources.shared.refresh(list.address) }
        reloadSources()
    }
    func refresh(_ url: URL) async throws {
        try await NovelSources.shared.refresh(url)
        reloadSources()
    }
    func setEnabled(_ enabled: Bool, _ keys: [String]) {
        guard !migrating else { return }
        NovelSources.shared.setEnabled(enabled, for: keys)
        reloadSources()
    }

    // MARK: Shelf

    func shelfBook(_ book: NovelBook) -> NovelLibrary.ShelfBook? {
        shelf.first { $0.book.id == book.id } ?? shelf.first { $0.id == book.match }
    }
    func isOnShelf(_ book: NovelBook) -> Bool { shelfBook(book) != nil }
    func download(for book: NovelBook) -> NovelOfflineDownload {
        if let download = downloads[book.id] { return download }
        let download = NovelOfflineDownload()
        downloads[book.id] = download
        return download
    }

    func saveOffline(_ book: NovelBook, chapters: [NovelChapter], indices: [Int]) {
        guard !migrating, !removing.contains(book.match), !book.isAudio, !indices.isEmpty else { return }
        if let index = shelf.firstIndex(where: { $0.book.id == book.id }) {
            guard !removing.contains(shelf[index].id) else { return }
            if shelf[index].offlineSourceIDs.insert(book.id).inserted { saveShelf() }
        } else if isOnShelf(book) {
            return
        } else {
            var entry = NovelLibrary.ShelfBook(book: book, chapterCount: chapters.count)
            entry.offlineSourceIDs = [book.id]
            shelf.insert(entry, at: 0)
            saveShelf()
        }
        download(for: book).start(book, chapters: chapters, indices: indices)
    }

    func toggleShelf(_ book: NovelBook) {
        guard !migrating, !removing.contains(book.match) else { return }
        if let entry = shelfBook(book) { Task { await remove([entry.id]) }; return }
        shelf.insert(NovelLibrary.ShelfBook(book: book), at: 0)
        shelfChecks[book.id] = nil
        saveShelf()
    }
    func remove(_ ids: Set<String>) async {
        guard !migrating else { return }
        let generation = migrationGeneration
        let entries = shelf.filter { ids.contains($0.id) && !removing.contains($0.id) }
        removing.formUnion(entries.map(\.id))
        removalError = nil
        for entry in entries {
            guard accepts(generation) else { return }
            for id in entry.offlineSourceIDs.union([entry.book.id]) { downloads[id]?.reset() }
            do {
                try await NovelBooks.shared.clear(entry.book, including: entry.offlineSourceIDs)
                guard accepts(generation) else { return }
                shelf.removeAll { $0.book.id == entry.book.id }
                shelfChecks[entry.book.id] = nil
                saveShelf()
            } catch {
                guard accepts(generation) else { return }
                removalError = error.localizedDescription
            }
            removing.remove(entry.id)
        }
    }

    /// Where reading stopped. Reading a book puts it on the shelf, most recent first.
    func record(_ book: NovelBook, chapter: NovelChapter, count: Int, position: Double, seconds: Double? = nil, volumeIndices: [Int]? = nil) {
        guard !migrating else { return }
        var entry = shelfBook(book) ?? NovelLibrary.ShelfBook(book: book)
        // A reader opened before an update still owns its older directory snapshot.
        let hasNewerDirectory = entry.book.id == book.id && entry.chapterCount > count
        if !hasNewerDirectory { entry.book = book }
        entry.chapterIndex = chapter.index; entry.chapterTitle = chapter.title
        entry.lastChapterID = chapter.offlineID
        entry.chapterCount = hasNewerDirectory ? entry.chapterCount : count
        if !hasNewerDirectory, let volumeIndices { entry.volumeIndices = volumeIndices }
        entry.position = min(1, max(0, position)); entry.seconds = seconds; entry.updated = Date()
        shelf.removeAll { $0.id == entry.id || $0.book.id == book.id }
        shelf.insert(entry, at: 0)
        saveShelf()
    }

    /// Reads the shelf's book from another source from now on, keeping the place and the bookmarks by chapter title.
    func switchSource(of old: NovelBook, to book: NovelBook, chapters: [NovelChapter]) {
        guard !migrating else { return }
        if NovelLibrary.switchSource(&shelf, from: old, to: book, chapters: chapters) { saveShelf() }
    }

    func adoptShelfUpdate(from old: NovelBook, book: NovelBook, chapters: [NovelChapter], generation: UUID) {
        guard accepts(generation), !Task.isCancelled else { return }
        if NovelLibrary.refreshShelf(&shelf, from: old, to: book, chapters: chapters) {
            shelfChecks[book.id] = Date()
            saveShelf()
        }
    }

    /// Checks only while the shelf is visible; cancellation follows the page and app lifecycle.
    func refreshShelf(force: Bool = false) async {
        while refreshingShelf {
            guard !migrating, !Task.isCancelled else { return }
            await withCheckedContinuation { shelfRefreshWaiters.append($0) }
        }
        guard !migrating, !Task.isCancelled else { return }
        let generation = migrationGeneration, request = UUID()
        shelfRefreshID = request; refreshingShelf = true; shelfRefreshMessage = nil
        defer {
            if shelfRefreshID == request { refreshingShelf = false; releaseShelfRefreshWaiters() }
        }
        let now = Date()
        let books = shelf.map(\.book).filter { force || now.timeIntervalSince(shelfChecks[$0.id] ?? .distantPast) >= 300 }
        var failures = 0
        await withTaskGroup(of: (NovelBook, NovelBook?, [NovelChapter]).self) { group in
            var queue = books[...]
            func enqueue() {
                guard let book = queue.popFirst() else { return }
                group.addTask {
                    do {
                        var filled = try await NovelBooks.shared.details(book)
                        try Task.checkCancellation()
                        let stillOnShelf = await MainActor.run {
                            guard self.accepts(generation), let entry = self.shelfBook(book) else { return false }
                            return entry.book.id == book.id && !self.removing.contains(entry.id)
                        }
                        guard stillOnShelf else { return (book, nil, []) }
                        let chapters = try await NovelBooks.shared.chapters(filled, refresh: true, allowCachedFallback: false)
                        try Task.checkCancellation()
                        if let latest = chapters.last(where: { !$0.isVolume && !$0.isArchived }) { filled.lastChapter = latest.title }
                        return (book, filled, chapters)
                    } catch { return (book, nil, []) }
                }
            }
            for _ in 0..<3 { enqueue() }
            for await (old, filled, chapters) in group {
                guard accepts(generation), !Task.isCancelled else { group.cancelAll(); break }
                if let filled {
                    adoptShelfUpdate(from: old, book: filled, chapters: chapters, generation: generation)
                } else if let entry = shelfBook(old), entry.book.id == old.id, !removing.contains(entry.id) {
                    failures += 1
                    // A failed source may be retried after a minute, or immediately by pulling to refresh.
                    shelfChecks[old.id] = Date().addingTimeInterval(-240)
                }
                enqueue()
            }
        }
        guard accepts(generation), !Task.isCancelled else { return }
        if failures > 0 { shelfRefreshMessage = "\(failures) 本书暂时无法更新，已保留原有目录和阅读进度。" }
    }

    private func releaseShelfRefreshWaiters() {
        let waiters = shelfRefreshWaiters; shelfRefreshWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Bookmarks (#1452)

    func bookmarks(_ book: NovelBook) -> [NovelBookmark] { shelfBook(book)?.bookmarks ?? [] }
    /// Marks a place. Reading has already put the book on the shelf.
    func addBookmark(_ bookmark: NovelBookmark, to book: NovelBook) {
        guard !migrating else { return }
        guard let index = shelf.firstIndex(where: { $0.id == book.match }) else { return }
        shelf[index].mark(bookmark)
        saveShelf()
    }
    func removeBookmark(_ id: NovelBookmark.ID, from book: NovelBook) {
        guard !migrating else { return }
        guard let index = shelf.firstIndex(where: { $0.id == book.match }) else { return }
        shelf[index].bookmarks.removeAll { $0.id == id }
        saveShelf()
    }

    private func saveShelf() { NovelLibrary.save(shelf, as: "shelf.json") }
}

enum NovelChapterTitle {
    /// A chapter title without spaces and punctuation, to find the same chapter in another source's list.
    static func key(_ title: String) -> String { NovelChapterMatch.key(title) }
}

/// Turning pages, or one long column to scroll.
enum NovelPageTurn: String, CaseIterable, Identifiable {
    case pages, scroll
    var id: String { rawValue }
    var title: String { self == .pages ? L10n.text("Paged") : L10n.text("Scroll") }
}

/// Whether the page follows the system's light or dark appearance or keeps one.
enum NovelAppearance: String, CaseIterable, Identifiable {
    case automatic, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .automatic: L10n.text("Automatic")
        case .light: L10n.text("Light")
        case .dark: L10n.text("Dark")
        }
    }
    func isDark(_ system: Bool) -> Bool { self == .dark || (self == .automatic && system) }
}

/// The reader's page colours, each with a light and a dark version (the palettes Readest uses).
enum NovelTheme: String, CaseIterable, Identifiable {
    case standard, gray, sepia, grass, cherry, sky, solarized, gruvbox, nord, contrast, sunset
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: L10n.text("Default")
        case .gray: L10n.text("Gray")
        case .sepia: L10n.text("Sepia")
        case .grass: L10n.text("Grass")
        case .cherry: L10n.text("Cherry")
        case .sky: L10n.text("Sky")
        case .solarized: L10n.text("Solarized")
        case .gruvbox: L10n.text("Gruvbox")
        case .nord: L10n.text("Nord")
        case .contrast: L10n.text("Contrast")
        case .sunset: L10n.text("Sunset")
        }
    }
    /// Background and text, as hex.
    private func hex(dark: Bool) -> (background: UInt32, text: UInt32) {
        switch (self, dark) {
        case (.standard, false): (0xFFFFFF, 0x171717)
        case (.standard, true): (0x222222, 0xE0E0E0)
        case (.gray, false): (0xE0E0E0, 0x222222)
        case (.gray, true): (0x444444, 0xC6C6C6)
        case (.sepia, false): (0xF1E8D0, 0x5B4636)
        case (.sepia, true): (0x342E25, 0xFFD595)
        case (.grass, false): (0xD7DBBD, 0x232C16)
        case (.grass, true): (0x333627, 0xD8DEBA)
        case (.cherry, false): (0xF0D1D5, 0x4E1609)
        case (.cherry, true): (0x462F32, 0xE5C4C8)
        case (.sky, false): (0xCEDEF5, 0x262D48)
        case (.sky, true): (0x282E47, 0xBABEE1)
        case (.solarized, false): (0xFDF6E3, 0x586E75)
        case (.solarized, true): (0x002B36, 0x93A1A1)
        case (.gruvbox, false): (0xFBF1C7, 0x3C3836)
        case (.gruvbox, true): (0x282828, 0xEBDBB2)
        case (.nord, false): (0xECEFF4, 0x2E3440)
        case (.nord, true): (0x2E3440, 0xD8DEE9)
        case (.contrast, false): (0xFFFFFF, 0x000000)
        case (.contrast, true): (0x000000, 0xFFFFFF)
        case (.sunset, false): (0xFFF7F0, 0x423126)
        case (.sunset, true): (0x3C2B25, 0xF6E1D7)
        }
    }
    func colors(dark: Bool) -> (background: Color, text: Color) {
        let hex = hex(dark: dark)
        return (Color(novelHex: hex.background), Color(novelHex: hex.text))
    }
}

extension Color {
    init(novelHex hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

// MARK: - Covers and cards

/// A book cover from its source (with the headers it asks for); a titled placeholder when it has none.
struct NovelCover: View {
    let book: NovelBook
    var body: some View {
        WithPerceptionTracking {
        Group {
            if let request = book.coverRequest {
                PosterImage(url: request.url, headers: request.headers, symbol: "book.closed")
            } else {
                NovelPlainCover(title: book.name, author: book.author)
            }
        }
        // An audiobook (#1130) is told from the text of the same title by a headphones mark.
        .overlay(alignment: .bottomTrailing) {
            if book.isAudio {
                Image(systemName: "headphones").font(.caption.weight(.bold)).foregroundStyle(.white)
                    .padding(6).background(.black.opacity(0.55), in: Circle()).padding(6)
                    .accessibilityHidden(true)
            }
        }
    
        }
    }
}

/// A cover drawn for books without one: the title on a tinted board, as printed spines are.
struct NovelPlainCover: View {
    let title: String
    let author: String
    /// From the title's characters, so a book keeps its colour (hashValue changes every launch).
    private var hue: Double { Double(title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 3600 } % 360) / 360 }
    var body: some View {
        WithPerceptionTracking {
        GeometryReader { proxy in WithPerceptionTracking {
            let width = proxy.size.width
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(hue: hue, saturation: 0.35, brightness: 0.42), Color(hue: hue, saturation: 0.45, brightness: 0.26)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Rectangle().fill(.white.opacity(0.10)).frame(width: max(2, width * 0.035)).padding(.leading, width * 0.07)
                VStack(alignment: .leading, spacing: width * 0.05) {
                    Text(title).font(.system(size: max(10, width * 0.13), weight: .bold, design: .serif)).lineLimit(4).minimumScaleFactor(0.6)
                    if !author.isEmpty { Text(author).font(.system(size: max(8, width * 0.08))).lineLimit(1).opacity(0.75) }
                }
                .foregroundStyle(.white)
                .padding(.leading, width * 0.17).padding(.trailing, width * 0.08).padding(.top, width * 0.14)
            }
         } }
        .accessibilityHidden(true)
    
        }
    }
}

/// A cover with its title and a detail line under it, for shelves and grids.
struct NovelCard: View {
    let book: NovelBook
    var caption: String? = nil
    var body: some View {
        WithPerceptionTracking {
        let detail = caption ?? book.author
        #if os(tvOS)
        VStack(spacing: 5) {
            Color.clear.aspectRatio(2.0 / 3.0, contentMode: .fit).overlay { NovelCover(book: book) }
            VStack(spacing: 0) {
                Text(book.name).font(.system(size: 26))
                Text(detail.isEmpty ? " " : detail).font(.system(size: 22, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }
            .lineLimit(1).cardCaption()
        }
        .accessibilityElement(children: .combine)
        #else
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay { NovelCover(book: book) }
                .posterClip(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(book.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                Text(detail.isEmpty ? " " : detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .cardCaption()
        }
        .accessibilityElement(children: .combine)
        #endif
    
        }
    }
}

/// Opens a book's page. `alternatives` are the same book from other sources (from a search).
struct NovelBookLink: View {
    let book: NovelBook
    var alternatives: [NovelBook] = []
    var caption: String? = nil
    var body: some View {
        WithPerceptionTracking {
        RouteLink { NovelDetailView(book: book, alternatives: alternatives) } label: { NovelCard(book: book, caption: caption) }
            .cardButton()
    
        }
    }
}

enum NovelLayout {
    #if os(tvOS)
    static let cardWidth: CGFloat = 220
    static let columns = [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 40, alignment: .top)]
    #elseif os(macOS)
    static let cardWidth: CGFloat = 140
    static let columns = [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 18, alignment: .top)]
    #else
    static let cardWidth: CGFloat = 104
    static let columns = [GridItem(.adaptive(minimum: 98, maximum: 140), spacing: 12, alignment: .top)]
    #endif
}

/// A titled row of books that scrolls sideways, as the Manga and Watch Now shelves.
struct NovelShelfRow<Item: Identifiable>: View {
    let title: String
    let items: [Item]
    var route: Route? = nil
    let link: (Item) -> NovelBookLink

    var body: some View {
        WithPerceptionTracking {
        #if os(tvOS)
        WatchNowTVRail(title: title, seeAll: route.map { WatchNowTVSeeAll(height: WatchNowTVCover.height, route: $0) }, gutter: Layout.gutter) {
            ForEach(items) { link($0).frame(width: NovelLayout.cardWidth) }
        }
        #else
        VStack(alignment: .leading, spacing: 0) {
            WatchNowPhoneHeading(title: title, route: route)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Layout.cardSpacing) {
                    ForEach(items) { link($0).frame(width: NovelLayout.cardWidth) }
                }
                .padding(.horizontal, DiscoverLayout.gutter)
            }
            .appScrollClipDisabled()
        }
        #endif
    
        }
    }
}

enum NovelProgressText {
    static func short(_ entry: NovelLibrary.ShelfBook) -> String {
        guard entry.started else { return L10n.text("Not started") }
        if let percent = entry.progressPercent {
            return "\(percent)% · " + L10n.text("%lld of %lld", min(entry.readableIndex + 1, entry.readableCount), entry.readableCount)
        }
        return entry.chapterTitle
    }
}

@MainActor @Perceptible final class NovelOfflineDownload {
    private(set) var saved: Set<String> = []
    private(set) var completed = 0
    private(set) var total = 0
    private(set) var message: String?
    private(set) var running = false
    @PerceptionIgnored private var revision = UUID()
    @PerceptionIgnored private var task: Task<Void, Never>?

    func reload(_ book: NovelBook, chapters: [NovelChapter]) async {
        guard !running else { return }
        let version = revision
        let result = await NovelBooks.shared.savedChapters(book, chapters: chapters)
        guard revision == version, !Task.isCancelled else { return }
        saved = result
    }

    func start(_ book: NovelBook, chapters: [NovelChapter], indices: [Int]) {
        guard !running else { return }
        let requested = indices.filter { chapters.indices.contains($0) && !chapters[$0].isVolume && !saved.contains(chapters[$0].offlineID) }
        guard !requested.isEmpty else { return }
        let version = UUID()
        revision = version; running = true; completed = 0; total = requested.count; message = nil
        task = Task {
            do {
                try await NovelBooks.shared.saveOffline(book, chapters: chapters, indices: requested) { index, success in
                    await MainActor.run {
                        guard self.revision == version else { return }
                        self.completed += 1
                        if success { self.saved.insert(chapters[index].offlineID) }
                    }
                }
            } catch is CancellationError {
            } catch {
                if revision == version { message = error.novelMessage }
            }
            if revision == version { running = false; task = nil }
        }
    }

    func cancel() { task?.cancel() }

    func reset() {
        revision = UUID(); cancel(); task = nil
        running = false; saved = []; message = nil
    }
}

extension Error {
    /// A book source's failure in words.
    var novelMessage: String {
        let text = localizedDescription
        if (self as? URLError)?.code == .timedOut || text.lowercased().contains("timed out") { return L10n.text("The source took too long to answer. Try again, or switch to another source.") }
        return text
    }
}
