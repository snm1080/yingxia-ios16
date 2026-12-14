import SwiftUI
import Perception
import TVCore

@MainActor @Perceptible final class Store {
    static let defaultURL = "https://raw.githubusercontent.com/qist/tvbox/master/fty.json"
    let searchModel = SearchModel()
    /// Song search and the music player; both outlive the Music page, so a song keeps playing elsewhere in the app.
    /// The Mac and Apple TV list every kind at once, in rows; a phone or iPad starts on songs.
    /// Music extensions the listener imported search alongside the catalogs; with none, they answer nothing at once.
    #if os(macOS) || os(tvOS)
    let musicSearch = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()], kind: .top)
    #else
    let musicSearch = MusicSearchModel(catalogs: MusicSearchModel.defaultCatalogs() + [MusicExtensionCatalog()])
    #endif
    let music = MusicPlaybackSession()
    /// The Music page's charts, playlists and new albums; fetched when that page first shows.
    /// The music extensions' library groups come after the catalogs' shelves.
    let musicBrowse = MusicBrowseModel(sources: MusicBrowseModel.defaultSources() + [MusicExtensionCatalog()])
    let recommendationModel = RecommendationModel()
    let playbackHistory: PlaybackHistory
    let followedShows: FollowedShows
    let playbackDefaults: UserDefaults
    let hiddenSources: HiddenSources
    let sourceOrder: SourceOrder
    /// Keeps the viewer's library the same on their other devices.
    let cloudSync: CloudSync?
    /// The history entry being resumed; another entry, or leaving the page, replaces or cancels it.
    private(set) var resumingHistoryID: String?
    private var resumeTask: Task<Void, Never>?
    private var resumeRequest = UUID()
    private(set) var historyPlaybackPreparation: HistoryPlaybackPreparation?
    private(set) var retiringHistoryPresentationID: UUID?
    private(set) var playerPresentationLifetime: PlayerPresentationLifetime?
    @PerceptionIgnored private var changesPlayerPresentationContent = false
    /// The selected subscription and all enabled Python sources, merged in list order.
    var subscription: Subscription? {
        didSet {
            // A restored/replaced document can have the same count and an older
            // importedAt than another enabled document. Never reuse source objects
            // merely because the merged timestamp and row count happen to match.
            siteListStamp = ""
            automaticCache = nil
            orderedCache = nil
            recommendationCache = nil
            homeSourceCache = nil
            groupsCache = [:]
            subscriptionRevision &+= 1
            historySourcesRevision &+= 1
        }
    }
    /// Cheap navigation identity for each merged catalog replacement. Tabs do
    /// not need to concatenate every source URL while responding to a touch.
    private(set) var subscriptionRevision: UInt64 = 0
    /// The address being typed in to add a subscription.
    var subscriptionAddress: String
    /// What to call the subscription being added; empty shows where it lives instead.
    var subscriptionName = ""
    /// Every subscription the viewer added, in the order they merge.
    var subscriptions: [SubscriptionEntry] = [] { didSet { historySourcesRevision &+= 1 } }
    @PerceptionIgnored private let historyProjection = LocalHistoryProjection()
    private var historySourcesRevision: UInt64 = 0
    /// Library ownership follows the enabled subscription, including every enabled Python source
    /// and local playback. Source selection cannot move progress into another library.
    var historySubscriptions: [SubscriptionEntry] {
        subscriptions.filter { $0.enabled && localSourceGroups[$0.address] != .python }
    }
    var historyScope: String? {
        subscriptions.first { $0.enabled && localSourceGroups[$0.address] != .python }?.address
    }
    var visibleHistory: [PlaybackHistoryEntry] {
        historyProjection.visible(entries: playbackHistory.entries, scope: historyScope,
                                  sourcesRevision: historySourcesRevision, telegram: TelegramLibrary.shared.records) {
            let entries = playbackHistory.entries(in: historyScope)
            guard !entries.isEmpty else { return [] }
            let sources = enabledHistorySourceIdentities
            var origins: [URL: URL] = [:]
            return entries.filter { entry in
                let context = entry.context
                if LocalMediaLibrary.isLocalSource(context.sourceKey) || context.sourceKey == CloudFiles.sourceKey { return true }
                if context.sourceKey.hasPrefix(TelegramSource.keyPrefix) { return telegramHistoryChannel(context) != nil }
                let identity: URL
                if let known = origins[context.origin] { identity = known }
                else {
                    identity = PlaybackHistoryContext.sourceIdentity(context.origin)
                    origins[context.origin] = identity
                }
                return historySourceEnabled(context, identity: identity, sources: sources)
            }
        }
    }
    func watchHistories(origin: URL, sourceKey: String, videoIDs: Set<String>) -> [PlaybackHistoryEntry] {
        historyProjection.matching(visibleHistory, origin: origin, sourceKey: sourceKey, videoIDs: videoIDs)
    }
    /// Snapshot once per history read; progress changes do not alter provider membership.
    /// Rebuilding from current catalogs keeps disable/remove/refresh checks immediate.
    private var enabledHistorySourceIdentities: Set<URL> {
        Set(subscriptions.compactMap { entry in
            guard entry.enabled, let origin = documents[entry.address]?.origin ?? URL(string: entry.address) else { return nil }
            return PlaybackHistoryContext.sourceIdentity(origin)
        })
    }
    /// Disabled or removed providers keep their saved rows, but do not appear in Watching or
    /// finish an in-flight resume. A refresh may remove a title; its provider still owns the row.
    private func historySourceEnabled(_ context: PlaybackHistoryContext) -> Bool {
        if LocalMediaLibrary.isLocalSource(context.sourceKey) || context.sourceKey == CloudFiles.sourceKey { return true }
        if context.sourceKey.hasPrefix(TelegramSource.keyPrefix) { return telegramHistoryChannel(context) != nil }
        return historySourceEnabled(context, identity: PlaybackHistoryContext.sourceIdentity(context.origin),
                                    sources: enabledHistorySourceIdentities)
    }
    private func historySourceEnabled(_ context: PlaybackHistoryContext, identity: URL, sources: Set<URL>) -> Bool {
        if sources.contains(identity) { return true }
        guard let config = subscription else { return false }
        return config.sites.contains { $0.isBuiltIn && $0.sourceKey == context.sourceKey && $0.origin(or: config.origin) == context.origin }
    }
    private func scopedHistoryChannel(_ channel: Channel) -> Channel {
        guard var context = channel.historyContext else { return channel }
        context.historyScope = historyScope ?? ""
        return Channel(name: channel.name, group: channel.group, url: channel.url, logo: channel.logo,
                       headers: channel.headers, skipScope: channel.skipScope, historyContext: context,
                       resumePosition: channel.resumePosition, subtitles: channel.subtitles, playback: channel.playback)
    }
    /// Independent subscription/Python management, including migration of existing lone scripts.
    var localSourceGroups: [String: LocalSourceGroup] = [:] { didSet { historySourcesRevision &+= 1 } }
    var subscriptionAutoUpdateEnabled: Bool {
        didSet {
            guard subscriptionAutoUpdateEnabled != oldValue else { return }
            defaults.set(subscriptionAutoUpdateEnabled, forKey: SubscriptionUpdateFrequency.enabledKey)
            subscriptionUpdateSchedule.settingsChanged()
            if subscriptionAutoUpdateEnabled { requestAutomaticSubscriptionUpdate() }
        }
    }
    var subscriptionUpdateFrequency: SubscriptionUpdateFrequency {
        didSet {
            guard subscriptionUpdateFrequency != oldValue else { return }
            defaults.set(subscriptionUpdateFrequency.rawValue, forKey: SubscriptionUpdateFrequency.frequencyKey)
            subscriptionUpdateSchedule.settingsChanged()
            requestAutomaticSubscriptionUpdate()
        }
    }
    /// Why a subscription last failed to refresh, by address; its last good copy stays in use.
    var subscriptionErrors: [String: String] = [:]
    /// The last good copy of each subscription, by address.
    private(set) var documents: [String: Subscription] = [:] { didSet { historySourcesRevision &+= 1 } }
    @PerceptionIgnored private var subscriptionStartupInput: SubscriptionStartupSnapshot.Input?
    @PerceptionIgnored private var subscriptionStartupTask: Task<SubscriptionStartupSnapshot, Never>?
    @PerceptionIgnored private var subscriptionStartupID = UUID()
    @PerceptionIgnored private var subscriptionStartupExcluded = Set<String>()
    let favorites: Favorites
    var importing = false {
        didSet { if oldValue && !importing && subscriptionUpdateTask == nil { requestAutomaticSubscriptionUpdate() } }
    }
    var restoringBackup = false {
        didSet { if oldValue && !restoringBackup { requestAutomaticSubscriptionUpdate() } }
    }
    var backupRecoveryRequired = false {
        didSet { if oldValue && !backupRecoveryRequired { requestAutomaticSubscriptionUpdate() } }
    }
    var error: String?
    /// Why the last subscription import failed. It shows under the address field, not in the app-wide alert: on
    /// iPhone and iPad that alert closed the Add Subscription sheet over it and took the viewer out of the form (#357).
    var importError: String?
    var notice: String?
    var localReading: LocalReadingSession?
    var playing: Channel? {
        // A direct playback/close intent also invalidates pending history work.
        willSet {
            if changesPlayerPresentationContent { return }
            cancelResume(dismissingPresentation: newValue == nil)
            if newValue == nil { retirePlayerPresentation() }
        }
        // An episode of a listening source (audiobooks, radio, songs) plays in the music player instead (#289).
        didSet {
            if let channel = playing, let media = channel.playback?.reading {
                playing = nil
                music.stop()
                localReading?.close()
                localReading = LocalReadingSession(channel: channel, media: media, catalog: catalog(for: channel), store: self)
                return
            }
            if let channel = playing, let queue = listeningQueue(for: channel) { playing = nil; listen(queue, from: channel) }
        }
    }
    /// Set while a listening source's episode goes to the video player on purpose.
    @PerceptionIgnored private var playsAsVideo = false
    var playbackCatalog: PlaybackCatalog?
    @PerceptionIgnored private let playbackCatalogCache = PlaybackCatalogCacheWriter()
    /// The Cloud Files folder the playing file came from; its next file plays after it.
    var filesFolder: CloudFilesFolder?
    var resolvingEpisode: Episode?
    var episodeError: String?
    var autoPlayNext: Bool {
        didSet { if persistsChanges { defaults.set(autoPlayNext, forKey: "autoPlayNextEpisode") } }
    }
    private var episodeRequest = UUID()
    private var episodeTask: Task<Void, Never>?
    var section: AppSection = .home
    /// nil opens the aggregate TG video page; an id limits browsing to that channel.
    var telegramChannelID: String?
    func selectTelegramChannel(_ id: String?) {
        cancelResume()
        telegramChannelID = id
        section = .telegram
    }
    /// The Mac sidebar folds away while the manga reader fills the window, and comes back when it closes.
    /// macOS 26 floats the sidebar over the page, so it covered the left part of every comic page.
    var hidesSidebar = false
    /// Every build shows the built-in services (Music, Bilibili, Douyin), the default subscription and
    /// the plugin pages only once a subscription that works has been added: one that is on and whose
    /// copy has sources or live playlists.
    var extrasUnlocked: Bool {
        subscriptions.contains { $0.enabled && documents[$0.address].map { !$0.sites.isEmpty || !$0.lives.isEmpty } == true }
    }
    /// Private service adapters used for playback fallback. The iOS catalog does not include them.
    private(set) var cloudDocument: Subscription?
    @PerceptionIgnored private var cloudFetchedAt: Date?
    @PerceptionIgnored private var cloudFetch: Task<Void, Never>?
    /// Sections kept out of the tab bar and sidebar until then; Manga while no Venera comic source list
    /// is subscribed (one is added with Add Subscription, like any other).
    var hiddenSections: [AppSection] {
        var hidden: [AppSection] = extrasUnlocked ? [] : [.music]
        if MangaStore.shared.repositories.isEmpty { hidden.append(.manga) }
        if NovelStore.shared.lists.isEmpty { hidden.append(.novels) }
        return hidden
    }
    private let defaults: UserDefaults
    var backupDefaults: UserDefaults { defaults }
    private let http = HTTPClient()
    @PerceptionIgnored private var restoredLocalSources = Set<String>()
    @PerceptionIgnored private var localSourceMigrationTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @PerceptionIgnored private var backupSourceActivationTask: Task<Void, Never>?
    @PerceptionIgnored private var backupSourceActivationID = UUID()
    @PerceptionIgnored private let subscriptionUpdateSchedule: SubscriptionUpdateSchedule
    @PerceptionIgnored private var subscriptionUpdateFingerprints: [String: SubscriptionUpdateFingerprint]
    @PerceptionIgnored private var subscriptionUpdateTask: Task<Void, Never>?
    @PerceptionIgnored private var subscriptionUpdateRequested = false
    @PerceptionIgnored private var subscriptionUpdatesReady = false
    @PerceptionIgnored private var subscriptionUpdatesForeground = false
    /// Rebuilt source rows are expensive (every source is classified and copied) and Watch Now reads
    /// them many times while drawing one frame. The stamp is the inputs, so a later frame reuses the row.
    /// Not observed: views fill these while drawing, and a write would draw every reader again.
    @PerceptionIgnored private var siteListStamp = ""
    @PerceptionIgnored private var cloudDrivesObserver: NSObjectProtocol?
    @PerceptionIgnored private var automaticCache: [Site]?
    @PerceptionIgnored private var orderedCache: [Site]?
    @PerceptionIgnored private var recommendationCache: [Site]?
    @PerceptionIgnored private var homeSourceCache: [Site]?
    @PerceptionIgnored private var groupsCache: [Bool: [SourceGroup]] = [:]
    /// What the cached rows were built from: the merged subscription, which subscriptions are on, and the viewer's hides and order.
    private func currentSiteListStamp() -> String {
        let imported = subscription?.importedAt.timeIntervalSince1970 ?? 0
        let entries = subscriptions.map { "\($0.address)=\($0.enabled)" }.joined(separator: "\n")
        return "\(subscription?.origin.absoluteString ?? "")|\(imported)|\(subscription?.sites.count ?? 0)|\(entries)|\(hiddenSources.revision)|\(sourceOrder.revision)"
    }
    private var persistsChanges: Bool {
        return true
    }
    init(defaults: UserDefaults = .standard) {
        #if os(macOS)
        if defaults === UserDefaults.standard { Self.adoptPreviousBundleDefaults(defaults) }
        #endif
        self.defaults = defaults
        subscriptionUpdateSchedule = SubscriptionUpdateSchedule(defaults: defaults)
        subscriptionAutoUpdateEnabled = defaults.bool(forKey: SubscriptionUpdateFrequency.enabledKey)
        subscriptionUpdateFrequency = defaults.string(forKey: SubscriptionUpdateFrequency.frequencyKey)
            .flatMap(SubscriptionUpdateFrequency.init(rawValue:)) ?? .automatic
        subscriptionUpdateFingerprints = defaults.data(forKey: "local.subscription.autoUpdate.fingerprints")
            .flatMap { try? JSONDecoder().decode([String: SubscriptionUpdateFingerprint].self, from: $0) } ?? [:]
        defaults.removeObject(forKey: "local.hiddenFeatures")
        defaults.removeObject(forKey: "local.library.historyScope")
        playbackDefaults = defaults
        playbackHistory = .shared
        hiddenSources = HiddenSources(defaults: playbackDefaults)
        #if os(macOS) || os(iOS)
        WebSniff.install(WKWebSniffer())
        #endif
        sourceOrder = SourceOrder(defaults: playbackDefaults)
        cloudSync = defaults === UserDefaults.standard ? CloudSync() : nil
        favorites = Favorites(defaults: defaults)
        followedShows = FollowedShows(defaults: defaults)
        favorites.isEnabled = true
        playbackHistory.isEnabled = true
        autoPlayNext = defaults.object(forKey: "autoPlayNextEpisode") == nil || defaults.bool(forKey: "autoPlayNextEpisode")
        let saved = defaults.data(forKey: "subscriptions").flatMap { try? JSONDecoder().decode([SubscriptionEntry].self, from: $0) }
        let legacyAddress = defaults.string(forKey: "local.subscription.pendingLegacyAddress")
            ?? (saved == nil ? defaults.string(forKey: "subscriptionAddress") : nil)
        let entries = saved ?? legacyAddress.map { [SubscriptionEntry(address: $0)] } ?? []
        var restoredGroups = defaults.data(forKey: "localSourceGroups").flatMap { try? JSONDecoder().decode([String: LocalSourceGroup].self, from: $0) } ?? [:]
        for entry in entries where restoredGroups[entry.address] == nil && URL(string: entry.address)?.pathExtension.lowercased() == "py" {
            restoredGroups[entry.address] = .python
        }
        localSourceGroups = restoredGroups
        // Unknown legacy groups need their documents before normalization, or an
        // enabled Python source could be mistaken for a second subscription.
        subscriptions = entries
        subscriptionAddress = ""
        // A rename/reorder can persist the modern list before disk migration
        // finishes. Keep its same-address fallback durable across that relaunch.
        if persistsChanges, saved == nil, let legacyAddress {
            defaults.set(legacyAddress, forKey: "local.subscription.pendingLegacyAddress")
        }
        subscriptionStartupInput = .init(entries: entries, groups: localSourceGroups, directory: Self.subscriptionDirectory,
                                         legacyAddress: legacyAddress,
                                         legacyData: legacyAddress == nil ? nil : defaults.data(forKey: "subscription"),
                                         migratesLegacy: persistsChanges)
        rebuildSubscription(resetting: false)
        searchModel.currentCatalog = { [weak self] in self?.subscription ?? LocalSearchManga.catalog ?? TelegramSource.searchCatalog }
        // Signing in to a drive or adding a server adds its source; signing out or removing one takes it away.
        cloudDrivesObserver = NotificationCenter.default.addObserver(forName: CloudFiles.drivesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshCloudFilesSources() }
        }
        hiddenSources.onVisibilityChange = { [weak self] in self?.sourceVisibilityChanged() }
        MangaStore.shared.applyHiddenSources(hiddenSources)
        DownloadLibrary.shared.resolver = { [weak self] item in
            guard let self else { throw CancellationError() }
            return try await self.resolveDownload(item)
        }
        // Songs that were downloading when the app quit carry on.
        MusicDownloadLibrary.shared.wake()
        setUpListening()
        setUpCloudSync()
    }
    // MARK: Listening sources (#289)

    /// The music player's queue for an episode of a listening source: the episodes of its line, from it on. Nil for
    /// other sources, for one whose streams turned out to be videos, and when the episode's details aren't at hand.
    private func listeningQueue(for channel: Channel) -> MusicQueue? {
        guard !playsAsVideo, let context = channel.historyContext, let catalog = catalog(for: channel),
              AudioSources.isCandidate(catalog.client.site),
              !AudioSourceVerdicts(defaults: playbackDefaults).showsVideo(context),
              let episode = context.episode(in: catalog.video.episodes) else { return nil }
        return AudioSources.queue(video: catalog.video, from: episode, site: catalog.client.site, origin: catalog.client.origin)
    }

    /// Plays Legado audiobook chapters through the retained native music queue.
    func listen(to book: NovelBook, chapters: [NovelChapter], from index: Int, at seconds: Double?) {
        let queue = NovelListening.queue(book: book, chapters: chapters, from: index)
        guard !queue.tracks.isEmpty else { return }
        music.play(queue, at: seconds.flatMap { $0 > 1 ? $0 : nil })
        #if os(iOS)
        music.presentsPlayer = true
        #endif
    }

    /// Plays the queue from the channel's stream, where this chapter stopped last time.
    private func listen(_ queue: MusicQueue, from channel: Channel) {
        var position = channel.resumePosition
        if position == nil, let context = channel.historyContext,
           let saved = visibleHistory.first(where: { $0.context.id == context.id }),
           saved.context.episodeID == context.episodeID, saved.context.episodeFlag == context.episodeFlag, saved.resumePosition > 1 {
            position = saved.resumePosition
        }
        Diagnostics.shared.record(.info, "music", "listening source \(channel.historyContext?.sourceKey ?? "-") queue=\(queue.tracks.count)")
        music.play(queue, at: position, stream: channel)
    }

    /// The music player gets a source's streams from here, saves where a book is in the playback history, and hands
    /// an episode with a picture, or one it can't play, to the video player.
    private func setUpListening() {
        music.resolveSource = { [weak self] source in
            guard let self else { throw CancellationError() }
            return try await self.resolveListening(source)
        }
        music.recordSource = { [weak self] source, position, duration in
            if let item = NovelListening.item(source) {
                NovelStore.shared.record(item.book, chapter: item.chapter, count: item.count,
                                         position: duration > 0 ? position / duration : 0, seconds: position)
                return
            }
            guard let self else { return }
            var context = source.context; context.historyScope = self.historyScope ?? ""
            self.playbackHistory.record(context, position: position, duration: duration)
        }
        music.handOffSource = { [weak self] stream, position, picture, covered, request in
            guard let self, let context = stream.historyContext else { return }
            if picture { AudioSourceVerdicts(defaults: self.playbackDefaults).recordVideo(context) }
            let channel = Channel(name: stream.name, group: stream.group, url: stream.url, logo: stream.logo, headers: stream.headers,
                                  skipScope: stream.skipScope, historyContext: context, resumePosition: position > 1 ? position : nil,
                                  subtitles: stream.subtitles, playback: stream.playback)
            Task { @MainActor [weak self] in
                // The video player can't open while Now Playing is still closing (as PlayOn waits for the player).
                if covered { try? await Task.sleep(for: .milliseconds(700)) }
                guard let self, !Task.isCancelled, self.playing == nil,
                      self.music.consumeVideoHandoff(request) else { return }
                self.playsAsVideo = true
                self.playing = channel
                self.playsAsVideo = false
            }
        }
    }

    /// A chapter's stream from its source, as Continue Watching gets an episode's.
    private func resolveListening(_ source: MusicSourceEpisode) async throws -> Channel {
        if let item = NovelListening.item(source) { return try await NovelListening.channel(for: item) }
        var context = source.context
        context.historyScope = historyScope ?? ""
        guard let client = historyClient(PlaybackHistoryEntry(context: context, position: 0, duration: 0, updatedAt: Date())) else {
            throw TVError.unsupported(L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue."))
        }
        let resolved = try await client.playback(source.episode)
        return Channel(name: "\(context.videoName) · \(context.episodeName)", group: resolved.group, url: resolved.url, logo: resolved.logo,
                       headers: resolved.headers, skipScope: context.id, historyContext: context, subtitles: resolved.subtitles, playback: resolved.playback)
    }

    /// The current media address of a downloading episode, from its source; the queue asks again when a link expires.
    private func resolveDownload(_ item: DownloadItem) async throws -> Channel {
        let config = subscription
        guard let site = config?.sites.first(where: { $0.key == item.source.siteKey })
                ?? cloudDocument?.sites.first(where: { $0.key == item.source.siteKey }) else {
            throw TVError.unsupported(L10n.text("%@ is no longer in your subscription, so this download can't continue.", item.source.siteName))
        }
        let base = CatalogClient(site: site, origin: config?.origin ?? URL(string: "https://example.invalid/")!, jarURL: config?.spiderURL)
        let client = config.map { base.applying($0) } ?? base
        let plan = try await client.preparePlayback(item.source.episode, forDownload: true)
        let channel = try await client.resolvePlayback(plan, choice: plan.choices[0])
        // A cloud-drive file downloads straight from its CDN, as it plays: through the plugin's
        // proxy every part costs the embedded runtime download threads and interpreted TLS.
        // A file of a drive in Cloud Files downloads from the address its stream reads.
        if channel.url.scheme == CloudStreams.scheme, let media = await CloudStreams.source(for: channel.url) {
            CloudStreams.stop(channel.url)
            return Channel(name: channel.name, group: channel.group, url: media.url, headers: media.headers)
        }
        // A drive's HLS copy downloads with the headers its CDN wants.
        if let headers = CloudStreams.playlistHeaders(for: channel.url) {
            CloudStreams.stop(channel.url)
            return Channel(name: channel.name, group: channel.group, url: channel.url, headers: channel.headers.merging(headers) { $1 })
        }
        let address = try await EmbeddedJarHost.shared.recoverProxy(channel.url)
        if let media = await EmbeddedJarHost.shared.directMedia(address) {
            Diagnostics.shared.record(.info, "download", "cloud direct host=\(media.url.host() ?? "-") length=\(media.length)")
            return Channel(name: channel.name, group: channel.group, url: media.url, headers: media.headers)
        }
        return address == channel.url ? channel : Channel(name: channel.name, group: channel.group, url: address, headers: channel.headers)
    }
    /// Large subscriptions run to megabytes, past the defaults size limit that aborts tvOS apps,
    /// so each parsed subscription lives in a file. tvOS only offers Caches, which the system may purge;
    /// `restoreSubscription()` refetches what is gone from the saved addresses.
    private static var subscriptionDirectory: URL {
        #if os(tvOS)
        return URL.cachesDirectory
        #else
        return URL.applicationSupportDirectory
        #endif
    }
    private static var legacyFile: URL { subscriptionDirectory.appending(path: "subscription.json") }
    private static var cloudFile: URL { subscriptionDirectory.appending(path: "cloud-sources.json") }
    private static func file(for entry: SubscriptionEntry) -> URL {
        subscriptionDirectory.appending(path: "subscriptions").appending(path: entry.cacheName)
    }
    private static func save(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }
    /// Lets sources on a shared spider borrow classes from the subscription's other plugin archives.
    private static func registerPlugins(_ subscription: Subscription) {
        let archives = subscription.pluginArchives
        Task { await PluginLocator.shared.use(archives) }
    }
    /// Concurrent startup/restore/import callers share one worker. Cancelling a
    /// caller does not cancel the saved catalog needed by the remaining callers.
    func loadSavedSubscriptions() async {
        guard let input = subscriptionStartupInput else { return }
        let request = subscriptionStartupID
        let task: Task<SubscriptionStartupSnapshot, Never>
        if let existing = subscriptionStartupTask { task = existing }
        else {
            task = Task.detached(priority: .userInitiated) { SubscriptionStartupSnapshot.load(input) }
            subscriptionStartupTask = task
        }
        let snapshot = await task.value
        defer { snapshot.discardStagedLegacyFile() }
        guard request == subscriptionStartupID, subscriptionStartupInput != nil else { return }
        subscriptionStartupInput = nil
        subscriptionStartupTask = nil
        let oldGroups = localSourceGroups, oldEntries = subscriptions
        var adopted = Set<String>()
        for entry in subscriptions where !subscriptionStartupExcluded.contains(entry.address) {
            if documents[entry.address] == nil, let document = snapshot.documents[entry.address] {
                documents[entry.address] = document
                adopted.insert(entry.address)
            }
            if localSourceGroups[entry.address] == nil {
                localSourceGroups[entry.address] = snapshot.inferredGroups[entry.address]
            }
        }
        subscriptionStartupExcluded.removeAll()
        subscriptions = LocalSourcePolicy.normalized(subscriptions, groups: localSourceGroups)
        if cloudDocument == nil {
            cloudDocument = snapshot.cloudDocument
            CloudSources.current = snapshot.cloudDocument
        }
        if persistsChanges, let legacyAddress = input.legacyAddress,
           adopted.contains(legacyAddress),
           let entry = subscriptions.first(where: { $0.address == legacyAddress }) {
            do {
                // Staging already wrote the bytes on the worker; only the atomic
                // ownership-checked rename remains before committing metadata.
                if snapshot.legacyNeedsMigration {
                    guard let staged = snapshot.stagedLegacyFile else { throw CocoaError(.fileWriteUnknown) }
                    let destination = Self.file(for: entry)
                    if FileManager.default.fileExists(atPath: destination.path) {
                        _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
                    } else { try FileManager.default.moveItem(at: staged, to: destination) }
                }
                saveSubscriptionList()
                retireLegacySubscription(legacyAddress)
            } catch {
                // Keep the old file/defaults so another launch can retry migration.
            }
        } else if input.legacyAddress == nil, oldGroups != localSourceGroups || oldEntries != subscriptions {
            saveSubscriptionList()
        }
        let prepared = snapshot.catalogForAdoption(entries: subscriptions, groups: localSourceGroups,
                                                   adopted: adopted, documentCount: documents.count)
        rebuildSubscription(resetting: false, preparedCatalog: prepared)
    }

    private func retireLegacySubscription(_ address: String) {
        guard persistsChanges, defaults.string(forKey: "local.subscription.pendingLegacyAddress") == address else { return }
        defaults.removeObject(forKey: "local.subscription.pendingLegacyAddress")
        defaults.removeObject(forKey: "subscription")
        try? FileManager.default.removeItem(at: Self.legacyFile)
    }

    private func invalidateSavedSubscriptions() {
        subscriptionStartupID = UUID()
        for migration in localSourceMigrationTasks.values { migration.task.cancel() }
        localSourceMigrationTasks.removeAll()
        subscriptionStartupInput = nil
        subscriptionStartupTask?.cancel()
        subscriptionStartupTask = nil
        subscriptionStartupExcluded.removeAll()
    }

    #if os(iOS)
    /// A CatPaw subscription shares one worker among its sites. Start that worker
    /// while the viewer is choosing a site; the worker pool coalesces a racing tap.
    func prepareSelectedSubscriptionRuntime() async {
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired,
              let selected = historySubscriptions.first, let document = documents[selected.address],
              let site = document.sites.first(where: { $0.isCatPawOpen && $0.runtime == .javascript }),
              let bundle = try? site.scriptURL(origin: site.origin(or: document.origin)),
              LocalSourceLibrary.profileIdentity(at: bundle) != nil else { return }
        _ = try? await EmbeddedNodeHost.shared.request(site: site, bundleURL: bundle,
            params: ["catPrepareOnly": "1"], http: http, origin: site.origin(or: document.origin))
    }
    #endif

    /// Reuses verified saved bundle catalogs without restarting their runtime.
    /// Old adapter catalogs migrate in the background; missing copies still hydrate.
    func restoreSubscription(selecting groups: Set<LocalSourceGroup>? = nil) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !importing, !restoringBackup, !backupRecoveryRequired else { return }
        let active = subscriptions.filter {
            $0.enabled && (groups == nil || groups!.contains(localSourceGroups[$0.address] ?? .subscription))
        }
        let candidates = active.filter { URL(string: $0.address)?.host()?.lowercased() == "sources.yingxia.invalid" && !restoredLocalSources.contains($0.address) }
        let generation = subscriptionStartupID
        var owned: [SubscriptionEntry] = []
        for entry in candidates {
            let cached = documents[entry.address]
            let policy = (try? await LocalSourceLibrary.shared.catalogRestorePolicy(address: entry.address, cached: cached)) ?? .reload
            guard !Task.isCancelled, generation == subscriptionStartupID,
                  !importing, !restoringBackup, !backupRecoveryRequired else { return }
            guard subscriptions.contains(where: { $0.address == entry.address && $0.enabled }),
                  documents[entry.address]?.importedAt == cached?.importedAt,
                  documents[entry.address]?.raw == cached?.raw else { continue }
            switch policy {
            case .reuse, .migrate:
                restoredLocalSources.insert(entry.address)
                subscriptionErrors[entry.address] = nil
                if case .migrate = policy, let cached { migrateLocalSubscription(entry, cached: cached) }
            case .reload:
                owned.append(entry)
            }
        }
        let missing = active.filter { documents[$0.address] == nil && URL(string: $0.address)?.host()?.lowercased() != "sources.yingxia.invalid" }
        guard !importing, !restoringBackup, !backupRecoveryRequired, !owned.isEmpty || !missing.isEmpty else { return }
        importing = true
        defer { importing = false }
        for entry in owned {
            restoredLocalSources.insert(entry.address)
            do {
                let value = try await LocalSourceLibrary.shared.storedSubscription(address: entry.address, http: http)
                try Task.checkCancellation()
                if subscriptions.contains(where: { $0.address == entry.address && $0.enabled }) { keep(value, for: entry) }
            } catch { subscriptionErrors[entry.address] = error.localizedDescription }
        }
        if !owned.isEmpty { rebuildSubscription(resetting: false) }
        if !missing.isEmpty { await fetch(missing) }
    }

    private func migrateLocalSubscription(_ entry: SubscriptionEntry, cached: Subscription) {
        guard localSourceMigrationTasks[entry.address] == nil else { return }
        let generation = subscriptionStartupID, http = http, request = UUID()
        let task = Task { [weak self] in
            defer {
                if self?.localSourceMigrationTasks[entry.address]?.id == request {
                    self?.localSourceMigrationTasks[entry.address] = nil
                }
            }
            let result: Result<Subscription, Error>
            do { result = .success(try await LocalSourceLibrary.shared.storedSubscription(address: entry.address, http: http)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled, generation == self.subscriptionStartupID,
                  self.localSourceMigrationTasks[entry.address]?.id == request,
                  !self.importing, !self.restoringBackup, !self.backupRecoveryRequired,
                  self.subscriptions.contains(where: { $0.address == entry.address && $0.enabled }),
                  let current = self.documents[entry.address],
                  current.origin == cached.origin, current.importedAt == cached.importedAt,
                  current.raw == cached.raw else { return }
            switch result {
            case .success(let value):
                self.keep(value, for: entry)
                self.rebuildSubscription(resetting: false)
            case .failure(let error):
                self.subscriptionErrors[entry.address] = error.localizedDescription
            }
        }
        localSourceMigrationTasks[entry.address] = (request, task)
    }
    /// Start only after the transaction releases its gates. Saved remote links
    /// become usable catalogs independently of automatic-update preferences;
    /// a network failure stays on that source and cannot undo a valid restore.
    func hydrateRestoredSubscriptions(_ categories: Set<LocalBackupCategory>) async {
        var groups = Set<LocalSourceGroup>()
        if categories.contains(.sources) { groups.insert(.subscription) }
        if categories.contains(.python) { groups.insert(.python) }
        guard !groups.isEmpty else { return }
        // Finishing the transaction may also release a user-enabled automatic
        // update. Let its import ownership finish before hydrating Python too.
        await subscriptionUpdateTask?.value
        guard !Task.isCancelled else { return }
        await restoreSubscription(selecting: groups)
    }
    func scheduleBackupSourceActivation(_ categories: Set<LocalBackupCategory>) {
        guard !categories.isDisjoint(with: [.sources, .python]) else { return }
        backupSourceActivationTask?.cancel()
        let request = UUID(); backupSourceActivationID = request
        backupSourceActivationTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.backupSourceActivationID == request { self.backupSourceActivationTask = nil } }
            await self.hydrateRestoredSubscriptions(categories)
        }
    }
    @PerceptionIgnored private var managedSubscriptionsCache: (entries: [SubscriptionEntry], groups: [String: LocalSourceGroup], rows: [LocalSourceGroup: [SubscriptionEntry]])?
    @PerceptionIgnored var localHomeSourcesCache: (revision: UInt64, hiddenRevision: Int, orderRevision: Int, groups: [LocalSourceGroup: [Site]])?
    var localSourceMembershipRevision: UInt64 { historySourcesRevision }
    func managedSubscriptions(in group: LocalSourceGroup) -> [SubscriptionEntry] {
        // The panel reads the same rows for its menu, title and configuration
        // button. Exact snapshots retain names/order/enabled flags across reads.
        if let cached = managedSubscriptionsCache,
           cached.entries == subscriptions, cached.groups == localSourceGroups { return cached.rows[group] ?? [] }
        var rows: [LocalSourceGroup: [SubscriptionEntry]] = [:]
        for entry in subscriptions {
            rows[localSourceGroups[entry.address] ?? .subscription, default: []].append(entry)
        }
        managedSubscriptionsCache = (subscriptions, localSourceGroups, rows)
        return rows[group] ?? []
    }
    /// The app marks readiness only after backup recovery and local adapter restoration.
    /// Scene callbacks before that point remember foreground state without starting I/O.
    func startSubscriptionUpdates() {
        subscriptionUpdatesReady = true
        requestAutomaticSubscriptionUpdate()
    }
    func subscriptionUpdateForegroundChanged(_ foreground: Bool) {
        subscriptionUpdatesForeground = foreground
        if foreground { subscriptionUpdateSchedule.enterForeground(); requestAutomaticSubscriptionUpdate() }
        else { subscriptionUpdateSchedule.leaveForeground() }
    }
    private func requestAutomaticSubscriptionUpdate() {
        guard subscriptionUpdatesReady, subscriptionUpdatesForeground, subscriptionAutoUpdateEnabled else { return }
        subscriptionUpdateRequested = true
        guard !importing, !restoringBackup, !backupRecoveryRequired, subscriptionUpdateTask == nil else { return }
        subscriptionUpdateTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.subscriptionUpdateRequested = false
                await self.checkAutomaticSubscriptionUpdates()
            } while self.subscriptionUpdateRequested && self.subscriptionUpdatesForeground && self.subscriptionAutoUpdateEnabled
                && !self.importing && !self.restoringBackup && !self.backupRecoveryRequired
            self.subscriptionUpdateTask = nil
        }
    }
    private func checkAutomaticSubscriptionUpdates() async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard subscriptionUpdatesReady, subscriptionUpdatesForeground, subscriptionAutoUpdateEnabled,
              !importing, !restoringBackup, !backupRecoveryRequired else { return }
        importing = true
        defer { importing = false }
        let owned: [LocalSourceRecord]
        do { owned = try await LocalSourceLibrary.shared.records() }
        catch {
            Diagnostics.shared.failure("subscription", "automatic update source index", error)
            return
        }
        let eligible = managedSubscriptions(in: .subscription).filter { entry in
            guard entry.enabled, let url = URL(string: entry.address),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !ImportedFiles.isImported(entry.address) else { return false }
            if url.host()?.lowercased() == "sources.yingxia.invalid" {
                guard let record = owned.first(where: { $0.address.absoluteString == entry.address }) else { return false }
                return record.group == .subscription && !record.input.isEmpty
                    && record.input.allSatisfy { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
            }
            return true
        }
        var changed = false
        for entry in eligible {
            guard subscriptionUpdatesForeground, subscriptionAutoUpdateEnabled, !restoringBackup, !backupRecoveryRequired,
                  subscriptions.contains(where: { $0.address == entry.address && $0.enabled }),
                  let check = subscriptionUpdateSchedule.begin(address: entry.address, frequency: subscriptionUpdateFrequency) else { continue }
            var succeeded = false
            defer { subscriptionUpdateSchedule.complete(check, succeeded: succeeded) }
            do {
                if URL(string: entry.address)?.host()?.lowercased() == "sources.yingxia.invalid" {
                    let prepared = try await LocalSourceLibrary.shared.refreshIfChanged(address: entry.address, http: http)
                    if let prepared {
                        let values = try await prepared.subscriptions(http: http)
                        guard subscriptionAutoUpdateEnabled, !restoringBackup,
                              subscriptions.contains(where: { $0.address == entry.address && $0.enabled }),
                              let index = prepared.records.firstIndex(where: { $0.address.absoluteString == entry.address }) else { continue }
                        try await LocalSourceLibrary.shared.commit(prepared)
                        guard subscriptions.contains(where: { $0.address == entry.address && $0.enabled }) else { continue }
                        keep(values[index], for: entry); changed = true
                    }
                } else {
                    let result = try await http.subscriptionUpdate(WebAddress.resolve(entry.address), previous: documents[entry.address],
                                                                   fingerprint: subscriptionUpdateFingerprints[entry.address])
                    guard subscriptionAutoUpdateEnabled, !restoringBackup,
                          subscriptions.contains(where: { $0.address == entry.address && $0.enabled }) else { continue }
                    if let value = result.subscription { keep(value, for: entry); changed = true }
                    subscriptionUpdateFingerprints[entry.address] = result.fingerprint
                    saveSubscriptionUpdateFingerprints()
                }
                subscriptionErrors[entry.address] = nil
                succeeded = true
            } catch {
                guard subscriptions.contains(where: { $0.address == entry.address && $0.enabled }) else { continue }
                subscriptionErrors[entry.address] = error.localizedDescription
                Diagnostics.shared.failure("subscription", "automatic update host=\(URL(string: entry.address)?.host() ?? "-")", error)
            }
        }
        if changed { rebuildSubscription() }
    }
    private func saveSubscriptionUpdateFingerprints() {
        guard persistsChanges else { return }
        defaults.set(try? JSONEncoder().encode(subscriptionUpdateFingerprints), forKey: "local.subscription.autoUpdate.fingerprints")
    }
    func importLocalSources(_ urls: [URL], group: LocalSourceGroup, containingFolder: URL? = nil, name: String? = nil,
                            importingCopy: Bool = false) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard !importing else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        do {
            notice = try await saveLocalSources(urls, group: group, containingFolder: containingFolder,
                                              name: name, importingCopy: importingCopy)
        } catch { importError = error.localizedDescription }
    }
    /// A file selection owns the source mutation lock until every item and its
    /// provider lease have finished. Per-file unlocks schedule automatic updates
    /// that would otherwise race the next file's asynchronous validation.
    func importLocalDocuments(_ selection: LocalDocumentSelection, group: LocalSourceGroup, name: String? = nil,
                              progress: (Int, Int, String) -> Void = { _, _, _ in }) async -> LocalDocumentBatchReport {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !importing, !restoringBackup, !backupRecoveryRequired else {
            return await selection.importDocuments(progress: progress) { _, _ in
                throw TVError.unsupported("另一个来源正在导入或更新，请稍后重试此文件")
            }
        }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        let proposedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return await selection.importDocuments(progress: progress) { _, url in
            let title = selection.urls.count > 1 && !proposedName.isEmpty
                ? proposedName + " · " + url.deletingPathExtension().lastPathComponent : proposedName
            return try await saveLocalSources([url], group: group, name: title, importingCopy: true)
        }
    }
    /// Copied imports have no remote origin to refresh. Legacy bookmarks also
    /// use Files now, so Update never needs another containing-folder grant.
    func sourceUpdateRequiresFile(_ entry: SubscriptionEntry) async throws -> Bool {
        guard let url = URL(string: entry.address) else { throw TVError.invalidURL }
        if ImportedFiles.isImported(entry.address) { return true }
        guard url.host()?.lowercased() == "sources.yingxia.invalid" else { return false }
        guard let record = try await LocalSourceLibrary.shared.records().first(where: { $0.address.absoluteString == entry.address }) else {
            throw TVError.unsupported("此设备没有接口文件，请重新导入")
        }
        return record.input.isEmpty || record.input.contains(where: \.isFileURL)
    }
    /// Replace exactly one existing entry. Name, ordering and activation belong
    /// to that entry; unlike an Add operation, an update must not change them.
    func replaceLocalDocuments(_ selection: LocalDocumentSelection, entry: SubscriptionEntry) async throws -> String {
        defer { selection.release() }
        await loadSavedSubscriptions()
        try Task.checkCancellation()
        guard !importing, !restoringBackup, !backupRecoveryRequired else {
            throw TVError.unsupported("另一个来源正在导入或更新，请稍后重试此文件")
        }
        guard subscriptions.contains(where: { $0.address == entry.address }) else {
            throw TVError.unsupported("此来源已不存在，请重新选择要更新的来源")
        }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        try Task.checkCancellation()
        try await selection.validateKind()
        if ImportedFiles.isImported(entry.address) {
            guard selection.urls.count == 1, let file = selection.urls.first,
                  !["zip", "md5"].contains(file.pathExtension.lowercased()), let origin = URL(string: entry.address) else {
                throw TVError.unsupported("此旧版单文件来源请选择更新后的 JSON 或脚本文件；保留原有版本")
            }
            let data = try await selection.readData(maxBytes: 20_000_000)
            let value = try await Subscription.parse(data, origin: origin).sniffingScripts(http: http)
            try Task.checkCancellation()
            guard subscriptions.contains(where: { $0.address == entry.address }), !restoringBackup else { throw CancellationError() }
            try ImportedFiles.replace(data, at: entry.address)
            await ScriptRuntime.shared.invalidateImportedFile(entry.address)
            keep(value, for: entry)
        } else {
            let prepared = try await LocalSourceLibrary.shared.prepareReplacement(selection.urls, address: entry.address, http: http)
            do {
                try Task.checkCancellation()
                let copies = try await prepared.subscriptions(http: http)
                try Task.checkCancellation()
                guard subscriptions.contains(where: { $0.address == entry.address }), !restoringBackup,
                      prepared.records.count == 1, prepared.records[0].address.absoluteString == entry.address,
                      copies.count == 1 else { throw CancellationError() }
                try await LocalSourceLibrary.shared.commit(prepared)
                keep(copies[0], for: entry)
            } catch {
                do { try await LocalSourceLibrary.shared.discard(prepared) }
                catch { Diagnostics.shared.failure("imports", "discard uncommitted replacement files", error) }
                throw error
            }
        }
        saveSubscriptionList(); rebuildSubscription()
        return "已更新“\(entry.title)”"
    }
    /// Both public entry points already own importing. Failures propagate to the
    /// individual caller, without another task's mutable error/notice fields.
    private func saveLocalSources(_ urls: [URL], group: LocalSourceGroup, containingFolder: URL? = nil,
                                  name: String? = nil, importingCopy: Bool) async throws -> String {
        try Task.checkCancellation()
        let scoped = (urls + (containingFolder.map { [$0] } ?? [])).filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let prepared = try await LocalSourceLibrary.shared.prepare(urls, group: group, http: http, containingFolder: containingFolder,
                                                                   name: name, importingCopy: importingCopy)
        let copies: [Subscription]
        do {
            try Task.checkCancellation()
            copies = try await prepared.subscriptions(http: http)
            try Task.checkCancellation()
            try await LocalSourceLibrary.shared.commit(prepared)
        } catch {
            do { try await LocalSourceLibrary.shared.discard(prepared) }
            catch { Diagnostics.shared.failure("imports", "discard uncommitted source files", error) }
            throw error
        }
        for (record, copy) in zip(prepared.records, copies) {
            let entry = SubscriptionEntry(address: record.address.absoluteString, name: record.name, enabled: false)
            if let index = subscriptions.firstIndex(where: { $0.address == entry.address }) {
                subscriptions[index].name = record.name
            } else { subscriptions.append(entry) }
            localSourceGroups[entry.address] = group
            keep(copy, for: entry)
        }
        let enabled = group == .python ? prepared.records : Array(prepared.records.prefix(1))
        for record in enabled {
            subscriptions = LocalSourcePolicy.setting(record.address.absoluteString, enabled: true, in: subscriptions, groups: localSourceGroups)
        }
        saveSubscriptionList(); rebuildSubscription()
        return "已导入 \(copies.reduce(0) { $0 + $1.sites.count }) 个来源"
    }
    func importSourceAddresses(_ text: String, group: LocalSourceGroup, name: String? = nil) async {
        let addresses = text.split(whereSeparator: { $0.isNewline }).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !addresses.isEmpty else { return }
        if group == .python {
            do { await importLocalSources(try addresses.map { try WebAddress.resolve($0) }, group: group, name: name) }
            catch { importError = error.localizedDescription }
        } else {
            for address in addresses {
                do {
                    let url = try WebAddress.resolve(address)
                    if url.pathExtension.lowercased() == "md5" || url.lastPathComponent == "index.js" {
                        await importLocalSources([url], group: group, name: name)
                    } else { await importSubscription(address: address, name: name) }
                } catch { importError = error.localizedDescription }
                if importError != nil { break }
            }
        }
    }
    func refreshSourceGroup(_ group: LocalSourceGroup) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard !importing else { return }
        importing = true; importError = nil
        defer { importing = false }
        let entries = managedSubscriptions(in: group).filter(\.enabled)
        await fetch(entries)
        let failures = entries.compactMap { entry in subscriptionErrors[entry.address].map { entry.title + "：" + $0 } }
        importError = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }
    func refreshSource(_ entry: SubscriptionEntry) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard !importing else { return }
        importing = true; importError = nil
        defer { importing = false }
        await fetch([entry])
        importError = subscriptionErrors[entry.address]
    }
    func moveManagedSubscription(_ entry: SubscriptionEntry, by offset: Int) {
        guard !restoringBackup, !importing, offset != 0 else { return }
        let group = localSourceGroups[entry.address] ?? .subscription
        var shown = managedSubscriptions(in: group)
        guard let index = shown.firstIndex(where: { $0.address == entry.address }),
              offset >= -index, offset < shown.count - index else { return }
        let moved = shown.remove(at: index)
        shown.insert(moved, at: index + offset)
        let addresses = Set(shown.map(\.address))
        var next = shown.makeIterator()
        // Preserve every other group's slots and all enabled/selection metadata.
        for slot in subscriptions.indices where addresses.contains(subscriptions[slot].address) {
            subscriptions[slot] = next.next()!
        }
        saveSubscriptionList(); rebuildSubscription()
    }
    func moveManagedSubscription(_ address: String, onto target: String) {
        let group = localSourceGroups[address] ?? .subscription
        let shown = managedSubscriptions(in: group)
        guard let from = shown.firstIndex(where: { $0.address == address }),
              let to = shown.firstIndex(where: { $0.address == target }) else { return }
        moveManagedSubscription(shown[from], by: to - from)
    }
    /// Adds the typed address, or refreshes it when it is already in the list. A directory (多仓)
    /// adds every subscription it lists, switched off, for the viewer to choose from.
    /// `address` is one typed in Settings, or one a link or a file handed over; `name` labels it the way a
    /// typed name does, and stays empty for a file.
    func importSubscription(address: String? = nil, name: String? = nil) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        let proposed = address ?? subscriptionAddress
        if let url = try? WebAddress.resolve(proposed), url.pathExtension.lowercased() == "py" || url.pathExtension.lowercased() == "md5" || url.lastPathComponent == "index.js" {
            await importLocalSources([url], group: url.pathExtension.lowercased() == "py" ? .python : .subscription, name: name)
            return
        }
        guard !importing else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        let typed = (address ?? subscriptionAddress).trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let url = try WebAddress.resolve(typed)
            switch try await http.subscriptionImport(url) {
            case .subscription(let value):
                let typedName = (address == nil ? subscriptionName : (name ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
                let previousName = subscriptions.first { $0.address == url.absoluteString }?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = typedName.isEmpty ? (previousName.isEmpty ? LocalSourcePolicy.name(for: url) : previousName) : typedName
                let entry = SubscriptionEntry(address: url.absoluteString, name: title)
                if let index = subscriptions.firstIndex(where: { $0.address == entry.address }) {
                    subscriptions[index].enabled = true
                    if !title.isEmpty { subscriptions[index].name = title }
                } else { subscriptions.append(entry) }
                localSourceGroups[entry.address] = .subscription
                subscriptions = LocalSourcePolicy.setting(entry.address, enabled: true, in: subscriptions, groups: localSourceGroups)
                keep(value, for: entry)
                if persistsChanges { defaults.set(url.absoluteString, forKey: "subscriptionAddress") }
                notice = L10n.text("Imported sources: %lld · Live playlists: %lld", value.sites.count, value.lives.count)
            case .directory(let entries):
                let added = entries.filter { entry in !subscriptions.contains { $0.address == entry.address } }
                subscriptions += added
                notice = L10n.text("This address lists %lld subscriptions. They were added switched off; turn on the ones you want.", added.count)
            case .comicSources(let count):
                // Comic source lists feed Manga (and show it); they are listed under Subscriptions too.
                MangaStore.shared.addRepository(url)
                notice = L10n.text("Added a Venera comic source list (%lld sources). Choose the ones to install in Comic Sources.", count)
            case .alist(let servers):
                // AList servers are browsed in Cloud Files, not merged as sources.
                let saved = try AListServers.add(servers)
                notice = saved.count == 1 ? L10n.text("Added the AList server %@. Browse it in Cloud Files.", saved[0].name)
                    : L10n.text("Added %lld AList servers. Browse them in Cloud Files.", saved.count)
            }
            if address == nil { subscriptionAddress = ""; subscriptionName = "" }
            saveSubscriptionList()
            rebuildSubscription()
        } catch {
            Diagnostics.shared.failure("subscription", "import host=\((try? WebAddress.resolve(typed))?.host() ?? "-")", error)
            importError = L10n.text("Import failed: %@", error.localizedDescription)
        }
    }
    /// Adds a subscription, or one spider script, from a file the viewer picked. The file is copied
    /// into the app (see `ImportedFiles`) and then added like an address.
    func importSubscriptionFile(_ file: URL) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        if ["py", "zip", "md5"].contains(file.pathExtension.lowercased()) || file.lastPathComponent == "index.js" || (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            await importLocalSources([file], group: file.pathExtension.lowercased() == "py" ? .python : .subscription)
            return
        }
        let scoped = file.startAccessingSecurityScopedResource()
        let copied = Result { try ImportedFiles.add(file) }
        if scoped { file.stopAccessingSecurityScopedResource() }
        guard case .success(let url) = copied else {
            if case .failure(let error) = copied { importError = L10n.text("Import failed: %@", error.localizedDescription) }
            return
        }
        let address = url.absoluteString, known = subscriptions.contains { $0.address == address }
        await importSubscription(address: address)
        // A file that added no subscription of its own leaves no copy behind.
        if !known, !subscriptions.contains(where: { $0.address == address }) { ImportedFiles.remove(address) }
    }
    /// Fetches every enabled subscription again; one that fails keeps its last good copy.
    func refreshSubscriptions() async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard !importing else { return }
        importing = true; importError = nil; notice = nil
        defer { importing = false }
        await fetch(subscriptions.filter(\.enabled))
        refreshCloudSources(force: true)
        let failed = subscriptions.filter { $0.enabled && subscriptionErrors[$0.address] != nil }.count
        if failed > 0 { notice = L10n.text("%lld subscriptions could not be refreshed; their last copies stay in use.", failed) }
    }
    func setSubscription(_ entry: SubscriptionEntry, enabled: Bool) async {
        await loadSavedSubscriptions()
        guard !Task.isCancelled, !restoringBackup, !backupRecoveryRequired else { return }
        guard !importing, subscriptions.contains(where: { $0.address == entry.address }) else { return }
        if enabled, documents[entry.address] == nil {
            importing = true
            defer { importing = false }
            do {
                let value: Subscription
                if URL(string: entry.address)?.host()?.lowercased() == "sources.yingxia.invalid" {
                    value = try await LocalSourceLibrary.shared.storedSubscription(address: entry.address, http: http)
                } else {
                    guard case .subscription(let loaded) = try await http.subscriptionImport(WebAddress.resolve(entry.address)) else {
                        throw TVError.unsupported("此地址没有可启用的订阅内容，请先更新来源")
                    }
                    value = loaded
                }
                guard subscriptions.contains(where: { $0.address == entry.address }) else { return }
                keep(value, for: entry)
            } catch {
                subscriptionErrors[entry.address] = error.localizedDescription
                return
            }
        }
        subscriptions = LocalSourcePolicy.setting(entry.address, enabled: enabled, in: subscriptions, groups: localSourceGroups)
        saveSubscriptionList()
        rebuildSubscription()
    }
    /// Names a subscription in Settings and Sources; an empty name shows where it lives again.
    func renameSubscription(_ entry: SubscriptionEntry, to name: String) {
        guard !restoringBackup else { return }
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }), subscriptions[index].name != name else { return }
        subscriptions[index].name = name
        saveSubscriptionList()
    }
    func removeSubscription(_ entry: SubscriptionEntry) { removeSubscriptions([entry.address]) }
    /// Removes several subscriptions and their saved copies, then merges what is left once.
    func removeSubscriptions(_ addresses: Set<String>) {
        guard !restoringBackup, !importing else { return }
        let removed = subscriptions.filter { addresses.contains($0.address) }
        guard !removed.isEmpty else { return }
        subscriptions.removeAll { addresses.contains($0.address) }
        for entry in removed {
            if subscriptionStartupInput != nil { subscriptionStartupExcluded.insert(entry.address) }
            retireLegacySubscription(entry.address)
            documents[entry.address] = nil; subscriptionErrors[entry.address] = nil
            localSourceGroups[entry.address] = nil
            subscriptionUpdateFingerprints[entry.address] = nil
            subscriptionUpdateSchedule.forget(entry.address)
            Task { try? await LocalSourceLibrary.shared.remove(address: entry.address) }
            if persistsChanges { try? FileManager.default.removeItem(at: Self.file(for: entry)); ImportedFiles.remove(entry.address) }
        }
        saveSubscriptionList()
        saveSubscriptionUpdateFingerprints()
        rebuildSubscription()
    }
    /// Moves a subscription one place up (-1) or down (1); earlier subscriptions win duplicate sources.
    func moveSubscription(_ entry: SubscriptionEntry, by offset: Int) {
        guard !restoringBackup else { return }
        guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }),
              subscriptions.indices.contains(index + offset) else { return }
        subscriptions.swapAt(index, index + offset)
        saveSubscriptionList()
        rebuildSubscription()
    }
    func moveSourceGroup(_ address: String, onto target: String, includeHidden: Bool) {
        guard !restoringBackup else { return }
        let shown = sourceGroups(includeHidden: includeHidden).compactMap { group -> String? in
            guard case .subscription(let value) = group.kind else { return nil }
            return value
        }
        let next = SubscriptionOrder.moving(address, onto: target, in: shown)
        guard next != shown else { return }
        subscriptions = SubscriptionOrder.applying(displayed: next, to: subscriptions)
        saveSubscriptionList()
        rebuildSubscription()
    }

    /// Fetches subscriptions side by side, keeps what arrives, and shows the merged result. A
    /// subscription that turns out to be a directory is replaced by the ones it lists, switched off.
    private func fetch(_ entries: [SubscriptionEntry]) async {
        let http = http
        let owned = entries.filter { URL(string: $0.address)?.host() == "sources.yingxia.invalid" }
        for entry in owned {
            do {
                let prepared = try await LocalSourceLibrary.shared.refresh(address: entry.address, http: http)
                let values = try await prepared.subscriptions(http: http)
                guard let record = prepared.records.firstIndex(where: { $0.address.absoluteString == entry.address }) else { continue }
                try await LocalSourceLibrary.shared.commit(prepared)
                // A removal while this request ran must not resurrect the source.
                if subscriptions.contains(where: { $0.address == entry.address }) { keep(values[record], for: entry) }
            } catch { subscriptionErrors[entry.address] = error.localizedDescription }
        }
        let remoteEntries = entries.filter { URL(string: $0.address)?.host() != "sources.yingxia.invalid" }
        let results = await withTaskGroup(of: (SubscriptionEntry, Result<SubscriptionImport, any Error>).self) { group in
            for entry in remoteEntries {
                group.addTask {
                    do { return (entry, .success(try await http.subscriptionImport(WebAddress.resolve(entry.address)))) }
                    catch { return (entry, .failure(error)) }
                }
            }
            var all: [(SubscriptionEntry, Result<SubscriptionImport, any Error>)] = []
            for await result in group { all.append(result) }
            return all
        }
        for (entry, result) in results {
            switch result {
            case .success(.subscription(let value)): keep(value, for: entry)
            case .success(.directory(let listed)):
                guard let index = subscriptions.firstIndex(where: { $0.address == entry.address }) else { continue }
                let known = Set(subscriptions.map(\.address))
                subscriptions.replaceSubrange(index...index, with: listed.filter { !known.contains($0.address) })
            case .success(.comicSources):
                subscriptionErrors[entry.address] = L10n.text("This address is now a comic source list. Add it again to use it for Manga.")
            case .success(.alist):
                subscriptionErrors[entry.address] = L10n.text("This address is now an AList server. Add it again to browse it in Cloud Files.")
            case .failure(let error):
                Diagnostics.shared.failure("subscription", "refresh host=\(URL(string: entry.address)?.host() ?? "-")", error)
                subscriptionErrors[entry.address] = error.localizedDescription
            }
        }
        saveSubscriptionList()
        rebuildSubscription()
    }
    private func keep(_ value: Subscription, for entry: SubscriptionEntry) {
        if subscriptionStartupInput != nil { subscriptionStartupExcluded.insert(entry.address) }
        documents[entry.address] = value
        // A manual import/refresh changes the baseline too. Establish its raw MD5
        // on the next check instead of comparing against an older document's hash.
        if subscriptionUpdateFingerprints.removeValue(forKey: entry.address) != nil { saveSubscriptionUpdateFingerprints() }
        subscriptionErrors[entry.address] = nil
        if persistsChanges, let data = try? JSONEncoder().encode(value) {
            do { try Self.save(data, to: Self.file(for: entry)); retireLegacySubscription(entry.address) }
            catch { }
        }
    }
    private func saveSubscriptionList() {
        guard persistsChanges else { return }
        defaults.set(try? JSONEncoder().encode(subscriptions), forKey: "subscriptions")
        defaults.set(try? JSONEncoder().encode(localSourceGroups), forKey: "localSourceGroups")
        cloudSync?.changed("subscriptions")
    }
    /// Restored code is indexed but stays inactive until explicitly enabled.
    /// Keeping prior cached documents allows an undo without network or scripts.
    func applyBackupSubscriptions(_ incoming: [SubscriptionEntry], groups: [String: LocalSourceGroup], replacing: Bool, activate: Bool = false,
                                  restoredDocuments: [String: Subscription]? = nil) throws {
        invalidateSavedSubscriptions()
        var next = replacing ? [] : subscriptions
        for var entry in incoming {
            if !activate { entry.enabled = false }
            if let index = next.firstIndex(where: { $0.address == entry.address }) {
                if replacing || activate { next[index] = entry }
            } else { next.append(entry) }
        }
        var nextGroups = replacing ? [:] : localSourceGroups
        for entry in incoming { nextGroups[entry.address] = groups[entry.address] ?? .subscription }
        if let restoredDocuments {
            for entry in incoming {
                if let document = restoredDocuments[entry.address] { try Self.save(JSONEncoder().encode(document), to: Self.file(for: entry)) }
                else if FileManager.default.fileExists(atPath: Self.file(for: entry).path) { try FileManager.default.removeItem(at: Self.file(for: entry)) }
            }
        } else if replacing && !activate {
            for entry in incoming where FileManager.default.fileExists(atPath: Self.file(for: entry).path) {
                try FileManager.default.removeItem(at: Self.file(for: entry))
            }
        }
        next = LocalSourcePolicy.normalized(next, groups: nextGroups)
        let data = try JSONEncoder().encode(next), groupData = try JSONEncoder().encode(nextGroups)
        defaults.set(data, forKey: "subscriptions"); defaults.set(groupData, forKey: "localSourceGroups")
        if let pending = defaults.string(forKey: "local.subscription.pendingLegacyAddress"),
           replacing || incoming.contains(where: { $0.address == pending }) {
            retireLegacySubscription(pending)
        }
        subscriptions = next; localSourceGroups = nextGroups
        if let restoredDocuments { documents = restoredDocuments }
        else if replacing && !activate {
            for entry in incoming { documents[entry.address] = nil; subscriptionErrors[entry.address] = nil }
        } else if activate {
            for entry in incoming where documents[entry.address] == nil {
                if let data = try? Data(contentsOf: Self.file(for: entry)), let copy = try? JSONDecoder().decode(Subscription.self, from: data) { documents[entry.address] = copy }
            }
        }
        // Restore/undo replaces documents outside keep(_:for:). Their MD5 baselines
        // belong to the replaced snapshots, including values persisted before undo.
        subscriptionUpdateFingerprints.removeAll()
        saveSubscriptionUpdateFingerprints()
        rebuildSubscription()
        cloudSync?.changed("subscriptions")
    }
    func stopForBackupRestore() {
        invalidateSavedSubscriptions()
        playbackCatalogCache.cancelPending()
        cancelResume(); cancelEpisodeSelection(); music.stop(); playing = nil
        localReading?.close(); localReading = nil
        #if os(iOS)
        PlaybackSession.current?.stop()
        #endif
    }
    /// Called with the coordinator's write/sync gates held, before either a
    /// snapshot or file replacement. Drain owners before touching their files.
    func prepareForBackupMigration(_ categories: Set<LocalBackupCategory>) async throws {
        await loadSavedSubscriptions()
        try Task.checkCancellation()
        if categories.contains(.telegram) { TelegramLibrary.shared.prepareForBackupMigration() }
        let update = subscriptionUpdateTask, cloud = cloudFetch
        let activation = backupSourceActivationTask
        let resume = resumeTask, episode = episodeTask
        subscriptionUpdateRequested = false
        update?.cancel(); cloud?.cancel(); activation?.cancel()
        stopForBackupRestore()
        searchModel.reset(); recommendationModel.reset()
        if categories.isDisjoint(with: [.music, .accounts]) { musicSearch.clear() }
        await update?.value; await cloud?.value; await activation?.value
        await resume?.value; await episode?.value
        await playbackCatalogCache.flush()
        subscriptionUpdateTask = nil; cloudFetch = nil; backupSourceActivationTask = nil
        // The cancelled subscription task's defer may have cleared importing.
        if restoringBackup { importing = true }
        guard await playbackHistory.flushPersistence() else {
            throw NSError(domain: "LocalBackup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: playbackHistory.persistenceError ?? "观看记录尚未写入存储，请稍后重试。"])
        }
        if categories.contains(.tmdb) {
            await TMDBMatchStore.shared.prepareForBackupRestore()
            await PlaybackTitleArtwork.shared.prepareForBackupRestore()
        }
        if !categories.isDisjoint(with: [.music, .accounts]) {
            await musicSearch.prepareForBackupRestore()
            await musicBrowse.prepareForBackupRestore()
            await LXSourceLibrary.shared.prepareForBackupRestore()
            await MusicExtensionLibrary.shared.prepareForBackupRestore()
        }
        if categories.contains(.music) {
            MusicLibrary.shared.prepareForBackupRestore()
            await MusicDownloadLibrary.shared.prepareForBackupRestore()
        }
        if !categories.isDisjoint(with: [.reading, .accounts]) {
            NovelStore.shared.prepareForBackupMigration()
            guard await NovelLibrary.prepareForBackupRestore() else {
                throw NSError(domain: "LocalBackup", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "阅读进度尚未写入存储，请稍后重试。"])
            }
            await NovelSources.shared.prepareForBackupMigration()
            await NovelRuntime.shared.prepareForBackupMigration()
            await NovelBooks.shared.prepareForBackupMigration()
        }
        if !categories.isDisjoint(with: [.manga, .accounts]) {
            MangaStore.shared.prepareForBackupMigration()
            guard await MangaLibrary.prepareForBackupRestore() else {
                throw NSError(domain: "LocalBackup", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "漫画进度尚未写入存储，请稍后重试。"])
            }
            await MangaSources.shared.invalidateForBackupRestore()
        }
        if !categories.isDisjoint(with: [.sources, .python, .accounts]) {
            await ScriptRuntime.shared.prepareForBackupRestore()
        }
        #if os(iOS) || os(tvOS)
        if !categories.isDisjoint(with: [.sources, .python, .accounts, .onlineSubtitles, .danmaku, .telegram]) {
            try await EmbeddedNodeHost.shared.prepareForBackupRestore()
        }
        if !categories.isDisjoint(with: [.sources, .python, .accounts]) {
            try await EmbeddedPythonHost.shared.prepareForBackupRestore()
        }
        #endif
        #if os(iOS)
        if categories.contains(.offlineModels) { await NativeLocalASRModels.shared.prepareForBackupRestore() }
        if !categories.isDisjoint(with: [.settings, .onlineSubtitles, .danmaku]) { PlayerFontLibrary.prepareForBackupRestore() }
        #endif
    }
    /// Re-read only selected local state. A valid restore must not depend on
    /// subscription credentials, network availability, or source execution.
    func reloadAfterBackupMigration(_ categories: Set<LocalBackupCategory>) async throws {
        try await LocalBackupReload.complete([
            { [self] in try reloadBackupPreferences(categories) },
            {
                if !categories.isDisjoint(with: [.reading, .accounts]) {
                    try await LocalBackupReload.complete([
                        { try await NovelSources.shared.reloadAfterBackupMigration() },
                        { await NovelRuntime.shared.reloadAfterBackupMigration() },
                        { await NovelBooks.shared.reloadAfterBackupMigration() },
                        { NovelLibrary.finishBackupRestore(); NovelStore.shared.reloadAfterBackupMigration() },
                    ])
                }
            },
            { if categories.contains(.tmdb) { try await TMDBMatchStore.shared.reloadAfterBackup() } },
            { [self] in
                if !categories.isDisjoint(with: [.manga, .accounts]) {
                    try await LocalBackupReload.complete([
                        { try await MangaSources.shared.reloadAfterBackup() },
                        { MangaLibrary.finishBackupRestore(); MangaStore.shared.reloadAfterBackup() },
                    ])
                }
                if !categories.isDisjoint(with: [.sources, .settings, .manga, .accounts]) {
                    MangaStore.shared.applyHiddenSources(hiddenSources)
                }
            },
            { [self] in
                if !categories.isDisjoint(with: [.music, .accounts]) {
                    await LXSourceLibrary.shared.reloadAfterBackup()
                    await MusicExtensionLibrary.shared.reloadAfterBackup()
                }
                if categories.contains(.music) {
                    MusicLibrary.shared.reloadAfterBackup()
                    await MusicDownloadLibrary.shared.reloadAfterBackup()
                    music.reloadPlaybackPreferencesAfterBackup()
                    musicSearch.reloadHistory()
                }
                if !categories.isDisjoint(with: [.music, .accounts]) {
                    musicSearch.clear(); musicSearch.refreshSources()
                    musicBrowse.resetAfterBackup()
                }
            },
            {
                #if os(iOS)
                if categories.contains(.offlineModels) { await NativeLocalASRModels.shared.reloadAfterBackup() }
                if !categories.isDisjoint(with: [.settings, .onlineSubtitles, .danmaku]) { PlayerFontLibrary.reloadAfterBackup() }
                #endif
            },
            {
                #if os(iOS) || os(tvOS)
                if !categories.isDisjoint(with: [.sources, .python, .accounts]) {
                    try await EmbeddedPythonHost.shared.reloadAfterBackup()
                }
                #endif
            },
            {
                #if os(iOS) || os(tvOS)
                if !categories.isDisjoint(with: [.sources, .python, .accounts, .onlineSubtitles, .danmaku, .telegram]) {
                    try await EmbeddedNodeHost.shared.reloadAfterBackup()
                }
                #endif
            },
            {
                if !categories.isDisjoint(with: [.sources, .python, .accounts]) {
                    await ScriptRuntime.shared.finishBackupRestore()
                }
            },
        ])
        if !categories.isDisjoint(with: [.sources, .python, .settings, .accounts]) { rebuildSubscription() }
        if !categories.isDisjoint(with: [.globalSearch, .sources, .python, .manga, .accounts]) {
            searchModel.reset(); recommendationModel.reset()
        }
        LocalBackupReload.post(categories)
    }
    private func reloadBackupPreferences(_ categories: Set<LocalBackupCategory>) throws {
        if !categories.isDisjoint(with: [.sources, .python]) {
            invalidateSavedSubscriptions()
            let decoder = JSONDecoder()
            let entries = try defaults.data(forKey: "subscriptions").map { try decoder.decode([SubscriptionEntry].self, from: $0) } ?? []
            let groups = try defaults.data(forKey: "localSourceGroups").map { try decoder.decode([String: LocalSourceGroup].self, from: $0) } ?? [:]
            subscriptions = LocalSourcePolicy.normalized(entries, groups: groups)
            localSourceGroups = groups
            var copies: [String: Subscription] = [:]
            for entry in subscriptions {
                if let data = try? Data(contentsOf: Self.file(for: entry)),
                   let value = try? decoder.decode(Subscription.self, from: data) { copies[entry.address] = value }
            }
            documents = copies
            for entry in subscriptions where categories.contains((groups[entry.address] ?? .subscription) == .python ? .python : .sources) {
                subscriptionErrors[entry.address] = nil; restoredLocalSources.remove(entry.address)
            }
        }
        if !categories.isDisjoint(with: [.settings, .sources, .python]) {
            subscriptionAutoUpdateEnabled = defaults.bool(forKey: SubscriptionUpdateFrequency.enabledKey)
            subscriptionUpdateFrequency = defaults.string(forKey: SubscriptionUpdateFrequency.frequencyKey)
                .flatMap(SubscriptionUpdateFrequency.init(rawValue:)) ?? .automatic
            subscriptionUpdateFingerprints = defaults.data(forKey: "local.subscription.autoUpdate.fingerprints")
                .flatMap { try? JSONDecoder().decode([String: SubscriptionUpdateFingerprint].self, from: $0) } ?? [:]
            subscriptionUpdateSchedule.reloadAfterBackup()
        }
        if categories.contains(.settings) {
            autoPlayNext = defaults.object(forKey: "autoPlayNextEpisode") as? Bool ?? true
        }
        if categories.contains(.telegram) { TelegramLibrary.shared.reload() }
        if categories.contains(.following) { followedShows.reload() }
        if !categories.isDisjoint(with: [.sources, .settings]) {
            hiddenSources.adopt(playbackDefaults.stringArray(forKey: "hiddenSources.v1") ?? [])
            sourceOrder.adopt(playbackDefaults.stringArray(forKey: "sourceOrder.v1") ?? [])
            let enabled = playbackDefaults.bool(forKey: "sourceOrder.enabled")
            if sourceOrder.enabled != enabled { sourceOrder.enabled = enabled }
        }
    }
    /// Favorites, Continue Watching, subscriptions and the viewer's hides and order follow them to their other
    /// devices. Continue Watching changes every few seconds while a video plays, so it waits longer between writes.
    private func setUpCloudSync() {
        guard let sync = cloudSync else { return }
        let favorites = favorites, history = playbackHistory, hidden = hiddenSources, order = sourceOrder
        let followed = followedShows
        sync.register("followedShows", current: { followed.syncValues }, apply: { followed.adopt($0) })
        followed.onChange = { sync.changed("followedShows") }
        sync.register("favorites", current: { favorites.syncValues }, apply: { favorites.adopt($0) })
        sync.register("history", delay: .seconds(30), current: { Dictionary(history.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { history.adopt($0.map(\.value)) })
        sync.register("subscriptions", current: { [weak self] in self?.syncedSubscriptions ?? [:] }, apply: { [weak self] in self?.adoptSubscriptions($0) })
        sync.register("hiddenSources", current: { Dictionary(hidden.savedKeys.map { ($0, true) }, uniquingKeysWith: { first, _ in first }) },
                      apply: { hidden.adopt($0.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }.map(\.id)) })
        sync.register("sourceOrder", current: { CloudSync.ranks(order.savedKeys) }, apply: { order.adopt(CloudSync.ordered($0)) })
        // Only "on" is an item: a new device's default (off) is no change, so it can't switch the order off everywhere.
        sync.register("sourceOrderOn", current: { order.enabled ? ["on": true] : [:] }, apply: { if order.enabled == $0.isEmpty { order.enabled = !$0.isEmpty } })
        favorites.onChange = { sync.changed("favorites") }
        history.onChange = { sync.changed("history") }
        hidden.onChange = { sync.changed("hiddenSources") }
        order.onChange = { sync.changed("sourceOrder"); sync.changed("sourceOrderOn") }
    }
    /// Hidden choices immediately reach the retained source stacks and any active search.
    private func sourceVisibilityChanged() {
        subscriptionRevision &+= 1
        searchModel.reset()
        recommendationModel.reset()
        MangaStore.shared.applyHiddenSources(hiddenSources)
    }

    private var syncedSubscriptions: [String: SyncedSubscription] {
        Dictionary(subscriptions.enumerated().map { ($0.element.address, SyncedSubscription(entry: $0.element, rank: $0.offset, group: localSourceGroups[$0.element.address] ?? .subscription)) },
                   uniquingKeysWith: { first, _ in first })
    }
    /// Subscriptions another device added, renamed, switched, moved or removed. A new one that is on loads.
    private func adoptSubscriptions(_ synced: [CloudSyncItem<SyncedSubscription>]) {
        guard !restoringBackup else { return }
        let ordered = synced.sorted { ($0.value.rank, $0.id) < ($1.value.rank, $1.id) }.map(\.value)
        let next = ordered.map(\.entry)
        var groups: [String: LocalSourceGroup] = [:]
        for value in ordered {
            let address = value.entry.address
            let sites = documents[address]?.sites ?? []
            let inferred: LocalSourceGroup = (!sites.isEmpty && sites.allSatisfy { $0.runtime == .python }) || URL(string: address)?.pathExtension.lowercased() == "py" ? .python : .subscription
            groups[address] = value.group ?? localSourceGroups[address] ?? inferred
        }
        let normalized = LocalSourcePolicy.normalized(next, groups: groups)
        guard normalized != subscriptions || groups != localSourceGroups else { return }
        let kept = Set(next.map(\.address))
        for entry in subscriptions where !kept.contains(entry.address) {
            if subscriptionStartupInput != nil { subscriptionStartupExcluded.insert(entry.address) }
            documents[entry.address] = nil; subscriptionErrors[entry.address] = nil
            try? FileManager.default.removeItem(at: Self.file(for: entry))
        }
        localSourceGroups = groups
        subscriptions = normalized
        saveSubscriptionList()
        rebuildSubscription()
        if subscriptions.contains(where: { $0.enabled && documents[$0.address] == nil }) { Task { await restoreSubscription() } }
    }
    /// Shows every enabled subscription that has a copy, merged in list order.
    private func rebuildSubscription(resetting: Bool = true,
                                     preparedCatalog: SubscriptionStartupSnapshot.PreparedCatalog? = nil) {
        if resetting { cancelResume(); searchModel.reset(); recommendationModel.reset() }
        let enabledDocuments: [Subscription]
        if let preparedCatalog { enabledDocuments = preparedCatalog.enabledDocuments }
        else {
            let orderedEntries = managedSubscriptions(in: .subscription) + managedSubscriptions(in: .python)
            let enabled = orderedEntries.filter(\.enabled).compactMap { documents[$0.address] }
            #if os(iOS)
            enabledDocuments = enabled.map(LocalEditionPolicy.importedCatalog)
            #else
            enabledDocuments = enabled
            #endif
        }
        let activeDanmakuSubscription = subscriptions.first {
            $0.enabled && localSourceGroups[$0.address] != .python
        }.flatMap { documents[$0.address] }
        CatPawDanmaku.configure(subscriptions: enabledDocuments, activeSubscription: activeDanmakuSubscription)
        if let preparedCatalog {
            #if os(iOS)
            subscription = preparedCatalog.merged
            #else
            subscription = preparedCatalog.merged?.withCloudSources(extrasUnlocked ? cloudDocument : nil)
            #endif
        } else { subscription = Subscription.merge(enabledDocuments)?.withCloudSources(extrasUnlocked ? cloudDocument : nil) }
        let owners = Dictionary(subscriptions.compactMap { entry -> (URL, String)? in
            guard let document = documents[entry.address] else { return nil }
            return (PlaybackHistoryContext.sourceIdentity(document.origin), localSourceGroups[entry.address] == .python ? "" : entry.address)
        }, uniquingKeysWith: { first, _ in first })
        playbackHistory.migrateLegacyScopes(owners)
        playbackHistory.recordingScope = historyScope ?? ""
        refreshCloudSources()
        if let subscription {
            Self.registerPlugins(subscription)
            hiddenSources.restoreBuiltIns(subscription.sites, origin: subscription.origin)
            hiddenSources.restoreAutoHidden(subscription.sites, origin: subscription.origin, health: .shared)
            #if os(iOS) || os(tvOS)
            // Converts the visible JAR sources' likely classes while the app sits idle (issue #274).
            let visible = subscription.sites.filter { !hiddenSources.contains($0, origin: subscription.origin) }
            let origin = subscription.origin, spider = subscription.spiderURL
            if !restoringBackup { Task { await PluginConversionAhead.shared.schedule(sites: visible, origin: origin, spider: spider) } }
            #endif
        }
    }
    /// Fetches Yingxia's own subscription while a subscription works: at once when there is no copy, else
    /// every ten minutes at most. A failed fetch keeps the last copy.
    private func refreshCloudSources(force: Bool = false) {
        guard !restoringBackup, !backupRecoveryRequired, extrasUnlocked, cloudFetch == nil else { return }
        if !force, cloudDocument != nil, let fetched = cloudFetchedAt, Date.now.timeIntervalSince(fetched) < 600 { return }
        let http = http, persists = persistsChanges
        cloudFetch = Task { [weak self] in
            let result: Result<Subscription, any Error>
            do { result = .success(try await CloudSources.fetch(http: http)) } catch { result = .failure(error) }
            guard let self else { return }
            self.cloudFetch = nil
            self.cloudFetchedAt = .now
            switch result {
            case .success(let document):
                if persists, let data = try? JSONEncoder().encode(document) { try? Self.save(data, to: Self.cloudFile) }
                CloudSources.current = document
                #if !os(iOS)
                let changed = (try? JSONEncoder().encode(document.raw)) != (try? JSONEncoder().encode(self.cloudDocument?.raw))
                #endif
                self.cloudDocument = document
                #if !os(iOS)
                if changed { self.rebuildSubscription() }
                #endif
            case .failure(let error):
                Diagnostics.shared.failure("subscription", "built-in sources", error)
            }
        }
    }
    private func refreshCloudFilesSources() {
        #if !os(iOS)
        guard let subscription, subscription.sites.filter(\.isCloudFiles) != CloudFilesSource.sites() else { return }
        rebuildSubscription()
        #endif
    }
    func searchVideos(_ title: String) {
        guard let config = subscription ?? LocalSearchManga.catalog ?? TelegramSource.searchCatalog else { return }
        let keyword = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        let old = defaults.data(forKey: "videoSearchHistory").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        defaults.set(try? JSONEncoder().encode(Array(([keyword] + old.filter { $0 != keyword }).prefix(20))), forKey: "videoSearchHistory")
        searchModel.search(keyword, config: config) { [hiddenSources] site in
            hiddenSources.contains(site, origin: config.origin)
        }
        section = .search
    }
    func toggleFavorite(_ channel: Channel) { favorites.toggle(.live(channel)) }
    func isFavorite(_ channel: Channel) -> Bool { favorites.contains(.live(channel)) }

    func catalogClient(for video: FavoriteVideo) -> CatalogClient? {
        if video.origin == LocalMediaLibrary.origin, let client = LocalMediaLibrary.shared.client(sourceKey: video.sourceKey, videoID: video.videoID) {
            return subscription.map { client.applying($0) } ?? client
        }
        guard let config = subscription,
              let site = config.sites.first(where: { $0.origin(or: config.origin) == video.origin && $0.sourceKey == video.sourceKey }) else { return nil }
        let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL).applying(config)
        if let push = PushMediaLibrary.shared.record(origin: video.origin, sourceKey: video.sourceKey, videoID: video.videoID) {
            return client.withPushInput(push.input, flags: push.flags)
        }
        return client
    }
    func reportMissingFavoriteSource() {
        error = L10n.text("This favorite's source is no longer in the current subscription. Restore that subscription to open it.")
    }

    func play(_ episode: FavoriteEpisode) {
        guard catalogClient(for: episode.video) != nil else { reportMissingFavoriteSource(); return }
        let position = episode.resumePosition(in: visibleHistory)
        var context = episode.historyContext(); context.historyScope = historyScope ?? ""
        resume(PlaybackHistoryEntry(context: context, position: position, duration: 0, updatedAt: Date()))
    }

    func play(_ file: FavoriteCloudFile) {
        guard let drive = CloudFiles.drive(key: file.driveKey) else {
            error = L10n.text("This file's drive is no longer in Cloud Files.")
            return
        }
        let cloud = CloudFile(id: file.fileID, name: file.fileName, isFolder: false, size: file.size)
        playFile(cloud, in: CloudFilesFolder(drive: drive, id: file.folderID, name: file.folderName, files: [cloud]))
    }

    @PerceptionIgnored private var pushSourceCache: (revision: UInt64, sites: [Site])?
    var pushSources: [Site] {
        guard let config = subscription else { pushSourceCache = nil; return [] }
        let candidates: [Site]
        if let cached = pushSourceCache, cached.revision == subscriptionRevision { candidates = cached.sites }
        else {
            candidates = MediaPush.sources(config.sites)
            pushSourceCache = (subscriptionRevision, candidates)
        }
        // Runtime availability remains live; only the whole-catalog name/key
        // matching is reused. Hidden callable push services remain included.
        let spider = config.spiderURL
        return candidates.filter { $0.canBrowse(jarURL: spider) }
    }

    /// The Watch Now source row follows built-ins and the sources page's subscription order.
    func recommendationSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = recommendationCache { return cached }
        let leading = automaticSites(config)
        let builtIn = leading.filter(\.isBuiltIn)
        let groups = sourceGroups(includeHidden: false)
        let result = SourceGroups.homeRow(builtIn: builtIn, groups: groups)
        rememberSiteLists(stamp)
        recommendationCache = result
        return result
    }

    /// The sources to show, in the viewer's own order while it is on.
    func orderedSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = orderedCache { return cached }
        let sites = automaticSites(config)
        let arranged = sourceOrder.enabled ? sourceOrder.arrange(sites, origin: config.origin) : sites
        rememberSiteLists(stamp)
        orderedCache = arranged
        return arranged
    }

    /// The home selector follows the subscription's own order, including changes
    /// made in its website, without runtime priority changing the displayed order.
    func homeSourceSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = homeSourceCache { return cached }
        let sites = SourceLists.browsable(config.sites, jarURL: config.spiderURL) {
            hiddenSources.contains($0, origin: config.origin)
        }
        rememberSiteLists(stamp)
        homeSourceCache = sites
        return sites
    }

    /// Built-in sources followed by subscription order. Hidden sources stay out.
    func automaticSites(_ config: Subscription) -> [Site] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = automaticCache { return cached }
        let sites = SourceLists.browsable(config.sites, jarURL: config.spiderURL) { hiddenSources.contains($0, origin: config.origin) }
        let arranged = sites.filter(\.isBuiltIn) + sites.filter { !$0.isBuiltIn }
        rememberSiteLists(stamp)
        automaticCache = arranged
        return arranged
    }

    /// Drops cached rows when their inputs changed. Each list fills itself, so a caller that only needs one does not build the others.
    private func rememberSiteLists(_ stamp: String) {
        guard stamp != siteListStamp else { return }
        siteListStamp = stamp
        automaticCache = nil
        orderedCache = nil
        recommendationCache = nil
        homeSourceCache = nil
        groupsCache = [:]
    }

    /// Turns the viewer's own source order on or off. The first time, it starts from the order on
    /// screen, so nothing jumps.
    func setCustomSourceOrder(_ enabled: Bool) {
        if enabled, sourceOrder.isEmpty, let config = subscription { sourceOrder.save(automaticSites(config), origin: config.origin) }
        sourceOrder.enabled = enabled
    }

    /// Moves a source within the viewer's order; `offset` is a position in `orderedSites`, as `move(fromOffsets:toOffset:)` takes it.
    func moveSource(_ site: Site, to offset: Int) {
        guard let config = subscription else { return }
        var sites = orderedSites(config)
        guard let index = sites.firstIndex(where: { $0.id == site.id }) else { return }
        sites.move(fromOffsets: [index], toOffset: max(0, min(offset, sites.count)))
        sourceOrder.save(sites, origin: config.origin)
    }

    /// The sources page's sections: built-in, then one per subscription.
    func sourceGroups(includeHidden: Bool) -> [SourceGroup] {
        let stamp = currentSiteListStamp()
        if stamp == siteListStamp, let cached = groupsCache[includeHidden] { return cached }
        guard let config = subscription else { return [] }
        var groups = SourceGroups.make(entries: subscriptions, documents: documents, builtIns: config.sites.filter(\.isBuiltIn), builtInOrigin: config.origin, mergedSites: config.sites, userHidden: { hiddenSources.contains($0, origin: config.origin) }, includeHidden: includeHidden, jarURL: config.spiderURL)
        // The viewer's own order, while it is on, orders the sources inside each group too.
        if sourceOrder.enabled { groups = sourceOrder.arrange(groups, origin: config.origin) }
        rememberSiteLists(stamp)
        groupsCache[includeHidden] = groups
        return groups
    }

    func catalogChannel(_ resolved: Channel, video: Video, episode: Episode, client: CatalogClient,
                        resumePosition: Double? = nil) -> Channel {
        var channel = episodeChannel(resolved, video: video, episode: episode, client: client, resumePosition: resumePosition)
        if resumePosition == 0 { channel.playbackRequestID = UUID() }
        remember(video, client: client.with(parses: subscription?.parseServices ?? client.parses), for: channel)
        return channel
    }

    /// The channel that plays `episode`, without making its video the one playing.
    private func episodeChannel(_ resolved: Channel, video: Video, episode: Episode, client: CatalogClient,
                                resumePosition: Double? = nil) -> Channel {
        var context = PlaybackHistoryContext(origin: client.origin, site: client.site, video: video, episode: episode)
        context.historyScope = historyScope ?? ""
        context.danmakuSelection = playbackHistory.danmakuSelection(for: context)
        if resolved.playback?.reading != nil, resumePosition != 0 {
            context.readingProgress = visibleHistory.first {
                PlaybackHistoryContext.sourceIdentity($0.context.origin) == PlaybackHistoryContext.sourceIdentity(context.origin) &&
                $0.context.sourceKey == context.sourceKey && $0.context.videoID == context.videoID && $0.context.episode(in: video.episodes) == episode
            }?.context.readingProgress
        }
        return Channel(name: "\(video.name) · \(episode.name)", group: resolved.group, url: resolved.url,
                       logo: resolved.logo, headers: resolved.headers, skipScope: context.id,
                       historyContext: context, resumePosition: resumePosition, subtitles: resolved.subtitles, playback: resolved.playback)
    }

    /// The video and its episode list, for the player's episode buttons and the next episode.
    private func remember(_ video: Video, client: CatalogClient, for channel: Channel) {
        guard let context = channel.historyContext else { return }
        playbackCatalogCache.enqueue(video, scope: context.id)
        // The Episodes menu's short labels (#318): kept from the episode before on the same video, else worked out off the
        // main thread.
        let kept = playbackCatalog.flatMap { $0.video == video ? $0 : nil }
        playbackCatalog = PlaybackCatalog(video: video, client: client, scope: context.id, labels: kept?.labels ?? [:],
                                          details: kept?.details ?? [:], pushHistory: PlaybackHistoryPush(context: context, client: client))
        guard kept == nil else { return }
        let episodes = video.episodes
        Task { [weak self] in
            let (labels, details) = await Task.detached(priority: .utility) {
                let labels = EpisodeLabels.labels(episodes)
                return (labels, EpisodeFileInfo.details(episodes, labels: labels))
            }.value
            // Still this video, though maybe the next episode by now.
            guard let self, !labels.isEmpty || !details.isEmpty, self.playbackCatalog?.video == video else { return }
            self.playbackCatalog?.labels = labels
            self.playbackCatalog?.details = details
        }
    }

    /// The next episode's stream, resolved ahead so the player can queue it behind this one; nil when
    /// auto-play is off, there is no next episode, or the source can't resolve it now.
    func upcomingEpisode(after channel: Channel) async -> Channel? {
        // Only while `channel` still plays: once the queue moves on, this was asked about the one before.
        let prefetch = playbackDefaults.object(forKey: "local.playback.prefetchNext") as? Bool ?? true
        if CloudFiles.isFile(channel.url) { return (autoPlayNext || prefetch) && playing == channel ? nextFile(after: channel) : nil }
        guard autoPlayNext || prefetch, let catalog = catalog(for: channel), let next = nextEpisode(after: channel) else { return nil }
        do {
            let resolved = try await catalog.client.playback(next)
            guard !Task.isCancelled, playing == channel else { return nil }
            return episodeChannel(resolved, video: catalog.video, episode: next, client: catalog.client)
        } catch {
            if !(error is CancellationError) { Diagnostics.shared.failure("catalog", "upcoming episode \(catalog.client.reportContext) flag=\(next.flag)", error) }
            return nil
        }
    }

    /// The queued episode started playing by itself: it becomes the one playing, as if it had been chosen.
    func advance(to next: Channel, from channel: Channel) {
        if CloudFiles.isFile(next.url), playing == channel { playing = next; return }
        guard playing == channel, let catalog = catalog(for: channel) else { return }
        cancelEpisodeSelection()
        remember(catalog.video, client: catalog.client, for: next)
        playing = next
    }

    func catalog(for channel: Channel) -> PlaybackCatalog? {
        guard let catalog = playbackCatalog, catalog.scope == channel.historyContext?.id else { return nil }
        return catalog
    }

    func nextEpisode(after channel: Channel) -> Episode? {
        guard let context = channel.historyContext else { return nil }
        return catalog(for: channel)?.playlist.next(after: context)
    }

    func previousEpisode(before channel: Channel) -> Episode? {
        guard let context = channel.historyContext else { return nil }
        return catalog(for: channel)?.playlist.previous(before: context)
    }

    /// The same episode on a transcoded line (FTY's 智 lines are the drive's own HLS) when the
    /// playing original can't play here. The same drive's line comes first: 夸父原1 → 夸父智1.
    func transcodedLine(for channel: Channel) -> Episode? {
        guard let context = channel.historyContext, let catalog = catalog(for: channel) else { return nil }
        let current = context.episodeFlag
        let candidates = catalog.video.episodes.filter {
            $0.name == context.episodeName && $0.flag != current && $0.flag.contains("智")
        }
        let sameDrive = current.replacingOccurrences(of: "原", with: "智").replacingOccurrences(of: "无限", with: "智")
        return candidates.first { $0.flag == sameDrive } ?? candidates.first
    }

    func selectEpisode(_ episode: Episode, from channel: Channel, failed: ((String) -> Void)? = nil) {
        guard playing == channel, let catalog = catalog(for: channel),
              catalog.video.episodes.contains(episode) else { return }
        cancelEpisodeSelection()
        let request = episodeRequest
        let sourceStarted = Date()
        Diagnostics.shared.record(.info, "player.startup", "entry=episode request=\(request) stage=resolve-begin")
        resolvingEpisode = episode; episodeError = nil
        episodeTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.episodeRequest == request { self.resolvingEpisode = nil; self.episodeTask = nil } }
            do {
                let resolved = try await catalog.client.playback(episode)
                guard !Task.isCancelled, self.episodeRequest == request, self.playing == channel else { return }
                Diagnostics.shared.record(.info, "player.startup", "entry=episode request=\(request) stage=source-ready elapsed=\(Date().timeIntervalSince(sourceStarted))")
                self.playing = self.catalogChannel(resolved, video: catalog.video, episode: episode, client: catalog.client)
            } catch {
                guard !Task.isCancelled, self.episodeRequest == request, self.playing == channel else { return }
                Diagnostics.shared.failure("catalog", "episode \(catalog.client.reportContext) flag=\(episode.flag)", error)
                self.episodeError = error.localizedDescription
                failed?(error.localizedDescription)
            }
        }
    }

    @discardableResult func cancelEpisodeSelection() -> Task<Void, Never>? {
        let previous = episodeTask
        episodeRequest = UUID()
        episodeTask?.cancel(); episodeTask = nil; resolvingEpisode = nil
        return previous
    }

    func waitForEpisodeSelection() async { let task = episodeTask; await task?.value }

    /// Resumes a watched title. Choosing another title while one is still being prepared switches
    /// to it: the earlier request is cancelled, which also stops its plugin call.
    func resume(_ entry: PlaybackHistoryEntry, mode: PlaybackResumeMode = .resume) {
        guard entry.context.libraryScope == historyScope else { error = "订阅已切换，请刷新观看记录"; return }
        guard historySourceEnabled(entry.context) else { error = L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue."); return }
        if let preparation = historyPlaybackPreparation, preparation.entry == entry, preparation.mode == mode,
           preparation.failure == nil, preparation.handoff == nil { return }
        let inheritedPresentationID = playerPresentationLifetime.flatMap { $0.canPresent ? $0.id : nil }
        changesPlayerPresentationContent = true
        playing = nil
        changesPlayerPresentationContent = false
        let request = beginHistoryResume(entry)
        #if os(macOS)
        resumeTask = Task { await resolveHistoryResume(entry, mode: mode, request: request) }
        #else
        historyPlaybackPreparation = HistoryPlaybackPreparation(id: request, entry: entry, mode: mode, startedAt: Date(),
                                                                presentationID: inheritedPresentationID)
        // Its appearance starts the provider task, so even a cold plugin cannot
        // gate the first player screen or its Close button.
        Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(request) stage=presentation-requested")
        #endif
    }

    func cancelResume(dismissingPresentation: Bool = true) {
        if dismissingPresentation, historyPlaybackPreparation != nil { retirePlayerPresentation() }
        resumeRequest = UUID()
        resumeTask?.cancel(); resumeTask = nil
        resumingHistoryID = nil
        historyPlaybackPreparation = nil
    }

    private func beginHistoryResume(_ entry: PlaybackHistoryEntry) -> UUID {
        cancelResume(dismissingPresentation: false)
        resumingHistoryID = entry.id
        return resumeRequest
    }

    private func retirePlayerPresentation() {
        guard let lifetime = playerPresentationLifetime, !lifetime.finished else { return }
        lifetime.close()
        retiringHistoryPresentationID = lifetime.id
    }

    /// Own the cover before any preparation task starts. The initial slot must
    /// still match; a cancelled pre-appearance cover cannot adopt a later tap.
    func playerPresentationAppeared(_ lifetime: PlayerPresentationLifetime, initialPreparationID: UUID?, initialChannel: Channel?) {
        guard lifetime.canPresent, retiringHistoryPresentationID == nil else { return }
        if let current = playerPresentationLifetime {
            if current === lifetime { return }
            lifetime.close()
            return
        }
        playerPresentationLifetime = lifetime
        if let initialPreparationID {
            guard let preparation = historyPlaybackPreparation, preparation.id == initialPreparationID,
                  preparation.isPresented else { retirePlayerPresentation(); return }
            historyPlaybackPreparation?.presentationID = lifetime.id
        } else {
            guard let initialChannel, playing == initialChannel, historyPlaybackPreparation == nil else { retirePlayerPresentation(); return }
        }
    }

    func dismissPlayerPresentation(_ lifetime: PlayerPresentationLifetime) {
        guard lifetime.canPresent, retiringHistoryPresentationID == nil else { return }
        guard playerPresentationLifetime === lifetime else { lifetime.close(); return }
        if historyPlaybackPreparation?.handoff != nil { return }
        retirePlayerPresentation()
        cancelResume(dismissingPresentation: false)
        playing = nil
    }

    func historyPreparation(in lifetime: PlayerPresentationLifetime) -> HistoryPlaybackPreparation? {
        guard lifetime.canPresent, playerPresentationLifetime === lifetime,
              retiringHistoryPresentationID == nil, let preparation = historyPlaybackPreparation,
              preparation.presentationID == lifetime.id, preparation.isPresented else { return nil }
        return preparation
    }

    /// Called by the preparation content in the existing player cover.
    func presentHistoryPlayback(_ request: UUID, presentationID: UUID) {
        guard let preparation = historyPlaybackPreparation, preparation.id == request, resumeRequest == request,
              preparation.failure == nil, preparation.handoff == nil, resumeTask == nil,
              retiringHistoryPresentationID == nil, preparation.presentationID == presentationID,
              let lifetime = playerPresentationLifetime, lifetime.id == presentationID, lifetime.canPresent else { return }
        Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(request) stage=presentation-visible elapsed=\(Date().timeIntervalSince(preparation.startedAt))")
        resumeTask = Task { await resolveHistoryResume(preparation.entry, mode: preparation.mode, request: request) }
    }

    func historyPlaybackPresentationDismissed(_ lifetime: PlayerPresentationLifetime) {
        let presentationID = lifetime.id
        // Complete before clearing request state: cancellation must never retire
        // this already-finished ID and wait for an onDismiss that cannot recur.
        lifetime.finish()
        if retiringHistoryPresentationID == presentationID { retiringHistoryPresentationID = nil }
        if playerPresentationLifetime === lifetime { playerPresentationLifetime = nil }
        guard let preparation = historyPlaybackPreparation, preparation.presentationID == presentationID else { return }
        guard resumeRequest == preparation.id, preparation.entry.context.libraryScope == historyScope,
              historySourceEnabled(preparation.entry.context), let channel = preparation.handoff else {
            cancelResume(dismissingPresentation: false)
            return
        }
        resumeTask = nil
        playing = channel
    }

    private func completeHistoryResume(_ channel: Channel, request: UUID) {
        guard resumeRequest == request else { return }
        if let preparation = historyPlaybackPreparation, preparation.id == request, preparation.presentationID != nil,
           channel.playback?.reading != nil || listeningQueue(for: channel) != nil {
            historyPlaybackPreparation?.handoff = channel
            retirePlayerPresentation()
            return
        }
        // The channel observer invalidates old work, but this task has completed
        // its source resolution and must not cancel itself during handoff.
        resumeTask = nil
        playing = channel
    }

    private func ownsHistoryResume(_ entry: PlaybackHistoryEntry, request: UUID, previousPlayback: Channel?,
                                   subscriptionOrigin: URL?, selectedScope: String?) -> Bool {
        !Task.isCancelled && resumeRequest == request && playing == previousPlayback &&
            subscription?.origin == subscriptionOrigin && historyScope == selectedScope && historySourceEnabled(entry.context)
    }

    /// The source a watched title came from. Any enabled subscription can hold it: it is found by its own origin
    /// and original key. Nil for Cloud Files, and once the source is gone.
    private func telegramHistoryChannel(_ context: PlaybackHistoryContext) -> TelegramChannelRecord? {
        guard context.sourceKey.hasPrefix(TelegramSource.keyPrefix) else { return nil }
        return TelegramLibrary.shared.records.first {
            TelegramSource.keyPrefix + $0.id == context.sourceKey && $0.address == context.origin
        }
    }

    func historyClient(_ entry: PlaybackHistoryEntry) -> CatalogClient? {
        guard entry.context.libraryScope == historyScope, historySourceEnabled(entry.context) else { return nil }
        if entry.context.origin == LocalMediaLibrary.origin, let client = LocalMediaLibrary.shared.client(sourceKey: entry.context.sourceKey, videoID: entry.context.videoID) {
            return subscription.map { client.applying($0) } ?? client
        }
        if let record = telegramHistoryChannel(entry.context) {
            return CatalogClient(site: TelegramSource.site(record.channel, title: record.title), origin: record.address)
        }
        guard entry.context.sourceKey != CloudFiles.sourceKey, let config = subscription,
              let site = config.sites.first(where: { PlaybackHistoryContext.sourceIdentity($0.origin(or: config.origin)) == PlaybackHistoryContext.sourceIdentity(entry.context.origin) && $0.sourceKey == entry.context.sourceKey })
        else { return nil }
        let client = CatalogClient(site: site, origin: config.origin, jarURL: config.spiderURL).applying(config)
        if let push = PushMediaLibrary.shared.record(origin: entry.context.origin, sourceKey: entry.context.sourceKey, videoID: entry.context.videoID) {
            return client.withPushInput(push.input, flags: push.flags)
        }
        return client
    }

    func resumeHistory(_ entry: PlaybackHistoryEntry, mode: PlaybackResumeMode = .resume) async {
        guard !Task.isCancelled else { return }
        guard entry.context.libraryScope == historyScope else { error = "订阅已切换，请刷新观看记录"; return }
        guard historySourceEnabled(entry.context) else { error = L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue."); return }
        let request = beginHistoryResume(entry)
        await resolveHistoryResume(entry, mode: mode, request: request)
    }

    private func resolveHistoryResume(_ entry: PlaybackHistoryEntry, mode: PlaybackResumeMode, request: UUID) async {
        guard !Task.isCancelled, resumeRequest == request else { return }
        let sourceStarted = Date(), startupRequest = request
        Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(startupRequest) stage=resolve-begin resume=\(mode == .resume)")
        defer { Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(startupRequest) stage=resolve-end elapsed=\(Date().timeIntervalSince(sourceStarted)) cancelled=\(Task.isCancelled)") }
        defer {
            if resumeRequest == request {
                resumingHistoryID = nil
                resumeTask = nil
                if historyPlaybackPreparation?.failure == nil && historyPlaybackPreparation?.handoff == nil {
                    historyPlaybackPreparation = nil
                }
            }
        }
        if entry.context.sourceKey == CloudFiles.sourceKey {
            resumeTask = nil
            resumeFile(PlaybackHistoryEntry(context: entry.context, position: entry.position(for: mode), duration: entry.duration, updatedAt: entry.updatedAt))
            if resumeRequest == request, historyPlaybackPreparation?.id == request, let message = error {
                error = nil
                historyPlaybackPreparation?.failure = message
            }
            return
        }
        let subscriptionOrigin = subscription?.origin
        let selectedScope = historyScope
        let previousPlayback = playing
        do {
            guard entry.context.libraryScope == historyScope, var client = historyClient(entry) else {
                throw TVError.unsupported(L10n.text("This history source is no longer in the current subscription. Restore that subscription to continue."))
            }
            let site = client.site
            var htmlResolution = false
            #if os(iOS)
            if entry.context.origin == LocalMediaLibrary.origin,
               let record = LocalMediaLibrary.shared.record(sourceKey: entry.context.sourceKey, id: entry.context.videoID),
               record.requiresHTMLSelection == true {
                client = try LocalHTMLHomeActions.restoredClient(record)
                if let config = subscription { client = client.applying(config) }
                htmlResolution = true
            }
            #endif
            // Plugin/API sources resolve an episode again. Direct-file APIs must refresh
            // their detail first so an expiring media address never becomes a resume shortcut.
            let catalog = playbackCatalog
            let isPushShare = PlaybackHistoryPush.matches(entry.context, client: client)
            var cachedPush = catalog.flatMap { $0.pushHistory?.video(in: $0, for: entry.context, client: client) }
            var video: Video
            if let cachedPush {
                video = cachedPush
                Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(startupRequest) stage=catalog-detail-reused")
            } else if isPushShare && client.pushInput == nil {
                // Older records sometimes retain only the complete original share as their video ID.
                // Rebuild its input and flags from a fresh listing before calling the provider.
                video = try await client.pushDetail(entry.context.videoID)
                var seen = Set<String>()
                client = client.withPushInput(entry.context.videoID, flags: video.episodes.map(\.flag).filter { seen.insert($0).inserted })
            } else { video = try await client.detail(entry.context.videoID, cached: site.type == 3 || site.type == 4) }
            guard ownsHistoryResume(entry, request: request, previousPlayback: previousPlayback,
                                    subscriptionOrigin: subscriptionOrigin, selectedScope: selectedScope) else { return }
            guard var episode = entry.context.episode(in: video.episodes) else {
                throw TVError.unsupported(L10n.text("The saved episode is no longer available from this source. Choose an episode again."))
            }
            let channel: Channel
            do { channel = try await client.playback(episode) }
            catch {
                try Task.checkCancellation()
                if isPushShare, error is CancellationError { throw error }
                guard ownsHistoryResume(entry, request: request, previousPlayback: previousPlayback,
                                        subscriptionOrigin: subscriptionOrigin, selectedScope: selectedScope) else { return }
                // The HTML resolver already refetched its original page with
                // a bounded deadline. Retrying its identical cached catalog
                // doubles a failed/source-verification wait without new input.
                if htmlResolution || (isPushShare && cachedPush == nil) { throw error }
                cachedPush = nil
                video = try await client.detail(entry.context.videoID)
                guard ownsHistoryResume(entry, request: request, previousPlayback: previousPlayback,
                                        subscriptionOrigin: subscriptionOrigin, selectedScope: selectedScope) else { return }
                guard let refreshed = entry.context.episode(in: video.episodes) else { throw error }
                episode = refreshed
                channel = try await client.playback(refreshed)
            }
            guard ownsHistoryResume(entry, request: request, previousPlayback: previousPlayback,
                                    subscriptionOrigin: subscriptionOrigin, selectedScope: selectedScope) else { return }
            Diagnostics.shared.record(.info, "player.startup", "entry=history request=\(startupRequest) stage=source-ready elapsed=\(Date().timeIntervalSince(sourceStarted))")
            // A source whose details carry no poster keeps the one saved with the entry.
            // Page progress is separate from video seconds. Nil lets the reader resume its saved
            // page; zero remains the explicit replay command for either kind of media.
            let position: Double? = channel.playback?.reading != nil && mode == .resume && !entry.completed ? nil : entry.position(for: mode)
            let resolved = catalogChannel(channel, video: video.keepingPoster(entry.context.poster, headers: entry.context.posterHeaders),
                                          episode: episode, client: client, resumePosition: position)
            if cachedPush != nil { playbackCatalog?.pushHistory = catalog?.pushHistory }
            completeHistoryResume(resolved, request: request)
        } catch {
            guard !(error is CancellationError), ownsHistoryResume(entry, request: request, previousPlayback: previousPlayback,
                                                                  subscriptionOrigin: subscriptionOrigin, selectedScope: selectedScope) else { return }
            Diagnostics.shared.failure("catalog", "resume source=\(entry.context.sourceKey)", error)
            let message = L10n.text("Unable to resume playback: %@", error.localizedDescription)
            if historyPlaybackPreparation?.id == request { historyPlaybackPreparation?.failure = message }
            else { self.error = message }
        }
    }
}

#if os(macOS)
extension Store {
    /// 1.7.7 moved the Mac app from `com.tvbox.yingxia.mac` to `com.jo32.yingxia.mac`, which starts a
    /// new defaults domain: subscriptions, favorites and settings would look lost. Copy the old domain
    /// over once (the app isn't sandboxed, so it can read it). Files under Application Support and
    /// Caches keep their `com.tvbox.yingxia` folder and need nothing.
    static func adoptPreviousBundleDefaults(_ defaults: UserDefaults) {
        let previous = "com.tvbox.yingxia.mac", done = "adoptedDefaults." + previous
        guard Bundle.main.bundleIdentifier != previous, !defaults.bool(forKey: done) else { return }
        for (key, value) in defaults.persistentDomain(forName: previous) ?? [:] where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: done)
    }
}
#endif

/// How this build reaches people. App Store and TestFlight builds are archived with
/// `SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) APPSTORE'`; direct downloads and sideloaded
/// builds leave it out.
enum Distribution {
    static var isAppStore: Bool {
        #if APPSTORE
        return true
        #else
        return false
        #endif
    }

    /// An App Store build installed from TestFlight, which leaves a sandbox receipt. A build promoted to the
    /// App Store gets a production receipt, so it stops sending people to TestFlight.
    static let isTestFlight: Bool = {
        #if APPSTORE
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #else
        return false
        #endif
    }()
}

// MARK: Cloud Files

/// A Cloud Files folder being played through: its files of the kind chosen, in order.
struct CloudFilesFolder {
    let drive: CloudFilesDrive
    let id: String
    let name: String
    let files: [CloudFile]
}

extension Store {
    /// Plays a file from Cloud Files, where it was left if it was being watched; the folder's other
    /// files follow it.
    func playFile(_ file: CloudFile, in folder: CloudFilesFolder) {
        let channel = CloudFiles.channel(file, in: folder.drive, folder: folder.id, folderName: folder.name)
        let saved = visibleHistory.first { $0.context.id == channel.historyContext?.id && $0.context.episodeID == file.id && !$0.completed }
        filesFolder = folder
        playing = scopedHistoryChannel(saved.map { CloudFiles.channel(file, in: folder.drive, folder: folder.id, folderName: folder.name, resumePosition: $0.resumePosition) } ?? channel)
    }

    func nextFile(after channel: Channel) -> Channel? { file(1, from: channel) }
    func previousFile(before channel: Channel) -> Channel? { file(-1, from: channel) }

    /// The file `offset` places from the playing one in its folder, for the player's Previous and Next.
    private func file(_ offset: Int, from channel: Channel) -> Channel? {
        guard let context = channel.historyContext, context.sourceKey == CloudFiles.sourceKey, let folder = filesFolder,
              folder.drive.key == context.episodeFlag, folder.id == context.videoID,
              let index = folder.files.firstIndex(where: { $0.id == context.episodeID }),
              folder.files.indices.contains(index + offset) else { return nil }
        return scopedHistoryChannel(CloudFiles.channel(folder.files[index + offset], in: folder.drive, folder: folder.id, folderName: folder.name))
    }

    /// Continue Watching on a Cloud Files folder: the file plays at once, and the folder is listed
    /// again meanwhile so the files after it still follow.
    fileprivate func resumeFile(_ entry: PlaybackHistoryEntry) {
        let context = entry.context
        guard let drive = CloudFiles.drive(key: context.episodeFlag) else {
            error = L10n.text("This file's drive is no longer in Cloud Files.")
            return
        }
        filesFolder = nil
        let channel = scopedHistoryChannel(CloudFiles.channel(context, resumePosition: entry.resumePosition))
        playing = channel
        Task { [weak self] in
            guard let files = try? await CloudFiles.list(drive, folder: context.videoID), let self, self.playing == channel else { return }
            let kind = CloudFile.kind(of: context.episodeName)
            self.filesFolder = CloudFilesFolder(drive: drive, id: context.videoID, name: context.videoName,
                                                files: files.filter { $0.kind == kind && drive.plays($0) })
        }
    }
}

struct PlaybackCatalog {
    let video: Video
    let client: CatalogClient
    let scope: String
    /// Short labels (第1集) for lines whose episode names are file names, by episode id.
    var labels: [Episode.ID: String] = [:]
    /// Resolution and size read from file names (4K · 5.2G, #620), shown under the episodes, by episode id.
    var details: [Episode.ID: String] = [:]
    var pushHistory: PlaybackHistoryPush?
    var playlist: EpisodePlaylist { EpisodePlaylist(video.episodes) }
}

/// A subscription as iCloud sync keeps it: the entry and its place in the list.
struct SyncedSubscription: Codable, Equatable, Sendable {
    var entry: SubscriptionEntry
    var rank: Int
    /// Optional for compatibility with devices that synchronized only entry/rank.
    var group: LocalSourceGroup? = nil
}
