#if os(iOS)
import SwiftUI
import Perception
import AVKit
import TVCore

/// iPhone and iPad share one playback session, including while its PiP window owns the picture.
/// Every operation below targets KSPlaybackEngine; AVQueuePlayer is retained idle only for
/// source compatibility with helpers compiled for other platforms.
@MainActor @Perceptible final class PlaybackSession {
    static let sharedLocal = PlaybackSession()
    static weak var current: PlaybackSession?
    let engine = KSPlaybackEngine()
    let player = AVQueuePlayer()
    let enhancer: VideoEnhancer
    let catalogDanmaku = CatalogDanmakuModel()
    @PerceptionIgnored lazy var mediaEnhancements = NativeMediaEnhancements(catalog: catalogDanmaku)
    let remoteSkip = NativeRemoteSkip()
    @PerceptionIgnored lazy var aiSubtitles = NativeAISubtitles(session: self)
    let externalSubtitles = ExternalSubtitles()
    let subtitles = SubtitleCues()
    var pictureInPictureActive = false
    @PerceptionIgnored var pictureInPictureController: PictureInPicture?
    var orientationPolicy = PlaybackOrientationPolicy()
    var history = PlaybackHistory.shared
    var skipDefaults = UserDefaults.standard
    var error: String?
    var loading = true
    var looping = false { didSet { if looping { discardUpcoming() } } }
    private(set) var buffering = false
    private(set) var showsPicture = false
    private(set) var errorSymbol = "play.slash.fill"
    private(set) var restoredPosition: Double?
    private(set) var requestedResumePosition: Double?
    private(set) var skipSettings = EpisodeSkipSettings()
    var position: Double { engine.position }
    var duration: Double { engine.duration }
    var paused: Bool { engine.paused }
    var muted: Bool { engine.muted }
    var hasTimeline: Bool { engine.isReady && engine.seekable && engine.duration > 0 && !isLive }
    private(set) var iptv: IPTVPlayback?
    @PerceptionIgnored private var iptvWatch: Task<Void, Never>?
    @PerceptionIgnored private var iptvOutputAt: TimeInterval?
    @PerceptionIgnored private var iptvAudioStart: Double?
    private(set) var isLive = false
    private(set) var qualities: [StreamQuality] = []
    private(set) var quality: Int?
    var audioChoices: [UngroupedAudio.Choice] { [] }
    var audioChoice: CMPersistentTrackID? { engine.tracks.first { $0.kind == .audio && $0.selected }.flatMap { Int32($0.id) } }
    private(set) var activeChannelID: String?
    @PerceptionIgnored private var activeObserver: NSObjectProtocol?
    @PerceptionIgnored private var backgroundObserver: NSObjectProtocol?
    @PerceptionIgnored private var backgroundHold: Task<Void, Never>?
    @PerceptionIgnored private var videoCacheObserver: NSObjectProtocol?
    @PerceptionIgnored private var cachePreparation: Task<Void, Never>?
    @PerceptionIgnored private var cachePreparationID = UUID()
    @PerceptionIgnored private var needsVideoCacheActivation = false
    @PerceptionIgnored private var recovery: Task<Void, Never>?
    @PerceptionIgnored private var recoveryAttempts = 0
    @PerceptionIgnored private var decoderRecoveryAttempts = 0
    @PerceptionIgnored private var lastRecovery: Date?
    @PerceptionIgnored private var liveRoomRecovery = LiveRoomRecovery()
    @PerceptionIgnored private var liveMaintenance: Task<Void, Never>?
    @PerceptionIgnored private var deferredVideoRecovery: (generation: UUID, input: UUID, failure: KSPlaybackFailure,
                                                          position: Double, timeline: Int)?
    var onPlaybackEnded: (() -> Void)?
    var onUnplayableFile: (() -> String?)?
    var upcomingEpisode: (@MainActor () async -> Channel?)?
    var playsOn: @MainActor () -> Bool = { false }
    var onAdvance: (@MainActor (Channel) -> Void)?
    static let upcomingLead = 30.0
    private(set) var boost: Float?
    private(set) var boostWanted: Float?
    var preferredSpeed: Float { selectedSpeed }
    @PerceptionIgnored private var selectedSpeed: Float = 1
    @PerceptionIgnored private var throttle: SpeedBoost.Throttle?
    @PerceptionIgnored private var generation = UUID()
    @PerceptionIgnored private var preparation: Task<Void, Never>?
    @PerceptionIgnored private var sampler: Task<Void, Never>?
    @PerceptionIgnored private var lastFrameCounters: (rendered: UInt64, dropped: UInt32)?
    @PerceptionIgnored private var transferTicker: Task<Void, Never>?
    @PerceptionIgnored private var cacheDisplayOwner: String?
    @PerceptionIgnored private var cacheDisplayRevision = UUID()
    @PerceptionIgnored private var lastCacheSample: TimeInterval?
    @PerceptionIgnored private var runtimePinTask: Task<Void, Never>?
    @PerceptionIgnored private var runtimePinnedURLs = Set<URL>()
    @PerceptionIgnored private var enhancementTicker: Task<Void, Never>?
    @PerceptionIgnored private var preparationStarted = Date()
    @PerceptionIgnored private var discSelection: Task<Void, Never>?
    @PerceptionIgnored private var discSelectionID = UUID()
    private(set) var selectingDiscTitle = false
    var castChannel: Channel? { playing }
    var currentPlaybackURL: URL? { _ = engine.mediaID; return currentPrepared?.url }
    var currentPlaybackHeaders: [String: String] { _ = engine.mediaID; return currentPrepared?.headers ?? [:] }
    var currentAudioSamplingUsesSeparateInput: Bool { _ = engine.mediaID; return currentPrepared?.audioURL != nil }
    var currentAudioSamplingIsHLS: Bool { _ = engine.mediaID; return currentPrepared?.audioURL == nil && currentPrepared?.isHLS == true }
    var currentAudioSamplingDisc: DiscPlaybackResource? {
        _ = engine.mediaID
        guard let prepared = currentPrepared, prepared.audioURL == nil else { return nil }
        return prepared.disc
    }
    var currentAudioSamplingURL: URL? {
        _ = engine.mediaID
        guard let prepared = currentPrepared else { return nil }
        return prepared.audioCacheIOURL ?? prepared.audioURL ?? prepared.cacheIOURL ?? prepared.url
    }
    var currentAudioSamplingHeaders: [String: String] {
        _ = engine.mediaID
        guard let prepared = currentPrepared else { return [:] }
        if prepared.audioURL != nil {
            return prepared.audioHeaders.isEmpty ? prepared.headers : prepared.audioHeaders
        }
        // The app-owned cache may redirect an extensionless HLS input to its
        // original manifest. Sampling must retain authorization on that path.
        return prepared.headers
    }
    var discTitles: [DiscPlaybackTitle] { _ = engine.mediaID; return currentPrepared?.disc?.titles ?? [] }
    var selectedDiscPlaylist: UInt32? { _ = engine.mediaID; return currentPrepared?.disc?.playlist }
    @PerceptionIgnored private var chat: BilibiliLiveChat?
    @PerceptionIgnored private var chatGeneration = UUID()
    @PerceptionIgnored private var playing: Channel?
    /// The request handed to the cover stays stable while decoder/disc/quality changes can
    /// replace the session's working source descriptor.
    private var presentedChannel: Channel?
    func presents(_ channel: Channel) -> Bool { presentedChannel == channel }
    @PerceptionIgnored private var sourceChannel: Channel?
    @PerceptionIgnored private var historyContext: PlaybackHistoryContext?
    @PerceptionIgnored private var pendingResume: Double?
    @PerceptionIgnored private var directResumeTarget: Double?
    @PerceptionIgnored private var restoringPosition = false
    @PerceptionIgnored private var skipScope: String?
    @PerceptionIgnored private var skipPass = EpisodeSkipPass()
    @PerceptionIgnored private var editingSkip = false
    @PerceptionIgnored private var resumeAfterEditing = false
    @PerceptionIgnored private var seekingSegment = false
    @PerceptionIgnored private var skipTicker: Task<Void, Never>?
    @PerceptionIgnored private var automatic: URL?
    @PerceptionIgnored private var currentPrepared: Prepared?
    private var sourceDanmaku: [Danmaku] = []
    @PerceptionIgnored private var sourceDanmakuLoading: Task<Void, Never>?
    @PerceptionIgnored private var sourceDanmakuGeneration = UUID()
    @PerceptionIgnored private var sourceDanmakuLoaded = false
    @PerceptionIgnored private var savedDownload = false
    private var switchNotice: String?
    @PerceptionIgnored private var healthyPrefetchSince: Date?
    @PerceptionIgnored private var upcomingTask: Task<Void, Never>?
    @PerceptionIgnored private var upcoming: (Channel, Prepared)?
    @PerceptionIgnored private var upcomingAttempted = false
    @PerceptionIgnored private var manualEpisodeSelection = false
    @PerceptionIgnored private var manualEpisodeSelectionOwner: UUID?
    @PerceptionIgnored private var interruptedEpisodePreparation: Channel?
    /// A short-drama swipe can suspend a retry after it saved the resume position and
    /// replaced the generation. Retain that intent if the viewer returns to this episode.
    private struct EpisodeRecoveryIntent {
        let channel: Channel
        let position: Double
        let timeline: Int
        let reusePrepared: Bool
        let failure: KSPlaybackFailure?
        let previousRecovery: Date?
    }
    @PerceptionIgnored private var episodeRecoveryIntent: EpisodeRecoveryIntent?
    @PerceptionIgnored private var interruptedEpisodeRecovery: EpisodeRecoveryIntent?
    @PerceptionIgnored private var prefetchWarm: Task<Void, Never>?
    @PerceptionIgnored private var prefetchComplete = false
    @PerceptionIgnored private var prefetchWarmID = UUID()
    @PerceptionIgnored private var advancing = false
    @PerceptionIgnored private var keepPausedAfterRestore = false
    @PerceptionIgnored private var sleepObservers: [NSObjectProtocol] = []
    @PerceptionIgnored private let sleepFade = PlaybackSleepFade()
    @PerceptionIgnored private var sleepFadeRevision: UUID?
    @PerceptionIgnored private var sleepFadeTransport: UUID?
    @PerceptionIgnored private var sleepPendingTransport: UUID?
    private(set) var transfer = Transfer()
    private(set) var videoCacheUsage: String?
    private(set) var videoCacheStatus: String?
    private(set) var cachedTimeRanges: [ClosedRange<Double>] = []
    private(set) var steps: [String] = []
    struct Transfer {
        var received: Int64 = 0
        var bytesPerSecond: Double?
        var required: Double?
        var host: String?
        var failure: String?
        var httpStatus: Int?
    }
    var danmaku: [Danmaku] {
        guard catalogDanmaku.enabled else { return [] }
        if mediaEnhancements.hasSelectedTrack { return mediaEnhancements.comments }
        if catalogDanmaku.selection.hasExplicitChoice { return catalogDanmaku.renderedComments }
        return sourceDanmaku.isEmpty || !LocalDanmakuPreferences.builtinEnabled() ? catalogDanmaku.renderedComments : sourceDanmaku
    }
    var danmakuOpacity: Double { catalogDanmaku.opacity }
    var danmakuRevision: String {
        if mediaEnhancements.hasSelectedTrack { return mediaEnhancements.revision.uuidString }
        return sourceDanmaku.isEmpty || catalogDanmaku.selection.hasExplicitChoice ? catalogDanmaku.renderedRevision : ""
    }
    var danmakuSourceRevision: String {
        if mediaEnhancements.hasSelectedTrack { return mediaEnhancements.sourceRevision.uuidString }
        return sourceDanmaku.isEmpty || catalogDanmaku.selection.hasExplicitChoice
            ? catalogDanmaku.renderedRevision : (engine.mediaID ?? "") + "|source"
    }
    init() {
        enhancer = VideoEnhancer(player: player)
        catalogDanmaku.nativeSourceReload = { [weak self] in await self?.loadSourceDanmaku() }
        externalSubtitles.engine = engine
        externalSubtitles.changed = { [weak self] in self?.updateSubtitles() }
        engine.onReady = { [weak self] in self?.ready() }
        engine.onTick = { [weak self] in self?.updatePictureState(); self?.updateSubtitles() }
        engine.onFinish = { [weak self] error in self?.finished(error) }
        engine.onDecoderChange = { [weak self] in self?.reopenCurrent() }
        engine.onAudioInterruption = { [weak self] in
            self?.resumeAfterEditing = false
            self?.clearBoost()
        }
        sleepObservers = [
            NotificationCenter.default.addObserver(forName: SleepTimer.fired, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleepTimerFired() }
            },
            NotificationCenter.default.addObserver(forName: SleepTimer.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.sleepFadeRevision != SleepTimer.shared.revision else { return }
                    self.sleepFade.cancel(); self.sleepFadeRevision = nil
                }
            },
        ]
        engine.pictureInPictureSubtitleProvider = { [weak self] _ in
            guard let self else { return (PlayerSubtitlePresentation(), PlayerSubtitlePresentation()) }
            let primary = PlayerSubtitlePresentation(lines: self.engine.subtitleLines,
                styledParts: self.engine.subtitleStyledParts, sourceTime: self.engine.subtitleSourceTime,
                bitmaps: self.engine.subtitleBitmaps, rendersASS: self.engine.subtitleASSRendered)
            let usesAI = !self.aiSubtitles.lines.isEmpty
            let secondary = PlayerSubtitlePresentation(lines: usesAI ? self.aiSubtitles.lines : self.engine.secondarySubtitleLines,
                styledParts: usesAI ? [] : self.engine.secondarySubtitleStyledParts,
                sourceTime: self.engine.secondarySubtitleSourceTime,
                bitmaps: usesAI ? [] : self.engine.secondarySubtitleBitmaps,
                rendersASS: !usesAI && self.engine.secondarySubtitleASSRendered)
            return (primary, secondary)
        }
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recoverAfterForeground() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleBackgroundHold() }
        }
        videoCacheObserver = NotificationCenter.default.addObserver(forName: MobileMediaServices.videoCacheChanged,
            object: nil, queue: .main) { [weak self] notification in
            let enabled = notification.userInfo?["enabled"] as? Bool
            let cleared = notification.userInfo?["cleared"] as? Bool == true
            MainActor.assumeIsolated {
                guard let self else { return }
                if cleared {
                    self.invalidateCacheDisplay()
                    return
                }
                guard let enabled, UserDefaults.standard.bool(forKey: "local.videoCache.enabled") == enabled else { return }
                if enabled { self.cacheDisplayRevision = UUID() }
                else { self.invalidateCacheDisplay() }
                self.needsVideoCacheActivation = enabled
                if enabled { self.activateVideoCache() }
                else { self.cachePreparationID = UUID(); self.cachePreparation?.cancel(); self.cachePreparation = nil }
            }
        }
    }
    func togglePlayback() { if paused { engine.play() } else { engine.pause(); clearBoost() } }
    private func sleepTimerFired() {
        guard playing != nil || preparation != nil || recovery != nil || iptv != nil else { return }
        sleepFade.cancel()
        sleepFadeRevision = SleepTimer.shared.revision
        sleepFadeTransport = nil
        clearBoost()
        if paused || !engine.isReady || engine.seeking || pendingResume != nil || restoringPosition {
            engine.pause()
            // Resolution may still be completing. Opening its result must
            // respect this pause unless a newer transport action supersedes it.
            sleepPendingTransport = engine.transportRevision
            saveHistory()
            return
        }
        let media = engine.mediaID, transport = engine.transportRevision
        sleepFadeTransport = transport
        sleepFade.start(volume: engine.volume, isCurrent: { [weak self] in
            self?.engine.mediaID == media
        }, shouldContinue: { [weak self] in
            guard let self else { return false }
            return self.engine.transportRevision == transport && !self.paused
        }, setVolume: { [weak self] in self?.engine.setVolume($0) }, pause: { [weak self] in
            guard let self else { return }
            self.engine.pause()
            self.sleepPendingTransport = self.engine.transportRevision
            self.saveHistory()
        })
    }
    func pauseForDeviceLock() {
        guard engine.pauseForDeviceLock(resumePending: resumeAfterEditing) else { return }
        resumeAfterEditing = false
        clearBoost()
    }
    func skip(_ seconds: Double) { engine.seek(to: position + seconds) }
    func chooseAudio(_ id: CMPersistentTrackID) { engine.selectAudio(id: String(id)) }
    func setSpeed(_ speed: Float) { selectedSpeed = min(8, max(0.25, speed)); clearBoost(); engine.speed = selectedSpeed }
    func setBoost(_ rate: Float?) {
        guard rate == nil || !paused else { return }
        throttle = rate.map { SpeedBoost.Throttle(wanted: Double($0), after: throttle) }; applyBoost()
    }
    private func applyBoost() {
        boost = throttle.map { Float($0.rate) }; boostWanted = throttle.flatMap { $0.limited ? Float($0.wanted) : nil }
        engine.speed = boost ?? selectedSpeed
    }
    private func clearBoost() { throttle = nil; boost = nil; boostWanted = nil; engine.speed = selectedSpeed }
    func beginEditingSkip() { editingSkip = true; resumeAfterEditing = !paused; engine.pause() }
    func endEditingSkip() { editingSkip = false; if resumeAfterEditing { engine.play() }; resumeAfterEditing = false }
    func applySkipSettings(_ settings: EpisodeSkipSettings) {
        guard let skipScope else { return }
        settings.save(scope: skipScope, defaults: skipDefaults); skipSettings = settings; skipPass = EpisodeSkipPass(); remoteSkip.settingsChanged()
    }
    func lineSwitchFailed(_ message: String) { switchNotice = nil; error = message; loading = false }
    func start(_ channel: Channel) {
        Self.current = self
        if presentedChannel == channel, error == nil, preparation != nil || recovery != nil || engine.mediaID != nil || iptv != nil { return }
        engine.beginPlaybackRequest()
        if let id = IPTVStationReference.id(for: channel) {
            if sourceChannel == channel, let iptv, error != nil {
                restartIPTV(iptv)
            } else if let choice = IPTVPlayback(reference: channel, id: id) {
                startIPTV(choice, reference: channel)
            } else {
                restoreMissingIPTV(channel, id: id)
            }
            return
        }
        let preservesPiP = engine.pictureInPictureActive
        stop(preservingPictureInPicture: preservesPiP)
        begin(channel); sourceChannel = channel; presentedChannel = channel
        let active = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            do {
                var next = channel
                var liveQualities: [StreamQuality] = [], liveQuality: Int?
                if let (platform, id) = LiveCatalog.room(channel.url), platform.chat == "bilibili", let room = Int(id) { self.listen(room: room) }
                if let room = IPTVPlatform.bilibiliChatRoom(channel.url) { self.listen(room: room) }
                if LiveCatalog.isRoom(channel.url) { (next, liveQualities, liveQuality) = try await LiveCatalog.resolve(channel) }
                let prepared = try await self.prepare(next)
                guard self.generation == active, !Task.isCancelled else { Self.release(next, prepared); return }
                self.playing = next
                self.currentPrepared = prepared
                self.automatic = prepared.url
                self.activeChannelID = channel.id
                let sourceQualities = PlaybackQualityRegistry.qualities(for: channel.url)
                self.qualities = sourceQualities.isEmpty ? liveQualities : sourceQualities
                self.quality = PlaybackQualityRegistry.selected(for: channel.url) ?? liveQuality
                self.open(prepared, channel: next, preservingPictureInPicture: preservesPiP)
                self.externalSubtitles.begin(next, playing: prepared.url)
                self.mediaEnhancements.begin(channel: channel, sessionID: active.uuidString.lowercased(), engine: self.engine)
                self.startSampler(generation: active)
                await self.loadSourceDanmaku()
            } catch {
                guard self.generation == active, !Task.isCancelled else { return }
                self.error = error.localizedDescription; self.loading = false
                Diagnostics.shared.failure("player", "KS prepare", error)
            }
        }
    }
    private func restoreMissingIPTV(_ channel: Channel, id: String) {
        stop()
        begin(channel); sourceChannel = channel; presentedChannel = channel; activeChannelID = channel.id
        steps = ["正在加载收藏频道的直播来源"]
        let active = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            var refreshFailure: Error?
            do {
                // Restored references contain stable station IDs. Remote
                // catalog contents are intentionally fetched on first use.
                try await IPTVLibrary.shared.refreshMissingAfterBackup()
            } catch { refreshFailure = error }
            guard self.generation == active, !Task.isCancelled else { return }
            // Another restored subscription may have failed while the source
            // owning this favorite loaded successfully.
            guard let choice = IPTVPlayback(reference: channel, id: id) else {
                self.error = refreshFailure?.localizedDescription ?? "此频道的直播来源已停用、已移除或没有可用线路。"
                self.loading = false
                return
            }
            self.preparation = nil
            self.startIPTV(choice, reference: channel)
        }
    }
    func chooseIPTVLine(_ index: Int) {
        guard var choice = iptv, choice.station.lines.indices.contains(index) else { return }
        choice.lineIndex = index
        choice.programme = nil
        choice.catchupLine = nil
        restartIPTV(choice)
    }

    func playIPTVProgramme(_ programme: IPTVProgramme, line: IPTVLine) {
        guard var choice = iptv else { return }
        choice.programme = programme
        choice.catchupLine = line
        restartIPTV(choice)
    }

    private func restartIPTV(_ choice: IPTVPlayback) {
        guard let reference = sourceChannel else { return }
        var next = choice
        next.attempted = []
        next.refreshed = false
        next.started = ProcessInfo.processInfo.systemUptime
        startIPTV(next, reference: reference)
    }

    private func startIPTV(_ selection: IPTVPlayback, reference: Channel, resume: Double? = nil,
                           preservingPlaybackIntent: Bool = false) {
        guard selection.enabledRecord != nil else {
            stopIPTV(selection, reference: reference, message: "此频道的直播来源已停用或已移除。")
            return
        }
        if preservingPlaybackIntent { stopForAutomaticIPTVTransition() }
        else { stop() }
        var choice = selection
        choice.attempted.insert(choice.lineIndex)
        iptv = choice
        let line = choice.line
        let descriptor = PlaybackDescriptor(format: line.url.pathExtension, isLive: choice.programme == nil && !line.isRecording)
        let channel = Channel(name: choice.station.name, group: choice.station.group, url: line.url, logo: choice.station.logo,
                              headers: line.headers, resumePosition: resume, playback: descriptor)
        begin(channel)
        sourceChannel = reference; presentedChannel = reference
        let active = generation
        switchNotice = "正在尝试线路 \(choice.lineIndex + 1)/\(choice.station.lines.count) · \(line.name)"
        // Include preparation, connection and the wait for real output in the same deadline.
        let remaining = 25 - (ProcessInfo.processInfo.systemUptime - choice.started)
        guard remaining > 0 else { stopIPTV(choice, reference: reference); return }
        // Switch promptly when another line can help. The only/last line and a
        // fixed replay have no alternative to try, so allow their CDN handshake
        // and first keyframe to use the existing total startup budget.
        let hasAnotherLine = choice.programme == nil && choice.station.lines.indices.contains { !choice.attempted.contains($0) }
        let delay = hasAnotherLine ? min(8, remaining) : remaining
        let network = IPTVNetworkPath.shared
        iptvWatch = Task { [weak self] in
            var delayLeft = delay
            while delayLeft > 0 {
                let prior = ProcessInfo.processInfo.systemUptime
                try? await Task.sleep(for: .seconds(min(1, delayLeft)))
                guard !Task.isCancelled, let self, self.generation == active, self.iptvOutputAt == nil else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - prior
                if self.engine.mediaID != nil && self.engine.paused {
                    self.iptv?.started += elapsed
                } else { delayLeft -= elapsed }
            }
            self?.iptvFailed(networkOffline: network.offline)
        }
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            do {
                let prepared = try await self.prepare(channel)
                guard self.generation == active, !Task.isCancelled else { Self.release(channel, prepared); return }
                self.playing = channel
                self.activeChannelID = reference.id
                self.currentPrepared = prepared
                self.open(prepared, channel: channel)
                self.externalSubtitles.begin(channel, playing: prepared.url)
                self.startSampler(generation: active)
            } catch {
                guard self.generation == active, !Task.isCancelled else { return }
                self.iptvFailed(networkOffline: network.offline)
            }
        }
    }

    private func iptvFailed(networkOffline: Bool) {
        guard var choice = iptv, let reference = sourceChannel else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let resume = !isLive && engine.isReady && engine.seekable ? position : nil
        if networkOffline {
            stopForAutomaticIPTVTransition()
            iptv = choice
            sourceChannel = reference; presentedChannel = reference
            steps = ["网络已断开，正在等待恢复"]
            switchNotice = steps.first
            let active = generation
            iptvWatch = Task { [weak self] in
                let deadline = ProcessInfo.processInfo.systemUptime + 25
                while IPTVNetworkPath.shared.offline && !Task.isCancelled,
                      ProcessInfo.processInfo.systemUptime < deadline {
                    try? await Task.sleep(for: .seconds(1))
                }
                guard !Task.isCancelled, let self, self.generation == active else { return }
                guard !IPTVNetworkPath.shared.offline else {
                    self.stopIPTV(choice, reference: reference, message: "网络仍未恢复，请连接网络后重试。")
                    return
                }
                choice.started = ProcessInfo.processInfo.systemUptime
                self.startIPTV(choice, reference: reference, resume: resume, preservingPlaybackIntent: true)
            }
            return
        }
        // After sustained output a subsequent disconnect starts a new recovery round.
        if let output = iptvOutputAt, now - output >= 8, !isLive || engine.liveOutputWasStable {
            choice.started = now
            choice.attempted.removeAll()
            choice.refreshed = false
        }
        continueIPTV(choice, reference: reference, resume: resume)
    }

    private func continueIPTV(_ selection: IPTVPlayback, reference: Channel, resume: Double?) {
        var choice = selection
        let remaining = 25 - (ProcessInfo.processInfo.systemUptime - choice.started)
        let count = choice.station.lines.count
        let next = (1...count).map { (choice.lineIndex + $0) % count }.first {
            !choice.attempted.contains($0) && (choice.programme == nil || $0 == choice.lineIndex)
        }
        guard let record = choice.enabledRecord else {
            stopIPTV(choice, reference: reference, message: "此频道的直播来源已停用或已移除。")
            return
        }
        if remaining > 0, next == nil, !choice.refreshed, choice.programme == nil, !record.asSingle {
            // Re-read this station's own source once. Respect a refresh already requested by
            // the settings screen and never publish an obsolete result into a new player generation.
            choice.refreshed = true
            stopForAutomaticIPTVTransition()
            iptv = choice; sourceChannel = reference; presentedChannel = reference
            switchNotice = "正在更新频道线路"
            let active = generation
            iptvWatch = Task { [weak self] in
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled, let self, self.generation == active else { return }
                self.stopIPTV(choice, reference: reference)
            }
            preparation = Task { [weak self] in
                let library = IPTVLibrary.shared
                if library.refreshingIDs.contains(record.id) {
                    while library.refreshingIDs.contains(record.id) && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                } else { try? await library.refresh(record.id) }
                guard !Task.isCancelled, let self, self.generation == active else { return }
                guard let current = choice.enabledRecord, let station = current.stations.first(where: { $0.id == choice.station.id }),
                      !station.lines.isEmpty else {
                    self.stopIPTV(choice, reference: reference, message: "直播来源已停用或频道已移除。")
                    return
                }
                var renewed = choice
                renewed.useRefreshedStation(station, in: current)
                if !renewed.attempted.contains(renewed.lineIndex) {
                    self.startIPTV(renewed, reference: reference, resume: resume, preservingPlaybackIntent: true)
                } else { self.continueIPTV(renewed, reference: reference, resume: resume) }
            }
        } else if remaining > 0, let next {
            choice.lineIndex = next
            startIPTV(choice, reference: reference, resume: resume, preservingPlaybackIntent: true)
        } else { stopIPTV(choice, reference: reference) }
    }

    private func stopIPTV(_ choice: IPTVPlayback, reference: Channel, message: String? = nil) {
        stop()
        iptv = choice
        sourceChannel = reference; presentedChannel = reference
        error = message ?? (choice.programme == nil ? "频道线路暂时无法播放，可重试或手动选择线路。" : "本档回看暂时无法播放，可重试或回到直播。")
        loading = false
    }

    private func stopForAutomaticIPTVTransition() {
        settleSleepBeforeReopen()
        // An idle native core is paused by default during prepare/offline wait.
        // Carry an actual media pause or a still-current timer stop across this
        // internal stop; a later manual Play invalidates the timer's revision.
        let preservePause = engine.mediaID != nil ? paused : sleepPendingTransport == engine.transportRevision
        stop()
        if preservePause {
            engine.pause()
            sleepPendingTransport = engine.transportRevision
        }
    }

    private func loadSourceDanmaku() async {
        guard LocalDanmakuPreferences.enabled(), LocalDanmakuPreferences.builtinEnabled(), !sourceDanmakuLoaded,
              let channel = sourceChannel, DanmakuSource.has(channel.url) else { return }
        if let sourceDanmakuLoading { await sourceDanmakuLoading.value; return }
        let active = sourceDanmakuGeneration
        let task = Task { [weak self] in
            guard let comments = await DanmakuSource.comments(for: channel.url), !Task.isCancelled, let self,
                  self.sourceDanmakuGeneration == active, !self.catalogDanmaku.selection.hasExplicitChoice,
                  LocalDanmakuPreferences.enabled(), LocalDanmakuPreferences.builtinEnabled() else { return }
            self.sourceDanmaku = comments; self.sourceDanmakuLoaded = true
            self.mediaEnhancements.sourceLoaded(count: comments.count)
        }
        sourceDanmakuLoading = task
        await task.value
        if sourceDanmakuGeneration == active { sourceDanmakuLoading = nil }
    }
    private func begin(_ channel: Channel) {
        engine.pausedForDeviceLock = false
        error = nil; loading = true; showsPicture = false; buffering = false; steps = ["正在解析播放地址"]
        preparationStarted = Date()
        transfer = Transfer(); transfer.host = channel.url.host()
        historyContext = channel.historyContext; requestedResumePosition = channel.resumePosition
        // Zero is an explicit restart. It must never become a lookup of the previous history.
        pendingResume = channel.resumePosition.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        directResumeTarget = nil
        restoringPosition = false; restoredPosition = nil
        skipScope = channel.skipScope ?? channel.historyContext?.id ?? "direct:" + channel.id
        skipSettings = skipScope.map { EpisodeSkipSettings.load(scope: $0, defaults: skipDefaults) } ?? EpisodeSkipSettings()
        skipPass = EpisodeSkipPass(); seekingSegment = false
        savedDownload = channel.url.scheme == DownloadLibrary.scheme
        isLive = channel.playback?.isLive == true || MediaAddress.streamingSchemes.contains(channel.url.scheme?.lowercased() ?? "")
            || LiveCatalog.isRoom(channel.url) || channel.group == L10n.text("Bilibili Live") || MediaDanmakuRegistry.descriptor(for: channel.url)?.live != nil
        if iptv != nil, let explicit = channel.playback?.isLive { isLive = explicit }
        let source = channel.historyContext?.sourceKey
        if !DanmakuSource.has(channel.url), source != Bilibili.siteKey, source != CloudFiles.sourceKey { catalogDanmaku.startAutomatic(channel.historyContext) }
        ErrorReports.shared.playing(live: isLive, format: channel.playback?.format.isEmpty == false ? channel.playback!.format : channel.url.pathExtension,
                                    source: source, danmaku: catalogDanmaku.enabled, sharper: false)
    }
    private func open(_ prepared: Prepared, channel: Channel, selections: KSPlaybackSelections? = nil,
                      preservingPictureInPicture: Bool = false) {
        settleSleepBeforeReopen()
        let pauseForSleep = consumeSleepPause()
        updateRuntimePlaybackPins(Set([channel.url, prepared.url, prepared.audioURL].compactMap { $0 }))
        error = nil; loading = true; showsPicture = false; buffering = false
        remoteSkip.begin(channel: channel, isLive: isLive)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { Diagnostics.shared.failure("player", "KS audio session", error) }
        let descriptor = channel.playback
        directResumeTarget = nil
        var directStartTime = 0.0
        if let disc = prepared.disc, disc.duration > 0, let requested = pendingResume,
           let target = PlaybackHistoryEntry.resumeTarget(requested, duration: disc.duration) {
            directStartTime = target
            directResumeTarget = target
            pendingResume = nil
        }
        steps = [directStartTime > 0 ? "正在恢复播放进度" : "正在连接视频", "等待第一帧画面"]
        Diagnostics.shared.record(.info, "player.startup", "stage=prepared elapsed=\(Date().timeIntervalSince(preparationStarted)) live=\(isLive) format=\(descriptor?.format ?? "")")
        engine.open(url: prepared.url, headers: prepared.headers, mediaID: generation.uuidString,
                    isHLS: prepared.isHLS,
                    disc: prepared.disc, startTime: directStartTime, isLive: isLive,
                    audioURL: prepared.audioURL, audioHeaders: prepared.audioHeaders,
                    cacheIOURL: prepared.cacheIOURL, audioCacheIOURL: prepared.audioCacheIOURL, selections: selections,
                    preservingPictureInPicture: preservingPictureInPicture)
        engine.configureSubtitlePreferences(scope: channel.skipScope ?? channel.historyContext?.id,
                                            preservingSelection: selections != nil)
        if selections != nil { externalSubtitles.restoreAfterReopen(channel) }
        engine.speed = selectedSpeed
        if keepPausedAfterRestore || pauseForSleep { engine.pause() }
        if let disc = prepared.disc, disc.format == .bluray {
            engine.setDiscChapters(disc.chapters.enumerated().map { index, chapter in
                KSPlaybackChapter(id: index, title: chapter.title, start: chapter.time,
                                  end: index + 1 < disc.chapters.count ? disc.chapters[index + 1].time : disc.duration)
            })
        }
        ExternalDisplay.shared.refresh()
    }
    private func consumeSleepPause() -> Bool {
        defer { sleepPendingTransport = nil }
        return sleepPendingTransport == engine.transportRevision
    }
    private func settleSleepBeforeReopen() {
        let shouldPause = sleepFade.isActive && sleepFadeTransport == engine.transportRevision
        // Restore the old media's volume before shutdown clears its identity.
        // A newer viewer transport command supersedes the consumed deadline.
        sleepFade.cancel(); sleepFadeTransport = nil
        if shouldPause {
            engine.pause()
            sleepPendingTransport = engine.transportRevision
        }
    }
    private func updateRuntimePlaybackPins(_ addresses: Set<URL>) {
        let addresses = Set(addresses.filter {
            ["127.0.0.1", "localhost", "::1", "[::1]"].contains($0.host?.lowercased() ?? "")
        })
        guard addresses != runtimePinnedURLs else { return }
        let removed = runtimePinnedURLs.subtracting(addresses)
        runtimePinnedURLs = addresses
        let previous = runtimePinTask
        runtimePinTask = Task {
            await previous?.value
            // Keep host commands ordered through rapid episode/core changes.
            // A delayed release of an old source cannot clear a newer owner.
            for url in removed {
                _ = await EmbeddedPythonHost.shared.setPlaybackPinned(url: url, pinned: false)
                _ = await EmbeddedNodeHost.shared.setPlaybackPinned(url, pinned: false)
            }
            // Multiple URLs may share one source proxy. Releasing its previous
            // address can release that source's owner, so reassert every desired
            // address after all removals rather than only newly added URLs.
            for url in addresses.sorted(by: { $0.absoluteString < $1.absoluteString }) {
                _ = await EmbeddedPythonHost.shared.setPlaybackPinned(url: url, pinned: true)
                _ = await EmbeddedNodeHost.shared.setPlaybackPinned(url, pinned: true)
            }
        }
    }
    private func ready() {
        guard recovery == nil else { return }
        buffering = false
        if iptv != nil, pendingResume == nil { updatePictureState(); return }
        Diagnostics.shared.record(.info, "player.startup", "stage=ready elapsed=\(Date().timeIntervalSince(preparationStarted))")
        if let requested = pendingResume {
            let target = PlaybackHistoryEntry.resumeTarget(requested, duration: duration)
            pendingResume = nil
            guard let target else { loading = false; return }
            restoringPosition = true
            steps = ["正在恢复播放进度"]
            let active = generation
            engine.seek(to: target) { [weak self] success in
                guard let self, self.generation == active else { return }
                self.restoringPosition = false; self.loading = false
                if success { self.restoredPosition = self.position }
                else if !self.engine.seeking { self.error = L10n.text("The player could not restore the saved position. Try again.") }
                if self.editingSkip { self.engine.pause() }
                self.keepPausedAfterRestore = false
            }
        } else {
            if let target = directResumeTarget {
                directResumeTarget = nil
                restoredPosition = position > 0 ? position : target
            }
            loading = false
            if editingSkip { engine.pause() }
            keepPausedAfterRestore = false
        }
    }
    private func updateSubtitles() {
        subtitles.updateKS(lines: engine.subtitleLines, pictureSize: engine.presentationSize)
        aiSubtitles.tick()
    }
    private func updatePictureState() {
        guard recovery == nil else { return }
        buffering = engine.buffering
        guard engine.isReady, !restoringPosition, pendingResume == nil else { return }
        if let choice = iptv, iptvOutputAt == nil {
            guard engine.mediaID == generation.uuidString, engine.hasPicture else { loading = true; return }
            if !engine.tracks.contains(where: { $0.kind == .video }) {
                guard engine.tracks.contains(where: { $0.kind == .audio && $0.selected }), !paused else { return }
                if iptvAudioStart == nil { iptvAudioStart = position }
                guard position - (iptvAudioStart ?? position) >= 0.5 else { return }
            }
            iptvOutputAt = ProcessInfo.processInfo.systemUptime
            iptvWatch?.cancel(); iptvWatch = nil
            switchNotice = nil
            choice.rememberLine()
            IPTVUserStations.shared.didPlay(choice.station)
        }
        loading = false
        if engine.hasPicture && !showsPicture {
            Diagnostics.shared.record(.info, "player.startup", "stage=first-picture elapsed=\(Date().timeIntervalSince(preparationStarted))")
            steps = []
        }
        showsPicture = engine.hasPicture
    }
    private func invalidateCacheDisplay() {
        cacheDisplayRevision = UUID()
        lastCacheSample = nil
        cachedTimeRanges = []
        engine.updateThumbnailCoverage([], invalidating: true)
    }
    /// Upstream-diag control build: one player.frames line every 10 s,
    /// same fields as the 影匣 build 102 line's comparable subset, so a
    /// same-episode run can be diffed against it. The first window only
    /// sets the baseline (counters are cumulative per input).
    private func logFrameSummary() {
        guard let counters = engine.frameCounters else { lastFrameCounters = nil; return }
        let previous = lastFrameCounters
        lastFrameCounters = (counters.rendered, counters.droppedFrames)
        guard let previous, counters.rendered >= previous.rendered else {
            _ = ThreadCPU.consumeWindow()
            return
        }
        let size = engine.presentationSize
        Diagnostics.shared.record(.info, "player.frames",
            "rendered=\(counters.rendered - previous.rendered) dropped=\(counters.droppedFrames &- previous.dropped) tickMaxMs=\(String(format: "%.1f", counters.tickMaxMs)) \(ThreadCPU.consumeWindow()) displayFPS=\(String(format: "%.1f", counters.displayFPS)) fps=\(String(format: "%.2f", engine.frameRate)) size=\(Int(size.width))x\(Int(size.height)) decoder=\(engine.currentDecoder) speed=\(engine.speed) paused=\(paused) buffering=\(buffering) live=\(isLive) pos=\(String(format: "%.1f", position))")
    }
    private func startSampler(generation active: UUID) {
        lastFrameCounters = nil
        liveMaintenance?.cancel(); liveMaintenance = nil
        if isLive, iptv == nil, currentPrepared?.owner != nil {
            liveMaintenance = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(90)) } catch { return }
                    guard let self, self.generation == active else { return }
                    guard UIApplication.shared.applicationState == .active || self.engine.pictureInPictureActive else { continue }
                    await self.maintainLiveAddress(generation: active)
                }
            }
        }
        sampler?.cancel()
        skipTicker?.cancel()
        transferTicker?.cancel()
        enhancementTicker?.cancel()
        videoCacheUsage = nil; videoCacheStatus = nil
        if cacheDisplayOwner != currentPrepared?.owner {
            cacheDisplayOwner = currentPrepared?.owner
            invalidateCacheDisplay()
        }
        transferTicker = Task { [weak self] in
            var rate = PlaybackTransferRate()
            var previousInput: UUID?, previousCounter: String?
            var rateIdentity = UUID()
            var nextTransferLog = 0.0
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                let input = self.engine.inputRevision
                let owner = self.currentPrepared?.owner
                let revision = self.cacheDisplayRevision
                let statistics: MobileMediaServices.VideoCacheStatistics?
                if let owner { statistics = try? await MobileMediaServices.videoCacheStatistics(owner) }
                else { statistics = nil }
                guard !Task.isCancelled, self.generation == active, self.engine.inputRevision == input,
                      self.currentPrepared?.owner == owner else { return }
                guard revision == self.cacheDisplayRevision else { continue }
                self.videoCacheUsage = statistics?.summary.usageText
                let now = ProcessInfo.processInfo.systemUptime
                if let statistics {
                    let ranges = statistics.enabled && !statistics.nativeFallback
                        ? self.engine.cachedTimeRanges(statistics.coverage) + statistics.timeRanges : []
                    self.cachedTimeRanges = ranges
                    self.lastCacheSample = now
                    self.engine.updateThumbnailCoverage(ranges)
                } else if self.lastCacheSample.map({ now - $0 >= 5 }) == true || owner == nil {
                    // A brief statistics outage should not blink the disk ranges.
                    // Never display an unverified snapshot indefinitely.
                    self.cachedTimeRanges = []
                    self.lastCacheSample = nil
                    self.engine.updateThumbnailCoverage([])
                }
                if let statistics {
                    self.videoCacheStatus = statistics.statusText
                } else if self.isLive {
                    self.videoCacheStatus = "直播不使用视频缓存"
                } else if !UserDefaults.standard.bool(forKey: "local.videoCache.enabled") {
                    self.videoCacheStatus = "视频缓存已关闭"
                } else {
                    self.videoCacheStatus = owner == nil ? "当前直接播放，未使用视频缓存" : "缓存状态暂不可用"
                }
                let bytes: Int64, counter: String
                if let disc = self.currentPrepared?.disc {
                    var received = disc.networkBytesRead
                    if let audio = self.currentPrepared?.audioURL, !audio.isFileURL, audio.host != nil {
                        // The full demux counter also includes the primary title.
                        received += min(max(0, self.engine.companionBytesRead), Int64.max - received)
                    }
                    bytes = received
                    counter = "disc"
                } else if let statistics, !statistics.nativeFallback {
                    bytes = statistics.networkBytes
                    counter = "cache"
                } else {
                    bytes = self.engine.bytesRead
                    counter = "input"
                }
                if previousInput != input || previousCounter != counter {
                    rateIdentity = UUID(); previousInput = input; previousCounter = counter
                    nextTransferLog = 0
                }
                self.transfer.received = bytes
                self.transfer.bytesPerSecond = rate.sample(bytes: bytes, at: now, identity: rateIdentity)
                if let speed = self.transfer.bytesPerSecond, now >= nextTransferLog {
                    nextTransferLog = now + 10
                    Diagnostics.shared.record(.info, "player.transfer", "input=\(input.uuidString.prefix(8)) counter=\(counter) received=\(bytes) demux=\(self.engine.bytesRead) bytesPerSecond=\(speed)")
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Network-backed comments must never hold the picture/readiness sampler.
        enhancementTicker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                await self.mediaEnhancements.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Keep skip decisions close to the actual boundary even at higher
        // playback rates; metadata and provider work stay on the slower sampler.
        skipTicker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                self.updateSkipping()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        sampler = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                self.buffering = self.engine.buffering
                self.updatePictureState()
                if self.needsVideoCacheActivation { self.activateVideoCache() }
                self.transfer.required = self.engine.bitrate > 0 ? self.engine.bitrate / 8 : nil
                if var throttle = self.throttle, !self.paused {
                    throttle.update(ahead: max(0, self.engine.bufferedPosition - self.position), waiting: self.buffering,
                                    videoLag: self.engine.boostVideoLag)
                    self.throttle = throttle; self.applyBoost()
                }
                self.remoteSkip.tick(settings: self.skipSettings, duration: self.duration, chapters: self.engine.chapters,
                                     sessionID: self.mediaEnhancements.sessionID, ready: self.mediaEnhancements.serviceReady)
                self.queueUpcomingIfDue()
                ticks += 1
                if ticks % 5 == 0 { self.saveHistory() }
                if ticks % 10 == 0 { self.logFrameSummary() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    private func updateSkipping() {
        remoteSkip.observeTimeline(time: position, revision: engine.timelineRevision,
                                   automatic: seekingSegment || pendingResume != nil || restoringPosition)
        guard iptv == nil, !isLive, !sleepFade.isActive, !editingSkip, !seekingSegment, !engine.seeking, pendingResume == nil, !restoringPosition, engine.isReady else { return }
        guard let action = remoteSkip.nextAction(time: position, duration: duration, playing: !paused && !engine.buffering, enabled: skipSettings.enabled) else { return }
        seekingSegment = true
        let active = generation
        engine.seek(to: action.target) { [weak self] success in
            guard let self, self.generation == active else { return }
            self.seekingSegment = false
            self.remoteSkip.observeTimeline(time: self.position, revision: self.engine.timelineRevision, automatic: success)
            self.remoteSkip.complete(action, succeeded: success)
        }
    }
    private func finished(_ failure: Error?) {
        guard recovery == nil else { return }
        // Live EOF and the output watchdog use the same failure type as a
        // decoder fault. A room must get a new signed URL before any reopen.
        if isLive, iptv == nil, let room = sourceChannel,
           LiveCatalog.isRoom(room.url) || PlaybackQualityRegistry.canRefreshLive(room.url) {
            guard !selectingDiscTitle, preparation == nil || engine.mediaID == generation.uuidString else { return }
            if recoverLiveRoom(after: failure) { return }
            engine.pause()
            error = failure?.localizedDescription ?? "直播连接已结束，请重试。"
            loading = false; buffering = false
            return
        }
        if let failure = failure as? KSPlaybackFailure, deferVideoRecovery(failure) { return }
        if failure == nil, !isLive, SleepTimer.shared.endsWithItem {
            saveHistory(completed: true)
            _ = SleepTimer.shared.itemEnded()
            engine.pause()
            return
        }
        if failure == nil, sleepFade.isActive {
            sleepFade.cancel(); engine.pause(); saveHistory(completed: true)
            return
        }
        if iptv != nil {
            if failure != nil || isLive || iptvOutputAt == nil {
                iptvFailed(networkOffline: IPTVNetworkPath.shared.offline)
            }
            return
        }
        if let failure {
            Diagnostics.shared.record(.warning, "player.recovery", "event=failure code=\(PlaybackFailureDiagnostics.codes(failure)) attempts=\(recoveryAttempts) decoderAttempts=\(decoderRecoveryAttempts) \(engine.failureDiagnostic)")
            if failure is KSPlaybackFailure {
                // First-open incompatibility needs another line/decoder. Only a
                // decoder that already presented this input may be rebuilt once.
                if engine.hasPresentedPicture, decoderRecoveryAttempts == 0,
                   recoverPlayback(reusePrepared: true, decoderFailure: failure as? KSPlaybackFailure) { return }
            } else if recoverPlayback() { return }
            engine.pause()
            error = failure.localizedDescription; loading = false; buffering = false
            Diagnostics.shared.record(.error, "player.recovery", "event=terminal code=\(PlaybackFailureDiagnostics.codes(failure)) \(engine.failureDiagnostic)")
            return
        }
        // play() seeks from EOF and its completion follows the latest engine
        // intent. A delayed session callback must not override a later pause.
        if looping { engine.play(); return }
        saveHistory(completed: true)
        guard !manualEpisodeSelection else { return }
        if playsOn(), playUpcoming() { return }
        onPlaybackEnded?()
    }
    func saveHistory(completed: Bool = false, item: AVPlayerItem? = nil) {
        guard let context = historyContext, engine.isReady, pendingResume == nil, !restoringPosition, !seekingSegment, !engine.seeking else { return }
        history.record(context, position: completed && duration > 0 ? duration : position, duration: duration)
    }
    func choose(quality: Int?) {
        guard let channel = playing, quality != self.quality else { return }
        let sourceURL = sourceChannel?.url ?? channel.url, requested = quality
        let savedPosition = position
        cancelDiscSelection()
        recovery?.cancel(); recovery = nil
        liveRoomRecovery = LiveRoomRecovery()
        preparation?.cancel(); discardUpcoming(); saveHistory()
        generation = UUID(); let active = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            do {
                var next: Channel
                var roomResult: (channel: Channel, qualities: [StreamQuality], current: Int?)?
                if let room = IPTVRoomAddress(sourceURL) {
                    let request = Channel(name: channel.name, group: channel.group, url: room.withQuality(requested).url)
                    let resolved = try await LiveCatalog.resolve(request)
                    roomResult = resolved
                    next = resolved.channel
                } else if let resolved = try await PlaybackQualityRegistry.resolve(for: sourceURL, quality: requested) {
                    next = Channel(name: channel.name, group: resolved.group, url: resolved.url, logo: channel.logo,
                                   headers: resolved.headers, skipScope: channel.skipScope, historyContext: channel.historyContext,
                                   resumePosition: savedPosition, subtitles: resolved.subtitles, playback: resolved.playback)
                } else if let url = requested.flatMap({ id in self.qualities.first { $0.id == id }?.url }) ?? self.automatic {
                    next = Channel(name: channel.name, group: channel.group, url: url, logo: channel.logo, headers: channel.headers,
                                   skipScope: channel.skipScope, historyContext: channel.historyContext, resumePosition: savedPosition,
                                   subtitles: channel.subtitles, playback: channel.playback)
                } else { return }
                if LiveCatalog.isRoom(next.url) { next = try await LiveCatalog.resolve(next).channel }
                let prepared = try await self.prepare(next)
                guard self.generation == active, !Task.isCancelled else { Self.release(next, prepared); return }
                if let previous = self.currentPrepared { Self.release(channel, previous) }
                self.pendingResume = self.isLive ? nil : savedPosition; self.restoringPosition = false; self.keepPausedAfterRestore = self.paused
                self.currentPrepared = prepared; self.quality = roomResult?.current ?? requested; self.playing = next
                if self.isLive, PlaybackQualityRegistry.canRefreshLive(next.url) {
                    self.sourceChannel = next
                    self.qualities = PlaybackQualityRegistry.qualities(for: next.url)
                    self.quality = PlaybackQualityRegistry.selected(for: next.url) ?? requested
                }
                if let roomResult { self.qualities = roomResult.qualities }
                self.externalSubtitles.begin(next, playing: prepared.url)
                self.open(prepared, channel: next)
                self.startSampler(generation: active)
            } catch {
                guard self.generation == active, !Task.isCancelled else { return }
                self.switchNotice = error.localizedDescription
                self.startSampler(generation: active)
            }
        }
    }
    private func reopenCurrent() {
        guard let channel = playing, let prepared = currentPrepared else { return }
        cancelDiscSelection()
        recovery?.cancel(); recovery = nil
        preparation?.cancel(); preparation = nil
        if let choice = iptv {
            // Decoder changes create a new input with the same station, catchup mode and pause intent.
            // Re-arm the first-output deadline on this new input just like a manual line change.
            guard let reference = sourceChannel else { return }
            let resume = isLive ? nil : position
            var next = choice
            next.started = ProcessInfo.processInfo.systemUptime
            next.attempted = []; next.refreshed = false
            startIPTV(next, reference: reference, resume: resume, preservingPlaybackIntent: true)
            return
        }
        saveHistory(); pendingResume = position; keepPausedAfterRestore = paused
        let selections = engine.selections
        externalSubtitles.prepareForReopen()
        generation = UUID()
        open(prepared, channel: channel, selections: selections); startSampler(generation: generation)
    }
    private func activateVideoCache() {
        guard !manualEpisodeSelection else { return }
        if currentPrepared?.owner != nil { needsVideoCacheActivation = false; return }
        guard cachePreparation == nil, preparation == nil, recovery == nil, !isLive,
              !engine.pictureInPictureActive, !PictureInPicture.shared.busy, !engine.seeking, !restoringPosition,
              !selectingDiscTitle, let channel = playing, let original = currentPrepared,
              original.owner == nil, original.disc == nil, engine.mediaID != nil else { return }
        let active = generation, input = engine.inputRevision, identity = UUID()
        cachePreparationID = identity
        cachePreparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.cachePreparationID == identity { self.cachePreparation = nil } }
            do {
                let prepared = try await self.prepare(channel)
                guard !Task.isCancelled, self.cachePreparationID == identity, self.generation == active,
                      self.playing?.id == channel.id, self.preparation == nil, self.recovery == nil,
                      self.engine.inputRevision == input, !self.engine.pictureInPictureActive, !PictureInPicture.shared.busy,
                      !self.engine.seeking, !self.restoringPosition else {
                    Self.release(channel, prepared, preservingSource: self.playing?.id == channel.id)
                    return
                }
                guard prepared.owner != nil else {
                    self.needsVideoCacheActivation = false
                    Self.release(channel, prepared, preservingSource: true)
                    return
                }
                let selections = self.engine.selections
                // Reading and cache setup leave the active player running. Use
                // the latest transport state when the replacement is ready.
                self.pendingResume = self.pendingResume ?? self.position
                self.keepPausedAfterRestore = self.paused
                self.restoringPosition = false
                self.currentPrepared = prepared
                self.needsVideoCacheActivation = false
                self.externalSubtitles.prepareForReopen()
                self.generation = UUID()
                self.open(prepared, channel: channel, selections: selections)
                if self.keepPausedAfterRestore { self.engine.pause() }
                self.startSampler(generation: self.generation)
                Self.release(channel, original, preservingSource: true)
            } catch {
                guard !Task.isCancelled, self.cachePreparationID == identity, self.generation == active else { return }
                self.needsVideoCacheActivation = false
                self.switchNotice = error.localizedDescription
            }
        }
    }
    func selectDiscTitle(_ playlist: UInt32) {
        guard !selectingDiscTitle, let channel = playing, let previous = currentPrepared,
              let disc = previous.disc, disc.playlist != playlist,
              disc.titles.contains(where: { $0.playlist == playlist }), let backing = previous.backingURL else { return }
        cancelDiscSelection()
        recovery?.cancel(); recovery = nil
        generation = UUID()
        preparation?.cancel(); preparation = nil; discardUpcoming()
        startSampler(generation: generation)
        selectingDiscTitle = true
        let active = generation, selection = discSelectionID
        discSelection = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.discSelectionID == selection { self.selectingDiscTitle = false; self.discSelection = nil }
            }
            do {
                let replacement = try await DiscPlayback.prepare(url: backing, headers: previous.backingHeaders, playlist: playlist)
                guard self.generation == active, self.discSelectionID == selection, !Task.isCancelled else { replacement.close(); return }
                self.settleSleepBeforeReopen()
                let wasPaused = self.paused
                self.engine.shutdown()
                previous.disc?.close()
                var prepared = previous
                prepared.disc = replacement
                self.pendingResume = nil; self.restoringPosition = false; self.keepPausedAfterRestore = wasPaused
                self.currentPrepared = prepared; self.loading = true; self.showsPicture = false; self.error = nil
                var descriptor = channel.playback ?? PlaybackDescriptor(format: "iso")
                descriptor.discPlaylist = Int(playlist)
                self.playing = channel.withPlayback(descriptor)
                if let source = self.sourceChannel { self.sourceChannel = source.withPlayback(descriptor) }
                self.open(prepared, channel: channel)
                if wasPaused { self.engine.pause() }
            } catch {
                guard self.generation == active, self.discSelectionID == selection, !Task.isCancelled else { return }
                self.switchNotice = error.localizedDescription
            }
        }
    }
    private func cancelDiscSelection() {
        discSelectionID = UUID(); discSelection?.cancel(); discSelection = nil; selectingDiscTitle = false
    }
    func stop() { stop(preservingPictureInPicture: false) }
    private func stop(preservingPictureInPicture: Bool) {
        // Retire metadata presentation before engine resets invalidate its views.
        presentedChannel = nil
        liveMaintenance?.cancel(); liveMaintenance = nil
        backgroundHold?.cancel(); backgroundHold = nil; deferredVideoRecovery = nil
        sleepFade.cancel(); sleepFadeRevision = nil; sleepFadeTransport = nil; sleepPendingTransport = nil
        iptvWatch?.cancel(); iptvWatch = nil
        iptv = nil; iptvOutputAt = nil; iptvAudioStart = nil
        updateRuntimePlaybackPins([])
        needsVideoCacheActivation = false
        cachePreparationID = UUID(); cachePreparation?.cancel(); cachePreparation = nil
        cancelDiscSelection()
        saveHistory()
        generation = UUID()
        recovery?.cancel(); recovery = nil; recoveryAttempts = 0; decoderRecoveryAttempts = 0; lastRecovery = nil
        liveRoomRecovery = LiveRoomRecovery()
        enhancementTicker?.cancel(); enhancementTicker = nil; selectingDiscTitle = false
        preparation?.cancel(); preparation = nil; sampler?.cancel(); sampler = nil
        skipTicker?.cancel(); skipTicker = nil
        transferTicker?.cancel(); transferTicker = nil
        discardUpcoming()
        if let playing, let currentPrepared { Self.release(playing, currentPrepared, retainForResume: !isLive) }
        currentPrepared = nil; automatic = nil
        aiSubtitles.stop()
        remoteSkip.stop(); mediaEnhancements.stop(); externalSubtitles.stop(); subtitles.resetKS()
        if preservingPictureInPicture { engine.prepareForInputReplacement() }
        else { engine.shutdown() }
        player.pause(); player.removeAllItems()
        catalogDanmaku.clear(); sourceDanmaku = []; chatGeneration = UUID(); chat?.stop(); chat = nil
        sourceDanmakuGeneration = UUID()
        sourceDanmakuLoading?.cancel(); sourceDanmakuLoading = nil; sourceDanmakuLoaded = false
        if playing != nil { ErrorReports.shared.stoppedPlaying() }
        playing = nil; sourceChannel = nil; activeChannelID = nil; historyContext = nil; pendingResume = nil; directResumeTarget = nil
        requestedResumePosition = nil; restoredPosition = nil; restoringPosition = false; keepPausedAfterRestore = false
        skipScope = nil; skipPass = EpisodeSkipPass(); skipSettings = EpisodeSkipSettings()
        editingSkip = false; resumeAfterEditing = false; seekingSegment = false
        transfer = Transfer(); videoCacheUsage = nil; videoCacheStatus = nil
        cacheDisplayOwner = nil
        invalidateCacheDisplay()
        steps = []; switchNotice = nil; orientationPolicy = PlaybackOrientationPolicy()
        qualities = []; quality = nil; showsPicture = false; buffering = false; loading = true
        onPlaybackEnded = nil; onUnplayableFile = nil; upcomingEpisode = nil; onAdvance = nil; playsOn = { false }
        clearBoost(); healthyPrefetchSince = nil; upcomingAttempted = false; advancing = false; manualEpisodeSelection = false
        manualEpisodeSelectionOwner = nil; interruptedEpisodePreparation = nil
        episodeRecoveryIntent = nil; interruptedEpisodeRecovery = nil
    }
    private func scheduleBackgroundHold() {
        backgroundHold?.cancel()
        let active = generation, input = engine.inputRevision
        backgroundHold = Task { @MainActor [weak self] in
            // AVKit starts automatic PiP during the background transition.
            // Give its willStart callback ownership before pausing an inline
            // video whose display link can no longer produce pictures.
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.generation == active, self.engine.inputRevision == input,
                  UIApplication.shared.applicationState == .background,
                  !PictureInPicture.shared.busy, !self.engine.pictureInPictureActive else { return }
            self.backgroundHold = nil
            self.engine.suspendForBackground()
        }
    }
    private func deferVideoRecovery(_ failure: KSPlaybackFailure, position: Double? = nil, timeline: Int? = nil) -> Bool {
        guard UIApplication.shared.applicationState != .active, currentPrepared != nil,
              engine.mediaID != nil, !selectingDiscTitle,
              preparation == nil || engine.mediaID == generation.uuidString,
              playing != nil || sourceChannel != nil else { return false }
        deferredVideoRecovery = (generation, engine.inputRevision, failure,
                                 position ?? pendingResume ?? directResumeTarget ?? self.position, timeline ?? engine.timelineRevision)
        engine.suspendForBackground()
        error = nil; loading = false; buffering = false
        Diagnostics.shared.record(.info, "player.recovery", "event=deferred-background \(engine.failureDiagnostic)")
        return true
    }
    private func recoverAfterForeground() {
        backgroundHold?.cancel(); backgroundHold = nil
        guard let prepared = currentPrepared, engine.mediaID != nil else { return }
        if let deferred = deferredVideoRecovery {
            deferredVideoRecovery = nil
            if deferred.generation == generation, deferred.input == engine.inputRevision {
                pendingResume = engine.timelineRevision == deferred.timeline ? deferred.position : position
                // A failed native decoder stays stopped until its replacement
                // can open in the foreground. Keep the same cached readers and
                // the latest explicit pause/seek intent, including paused return.
                if decoderRecoveryAttempts == 0,
                   recoverPlayback(reusePrepared: true, decoderFailure: deferred.failure) { return }
                finished(deferred.failure)
                return
            }
        }
        // The cache and HLS proxy can use loopback URLs; the disc reader owns its original input.
        // Returning from PiP changes the surface; it does not invalidate any of those readers.
        engine.resumeAfterForeground()
        guard !paused else { return }
        if prepared.disc?.isAvailable == false || error != nil {
            if iptv != nil { iptvFailed(networkOffline: IPTVNetworkPath.shared.offline) }
            else { _ = recoverPlayback() }
        }
    }
    /// Signed HLS maintenance changes the proxy's next playlist request only.
    /// A healthy native input, picture, PiP and transport intent stay in place.
    private func maintainLiveAddress(generation active: UUID) async {
        guard generation == active, !Task.isCancelled, isLive, iptv == nil,
              recovery == nil, preparation == nil,
              let prepared = currentPrepared, let owner = prepared.owner,
              let previous = prepared.backingURL, let room = sourceChannel,
              LiveCatalog.isRoom(room.url) || PlaybackQualityRegistry.canRefreshLive(room.url) else { return }
        let input = engine.inputRevision, selected = quality
        let parameters: [String: JSONValue] = ["id": .string(owner), "url": .string(prepared.url.absoluteString),
                                               "expectedURL": .string(previous.absoluteString)]
        do {
            let status = try await MobileMediaServices.call("playback.live.status", parameters)
            guard status.object?["renewable"] == .bool(true), generation == active,
                  engine.inputRevision == input, !Task.isCancelled, quality == selected else { return }
            let fresh: Channel
            if let address = IPTVRoomAddress(room.url) {
                let request = Channel(name: room.name, group: room.group, url: address.withQuality(selected).url, logo: room.logo)
                fresh = try await LiveCatalog.resolve(request).channel
            } else if LiveCatalog.isRoom(room.url) {
                var address = URLComponents(url: room.url, resolvingAgainstBaseURL: false)
                var items = (address?.queryItems ?? []).filter { $0.name != "q" }
                if let selected { items.append(URLQueryItem(name: "q", value: String(selected))) }
                address?.queryItems = items
                let request = Channel(name: room.name, group: room.group, url: address?.url ?? room.url, logo: room.logo)
                fresh = try await LiveCatalog.resolve(request).channel
            } else if let resolved = try await PlaybackQualityRegistry.resolve(for: room.url, quality: selected) {
                fresh = Channel(name: room.name, group: resolved.group, url: resolved.url, logo: room.logo,
                    headers: resolved.headers, skipScope: room.skipScope, historyContext: room.historyContext,
                    subtitles: resolved.subtitles, playback: resolved.playback)
            }
            else { return }
            guard generation == active, engine.inputRevision == input, !Task.isCancelled,
                  quality == selected, sourceChannel?.url == room.url, currentPrepared?.owner == owner,
                  recovery == nil, preparation == nil else { return }
            var update = parameters
            update["upstreamURL"] = .string(fresh.url.absoluteString)
            update["headers"] = .object(fresh.headers.mapValues(JSONValue.string))
            let result = try await MobileMediaServices.call("playback.live.renew", update)
            guard result.object?["renewed"] == .bool(true), generation == active,
                  engine.inputRevision == input, !Task.isCancelled, quality == selected,
                  sourceChannel?.url == room.url, currentPrepared?.owner == owner else { return }
            currentPrepared?.backingURL = fresh.url
            currentPrepared?.backingHeaders = fresh.headers
            playing = fresh
            if !LiveCatalog.isRoom(room.url) { sourceChannel = fresh }
            Diagnostics.shared.record(.info, "player.live", "event=signature-renewed input=retained")
        } catch {
            // A failed maintenance request is not evidence of interrupted
            // playback. The output watchdog still owns actual stream recovery.
            guard generation == active, engine.inputRevision == input, !Task.isCancelled else { return }
            Diagnostics.shared.record(.warning, "player.live", "event=signature-renewal-unavailable input=retained")
        }
    }
    @discardableResult private func recoverLiveRoom(after failure: Error?) -> Bool {
        guard isLive, iptv == nil, !manualEpisodeSelection, !selectingDiscTitle, recovery == nil,
              let room = sourceChannel, LiveCatalog.isRoom(room.url) || PlaybackQualityRegistry.canRefreshLive(room.url),
              preparation == nil || engine.mediaID == generation.uuidString else { return false }
        let input = engine.inputRevision
        guard let firstDelay = liveRoomRecovery.delay(input: input, stableOutput: engine.liveOutputWasStable) else { return false }
        let request: Channel
        if let address = IPTVRoomAddress(room.url) {
            request = Channel(name: room.name, group: room.group, url: address.withQuality(quality).url, logo: room.logo)
        } else if LiveCatalog.isRoom(room.url), let quality, var address = URLComponents(url: room.url, resolvingAgainstBaseURL: false) {
            var items = (address.queryItems ?? []).filter { $0.name != "q" }
            items.append(URLQueryItem(name: "q", value: String(quality)))
            address.queryItems = items
            request = Channel(name: room.name, group: room.group, url: address.url ?? room.url, logo: room.logo)
        } else { request = room }
        cancelDiscSelection()
        preparation?.cancel(); preparation = nil; discardUpcoming()
        deferredVideoRecovery = nil
        generation = UUID(); let active = generation
        restoringPosition = false; seekingSegment = false; pendingResume = nil
        preparationStarted = Date()
        error = nil; loading = true; buffering = false
        steps = ["直播连接中断，正在刷新播放地址"]
        Diagnostics.shared.record(.warning, "player.live", "event=refresh-begin code=\(failure.map(PlaybackFailureDiagnostics.codes) ?? "eof")")
        recovery = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.recovery = nil } }
            var delay = firstDelay
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: delay)
                    // Background inline playback owns no visible output. PiP
                    // remains a visible player and may refresh its connection.
                    while UIApplication.shared.applicationState != .active && !self.engine.pictureInPictureActive {
                        try await Task.sleep(for: .milliseconds(250))
                        guard self.generation == active else { return }
                    }
                    guard self.generation == active, !Task.isCancelled else { return }
                    let resolved: (channel: Channel, qualities: [StreamQuality], current: Int?)
                    if LiveCatalog.isRoom(request.url) {
                        resolved = try await LiveCatalog.resolve(request)
                    } else if let fresh = try await PlaybackQualityRegistry.resolve(for: request.url, quality: self.quality) {
                        let channel = Channel(name: room.name, group: fresh.group, url: fresh.url, logo: room.logo,
                            headers: fresh.headers, skipScope: room.skipScope, historyContext: room.historyContext,
                            subtitles: fresh.subtitles, playback: fresh.playback)
                        resolved = (channel, PlaybackQualityRegistry.qualities(for: fresh.url), PlaybackQualityRegistry.selected(for: fresh.url))
                    } else { throw KSPlaybackFailure(message: "直播来源信息已失效，请重新打开房间。") }
                    guard self.generation == active, !Task.isCancelled else { return }
                    let prepared = try await self.prepare(resolved.channel)
                    guard self.generation == active, !Task.isCancelled else {
                        Self.release(resolved.channel, prepared)
                        return
                    }
                    // The app can leave the foreground during network work.
                    // Release that unopened result and wait before resolving again.
                    guard UIApplication.shared.applicationState == .active || self.engine.pictureInPictureActive else {
                        Self.release(resolved.channel, prepared)
                        delay = .milliseconds(250)
                        continue
                    }
                    self.settleSleepBeforeReopen()
                    let wasPaused = self.paused
                    let selections = self.engine.selections
                    self.externalSubtitles.prepareForReopen()
                    let previous = self.currentPrepared, previousChannel = self.playing ?? room
                    self.currentPrepared = prepared; self.playing = resolved.channel; self.automatic = prepared.url
                    if !LiveCatalog.isRoom(room.url) { self.sourceChannel = resolved.channel }
                    self.qualities = resolved.qualities; self.quality = resolved.current ?? self.quality
                    self.keepPausedAfterRestore = wasPaused
                    self.recovery = nil
                    self.open(prepared, channel: resolved.channel, selections: selections, preservingPictureInPicture: true)
                    if let previous { Self.release(previousChannel, previous) }
                    guard self.generation == active, !Task.isCancelled else { return }
                    self.mediaEnhancements.begin(channel: resolved.channel, sessionID: active.uuidString.lowercased(), engine: self.engine)
                    self.startSampler(generation: active)
                    Diagnostics.shared.record(.info, "player.live", "event=refreshed paused=\(wasPaused)")
                    return
                } catch {
                    guard self.generation == active, !Task.isCancelled else { return }
                    if let next = self.liveRoomRecovery.delay(input: input, stableOutput: false) {
                        delay = next
                        continue
                    }
                    self.engine.pause()
                    self.error = error.localizedDescription; self.loading = false; self.buffering = false
                    Diagnostics.shared.record(.error, "player.live", "event=refresh-exhausted code=\(PlaybackFailureDiagnostics.codes(error))")
                    return
                }
            }
        }
        return true
    }
    @discardableResult private func recoverPlayback(reusePrepared: Bool = false, decoderFailure: KSPlaybackFailure? = nil) -> Bool {
        guard !manualEpisodeSelection, recovery == nil, recoveryAttempts < 2, !selectingDiscTitle,
              preparation == nil || engine.mediaID == generation.uuidString,
              let selected = playing ?? sourceChannel else { return false }
        let source: Channel
        if !reusePrepared, let room = sourceChannel, let address = IPTVRoomAddress(room.url) {
            source = Channel(name: room.name, group: room.group, url: address.withQuality(quality).url)
        } else if !reusePrepared, let room = sourceChannel, LiveCatalog.isRoom(room.url) { source = room }
        else { source = selected }
        if reusePrepared, currentPrepared == nil { return false }
        if let lastRecovery, Date().timeIntervalSince(lastRecovery) < 2 { return false }
        saveHistory()
        cancelDiscSelection()
        preparation?.cancel(); preparation = nil; discardUpcoming()
        let previousRecovery = lastRecovery
        recoveryAttempts += 1; lastRecovery = Date()
        deferredVideoRecovery = nil
        Diagnostics.shared.record(.info, "player.recovery", "event=begin reuseInput=\(reusePrepared) attempt=\(recoveryAttempts) \(engine.failureDiagnostic)")
        let savedPosition = pendingResume ?? directResumeTarget ?? position, savedTimeline = engine.timelineRevision
        if !isLive, iptv == nil, let presentedChannel {
            episodeRecoveryIntent = EpisodeRecoveryIntent(channel: presentedChannel, position: savedPosition, timeline: savedTimeline,
                reusePrepared: reusePrepared, failure: decoderFailure, previousRecovery: previousRecovery)
        }
        generation = UUID(); let active = generation
        restoringPosition = false; seekingSegment = false; pendingResume = nil; directResumeTarget = nil
        preparationStarted = Date()
        error = nil; loading = true; buffering = false
        steps = [reusePrepared ? "正在恢复视频解码" : "正在重新解析播放地址"]
        recovery = Task { [weak self] in
            guard let self, self.generation == active, !Task.isCancelled else { return }
            defer { if self.generation == active { self.episodeRecoveryIntent = nil } }
            if reusePrepared, UIApplication.shared.applicationState != .active {
                // The app can leave the foreground after finished() schedules
                // this task. A queued retry must not open hardware in that gap.
                self.recovery = nil
                self.recoveryAttempts = max(0, self.recoveryAttempts - 1)
                self.lastRecovery = previousRecovery
                _ = self.deferVideoRecovery(decoderFailure ?? KSPlaybackFailure(message: "视频解码暂不可用。"),
                                            position: savedPosition, timeline: savedTimeline)
                return
            }
            do {
                let channel = !reusePrepared && LiveCatalog.isRoom(source.url) ? try await LiveCatalog.resolve(source).0 : source
                let prepared: Prepared
                if reusePrepared, let current = self.currentPrepared { prepared = current }
                else { prepared = try await self.prepare(channel) }
                guard self.generation == active, !Task.isCancelled else {
                    if !reusePrepared { Self.release(channel, prepared) }
                    return
                }
                // Take the latest intent: pause/seek can be used while network
                // preparation runs. Shutdown callbacks belong to the old epoch.
                self.settleSleepBeforeReopen()
                let wasPaused = self.paused
                let resume = self.engine.seeking || self.engine.timelineRevision != savedTimeline ? self.position : savedPosition
                let selections = self.engine.selections
                if reusePrepared { self.decoderRecoveryAttempts += 1 }
                self.externalSubtitles.prepareForReopen()
                self.engine.shutdown()
                if !reusePrepared, let previous = self.currentPrepared { Self.release(source, previous) }
                self.currentPrepared = prepared; self.playing = channel
                self.pendingResume = self.isLive ? nil : resume; self.keepPausedAfterRestore = wasPaused
                self.recovery = nil
                self.open(prepared, channel: channel, selections: selections)
                self.startSampler(generation: active)
                Diagnostics.shared.record(.info, "player.recovery", "event=reopened attempt=\(self.recoveryAttempts) resume=\(self.pendingResume ?? 0) paused=\(wasPaused)")
            } catch {
                guard self.generation == active, !Task.isCancelled else { return }
                self.engine.pause()
                self.error = error.localizedDescription; self.loading = false; self.buffering = false
                Diagnostics.shared.record(.error, "player.recovery", "event=prepare-failed code=\(PlaybackFailureDiagnostics.codes(error)) attempt=\(self.recoveryAttempts)")
            }
            if self.generation == active { self.recovery = nil }
        }
        return true
    }
    private func listen(room: Int) {
        chat?.stop()
        chatGeneration = UUID()
        let activeChat = chatGeneration
        let chat = BilibiliLiveChat(room: room); self.chat = chat
        chat.start { [weak self] text, color, position in
            Task { @MainActor [weak self] in
                guard let self, self.chatGeneration == activeChat else { return }
                self.sourceDanmaku.append(Danmaku(time: max(self.position + 0.2, self.sourceDanmaku.last?.time ?? 0), position: position, color: color, text: text))
                if self.sourceDanmaku.count > 4000 { self.sourceDanmaku.removeFirst(1000) }
            }
        }
    }
    private struct Prepared {
        var url: URL
        var headers: [String: String]
        var owner: String?
        var backingURL: URL?
        var backingHeaders: [String: String] = [:]
        var disc: DiscPlaybackResource?
        var isHLS = false
        var audioURL: URL?
        var audioHeaders: [String: String] = [:]
        var cacheIOURL: URL?
        var audioCacheIOURL: URL?
    }
    nonisolated private static func refreshHuyaFLV(_ previous: URL) async throws -> (url: URL, headers: [String: String]) {
        guard let fresh = try await PlaybackQualityRegistry.resolve(for: previous, quality: PlaybackQualityRegistry.selected(for: previous)),
              isHuyaFLV(fresh.url), fresh.playback?.isLive == true else {
            throw TVError.unsupported("虎牙直播地址已失效，请重新打开房间。")
        }
        try Task.checkCancellation()
        return (fresh.url, fresh.headers)
    }
    nonisolated private static func isHuyaFLV(_ address: URL) -> Bool {
        let host = address.host()?.lowercased() ?? ""
        return (host == "flv.huya.com" || host.hasSuffix(".flv.huya.com"))
            && address.pathExtension.lowercased() == "flv"
    }
    private func prepare(_ channel: Channel) async throws -> Prepared {
        var address = channel.url
        var headers = channel.headers
        try Task.checkCancellation()
        // A source's HTTP URL is already a native FFmpeg input. Only relocate
        // a suspended local server; keep its path, selected quality and query.
        if address.scheme == "http", ["127.0.0.1", "localhost"].contains(address.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(address) { address = relocated }
        if CloudFiles.isFile(address) { address = try await CloudFiles.prepare(address) }
        if let source = await CloudStreams.source(for: address) {
            address = source.url; headers.merge(source.headers) { _, value in value }
        }
        try Task.checkCancellation()
        if address.scheme == DownloadLibrary.scheme {
            address = try await DownloadLibrary.shared.playbackAddress(for: address, preserveContainer: true) { _ in }
        }
        if address.scheme == HongguoStreams.scheme {
            address = try await HongguoStreams.playbackURL(for: address)
        }
        if let upstream = LiveRepair.upstream(address) {
            headers.merge(LiveRepair.headers(for: address)) { _, value in value }; address = upstream
        }
        if isLive, Self.isHuyaFLV(address), PlaybackQualityRegistry.canRefreshLive(address) {
            let local = try await LiveFLVRemux.open(address, headers: headers, refresh: Self.refreshHuyaFLV)
            do { try Task.checkCancellation() } catch { Remux.stop(local); throw error }
            return Prepared(url: local, headers: [:], backingURL: address, backingHeaders: headers)
        }
        var descriptor = channel.playback
        if let audio = descriptor?.audioURL, audio.scheme == "http", ["127.0.0.1", "localhost"].contains(audio.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(audio) { descriptor?.audioURL = relocated }
        let playlist = descriptor?.discPlaylist.flatMap(UInt32.init(exactly:))
        let isHLS: Bool
        switch try await DiscPlayback.resolveInput(url: address, headers: headers, format: descriptor?.format, formatDeclared: descriptor?.formatDeclared, playlist: playlist) {
        case .media(let playlist):
            isHLS = playlist
            if playlist {
                if descriptor == nil { descriptor = PlaybackDescriptor(format: "m3u8") }
                else { descriptor?.format = "m3u8" }
            }
        case .title(let disc):
            do { try Task.checkCancellation() }
            catch { disc.close(); throw error }
            return Prepared(url: address, headers: headers, backingURL: address, backingHeaders: headers, disc: disc,
                            audioURL: descriptor?.audioURL, audioHeaders: descriptor?.audioHeaders ?? [:])
        }
        let next = Channel(name: channel.name, group: channel.group, url: address, logo: channel.logo, headers: headers,
                           skipScope: channel.skipScope, historyContext: channel.historyContext, resumePosition: channel.resumePosition,
                           subtitles: channel.subtitles, playback: descriptor)
        let resumeIdentity = next.historyContext.map { [$0.historyIdentity, $0.episodeFlag, $0.episodeID] } ?? []
        let prepared = try await MobileMediaServices.preparePlayable(next,
            cacheEnabled: UserDefaults.standard.bool(forKey: "local.videoCache.enabled"),
            sizeGB: max(1, min(4, UserDefaults.standard.integer(forKey: "local.videoCache.sizeGB"))),
            adClean: UserDefaults.standard.bool(forKey: "local.hlsAdClean"), isLive: isLive,
            scopeIPTVHeaders: iptv != nil || sourceChannel.flatMap { IPTVRoomAddress($0.url) } != nil, resumeIdentity: resumeIdentity)
        return Prepared(url: prepared.url, headers: prepared.headers, owner: prepared.ownerID, backingURL: address,
                        isHLS: isHLS, audioURL: prepared.audioURL, audioHeaders: prepared.audioHeaders,
                        cacheIOURL: prepared.cacheIOURL, audioCacheIOURL: prepared.audioCacheIOURL)
    }
    private static func release(_ channel: Channel, _ prepared: Prepared, retainForResume: Bool = false, preservingSource: Bool = false) {
        if Remux.isRemuxed(prepared.url) { Remux.stop(prepared.url) }
        if let owner = prepared.owner {
            Task { _ = try? await MobileMediaServices.call("playback.release", ["id": .string(owner), "retainForResume": .bool(retainForResume)]) }
        }
        prepared.disc?.close()
        // A cache handoff borrows the playing source, including a Hongguo
        // decrypting proxy or a cloud playlist's authentication headers.
        guard !preservingSource else { return }
        HongguoStreams.stop(channel.url)
        CloudStreams.stop(prepared.backingURL ?? prepared.url)
    }
    /// A manual episode intent keeps at most a matching prepared next episode. The caller
    /// waits for cancelled native work to finish before resolving its final swipe target.
    func suspendEpisodePrefetch(for episode: Episode?, context: PlaybackHistoryContext, owner: UUID) -> [Task<Void, Never>] {
        guard iptv == nil, !isLive else { return [] }
        manualEpisodeSelection = true; manualEpisodeSelectionOwner = owner
        healthyPrefetchSince = nil
        let previous = [preparation, recovery, cachePreparation, upcomingTask, prefetchWarm].compactMap { $0 }
        if preparation != nil, currentPrepared == nil { interruptedEpisodePreparation = presentedChannel }
        if recovery != nil, let intent = episodeRecoveryIntent {
            interruptedEpisodeRecovery = intent
            interruptedEpisodePreparation = intent.channel
            episodeRecoveryIntent = nil
            recoveryAttempts = max(0, recoveryAttempts - 1); lastRecovery = intent.previousRecovery
        }
        for task in previous { task.cancel() }
        preparation = nil; recovery = nil
        cachePreparation = nil; cachePreparationID = UUID()
        upcomingTask = nil; prefetchWarm = nil; prefetchWarmID = UUID()
        if episode.map({ upcomingMatches($0, context: context) }) != true {
            if let (channel, prepared) = upcoming { Self.release(channel, prepared) }
            upcoming = nil; prefetchComplete = false
        }
        return previous
    }

    /// Return only this still-current cancelled preparation. The view checks that the player
    /// is still presented before resuming it; closing the player must not restart playback.
    func resumeEpisodePrefetch(owner: UUID) -> Channel? {
        guard manualEpisodeSelection, manualEpisodeSelectionOwner == owner else { return nil }
        manualEpisodeSelection = false; manualEpisodeSelectionOwner = nil
        healthyPrefetchSince = nil; upcomingAttempted = false
        defer { interruptedEpisodePreparation = nil }
        guard preparation == nil, let interruptedEpisodePreparation,
              interruptedEpisodePreparation == presentedChannel else { return nil }
        if interruptedEpisodeRecovery != nil { return interruptedEpisodePreparation }
        guard currentPrepared == nil else { return nil }
        return interruptedEpisodePreparation
    }

    /// Called only after the cancelled task drained and Store confirmed this channel is
    /// still presented. Resume through the bounded retry path to retain tracks and pause.
    func resumeInterruptedEpisodeRecovery(_ channel: Channel) -> Bool {
        guard let intent = interruptedEpisodeRecovery, intent.channel == channel,
              presentedChannel == channel, !manualEpisodeSelection else { return false }
        interruptedEpisodeRecovery = nil
        pendingResume = engine.seeking || engine.timelineRevision != intent.timeline ? position : intent.position
        if !recoverPlayback(reusePrepared: intent.reusePrepared, decoderFailure: intent.failure) {
            error = "播放恢复已取消，请重试当前集。"; loading = false; buffering = false
        }
        return true
    }

    func playUpcoming(matching episode: Episode, context: PlaybackHistoryContext) -> Bool {
        guard upcomingMatches(episode, context: context) else { return false }
        return playUpcoming()
    }

    private func upcomingMatches(_ episode: Episode, context: PlaybackHistoryContext) -> Bool {
        guard let next = upcoming?.0.historyContext else { return false }
        return next.id == context.id && next.libraryScope == context.libraryScope &&
            next.episodeFlag == episode.flag && next.episodeID == episode.id
    }

    private func queueUpcomingIfDue() {
        guard iptv == nil, !manualEpisodeSelection else { return }
        let enabled = UserDefaults.standard.object(forKey: "local.playback.prefetchNext") as? Bool ?? true
        let ahead = max(0, engine.bufferedPosition - position)
        let healthy = NextMediaPolicy.mayPrepare(enabled: enabled, paused: paused, buffering: buffering,
            seeking: engine.seeking || restoringPosition || seekingSegment, bufferedSeconds: ahead, speed: Double(engine.speed))
        guard healthy else {
            healthyPrefetchSince = nil
            prefetchWarmID = UUID(); prefetchWarm?.cancel(); prefetchWarm = nil
            return
        }
        if healthyPrefetchSince == nil { healthyPrefetchSince = Date() }
        if upcoming != nil { warmUpcomingIfSafe(); return }
        guard Date().timeIntervalSince(healthyPrefetchSince!) >= 3, !upcomingAttempted, !looping, !isLive,
              duration > 0, duration - position < Self.upcomingLead * Double(max(1, engine.speed)), let upcomingEpisode else { return }
        upcomingAttempted = true; let active = generation
        upcomingTask = Task { [weak self] in
            guard let next = await upcomingEpisode(), let self, self.generation == active, !Task.isCancelled else { return }
            do {
                let prepared = try await self.prepare(next)
                guard self.generation == active, !Task.isCancelled else { Self.release(next, prepared); return }
                self.upcoming = (next, prepared); self.prefetchComplete = false; self.warmUpcomingIfSafe()
            } catch { Diagnostics.shared.record(.warning, "player", "KS next preparation: \(error.localizedDescription)") }
        }
    }
    private func warmUpcomingIfSafe() {
        guard !manualEpisodeSelection else { return }
        let healthy = NextMediaPolicy.mayPrepare(enabled: UserDefaults.standard.object(forKey: "local.playback.prefetchNext") as? Bool ?? true,
            paused: paused, buffering: buffering, seeking: engine.seeking || restoringPosition || seekingSegment,
            bufferedSeconds: max(0, engine.bufferedPosition - position), speed: Double(engine.speed))
        guard healthy, let since = healthyPrefetchSince, Date().timeIntervalSince(since) >= 3 else { return }
        guard !prefetchComplete, prefetchWarm == nil, let owner = upcoming?.1.owner else { return }
        let active = generation, warmID = UUID()
        prefetchWarmID = warmID
        prefetchWarm = Task { [weak self] in
            do {
                try await MobileMediaServices.prefetchPlayback(owner)
                guard let self, self.generation == active, self.prefetchWarmID == warmID, !Task.isCancelled else { return }
                self.prefetchComplete = true
            } catch {}
            if let self, self.generation == active, self.prefetchWarmID == warmID { self.prefetchWarm = nil }
        }
    }
    private func discardUpcoming() {
        prefetchWarmID = UUID(); prefetchWarm?.cancel(); prefetchWarm = nil; prefetchComplete = false
        upcomingTask?.cancel(); upcomingTask = nil
        if let (channel, prepared) = upcoming { Self.release(channel, prepared) }; upcoming = nil
    }
    func playUpcoming() -> Bool {
        guard let (channel, prepared) = upcoming, !advancing else { return false }
        advancing = true; upcoming = nil
        let advance = onAdvance, end = onPlaybackEnded, resolve = upcomingEpisode, shouldPlay = playsOn
        saveHistory()
        let preservesPiP = engine.pictureInPictureActive
        stop(preservingPictureInPicture: preservesPiP); begin(channel); sourceChannel = channel; presentedChannel = channel
        onAdvance = advance; onPlaybackEnded = end; upcomingEpisode = resolve; playsOn = shouldPlay
        playing = channel; currentPrepared = prepared; automatic = prepared.url; activeChannelID = channel.id
        open(prepared, channel: channel, preservingPictureInPicture: preservesPiP)
        externalSubtitles.begin(channel, playing: prepared.url)
        mediaEnhancements.begin(channel: channel, sessionID: generation.uuidString.lowercased(), engine: engine)
        startSampler(generation: generation)
        onAdvance?(channel)
        advancing = false
        return true
    }
    var loadingProgress: LoadingProgress {
        var progress = LoadingProgress(title: L10n.text(loading ? "Connecting…" : "Buffering…"))
        progress.steps = steps
        if let switchNotice { progress.reason = switchNotice }
        else if let failure = transfer.failure { progress.reason = failure }
        if let speed = transfer.bytesPerSecond { progress.detail = L10n.text("Downloading at %@", Self.rate(speed)) }
        return progress
    }
    func wait(elapsed: TimeInterval, resume: Double?, linesHint: Bool) -> PlaybackWait {
        var result = PlaybackWait(message: loading ? Self.preparing(resume) : L10n.text("Buffering…"), caption: switchNotice,
                                  suggestsLines: linesHint && elapsed >= LoadingCard.patience)
        if elapsed >= PlaybackWait.detailsAfter { result.detail = loadingProgress.detail; result.steps = steps }
        return result
    }
    static func server(_ host: String?) -> String {
        guard let host, !host.isEmpty, !["127.0.0.1", "localhost"].contains(host) else { return L10n.text("the video server") }; return host
    }
    private static func rate(_ value: Double) -> String {
        L10n.text("%@/s", ByteCountFormatter.string(fromByteCount: Int64(value.isFinite ? min(1e15, max(0, value)) : 0), countStyle: .file))
    }
    static func preparing(_ resume: Double?) -> String {
        guard let resume, resume.isFinite, resume >= 5 else { return L10n.text("Getting it ready") }
        return L10n.text("Getting it ready · from %@", Duration.seconds(Int(resume)).formatted(.time(pattern: resume >= 3600 ? .hourMinuteSecond : .minuteSecond)))
    }
}
#endif
