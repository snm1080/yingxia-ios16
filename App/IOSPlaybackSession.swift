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
    private(set) var isLive = false
    private(set) var qualities: [StreamQuality] = []
    private(set) var quality: Int?
    var audioChoices: [UngroupedAudio.Choice] { [] }
    var audioChoice: CMPersistentTrackID? { engine.tracks.first { $0.kind == .audio && $0.selected }.flatMap { Int32($0.id) } }
    private(set) var activeChannelID: String?
    @PerceptionIgnored private var activeObserver: NSObjectProtocol?
    @PerceptionIgnored private var lockObserver: NSObjectProtocol?
    @PerceptionIgnored private var lockPaused = false
    @PerceptionIgnored private var videoCacheObserver: NSObjectProtocol?
    @PerceptionIgnored private var cachePreparation: Task<Void, Never>?
    @PerceptionIgnored private var cachePreparationID = UUID()
    @PerceptionIgnored private var needsVideoCacheActivation = false
    /// The outgoing episode's owner release, stored by stop() so the
    /// replacement episode's prepare can wait for it to land in Node first.
    @PerceptionIgnored private var pendingOwnerRelease: Task<Void, Never>?
    @PerceptionIgnored private var recovery: Task<Void, Never>?
    @PerceptionIgnored private var recoveryAttempts = 0
    @PerceptionIgnored private var failureResumePosition: Double?
    @PerceptionIgnored private var decoderRecoveryAttempts = 0
    @PerceptionIgnored private var lastRecovery: Date?
    /// Positions where the decoder already failed once in this episode, with
    /// the forward jump last used to get past each. A rebuild that lands on
    /// the same frames fails identically, so a repeat failure near a
    /// recorded spot reopens past it instead of looping on it. Cleared when
    /// playback runs well past the furthest spot, and per episode.
    @PerceptionIgnored private var decoderBadSpots: [(position: Double, skip: Double)] = []
    @PerceptionIgnored private var decoderBadSpotsEpisode: String?
    /// Whether the current failure chain already spent its one escalation
    /// to a fresh source resolve, and the episode it was spent on. The flag
    /// is keyed to the episode so the restart the re-resolve itself causes
    /// (same episode, fresh address) cannot spend it a second time, while a
    /// different episode — or a presented picture — starts a new chain.
    @PerceptionIgnored private var reresolveEscalated = false
    @PerceptionIgnored private var reresolveEscalatedEpisode: String?
    /// Build 91: backoff re-resolves after the one immediate escalation.
    /// The dou proxy can hand back a cached signed address that is already
    /// expired (HTTP 400 on open); an immediate re-resolve hits the same
    /// spider cache and returns the same dead address, so retries wait
    /// 5/10/20 s for the cache to age out before resolving again. At most
    /// three, per failure chain; a presented picture or a different
    /// episode resets the count, and stop() (manual switch, exit) cancels
    /// a pending wait outright.
    @PerceptionIgnored private var reresolveBackoffTask: Task<Void, Never>?
    @PerceptionIgnored private var reresolveBackoffAttempts = 0
    private static let reresolveBackoffDelays: [Double] = [5, 10, 20]
    /// Build 91 frame-drop diagnosis: last cumulative core counters the
    /// 10-second summary differenced against, per sampler generation.
    @PerceptionIgnored private var lastFrameCounters: (rendered: UInt64, cumulative: [UInt32])?
    /// Build 93: worst single saveHistory / logFrameSummary durations in
    /// the window; the summary reports the previous window's own cost.
    /// Build 94: saveHistory records asynchronously, so saveHistoryMaxMs
    /// is now the main-actor side only (snapshot + dispatch + sync report).
    @PerceptionIgnored private var lastTickSchedLate: (sumMs: Double, count: UInt32)?
    @PerceptionIgnored private var saveHistoryMaxMs = 0.0
    @PerceptionIgnored private var frameSummaryMaxMs = 0.0
    /// Whether the playing channel is armed for the automatic live
    /// re-resolve, and whether this playback already spent it. Builds
    /// 62/63 armed it from the `LiveBundleSources` registry — a
    /// view-side table the playlist fetch populates, consulted in
    /// `open(_:)` by channel identity. The build-63 export showed two
    /// textbook deaths (everPicture, terminal, ~120 s in) with not one
    /// re-resolve line: the consultation keys on the channel's name,
    /// and a guide play renames its channel ("台名 · 节目标题") before
    /// the session ever sees it, so the lookup missed for exactly the
    /// entry/guide opens the remedy exists for; any open whose listing
    /// fetch the registry missed disarmed silently the same way. Build
    /// 64 arms from facts the session itself holds: the play address is
    /// one of the bundle workers' own /live routes and the channel
    /// carries no catalogue episode behind it (a live listing's channel,
    /// however it was opened — list, entry, or guide, live phase or
    /// catchup). The registry survives only as a data source for the
    /// refetch, looked up again when the remedy fires. A live stream
    /// that dies after presenting picture — its upstream assignment
    /// expiring (~60 s), or the bundle worker that served it evicted
    /// once its resolve-time grace ran out (~120 s) — cannot be revived
    /// by re-preparing the address in hand; resolving the channel afresh
    /// is the one remedy, spent once per playback however often the
    /// stream dies after that.
    @PerceptionIgnored private var liveRouteArmed = false
    @PerceptionIgnored private var liveReresolveUsed = false
    /// Build 65: the one-shot above starved a periodic death. Build 64's
    /// replay test recovered once, died again ~55 s later, and got no
    /// second remedy (Sam: "还是要手动点") — but the upstream assignment
    /// behind these routes dies every ~55–110 s, so a single shot only
    /// postpones the manual tap by one cycle. A spend now earns the
    /// next: when the play a re-resolve recovered goes on to present at
    /// least `liveReresolveReArmSeconds` of real playback before dying
    /// again, the remedy re-arms; a recovery that dies unpictured or
    /// almost at once earns nothing, so the build-62 spin (a remedy
    /// whose own landing re-arms it unconditionally) stays impossible.
    /// Total spends per play intent are capped regardless of earnings.
    /// Like `siteRecoveryEpisode`, the ledger is reset by `begin(_:)`
    /// (the intent boundary), never by `stop()`. Build 66 carves out
    /// the replay target: its spends also live in `replayRescueLedger`,
    /// which a new intent for the same target inherits rather than
    /// resetting (see `begin(_:)`), so the cap binds across intents.
    @PerceptionIgnored private var liveReresolveSpends = 0
    /// The playhead position the current recovered play started from —
    /// the resume point for a replay, zero at the live edge. The next
    /// death's position minus this is the pictured playback the last
    /// recovery bought. Nil while no recovery is outstanding.
    @PerceptionIgnored private var liveReresolveRecoveryBase: Double?
    /// The replay target the current intent is playing, when it is one
    /// (build 66; see `replayRescueKey`). Set by `begin(_:)`, read by
    /// the fire path and by `stop()`'s banking. Nil for live plays and
    /// catalogue episodes, whose rescue state stays per-intent.
    @PerceptionIgnored private var liveReresolveTargetKey: String?
    /// Build 68: the play's address is a worker /live route in live
    /// form — it names no programme window, or the window it names
    /// ends at the current moment (the programme still airing, or
    /// just ended within `liveWindowEndTolerance`). Such a play is
    /// a live play wearing an episode's clothes: the site-form
    /// (episode-entry) open of a live channel reaches the session
    /// with no live marker, so `isLive` stays false and every
    /// recovery resumed it inside the window — Sam's "直播中断恢复
    /// 会跳到回放". Set by `begin(_:)` beside the `isLive`
    /// determination; the rescue paths consult it together with
    /// the death-time edge test (`rescueAsLive`). The session's
    /// live marker itself is unchanged, so timeline, history and
    /// skip behaviour for these plays are untouched.
    @PerceptionIgnored private var liveEdgeForm = false
    /// The live form with no window at all (the detail page's 直播
    /// episode): such a play has nothing to resume into, so
    /// `begin(_:)` drops the incoming resume outright and the play
    /// is no replay-ledger target.
    @PerceptionIgnored private var liveFormNoWindow = false
    /// The resume this intent opened with, after `begin(_:)`'s
    /// ledger inheritance — the base a first death is measured
    /// against when no recovery is outstanding yet in this intent
    /// (build 68; the poison-spot cycle crosses intents, so the
    /// instant-death judgement cannot live only in
    /// `liveReresolveRecoveryBase`).
    @PerceptionIgnored private var liveReresolveIntentResume: Double?
    /// Build 68: the poison-spot state for the current target,
    /// mirroring the ledger entry (see `ReplayRescueLedgerEntry`).
    @PerceptionIgnored private var liveReresolveSkipSpot: Double = 0
    @PerceptionIgnored private var liveReresolveSpotDeaths: Int = 0
    @PerceptionIgnored private var liveReresolveSkipOffset: Double = 0
    private static let liveReresolveSpendCap = 6
    private static let liveReresolveReArmSeconds: Double = 30
    /// A replay recovery that presented less than this before dying
    /// never landed — its assignment was dead on arrival — and earns
    /// an immediate same-budget retry instead of counting as a
    /// recovery (build 66; see `beginLiveAutoReresolve`).
    private static let liveReresolveInstantDeathSeconds: Double = 10
    /// A window ending this close to now still counts as the
    /// current programme for the live-form determination (build 68).
    private static let liveWindowEndTolerance: TimeInterval = 120
    /// A death this close to the end of the timeline counts as
    /// dying at the live edge (build 68).
    private static let liveEdgeToleranceSeconds: Double = 60
    /// Poison-spot skips (build 68): the first step past a spot
    /// that killed two recoveries in a row, doubling per repeat,
    /// capped — content loss stays in seconds, never a blunt
    /// minute (Sam rejected a flat 60 s skip).
    private static let liveSkipFirstStep: Double = 10
    private static let liveSkipMaxStep: Double = 40
    /// A death within this distance of the tracked spot (or of
    /// where the last skip landed) counts as the same spot.
    private static let liveSpotTolerance: Double = 5
    /// The last time each port's by-port owner lookup came back empty.
    /// `prepare(_:)` runs for the player and again for the queued next
    /// episode, and a port with no live owner has none for any of them;
    /// asking the host again within the window only repeats the answer
    /// (build 64's export: two identical verb calls per attempt, every
    /// attempt). The store's recovery calls the verb directly and is
    /// not memoised — its one call per intent is the escalation's cue.
    private static var relistenNoOwnerAt: [Int: Date] = [:]
    private static let relistenNoOwnerWindow: TimeInterval = 20
    /// The episode whose site-form play already spent its probe +
    /// state-invalidation recovery. The budget belongs to one user play
    /// intent (one tap in the detail page): build 62 kept it in a field
    /// `stop()` cleared, and every start — including the landing of the
    /// recovery's own re-resolve — passes through `stop()`, so the spent
    /// budget was wiped by the very restart the recovery caused and the
    /// recovery re-armed forever (64 cycles in the build-62 export).
    /// Build 63: `stop()` no longer clears it; `start(_:)` decides — a
    /// start the recovery itself caused (flagged in
    /// `siteRecoveryInFlight`) keeps the budget, any other start is a
    /// fresh intent and re-arms it.
    @PerceptionIgnored private var siteRecoveryEpisode: String?
    @PerceptionIgnored private var siteRecoveryInFlight = false
    /// Process-lifetime backstop ledger for the site-play recovery, keyed
    /// by site: the per-intent budget above is the real limit, this only
    /// guarantees no future re-arm path can spin — at most
    /// `siteRecoverySessionCap` recoveries per site per app run, each at
    /// least `siteRecoveryMinimumInterval` after the previous one.
    private static var siteRecoveryLedger: [String: [Date]] = [:]
    private static let siteRecoverySessionCap = 4
    private static let siteRecoveryMinimumInterval: TimeInterval = 15
    /// Build 66: the replay rescue ledger, keyed by replay target and
    /// held outside any play intent. Build 65 kept the spends in a
    /// field `begin(_:)` reset, so when a death fell through to a
    /// remedy that restarts playback through `start(_:)` — the
    /// store's re-resolve, the error page's Try Again, a manual
    /// re-tap — the new intent was born with a zeroed counter and a
    /// window-start position: build 65's own export closes with three
    /// fires all reading spend=1/6 and resume collapsed from 294.6 s
    /// to 6.2/1.4/1.2, the cap defeated by construction. This ledger
    /// survives `begin(_:)`: a new intent for the same target
    /// inherits its spends and its last good position, and the cap
    /// is enforced against the inherited count, so an exhausted
    /// target stays exhausted however playback restarts. Process-
    /// lifetime like the site ledger above; a different programme is
    /// a different key, and writes prune entries a day old.
    private struct ReplayRescueLedgerEntry {
        var spends: Int
        var lastGoodPosition: Double
        var updatedAt: Date
        /// Build 68: the poison-spot state for this target — the
        /// position whose segment would not play, how many instant
        /// deaths it has caused, and the forward offset the last
        /// skip applied from it (see `noteInstantDeath`). Held in
        /// the ledger like the spends, because the death → recovery
        /// → death cycle crosses play intents exactly as the spends
        /// do. Zero/zero/zero while no spot is tracked.
        var skipSpot: Double = 0
        var spotDeaths: Int = 0
        var skipOffset: Double = 0
    }
    private static var replayRescueLedger: [String: ReplayRescueLedgerEntry] = [:]
    private static let replayRescueLedgerLifetime: TimeInterval = 24 * 60 * 60
    /// The identity of a replay target: the channel as the guide
    /// named it, its route path, and the programme window its
    /// catchup address carries. Host and port are excluded — the
    /// worker serving the route changes ports across generations
    /// while the window the address names does not. Nil for anything
    /// that is not a worker-route replay open.
    private static func replayRescueKey(_ channel: Channel) -> String? {
        guard channel.historyContext == nil, isWorkerLiveRoute(channel.url) else { return nil }
        var key = channel.name + "|" + channel.url.path
        if let query = channel.url.query, !query.isEmpty { key += "?" + query }
        return key
    }
    /// Banks a target's rescue state. The position only ever moves
    /// forward — a later, shorter play (an instant death reported
    /// from wherever it collapsed to) must not drag the resume point
    /// back toward the window start. The skip state is banked as
    /// given: the session's fields mirror the entry (loaded by
    /// `begin(_:)`, mutated by the rescue), so writing them back is
    /// a faithful copy, not a merge.
    private static func recordReplayRescue(key: String, spends: Int, lastGoodPosition: Double,
                                           skipSpot: Double = 0, spotDeaths: Int = 0, skipOffset: Double = 0) {
        let now = Date()
        replayRescueLedger = replayRescueLedger.filter { now.timeIntervalSince($0.value.updatedAt) < replayRescueLedgerLifetime }
        let previous = replayRescueLedger[key]
        replayRescueLedger[key] = ReplayRescueLedgerEntry(
            spends: spends,
            lastGoodPosition: max(previous?.lastGoodPosition ?? 0, lastGoodPosition),
            updatedAt: now,
            skipSpot: skipSpot, spotDeaths: spotDeaths, skipOffset: skipOffset)
    }
    /// The programme window a worker-route address carries, if any:
    /// catchup addresses name it in the query (`playbacktime` /
    /// `endtime`, epoch seconds — the spider's episode addresses
    /// and the guide's catchup templates both use that pair). A
    /// live-form address carries neither.
    private static func routeWindow(_ url: URL) -> (hasWindow: Bool, end: Date?) {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return (false, nil) }
        func epoch(_ name: String) -> Double? {
            items.first(where: { $0.name == name })?.value.flatMap(Double.init)
        }
        let start = epoch("playbacktime"), end = epoch("endtime")
        guard start != nil || end != nil else { return (false, nil) }
        return (true, end.map { Date(timeIntervalSince1970: $0) })
    }
    var onPlaybackEnded: (() -> Void)?
    var onUnplayableFile: (() -> String?)?
    /// Asks the store to resolve the failed channel's episode afresh, as the
    /// error page's Try Again does; true when a re-resolve is under way.
    var onEscalateReresolve: (@MainActor (Channel, Double?) -> Bool)?
    /// Asks the store to heal a site-form play whose worker route answers
    /// no bytes: probe already logged by the session, the store restarts
    /// the bundle's worker, invalidates the spider's persisted state and
    /// resolves the episode afresh. True when a re-resolve is under way,
    /// exactly as with `onEscalateReresolve`.
    var onSitePlayRecovery: (@MainActor (Channel) async -> Bool)?
    var upcomingEpisode: (@MainActor () async -> Channel?)?
    var playsOn: @MainActor () -> Bool = { false }
    var onAdvance: (@MainActor (Channel) -> Void)?
    private(set) var boost: Float?
    private(set) var boostWanted: Float?
    var preferredSpeed: Float { selectedSpeed }
    @PerceptionIgnored private var selectedSpeed: Float = 1
    @PerceptionIgnored private var throttle: SpeedBoost.Throttle?
    @PerceptionIgnored private var generation = UUID()
    @PerceptionIgnored private var preparation: Task<Void, Never>?
    @PerceptionIgnored private var sampler: Task<Void, Never>?
    @PerceptionIgnored private var transferTicker: Task<Void, Never>?
    @PerceptionIgnored private var runtimePinTask: Task<Void, Never>?
    @PerceptionIgnored private var runtimePinnedURLs = Set<URL>()
    @PerceptionIgnored private var enhancementTicker: Task<Void, Never>?
    @PerceptionIgnored private var preparationStarted = Date()
    @PerceptionIgnored private var discSelection: Task<Void, Never>?
    @PerceptionIgnored private var discSelectionID = UUID()
    private(set) var selectingDiscTitle = false
    var currentPlaybackURL: URL? { _ = engine.mediaID; return currentPrepared?.url }
    var currentPlaybackHeaders: [String: String] { _ = engine.mediaID; return currentPrepared?.headers ?? [:] }
    var currentAudioSamplingUsesSeparateInput: Bool { _ = engine.mediaID; return currentPrepared?.audioURL != nil }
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
    @PerceptionIgnored private var sourceChannel: Channel?
    @PerceptionIgnored private var historyContext: PlaybackHistoryContext?
    @PerceptionIgnored private var pendingResume: Double?
    @PerceptionIgnored private var restoringPosition = false
    @PerceptionIgnored private var skipScope: String?
    @PerceptionIgnored private var skipPass = EpisodeSkipPass()
    @PerceptionIgnored private var editingSkip = false
    @PerceptionIgnored private var resumeAfterEditing = false
    @PerceptionIgnored private var seekingSegment = false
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
    @PerceptionIgnored private var prefetchWarm: Task<Void, Never>?
    @PerceptionIgnored private var prefetchComplete = false
    @PerceptionIgnored private var prefetchWarmID = UUID()
    @PerceptionIgnored private var advancing = false
    @PerceptionIgnored private var keepPausedAfterRestore = false
    private(set) var transfer = Transfer()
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
        externalSubtitles.cues = subtitles
        catalogDanmaku.nativeSourceReload = { [weak self] in await self?.loadSourceDanmaku() }
        externalSubtitles.engine = engine
        externalSubtitles.changed = { [weak self] in self?.updateSubtitles() }
        subtitles.nativeChosen = { [weak self] in self?.externalSubtitles.nativeChosen() }
        engine.onReady = { [weak self] in self?.ready() }
        engine.onTick = { [weak self] in self?.updatePictureState(); self?.updateSubtitles() }
        engine.onFinish = { [weak self] error in self?.finished(error) }
        engine.onDecoderChange = { [weak self] in self?.reopenCurrent() }
        // Build 106: wedged VideoToolbox seek — reopen in software at
        // the seek target (engine.position already holds it). Manual
        // soft switch proved this recovers; switching back to hard
        // wedged again, so stay soft for this playback.
        engine.onSeekStalled = { [weak self] _ in
            guard let self else { return }
            Diagnostics.shared.record(.warning, "player.recovery", "event=seek-stall-soft at=\(self.position)")
            self.engine.setDecoder("software")
        }
        engine.pictureInPictureSubtitleProvider = { [weak self] time in
            guard let self else { return (PlayerSubtitlePresentation(), PlayerSubtitlePresentation()) }
            self.subtitles.updateKS(lines: self.engine.subtitleLines, pictureSize: self.engine.presentationSize)
            self.subtitles.advance(to: time)
            let external = self.externalSubtitles.document != nil
            let primary = PlayerSubtitlePresentation(lines: self.subtitles.lines,
                styledParts: external ? self.subtitles.styledParts : self.engine.subtitleStyledParts,
                sourceTime: external ? self.subtitles.styledSourceTime : self.engine.subtitleSourceTime,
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
        lockObserver = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleDeviceLock() }
        }
        videoCacheObserver = NotificationCenter.default.addObserver(forName: MobileMediaServices.videoCacheChanged,
            object: nil, queue: .main) { [weak self] notification in
            let enabled = notification.userInfo?["enabled"] as? Bool ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.needsVideoCacheActivation = enabled
                if enabled { self.activateVideoCache() }
                else { self.cachePreparationID = UUID(); self.cachePreparation?.cancel(); self.cachePreparation = nil }
            }
        }
    }
    func togglePlayback() { if paused { engine.play() } else { engine.pause(); clearBoost() } }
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
        if sourceChannel == channel, error == nil, engine.mediaID != nil { return }
        // A manual switch to the episode that is already prepared must consume
        // the preparation, not release it in stop() and resolve from cold.
        if consumeUpcoming(for: channel) { return }
        // The site-play recovery budget is spent per play intent. The
        // recovery's own re-resolve lands here as a start for the same
        // episode (flagged when it fired): that start keeps the spent
        // budget, so the recovery cannot re-arm on its own restart. Any
        // other start — the user tapping the episode again, switching
        // episodes and coming back — is a new intent and re-arms it.
        let recoveryLanding = siteRecoveryInFlight && siteRecoveryEpisode != nil
            && Self.episodeKey(channel) == siteRecoveryEpisode
        siteRecoveryInFlight = false
        if !recoveryLanding { siteRecoveryEpisode = nil }
        stop()
        begin(channel); sourceChannel = channel
        let active = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            do {
                var next = channel
                var liveQualities: [StreamQuality] = [], liveQuality: Int?
                if let (platform, id) = LiveCatalog.room(channel.url), platform.chat == "bilibili", let room = Int(id) { self.listen(room: room) }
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
                self.open(prepared, channel: next)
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
    private func loadSourceDanmaku() async {
        guard LocalDanmakuPreferences.enabled(), LocalDanmakuPreferences.builtinEnabled(), !sourceDanmakuLoaded,
              let channel = sourceChannel else { return }
        if let sourceDanmakuLoading { await sourceDanmakuLoading.value; return }
        let active = sourceDanmakuGeneration
        let task = Task { [weak self] in
            // The play result's own comment feed is registered for this exact
            // media address and outranks the title match, so fetch it first,
            // now, while the worker that minted the address is still alive.
            // A failed or empty feed falls back to the registered Bilibili
            // track, silently; the automatic title match behind both (and an
            // explicit user choice above both) is untouched. Neither path
            // consults the danmaku API configuration, so a source's own
            // comments appear even with no API configured.
            let descriptor = MediaDanmakuRegistry.descriptor(for: channel.url)
            let outcome = await descriptor?.suppliedOutcome()
            var loaded = outcome?.comments
            if loaded == nil { loaded = await DanmakuSource.comments(for: channel.url) }
            guard !Task.isCancelled, let self,
                  self.sourceDanmakuGeneration == active, !self.catalogDanmaku.selection.hasExplicitChoice,
                  LocalDanmakuPreferences.enabled(), LocalDanmakuPreferences.builtinEnabled() else { return }
            if let comments = loaded {
                self.sourceDanmaku = comments; self.sourceDanmakuLoaded = true
                self.mediaEnhancements.sourceLoaded(count: comments.count)
            } else if let outcome, descriptor?.feed != nil {
                // The source named a feed and it delivered none: say so in
                // the panel, empty and failed kept apart, instead of the
                // silent nothing this used to leave behind.
                if case .empty = outcome { self.mediaEnhancements.sourceUnavailable(empty: true) }
                else { self.mediaEnhancements.sourceUnavailable(empty: false) }
            }
        }
        sourceDanmakuLoading = task
        await task.value
        if sourceDanmakuGeneration == active { sourceDanmakuLoading = nil }
    }
    private func begin(_ channel: Channel) {
        // A different episode begins a new failure chain, which may spend
        // its own escalation. The restart a re-resolve causes begins the
        // SAME episode, so its spent escalation survives it.
        if Self.episodeKey(channel) != reresolveEscalatedEpisode {
            reresolveEscalated = false; reresolveEscalatedEpisode = nil
            reresolveBackoffAttempts = 0
        }
        if Self.episodeKey(channel) != siteRecoveryEpisode { siteRecoveryEpisode = nil; siteRecoveryInFlight = false }
        liveReresolveUsed = false
        liveReresolveSpends = 0; liveReresolveRecoveryBase = nil
        liveReresolveIntentResume = nil
        liveReresolveSkipSpot = 0; liveReresolveSpotDeaths = 0; liveReresolveSkipOffset = 0
        liveEdgeForm = false; liveFormNoWindow = false
        if (Self.episodeKey(channel) ?? channel.id) != decoderBadSpotsEpisode {
            decoderBadSpots.removeAll(); decoderBadSpotsEpisode = Self.episodeKey(channel) ?? channel.id
        }
        error = nil; loading = true; showsPicture = false; buffering = false; steps = ["正在解析播放地址"]
        preparationStarted = Date()
        transfer = Transfer(); transfer.host = channel.url.host()
        historyContext = channel.historyContext; requestedResumePosition = channel.resumePosition
        // Zero is an explicit restart. It must never become a lookup of the previous history.
        pendingResume = channel.resumePosition.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        restoringPosition = false; restoredPosition = nil
        skipScope = channel.skipScope ?? channel.historyContext?.id ?? "direct:" + channel.id
        skipSettings = skipScope.map { EpisodeSkipSettings.load(scope: $0, defaults: skipDefaults) } ?? EpisodeSkipSettings()
        skipPass = EpisodeSkipPass(); seekingSegment = false
        savedDownload = channel.url.scheme == DownloadLibrary.scheme
        isLive = channel.playback?.isLive == true || MediaAddress.streamingSchemes.contains(channel.url.scheme?.lowercased() ?? "")
            || LiveCatalog.isRoom(channel.url) || channel.group == L10n.text("Bilibili Live") || MediaDanmakuRegistry.descriptor(for: channel.url)?.live != nil
        // Build 68: the live-form determination, made here beside
        // the live marker (see `liveEdgeForm`). A worker /live
        // route whose address names no window is the route's live
        // form; a window ending at the current moment is the
        // programme still airing. The no-window form also drops
        // the incoming resume: a live channel opens at its edge,
        // never at a stored position.
        if !isLive, Self.isWorkerLiveRoute(channel.url) {
            let window = Self.routeWindow(channel.url)
            liveFormNoWindow = !window.hasWindow
            liveEdgeForm = liveFormNoWindow
                || (window.end.map { $0 >= Date().addingTimeInterval(-Self.liveWindowEndTolerance) } ?? false)
            if liveFormNoWindow { pendingResume = nil }
        }
        // Build 66: a replay target's rescue ledger lives outside
        // the intent (see `replayRescueLedger`), so this new intent
        // inherits what earlier intents for the same programme
        // spent and where they got to, instead of the reset above
        // being born again at zero. The inherited position only
        // raises the resume — the channel's own resume stands when
        // it reaches further. An intent whose inherited count
        // already meets the cap is born spent: its deaths surface
        // the error rather than firing the remedy once more.
        //
        // Build 68 bounds that: an exhausted target is RELEASED
        // here, at the next intent, instead of staying exhausted
        // forever. Build 66's ledger pinned the position the
        // budget died at — which was the poison spot itself — so
        // a manual re-entry was dragged back to the bad spot by
        // the inheritance before the user could do anything (Sam:
        // "播放失败，手动点也不行"). The entry is dropped whole:
        // this intent starts clean, with only the channel's own
        // history resume, and banks a fresh entry only from what
        // it actually plays. The rescue never blocks the manual
        // path.
        liveReresolveTargetKey = !isLive && !liveFormNoWindow ? Self.replayRescueKey(channel) : nil
        if let targetKey = liveReresolveTargetKey, let entry = Self.replayRescueLedger[targetKey] {
            if entry.spends >= Self.liveReresolveSpendCap {
                Self.replayRescueLedger[targetKey] = nil
                Diagnostics.shared.record(.info, "player", "auto re-resolve released target spends=\(entry.spends)/\(Self.liveReresolveSpendCap)")
            } else {
                liveReresolveSpends = entry.spends
                liveReresolveSkipSpot = entry.skipSpot
                liveReresolveSpotDeaths = entry.spotDeaths
                liveReresolveSkipOffset = entry.skipOffset
                if entry.lastGoodPosition > 5, entry.lastGoodPosition > (pendingResume ?? 0) {
                    pendingResume = entry.lastGoodPosition
                }
                Diagnostics.shared.record(.info, "player", "auto re-resolve inherited spends=\(entry.spends)/\(Self.liveReresolveSpendCap) resume=\(pendingResume ?? 0)")
            }
        }
        liveReresolveIntentResume = liveReresolveTargetKey != nil ? pendingResume : nil
        let source = channel.historyContext?.sourceKey
        if !DanmakuSource.has(channel.url), source != Bilibili.siteKey, source != CloudFiles.sourceKey { catalogDanmaku.startAutomatic(channel.historyContext) }
        ErrorReports.shared.playing(live: isLive, format: channel.playback?.format.isEmpty == false ? channel.playback!.format : channel.url.pathExtension,
                                    source: source, danmaku: catalogDanmaku.enabled, sharper: false)
    }
    private func open(_ prepared: Prepared, channel: Channel, selections: KSPlaybackSelections? = nil) {
        updateRuntimePlaybackPins(Set([channel.url, prepared.url, prepared.audioURL].compactMap { $0 }))
        // Arm (or clear) the live re-resolve for this playback, from the
        // session's own facts (build 64; see `liveRouteArmed`): a worker
        // /live route behind a channel with no catalogue episode is a
        // live source's channel, from whichever entry point opened it.
        // The registry is no longer consulted here: builds 62/63 armed
        // from `LiveBundleSources.entry(for:)`, whose keys both embed
        // the listed channel's name and address — and a guide catchup
        // play rewrites both before the session sees the channel (the
        // name gains " · 节目标题", the address gains the programme
        // window), so a replay could never arm, while a live play,
        // which keeps name and address intact, armed and fired (the
        // 13:23 recovery in Sam's build-63 export, against the 12:46
        // and 12:53 catchup deaths that got nothing). Coverage followed
        // the session's live marker; it is decided here instead, for
        // live and replay alike.
        liveRouteArmed = channel.historyContext == nil
            && (Self.isWorkerLiveRoute(channel.url) || (prepared.backingURL.map(Self.isWorkerLiveRoute) ?? false))
        if liveRouteArmed {
            Diagnostics.shared.record(.info, "player", "live auto-reresolve armed mode=\(isLive ? "live" : "replay") addr=\(PlaybackFailureDiagnostics.address(prepared.backingURL ?? channel.url))")
        }
        error = nil; loading = true; showsPicture = false; buffering = false
        remoteSkip.begin(channel: channel, isLive: isLive)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { Diagnostics.shared.failure("player", "KS audio session", error) }
        let descriptor = channel.playback
        steps = ["正在连接视频", "等待第一帧画面"]
        Diagnostics.shared.record(.info, "player.startup", "stage=prepared elapsed=\(Date().timeIntervalSince(preparationStarted)) live=\(isLive) format=\(descriptor?.format ?? "")")
        engine.open(url: prepared.url, headers: prepared.headers, mediaID: generation.uuidString,
                    format: prepared.disc == nil ? descriptor?.format : "mpegts", isLive: isLive,
                    audioURL: prepared.audioURL, audioHeaders: prepared.audioHeaders,
                    cacheIOURL: prepared.cacheIOURL, audioCacheIOURL: prepared.audioCacheIOURL, selections: selections)
        if selections != nil { externalSubtitles.restoreAfterReopen(channel) }
        engine.speed = selectedSpeed
        if keepPausedAfterRestore { engine.pause() }
        if let disc = prepared.disc {
            engine.setDiscChapters(disc.chapters.enumerated().map { index, chapter in
                KSPlaybackChapter(id: index, title: chapter.title, start: chapter.time,
                                  end: index + 1 < disc.chapters.count ? disc.chapters[index + 1].time : disc.duration)
            })
        }
        ExternalDisplay.shared.refresh()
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
            loading = false
            if editingSkip { engine.pause() }
            keepPausedAfterRestore = false
        }
    }
    private func updateSubtitles() {
        subtitles.updateKS(lines: engine.subtitleLines, pictureSize: engine.presentationSize)
        subtitles.advance(to: engine.displayPosition)
        aiSubtitles.tick()
    }
    private func updatePictureState() {
        guard recovery == nil else { return }
        // Build 98: onTick runs at 20 Hz; same-value Perception sets still
        // notify, re-evaluating the player surface body every tick.
        if buffering != engine.buffering { buffering = engine.buffering }
        guard engine.isReady, !restoringPosition, pendingResume == nil else { return }
        if loading { loading = false }
        if engine.hasPicture && !showsPicture {
            Diagnostics.shared.record(.info, "player.startup", "stage=first-picture elapsed=\(Date().timeIntervalSince(preparationStarted))")
            steps = []
            // A presented picture closes the failure chain: a failure after
            // this is a new chain and may escalate again.
            reresolveEscalated = false; reresolveEscalatedEpisode = nil; siteRecoveryEpisode = nil; siteRecoveryInFlight = false
            reresolveBackoffAttempts = 0
        }
        if showsPicture != engine.hasPicture { showsPicture = engine.hasPicture }
        // Playback running well past a recorded bad spot retires it: a
        // failure further along is a new spot, not a repeat of this one.
        if let furthest = decoderBadSpots.map({ $0.position }).max(), position > furthest + 45 { decoderBadSpots.removeAll() }
    }
    /// Build 91: one line every 10 s while a sampler runs — frames the
    /// core actually displayed and dropped in the window, against the
    /// content spec, danmaku state and speed, so a drop report can be
    /// aligned with what else the app was doing. Counters are cumulative
    /// per input; a reopened input restarts them, which the differencing
    /// reads as a fresh baseline rather than a negative window.
    private func logFrameSummary() {
        let summaryStarted = ProcessInfo.processInfo.systemUptime
        defer {
            frameSummaryMaxMs = max(frameSummaryMaxMs,
                                    (ProcessInfo.processInfo.systemUptime - summaryStarted) * 1000)
        }
        guard let counters = engine.frameCounters else { lastFrameCounters = nil; return }
        // Build 101对照: diagnostics toggle off stops watchdog (gated in
        // ping) and reduces frames to the minimal comparable line —
        // dropped + thread CPU + toggle state — so Sam can still
        // compare mainCpuMs/dropped for this segment.
        if !DiagToggles.diagnostics {
            let prevDropped = lastFrameCounters?.cumulative.first ?? counters.droppedFrames
            lastFrameCounters = (counters.rendered, [counters.droppedFrames])
            Diagnostics.shared.record(.info, "player.frames",
                "dropped=\(counters.droppedFrames &- prevDropped) \(ThreadCPU.consumeWindow()) \(DiagToggles.stateString()) pos=\(String(format: "%.1f", position))")
            return
        }
        // Build 92 split: every cumulative counter differenced the same
        // way; tickMaxMs is already a per-window value.
        let cumulative: [UInt32] = [counters.droppedFrames, counters.droppedPackets,
            counters.droppedCatchUp, counters.droppedTimeline, counters.droppedFlush,
            counters.droppedOther, counters.catchUpDiff40, counters.catchUpDiff60,
            counters.catchUpDiff100, counters.ticks, counters.ticksLate25,
            counters.decoded, counters.lateArrival40, counters.lateArrival60,
            counters.lateArrival100, counters.tickSpike50]
        let previous = lastFrameCounters
        let previousSchedLate = lastTickSchedLate
        lastFrameCounters = (counters.rendered, cumulative)
        lastTickSchedLate = (counters.tickSchedLateSumMs, counters.tickSchedLateCount)
        guard let previous, counters.rendered >= previous.rendered,
              previous.cumulative.count == cumulative.count else {
            _ = MainThreadWatchdog.shared.consumeWindowMaxMs()
            _ = engine.consumeSampleMaxMs()
            _ = WebHTVSync.shared.consumeReportWindowMaxMs()
            _ = ErrorReports.consumeContextWriteCount()
            _ = CloudSync.consumeWindowMaxMs(); _ = CloudSync.consumeComputeWindowMaxMs()
            _ = ThreadCPU.consumeWindow()
            _ = PlaybackHistory.consumePersistDrainWindowMaxMs()
            _ = PlaybackHistory.consumePersistBreakdownWindow()
            _ = PlaybackHistory.consumeRecordComputeWindowMaxMs()
            saveHistoryMaxMs = 0
            return
        }
        let schedLateCount = counters.tickSchedLateCount &- (previousSchedLate?.count ?? counters.tickSchedLateCount)
        let schedLateMeanMs = schedLateCount > 0
            ? (counters.tickSchedLateSumMs - (previousSchedLate?.sumMs ?? counters.tickSchedLateSumMs)) / Double(schedLateCount)
            : 0
        let d = zip(cumulative, previous.cumulative).map { $0 &- $1 }
        let size = engine.presentationSize
        let comments = danmaku
        let window = comments.filter { $0.time >= position - 8 && $0.time <= position }.count
        Diagnostics.shared.record(.info, "player.frames",
            "rendered=\(counters.rendered - previous.rendered) dropped=\(d[0]) droppedPackets=\(d[1]) dropCatchUp=\(d[2]) dropTimeline=\(d[3]) dropFlush=\(d[4]) dropOther=\(d[5]) catchUpDiff40=\(d[6]) catchUpDiff60=\(d[7]) catchUpDiff100=\(d[8]) ticks=\(d[9]) ticksLate25=\(d[10]) tickSpike50=\(d[15]) tickMaxMs=\(String(format: "%.1f", counters.tickMaxMs)) tickSchedLateMaxMs=\(String(format: "%.1f", counters.tickSchedLateMaxMs)) tickSchedLateMeanMs=\(String(format: "%.2f", schedLateMeanMs)) drawMaxMs=\(String(format: "%.1f", counters.drawMaxMs)) watchdogMaxMs=\(MainThreadWatchdog.shared.consumeWindowMaxMs()) sampleMaxMs=\(String(format: "%.1f", engine.consumeSampleMaxMs())) saveHistoryMaxMs=\(String(format: "%.1f", saveHistoryMaxMs)) syncReportMaxMs=\(WebHTVSync.shared.consumeReportWindowMaxMs()) quitCtxWrites=\(ErrorReports.consumeContextWriteCount()) cloudSyncMaxMs=\(CloudSync.consumeWindowMaxMs()) cloudSyncComputeMaxMs=\(CloudSync.consumeComputeWindowMaxMs()) persistDrainMaxMs=\(PlaybackHistory.consumePersistDrainWindowMaxMs()) recordComputeMaxMs=\(PlaybackHistory.consumeRecordComputeWindowMaxMs()) \(PlaybackHistory.consumePersistBreakdownWindow()) posPublish=\(engine.consumePositionPublishCount()) entriesAssign=\(PlaybackHistory.consumeEntriesAssignCount()) \(DanmakuPresentStats.consume()) \(SurfaceBodyStats.consume()) \(SpikeMarks.consumeWindow()) \(ThreadCPU.consumeWindow()) frameSummaryMaxMs=\(String(format: "%.1f", frameSummaryMaxMs)) decoded=\(d[11]) lateArrival40=\(d[12]) lateArrival60=\(d[13]) lateArrival100=\(d[14]) displayFPS=\(String(format: "%.1f", counters.displayFPS)) sourceFPS=\(String(format: "%.2f", engine.frameRate)) size=\(Int(size.width))x\(Int(size.height)) decoder=\(engine.currentDecoder) syncDiff=\(String(format: "%.3f", counters.syncDiff)) danmaku=\(catalogDanmaku.enabled ? "on" : "off") danmakuLoaded=\(comments.count) danmakuWindow8s=\(window) speed=\(engine.speed) paused=\(paused) buffering=\(buffering) live=\(isLive) \(DiagToggles.stateString()) pos=\(String(format: "%.1f", position))")
        saveHistoryMaxMs = 0
        frameSummaryMaxMs = 0
    }
    /// Build 91: what the session was doing when the main-thread watchdog
    /// caught a stall, so watchdog lines can be told apart by phase.
    var diagnosticContext: String {
        let state = playing == nil && sourceChannel == nil ? "idle"
            : loading ? "loading" : buffering ? "buffering" : paused ? "paused" : "playing"
        return "state=\(state) live=\(isLive) danmaku=\(catalogDanmaku.enabled ? "on" : "off") speed=\(engine.speed) pos=\(String(format: "%.1f", position))"
    }
    private func startSampler(generation active: UUID) {
        lastFrameCounters = nil
        lastTickSchedLate = nil
        sampler?.cancel()
        transferTicker?.cancel()
        enhancementTicker?.cancel()
        transferTicker = Task { [weak self] in
            var rate = PlaybackTransferRate()
            var previousInput: UUID?, previousOrigin: Bool?
            var rateIdentity = UUID()
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                let input = self.engine.inputRevision
                let owner = self.currentPrepared?.owner
                var bytes = self.engine.bytesRead, originStatistics = false
                if let owner, let statistics = try? await MobileMediaServices.videoCacheStatistics(owner), !statistics.nativeFallback {
                    bytes = statistics.networkBytes
                    originStatistics = true
                }
                guard !Task.isCancelled, self.generation == active, self.engine.inputRevision == input,
                      self.currentPrepared?.owner == owner else { return }
                if previousInput != input || previousOrigin != originStatistics {
                    rateIdentity = UUID(); previousInput = input; previousOrigin = originStatistics
                }
                self.transfer.bytesPerSecond = rate.sample(bytes: bytes, at: ProcessInfo.processInfo.systemUptime,
                    identity: rateIdentity)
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
        sampler = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self, self.generation == active else { return }
                if self.buffering != self.engine.buffering { self.buffering = self.engine.buffering }
                self.updatePictureState()
                if self.needsVideoCacheActivation { self.activateVideoCache() }
                let bytes = self.engine.bytesRead
                if self.transfer.received != bytes { self.transfer.received = bytes }
                let required = self.engine.bitrate > 0 ? self.engine.bitrate / 8 : nil
                if self.transfer.required != required { self.transfer.required = required }
                if var throttle = self.throttle, !self.paused {
                    throttle.update(ahead: max(0, self.engine.bufferedPosition - self.position), waiting: self.buffering,
                                    videoLag: self.engine.boostVideoLag)
                    self.throttle = throttle; self.applyBoost()
                }
                self.remoteSkip.tick(settings: self.skipSettings, duration: self.duration, chapters: self.engine.chapters,
                                     sessionID: self.mediaEnhancements.sessionID, ready: self.mediaEnhancements.serviceReady)
                self.updateSkipping()
                self.queueUpcomingIfDue()
                ticks += 1
                if ticks % 5 == 0, DiagToggles.historyPeriodic { SpikeMarks.mark("saveHistory"); self.saveHistory() }
                if ticks % 10 == 0 { SpikeMarks.mark("frameSummary"); self.logFrameSummary() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    private func updateSkipping() {
        guard !isLive, !editingSkip, !seekingSegment, !engine.seeking, pendingResume == nil, !restoringPosition, engine.isReady else { return }
        guard let action = remoteSkip.nextAction(time: position, duration: duration, playing: !paused && !buffering, enabled: skipSettings.enabled) else { return }
        seekingSegment = true
        let active = generation
        engine.seek(to: action.target) { [weak self] success in
            guard let self, self.generation == active else { return }
            self.seekingSegment = false
            self.remoteSkip.complete(action, succeeded: success)
        }
    }
    private func finished(_ failure: Error?) {
        guard recovery == nil else { return }
        if let failure {
            // Build 108: bank the displayed position at the first failure.
            // The session's own reopen resets the engine to 0, and the
            // escalate-to-reresolve that follows used to resume from the
            // history record instead — build 105 coalesces position-only
            // history publishes to 30 s, so that record lags 15-20 s and
            // recovery visibly rewound. The banked value rides the
            // escalation (and its backoff retries) as an override.
            let displayed = max(position, engine.displayPosition)
            if displayed > 0 { failureResumePosition = displayed }
            Diagnostics.shared.record(.warning, "player.recovery", "event=failure code=\(PlaybackFailureDiagnostics.codes(failure)) attempts=\(recoveryAttempts) decoderAttempts=\(decoderRecoveryAttempts) \(engine.failureDiagnostic)")
            if failure is KSPlaybackFailure {
                // A spot that already failed once after a rebuild fails
                // identically on every rebuild: reopen past it instead of
                // looping on it.
                if engine.hasPresentedPicture, !isLive, let skip = decoderBadSpotSkip(at: position),
                   recoverPlayback(reusePrepared: true, skipForward: skip) { return }
                // First-open incompatibility needs another line/decoder. Only a
                // decoder that already presented this input may be rebuilt once.
                if engine.hasPresentedPicture, decoderRecoveryAttempts == 0,
                   recoverPlayback(reusePrepared: true) { decoderRecoveryAttempts += 1; return }
            } else if recoverPlayback() { return }
            if beginLiveAutoReresolve(failure) { return }
            if beginSitePlayRecovery(failure) { return }
            // The session's own recovery only ever re-prepares the address
            // already in hand; when that address itself is dead it fails
            // identically, and only resolving the episode afresh through
            // its source — what the error page's Try Again does — can
            // revive it. Escalate to that once per failure chain before
            // surfacing the error page.
            if escalateToReresolve(failure) { return }
            if scheduleReresolveBackoff(failure) { return }
            engine.pause()
            error = failure.localizedDescription; loading = false; buffering = false
            Diagnostics.shared.record(.error, "player.recovery", "event=terminal code=\(PlaybackFailureDiagnostics.codes(failure)) addr=\(PlaybackFailureDiagnostics.address((sourceChannel ?? playing)?.url)) \(engine.failureDiagnostic)")
            return
        }
        if looping { engine.seek(to: 0) { [weak self] ok in if ok { self?.engine.play() } }; return }
        saveHistory(completed: true)
        if playsOn(), playUpcoming(auto: true) { return }
        onPlaybackEnded?()
    }
    /// Spends this failure chain's one escalation: asks the store, through
    /// the player view's wiring, to resolve the playing episode afresh —
    /// the exact call the error page's Try Again makes, history position
    /// included. True when a re-resolve is under way; it restarts playback
    /// through the store's playing channel, so this session only has to
    /// stay in its loading state, and if the user has meanwhile switched
    /// episodes the store discards the result exactly as it does for the
    /// manual retry. False when the chain already escalated, when no
    /// wiring is installed, or when the channel has no catalogue behind
    /// it — the caller then goes terminal exactly as before.
    private func escalateToReresolve(_ failure: Error) -> Bool {
        guard !reresolveEscalated, let channel = sourceChannel ?? playing,
              let onEscalateReresolve, onEscalateReresolve(channel, failureResumePosition) else { return false }
        reresolveEscalated = true
        reresolveEscalatedEpisode = Self.episodeKey(channel)
        Diagnostics.shared.record(.info, "player.recovery", "event=escalate-reresolve code=\(PlaybackFailureDiagnostics.codes(failure)) attempts=\(recoveryAttempts) decoderAttempts=\(decoderRecoveryAttempts) addr=\(PlaybackFailureDiagnostics.address(channel.url))")
        engine.pause()
        error = nil; loading = true; buffering = false
        steps = ["正在重新解析播放地址"]
        return true
    }
    /// Build 91: the immediate escalation already spent itself and the
    /// re-resolved address failed the same way — the spider cache behind
    /// it is serving a dead signed address (the proxy's HTTP 400), and
    /// resolving again at once only re-reads that cache. Wait out the
    /// backoff ladder (5/10/20 s, three attempts) and resolve afresh
    /// after each wait; only when the ladder is spent does the failure
    /// go terminal. False when no escalation was spent (nothing to
    /// retry through), the ladder is exhausted, or no wiring exists —
    /// the caller then surfaces the error exactly as before. A manual
    /// episode switch or exit cancels the wait in stop().
    private func scheduleReresolveBackoff(_ failure: Error) -> Bool {
        guard reresolveEscalated, reresolveBackoffTask == nil,
              reresolveBackoffAttempts < Self.reresolveBackoffDelays.count,
              let channel = sourceChannel ?? playing, let onEscalateReresolve else { return false }
        let delay = Self.reresolveBackoffDelays[reresolveBackoffAttempts]
        reresolveBackoffAttempts += 1
        let attempt = reresolveBackoffAttempts
        let active = generation
        Diagnostics.shared.record(.info, "player.recovery", "event=reresolve-backoff attempt=\(attempt)/\(Self.reresolveBackoffDelays.count) delay=\(delay)s code=\(PlaybackFailureDiagnostics.codes(failure)) addr=\(PlaybackFailureDiagnostics.address(channel.url))")
        engine.pause()
        error = nil; loading = true; buffering = false
        steps = ["正在等待重新解析播放地址"]
        reresolveBackoffTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.generation == active else { return }
            self.reresolveBackoffTask = nil
            if onEscalateReresolve(channel, self.failureResumePosition) {
                Diagnostics.shared.record(.info, "player.recovery", "event=reresolve-backoff-fired attempt=\(attempt)")
                self.steps = ["正在重新解析播放地址"]
            } else {
                Diagnostics.shared.record(.error, "player.recovery", "event=terminal code=\(PlaybackFailureDiagnostics.codes(failure)) addr=\(PlaybackFailureDiagnostics.address(channel.url)) \(self.engine.failureDiagnostic)")
                self.error = failure.localizedDescription; self.loading = false; self.buffering = false
            }
        }
        return true
    }
    /// Build 68: the death-time half of the live-form judgement —
    /// the play died at the live edge. A timeline-less play has
    /// nothing to resume into and counts as at the edge; a windowed
    /// play counts when its playhead died within
    /// `liveEdgeToleranceSeconds` of the timeline's end (a viewer
    /// who had seeked or paused back into the window fails this,
    /// and keeps the replay rescue).
    private var atLiveEdge: Bool {
        duration <= 0 || duration - position <= Self.liveEdgeToleranceSeconds
    }
    /// Build 68: this death is rescued as a live death — either the
    /// session's own live marker says so, or the play is a live-form
    /// route (see `liveEdgeForm`) that died at its edge. A live
    /// rescue re-resolves the live address and rejoins the edge,
    /// with no window resume.
    private var rescueAsLive: Bool { isLive || (liveEdgeForm && atLiveEdge) }
    /// Build 68: registers an instant death at `deathSpot` — the
    /// position a recovery (or an inheriting intent) resumed from
    /// and died at within `liveReresolveInstantDeathSeconds` — and
    /// returns where the next recovery should resume instead, or
    /// nil while the spot has only killed once. Build 66's export
    /// shows why: a catchup window can carry a segment that will
    /// not play (terminal `other:1`, picture=false, at one fixed
    /// playhead position), and re-resolving the window returns the
    /// same playlist, so every recovery resumed onto the same spot
    /// and died there until the budget burned. From the second
    /// death at a spot, the resume steps past it — 10 s first,
    /// doubling per repeat, capped at 40 s — so the content lost
    /// is seconds, not a blunt minute. The state lives in the
    /// session's mirror of the ledger entry and is banked by the
    /// fire below and by `stop()`.
    private func noteInstantDeath(at deathSpot: Double) -> Double? {
        let landed = liveReresolveSkipSpot + liveReresolveSkipOffset
        // Build 75: a death at the spot itself counts as the same
        // spot, not only a death where the last skip landed. An
        // inheriting intent resumes at the banked position — the
        // spot — because the skip only lands when a fire applies
        // it, so the death that should advance the ladder still
        // reports from the spot; counting only landings reset the
        // count on every other death and the ladder oscillated
        // (build 74's export: two skips at the same spot, both
        // step=10 — the 20/40 steps were never reached).
        if liveReresolveSkipSpot > 0,
           abs(deathSpot - liveReresolveSkipSpot) <= Self.liveSpotTolerance
            || abs(deathSpot - landed) <= Self.liveSpotTolerance {
            liveReresolveSpotDeaths += 1
        } else {
            liveReresolveSkipSpot = deathSpot
            liveReresolveSkipOffset = 0
            liveReresolveSpotDeaths = 1
        }
        guard liveReresolveSpotDeaths >= 2 else { return nil }
        liveReresolveSkipOffset = liveReresolveSkipOffset == 0
            ? Self.liveSkipFirstStep : min(liveReresolveSkipOffset * 2, Self.liveSkipMaxStep)
        let target = liveReresolveSkipSpot + liveReresolveSkipOffset
        Diagnostics.shared.record(.info, "player", "auto re-resolve skip from=\(liveReresolveSkipSpot) to=\(target) step=\(liveReresolveSkipOffset)")
        return target
    }
    /// A live stream that presented picture and then died for good. The
    /// failure chain reaches here only after the session's own recovery
    /// spent itself re-opening the address in hand — which is precisely
    /// what cannot help either death: the upstream assignment behind the
    /// address expired (~60 s in, both decoders reporting bad data at
    /// once), or the bundle worker that served it was evicted once the
    /// grace its last resolve bought ran out (~120 s). Resolve the
    /// channel afresh and open what it names now. Once per playback at
    /// first; build 65 lets a spend earn the next (see
    /// `liveReresolveSpends`), because the assignment death recurs on
    /// the same ~55–110 s period and one shot only defers the manual
    /// tap by a single cycle. Not gated on the failure's shape —
    /// decoder-class and input-class terminals alike.
    /// The arming was decided at open from the session's own facts
    /// (`liveRouteArmed`); builds 62/63 armed from a registry lookup the
    /// guide's catchup plays could never hit (see `open`), which left
    /// every replay death — Sam's 12:46 and 12:53 sessions — without
    /// the remedy a live play got at 13:23 in the same export.
    ///
    /// The remedy follows the session's live marker. A live play is
    /// re-resolved through its source's fresh listing when the listing
    /// can be found again (the registry, retried under the channel's
    /// un-renamed name) — the fresh listing also heals a moved worker —
    /// and falls back to re-preparing the channel itself. A replay
    /// (catchup) play is NEVER resolved through the listing: the listed
    /// channel is the live address, and handing it over would silently
    /// turn the replay into a live play. Instead the playing channel
    /// itself is re-prepared — its address is the source's catchup
    /// address, programme window included (`LiveGuide.catchupURL`
    /// built it from the programme's start and end), so preparation
    /// re-issues the original replay request against the same window,
    /// and playback resumes at the position the death interrupted.
    private func beginLiveAutoReresolve(_ failure: Error) -> Bool {
        // Build 65's re-arm, judged before the one-shot gate so a
        // qualifying death re-arms in the same pass: the play the last
        // spend recovered must have presented at least
        // `liveReresolveReArmSeconds` of real playback (playhead travel
        // since the recovery opened — the playhead only advances while
        // pictured, so a recovery that died unpictured or almost at
        // once measures ~0 and earns nothing), and the intent's total
        // spends must be under the cap.
        //
        // Build 66 adds the replay instant death: a replay recovery
        // that dies within `liveReresolveInstantDeathSeconds` never
        // landed — the assignment it was handed was dead on arrival.
        // Build 65 judged that a spent remedy and let the death fall
        // through to remedies whose restart reset the ledger (build
        // 65's export closes on exactly that). It now re-arms in the
        // same pass instead — the fire below spends the next count
        // and re-prepares the channel, which is what mints a fresh
        // assignment — and resumes from the last good position, not
        // from wherever the stillborn play reported. Live keeps
        // build 65's rule unchanged.
        // Build 68: judged once, at the death, before anything is
        // rebuilt — a live-form play that died at its edge is
        // rescued as live (see `rescueAsLive`), and the poison-spot
        // bookkeeping below only concerns replay deaths.
        let asLive = rescueAsLive
        var resumeOverride: Double?
        /// Build 75: this pass registered an instant death (the
        /// poison-spot judgement below, or the instant-death re-arm
        /// further down). It qualifies the fire on its own — see
        /// the guard.
        var registeredInstantDeath = false
        // Build 68: the poison spot. A death within the instant-
        // death window of the position a recovery resumed from —
        // or, in an intent that has not recovered yet, of the
        // resume it inherited — is registered against the target's
        // tracked spot; from the spot's second death the resume
        // steps past it (see `noteInstantDeath`). Judged here,
        // before the re-arm below, so the same pass's fire spends
        // the next count with the stepped resume.
        if !asLive, liveReresolveTargetKey != nil {
            var deathSpot: Double?
            if let base = liveReresolveRecoveryBase, position - base < Self.liveReresolveInstantDeathSeconds {
                deathSpot = base
            } else if liveReresolveRecoveryBase == nil, let start = liveReresolveIntentResume,
                      liveReresolveSpends > 0, position - start < Self.liveReresolveInstantDeathSeconds {
                deathSpot = start
            }
            if let deathSpot {
                registeredInstantDeath = true
                resumeOverride = noteInstantDeath(at: deathSpot)
            }
        }
        if liveReresolveUsed, let base = liveReresolveRecoveryBase {
            let played = position - base
            if !asLive, played < Self.liveReresolveInstantDeathSeconds, liveReresolveSpends < Self.liveReresolveSpendCap {
                liveReresolveUsed = false
                liveReresolveRecoveryBase = nil
                registeredInstantDeath = true
                if resumeOverride == nil { resumeOverride = max(position, base) }
                Diagnostics.shared.record(.info, "player", "auto re-resolve instant death played=\(played) spends=\(liveReresolveSpends)/\(Self.liveReresolveSpendCap)")
            } else if played >= Self.liveReresolveReArmSeconds, liveReresolveSpends < Self.liveReresolveSpendCap {
                liveReresolveUsed = false
                liveReresolveRecoveryBase = nil
                // A recovery that played this long got past
                // wherever it landed: any tracked spot is retired.
                liveReresolveSkipSpot = 0; liveReresolveSpotDeaths = 0; liveReresolveSkipOffset = 0
                Diagnostics.shared.record(.info, "player", "auto re-resolve re-armed played=\(played) spends=\(liveReresolveSpends)/\(Self.liveReresolveSpendCap)")
            }
        }
        // Build 75: two qualifications stand beside the picture
        // gate, because the gate is per-open — the engine resets
        // `hasPresentedPicture` at every shutdown, so any death in
        // a fresh open is unpictured by construction, and the
        // deaths that matter most here are exactly those: a
        // recovery's stillborn reopen and an inheriting intent's
        // first open (a registered instant death, above), and a
        // live play that never opened at all. Build 74's export
        // shows both refused: the replay re-arm logged its
        // instant death and then never fired (spends frozen at
        // 4/6, the skip target computed and discarded), and the
        // live nxws open failure armed on every attempt and
        // never fired, leaving the manual tap as the only fresh
        // re-resolve. The spend cap remains the bound in both
        // cases — a replay target's fires are counted in its
        // ledger, and a live open failure fires once
        // (`liveReresolveUsed` is not re-armed for an unpictured
        // live death — the re-arm branches above are build 65's
        // pictured rules, unchanged).
        //
        // The live qualification also requires the session's own
        // recovery to have spent its reopen: the failure chain
        // reaches here only after `recoverPlayback` has had its
        // chance in this intent (see `finished`), and its attempt
        // count is the record of that — a first-open failure the
        // generic recovery never ran against (its decoder
        // branches skip unpictured plays) keeps today's terminal.
        let liveOpenFailure = asLive && recoveryAttempts > 0
        guard engine.hasPresentedPicture || registeredInstantDeath || liveOpenFailure,
              !liveReresolveUsed, liveRouteArmed,
              let current = playing ?? sourceChannel else { return false }
        liveReresolveUsed = true
        liveReresolveSpends += 1
        let resumeAt = resumeOverride ?? max(position, engine.displayPosition) // Build 107: published position lags ~7s; resume from displayed picture, not back 10s
        generation = UUID(); let active = generation
        restoringPosition = false; seekingSegment = false; pendingResume = nil
        preparationStarted = Date()
        error = nil; loading = true; buffering = false
        steps = ["正在重新连接直播"]
        if asLive {
            Diagnostics.shared.record(.info, "player", "auto re-resolve fired mode=live channel=\(current.name) addr=\(PlaybackFailureDiagnostics.address(current.url)) spend=\(liveReresolveSpends)/\(Self.liveReresolveSpendCap)")
        } else {
            Diagnostics.shared.record(.info, "player", "auto re-resolve fired mode=replay channel=\(current.name) target=\(current.url.absoluteString) spend=\(liveReresolveSpends)/\(Self.liveReresolveSpendCap)")
        }
        // Build 66: bank the spend in the target's out-of-intent
        // ledger as it is made, together with the position it
        // resumes from, so a later intent for the same programme
        // inherits both (see `replayRescueLedger`). Build 68: a
        // rescue judged live banks nothing — it is not a replay
        // spend, and its edge landing must not move the target's
        // resume point.
        if !asLive, let key = liveReresolveTargetKey ?? Self.replayRescueKey(current) {
            Self.recordReplayRescue(key: key, spends: liveReresolveSpends, lastGoodPosition: resumeAt,
                                    skipSpot: liveReresolveSkipSpot, spotDeaths: liveReresolveSpotDeaths, skipOffset: liveReresolveSkipOffset)
        }
        recovery = Task { [weak self] in
            guard let self else { return }
            do {
                let next: Channel
                if asLive, let entry = Self.liveSourceEntry(for: current) {
                    let http = HTTPClient()
                    _ = await EmbeddedNodeHost.shared.bundleBase(addedAddress: URL(string: entry.identity) ?? current.url, http: http)
                    let listed = try await http.channels(entry.source)
                    guard self.generation == active, !Task.isCancelled else { return }
                    guard let match = Self.matchListedChannel(listed, for: current) else {
                        Diagnostics.shared.record(.warning, "player", "auto re-resolve failed: channel no longer listed")
                        self.surfaceLiveReresolveFailure(failure)
                        return
                    }
                    next = match
                } else {
                    next = current
                }
                let prepared = try await self.prepare(next)
                guard self.generation == active, !Task.isCancelled else { Self.release(next, prepared); return }
                let wasPaused = self.paused
                self.externalSubtitles.prepareForReopen()
                self.engine.shutdown()
                if let previous = self.currentPrepared { Self.release(current, previous) }
                self.currentPrepared = prepared; self.playing = next; self.sourceChannel = next
                // A replay resumes inside its window where it died; a
                // live play simply rejoins the live edge.
                self.pendingResume = (!asLive && resumeAt > 5) ? resumeAt : nil
                self.keepPausedAfterRestore = wasPaused
                self.recovery = nil
                self.open(prepared, channel: next)
                // The base the next death is measured against for build
                // 65's re-arm: the point this recovered play actually
                // starts from — the resume it will restore to inside
                // the replay window, the live edge for a live play.
                self.liveReresolveRecoveryBase = asLive ? 0 : (self.pendingResume ?? 0)
                self.startSampler(generation: active)
                if asLive {
                    Diagnostics.shared.record(.info, "player", "auto re-resolve recovered mode=live addr=\(PlaybackFailureDiagnostics.address(next.url))")
                } else {
                    Diagnostics.shared.record(.info, "player", "auto re-resolve recovered mode=replay target=\(next.url.absoluteString) resume=\(resumeAt)")
                }
            } catch {
                guard self.generation == active, !Task.isCancelled else { return }
                Diagnostics.shared.record(.warning, "player", "auto re-resolve failed: \(error.localizedDescription)")
                self.surfaceLiveReresolveFailure(failure)
            }
            if self.generation == active { self.recovery = nil }
        }
        return true
    }
    /// The registry entry behind a live channel being re-resolved,
    /// retried under the channel's base name when the exact lookup
    /// misses: both of the registry's keys embed the name, so a channel
    /// that reached the session under a decorated name ("台名 · …") can
    /// only be found through the channel it was decorated from. Live
    /// plays only — a replay never consults the listing (see
    /// `beginLiveAutoReresolve`).
    private static func liveSourceEntry(for channel: Channel) -> LiveBundleSources.Entry? {
        if let entry = LiveBundleSources.entry(for: channel) { return entry }
        guard let cut = channel.name.range(of: " · ") else { return nil }
        let base = Channel(name: String(channel.name[..<cut.lowerBound]), group: channel.group, url: channel.url,
                           logo: channel.logo, tvgId: channel.tvgId, headers: channel.headers)
        return LiveBundleSources.entry(for: base)
    }
    /// The channel a fresh listing offers for the live one that died:
    /// exact name first, then the base name a decorated open renamed
    /// away from, then — the rename-proof identity — the same route
    /// path in the same group.
    private static func matchListedChannel(_ listed: [Channel], for current: Channel) -> Channel? {
        let baseName = current.name.range(of: " · ").map { String(current.name[..<$0.lowerBound]) } ?? current.name
        return listed.first(where: { $0.name == current.name && $0.group == current.group
                && ($0.tvgId ?? "") == (current.tvgId ?? "") })
            ?? listed.first(where: { $0.name == current.name && $0.group == current.group })
            ?? listed.first(where: { $0.name == baseName && $0.group == current.group
                && ($0.tvgId ?? "") == (current.tvgId ?? "") })
            ?? listed.first(where: { $0.name == baseName && $0.group == current.group })
            ?? listed.first(where: { $0.url.path == current.url.path && $0.group == current.group })
    }
    private func surfaceLiveReresolveFailure(_ failure: Error) {
        engine.pause()
        error = failure.localizedDescription; loading = false; buffering = false
        Diagnostics.shared.record(.error, "player", "auto re-resolve terminal code=\(PlaybackFailureDiagnostics.codes(failure))")
    }
    /// A site-form play — a catalogue episode whose resolved address is
    /// one of the bundle's own /live routes — that fails before any
    /// picture: the address resolves, the route answers, and the player
    /// receives no bytes, deterministically, even across app restarts,
    /// because the bad state is persisted in the bundle's profile rather
    /// than held in any worker's memory. Probe the address once so the
    /// export shows what the worker really answered, then hand over to
    /// the store, which restarts the worker, invalidates the spider's
    /// persisted state and re-resolves the episode. Once per play intent
    /// (see `siteRecoveryEpisode`); the hand-off spends the chain's
    /// re-resolve escalation too, since the store's remedy already ends
    /// in that same re-resolve. A process-lifetime backstop ledger caps
    /// the recovery per site as a second, independent guarantee.
    private func beginSitePlayRecovery(_ failure: Error) -> Bool {
        guard !engine.hasPresentedPicture, let onSitePlayRecovery,
              let channel = sourceChannel ?? playing, channel.historyContext != nil,
              siteRecoveryEpisode != Self.episodeKey(channel),
              let playURL = currentPrepared?.backingURL ?? playing?.url,
              Self.isWorkerLiveRoute(playURL) else { return false }
        let siteKey = Self.siteRecoverySiteKey(channel, playURL: playURL)
        let now = Date()
        let past = Self.siteRecoveryLedger[siteKey] ?? []
        if past.count >= Self.siteRecoverySessionCap {
            Diagnostics.shared.record(.warning, "player", "site-play recovery blocked by backstop site=\(siteKey) count=\(past.count) (session cap)")
            return false
        }
        if let last = past.last, now.timeIntervalSince(last) < Self.siteRecoveryMinimumInterval {
            Diagnostics.shared.record(.warning, "player", "site-play recovery blocked by backstop site=\(siteKey) count=\(past.count) (minimum interval)")
            return false
        }
        Self.siteRecoveryLedger[siteKey] = past + [now]
        siteRecoveryEpisode = Self.episodeKey(channel)
        siteRecoveryInFlight = true
        reresolveEscalated = true; reresolveEscalatedEpisode = Self.episodeKey(channel)
        let active = generation
        engine.pause()
        error = nil; loading = true; buffering = false
        steps = ["正在恢复播放"]
        Diagnostics.shared.record(.info, "player", "site-play recovery fired addr=\(PlaybackFailureDiagnostics.address(playURL))")
        recovery = Task { [weak self] in
            guard let self else { return }
            await self.probeWorkerPlayAddress(playURL)
            guard self.generation == active, !Task.isCancelled else { return }
            let handedOff = await onSitePlayRecovery(channel)
            guard self.generation == active, !Task.isCancelled else { return }
            self.recovery = nil
            if handedOff {
                Diagnostics.shared.record(.info, "player", "site-play recovery handed off to reresolve")
            } else {
                // No re-resolve will land: the in-flight flag must not
                // leak into the user's next tap and keep its budget spent.
                self.siteRecoveryInFlight = false
                Diagnostics.shared.record(.warning, "player", "site-play recovery unavailable; surfacing failure")
                self.error = failure.localizedDescription; self.loading = false; self.buffering = false
            }
        }
        return true
    }
    /// The site a site-play recovery is charged to in the backstop
    /// ledger: the catalogue's source key when the channel carries one,
    /// else the play route's family segment, which names the spider.
    private static func siteRecoverySiteKey(_ channel: Channel, playURL: URL) -> String {
        if let sourceKey = channel.historyContext?.sourceKey, !sourceKey.isEmpty { return sourceKey }
        let parts = playURL.path.split(separator: "/").map(String.init)
        if parts.count > 1, parts[0] == "live" { return "live/\(parts[1])" }
        return "unknown"
    }
    private static func isWorkerLiveRoute(_ url: URL) -> Bool {
        url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host ?? "")
            && url.path.hasPrefix("/live/")
    }
    /// The pre-handoff remedy for a worker /live route that answers no
    /// new connection: force the worker that owns its port to rebind its
    /// bundle server (the host resolves the port through the same
    /// mapping `relocate` trusts, so the rebind lands on the worker that
    /// minted the address — the build-62/63 restart named a derived
    /// (bundle, profile) pair instead and never touched it), rewrite the
    /// address onto the port the owner listens on now, and probe the
    /// rewritten address once. The address is returned either way —
    /// rewritten when a rebind applied, as it stood when no live worker
    /// owns the port — and every step is logged, so an export shows the
    /// ownership hit and the ports before and after.
    private static func reviveWorkerRouteIfDead(_ url: URL) async -> URL {
        if await PlaybackFailureDiagnostics.routeReachable(url, timeout: 3) { return url }
        guard let port = url.port else { return url }
        // One verb call per port per window (build 65): a port with no
        // live owner has none for the player's prepare or the queued
        // episode's, and build 64's export shows the pair of identical
        // calls landing on every attempt. The store's recovery is the
        // path that escalates a no-owner answer; it calls the verb
        // directly and is not memoised.
        if let missed = Self.relistenNoOwnerAt[port], Date().timeIntervalSince(missed) < Self.relistenNoOwnerWindow {
            Diagnostics.shared.record(.info, "player", "play route relisten-by-port port=\(port) skipped: no owner already established")
            return url
        }
        Diagnostics.shared.record(.warning, "player", "play route dead before hand-off addr=\(PlaybackFailureDiagnostics.address(url)); relistening its owner")
        let relisten = await EmbeddedNodeHost.shared.relistenPort(port)
        Diagnostics.shared.record(.info, "player", "play route relisten-by-port port=\(port) applied=\(relisten.applied) currentPort=\(relisten.port ?? -1) previousPort=\(relisten.previousPort ?? -1)")
        if !relisten.applied { Self.relistenNoOwnerAt[port] = Date() }
        guard relisten.applied, let current = relisten.port, current != port,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.port = current
        guard let rewritten = components.url else { return url }
        let reachable = await PlaybackFailureDiagnostics.routeReachable(rewritten, timeout: 3)
        Diagnostics.shared.record(.info, "player", "play route rewritten addr=\(PlaybackFailureDiagnostics.address(rewritten)) reachable=\(reachable)")
        return rewritten
    }
    /// One short GET of the address the player just failed on, so the
    /// diagnostics export carries the worker's real answer — HTTP status
    /// and the first bytes of body — instead of only the player's error.
    /// The byte loop is capped both ways: a stream route that never ends
    /// its response must not hold the recovery up.
    private func probeWorkerPlayAddress(_ url: URL) async {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "GET"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.connectionProxyDictionary = [:]
        let probe = URLSession(configuration: configuration)
        defer { probe.finishTasksAndInvalidate() }
        do {
            let (bytes, response) = try await probe.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            var collected = Data()
            let deadline = Date().addingTimeInterval(5)
            for try await byte in bytes {
                collected.append(byte)
                if collected.count >= 200 || Date() > deadline { break }
            }
            let body = String(decoding: collected, as: UTF8.self)
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            Diagnostics.shared.record(.info, "player", "play-probe status=\(status) body=\(body) addr=\(PlaybackFailureDiagnostics.address(url))")
        } catch {
            Diagnostics.shared.record(.warning, "player", "play-probe error=\(error.localizedDescription) addr=\(PlaybackFailureDiagnostics.address(url))")
        }
    }
    /// What makes two channels the same episode for failure-chain purposes:
    /// the catalogue identity the history and the episode list already use.
    private static func episodeKey(_ channel: Channel) -> String? {
        guard let context = channel.historyContext else { return nil }
        return "\(context.id)|\(context.episodeID)|\(context.episodeFlag)"
    }
    func saveHistory(completed: Bool = false, item: AVPlayerItem? = nil) {
        let saveStarted = ProcessInfo.processInfo.systemUptime
        defer {
            saveHistoryMaxMs = max(saveHistoryMaxMs,
                                   (ProcessInfo.processInfo.systemUptime - saveStarted) * 1000)
        }
        guard let context = historyContext, engine.isReady, pendingResume == nil, !restoringPosition, !seekingSegment, !engine.seeking else { return }
        history.recordAsync(context, position: completed && duration > 0 ? duration : position, duration: duration)
        WebHTVSync.shared.report(context: context, position: position, duration: duration, completed: completed)
    }
    func choose(quality: Int?) {
        guard let channel = playing, quality != self.quality else { return }
        let sourceURL = sourceChannel?.url ?? channel.url, requested = quality
        let savedPosition = position, wasPaused = paused
        cancelDiscSelection()
        recovery?.cancel(); recovery = nil
        preparation?.cancel(); discardUpcoming(); saveHistory()
        generation = UUID(); let active = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == active { self.preparation = nil } }
            do {
                var next: Channel
                if let resolved = try await PlaybackQualityRegistry.resolve(for: sourceURL, quality: requested) {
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
                self.pendingResume = savedPosition; self.restoringPosition = false; self.keepPausedAfterRestore = wasPaused
                self.currentPrepared = prepared; self.quality = requested; self.playing = next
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
        saveHistory(); pendingResume = position; keepPausedAfterRestore = paused
        let selections = engine.selections
        externalSubtitles.prepareForReopen()
        generation = UUID()
        open(prepared, channel: channel, selections: selections); startSampler(generation: generation)
    }
    private func activateVideoCache() {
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
                      !self.engine.seeking, !self.restoringPosition else { Self.release(channel, prepared); return }
                guard prepared.owner != nil else {
                    self.needsVideoCacheActivation = false
                    Self.release(channel, prepared)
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
                Self.release(channel, original)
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
        let active = generation, selection = discSelectionID, wasPaused = paused
        discSelection = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.discSelectionID == selection { self.selectingDiscTitle = false; self.discSelection = nil }
            }
            do {
                let replacement = try await DiscPlayback.prepare(url: backing, headers: previous.backingHeaders, playlist: playlist)
                guard self.generation == active, self.discSelectionID == selection, !Task.isCancelled else { replacement.close(); return }
                self.engine.shutdown()
                previous.disc?.close()
                let prepared = Prepared(url: replacement.playbackURL, headers: [:], backingURL: backing,
                                        backingHeaders: previous.backingHeaders, disc: replacement)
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
    func stop() {
        // Build 66: bank the position this intent reached into its
        // replay target's rescue ledger before anything is torn
        // down, so a later intent for the same programme resumes
        // where this one actually got to, not only where its deaths
        // happened. Spends were banked as they were made, at the
        // fire; the ledger itself is NOT cleared here — every start
        // passes through stop(), the restarts included, and clearing
        // it here would re-create the reset build 66 exists to end.
        if let key = liveReresolveTargetKey, position > 0 {
            Self.recordReplayRescue(key: key, spends: liveReresolveSpends, lastGoodPosition: position,
                                    skipSpot: liveReresolveSkipSpot, spotDeaths: liveReresolveSpotDeaths, skipOffset: liveReresolveSkipOffset)
        }
        updateRuntimePlaybackPins([])
        needsVideoCacheActivation = false
        cachePreparationID = UUID(); cachePreparation?.cancel(); cachePreparation = nil
        cancelDiscSelection()
        saveHistory()
        generation = UUID()
        // A manual switch or exit cancels a pending backoff wait at once;
        // the attempt count survives stop() like the escalation flag, so
        // the re-resolve's own restart cannot refill the budget.
        reresolveBackoffTask?.cancel(); reresolveBackoffTask = nil
        recovery?.cancel(); recovery = nil; recoveryAttempts = 0; decoderRecoveryAttempts = 0; lastRecovery = nil
        decoderBadSpots.removeAll(); decoderBadSpotsEpisode = nil
        enhancementTicker?.cancel(); enhancementTicker = nil; selectingDiscTitle = false
        preparation?.cancel(); preparation = nil; sampler?.cancel(); sampler = nil
        transferTicker?.cancel(); transferTicker = nil
        discardUpcoming()
        if let playing, let currentPrepared, let releaseTask = Self.release(playing, currentPrepared) {
            // Chain behind any release a previous stop() is still waiting on:
            // the next prepare drains this task before it adds another owner.
            let previous = pendingOwnerRelease
            pendingOwnerRelease = Task { await previous?.value; await releaseTask.value }
        }
        currentPrepared = nil; automatic = nil
        aiSubtitles.stop()
        remoteSkip.stop(); mediaEnhancements.stop(); externalSubtitles.stop(); subtitles.resetKS()
        engine.shutdown(); player.pause(); player.removeAllItems()
        catalogDanmaku.clear(); sourceDanmaku = []; chatGeneration = UUID(); chat?.stop(); chat = nil
        sourceDanmakuGeneration = UUID()
        sourceDanmakuLoading?.cancel(); sourceDanmakuLoading = nil; sourceDanmakuLoaded = false
        if playing != nil { ErrorReports.shared.stoppedPlaying() }
        playing = nil; sourceChannel = nil; activeChannelID = nil; historyContext = nil; pendingResume = nil
        // The site-play recovery budget (`siteRecoveryEpisode`) is NOT
        // cleared here: every start passes through stop(), the recovery's
        // own re-resolve included, and clearing it here is what let the
        // build-62 recovery re-arm and loop. start(_:) owns its lifetime.
        liveRouteArmed = false; liveReresolveUsed = false
        requestedResumePosition = nil; restoredPosition = nil; restoringPosition = false; keepPausedAfterRestore = false; lockPaused = false
        skipScope = nil; skipPass = EpisodeSkipPass(); skipSettings = EpisodeSkipSettings()
        editingSkip = false; resumeAfterEditing = false; seekingSegment = false
        transfer = Transfer(); steps = []; switchNotice = nil; orientationPolicy = PlaybackOrientationPolicy()
        qualities = []; quality = nil; showsPicture = false; buffering = false; loading = true
        onPlaybackEnded = nil; onUnplayableFile = nil; onEscalateReresolve = nil; onSitePlayRecovery = nil; upcomingEpisode = nil; onAdvance = nil; playsOn = { false }
        clearBoost(); healthyPrefetchSince = nil; upcomingAttempted = false; advancing = false
    }
    /// The device is locking (protected data going away). Video pauses and does
    /// not resume by itself when the device unlocks — the user presses play
    /// (upstream build03 behaviour). A video caught buffering or mid-scrub also
    /// drops its pending resume, so nothing queued can restart it later.
    /// Audio-only playback is not paused: music and audiobooks run in their own
    /// player, and this session's picture-off listening (video track "no")
    /// keeps playing too.
    private func handleDeviceLock() {
        guard engine.mediaID != nil, engine.selections.video != "no" else { return }
        lockPaused = true
        if buffering || engine.seeking {
            pendingResume = nil
            keepPausedAfterRestore = true
        }
        if !paused { engine.pause() }
    }
    private func recoverAfterForeground() {
        guard let prepared = currentPrepared, engine.mediaID != nil else { return }
        // The cache, HLS proxy and disc reader intentionally use loopback URLs.
        // Returning from PiP changes the surface; it does not invalidate any of those readers.
        engine.resumeAfterForeground()
        if lockPaused {
            // Locked while playing: whatever the core did in the background,
            // the video stays paused until the user presses play.
            lockPaused = false
            engine.pause()
            return
        }
        guard !paused else { return }
        if prepared.disc?.isAvailable == false || error != nil { _ = recoverPlayback() }
    }
    /// The forward jump that carries playback past a position whose frames
    /// the decoder cannot decode, or nil when this position has not failed
    /// before — the caller then spends the plain on-the-spot rebuild, and
    /// this records the spot. A repeat failure near a recorded spot doubles
    /// the previous jump (5 s first, capped at 30 s); a jump that would land
    /// in the episode's last second is not offered.
    private func decoderBadSpotSkip(at failurePosition: Double) -> Double? {
        guard failurePosition.isFinite, failurePosition >= 0 else { return nil }
        if let index = decoderBadSpots.firstIndex(where: { abs($0.position - failurePosition) <= 20 }) {
            let skip = decoderBadSpots[index].skip <= 0 ? 5 : min(decoderBadSpots[index].skip * 2, 30)
            if duration > 0, failurePosition + skip >= duration - 1 { return nil }
            decoderBadSpots[index] = (failurePosition, skip)
            Diagnostics.shared.record(.warning, "player.recovery", "event=badspot-skip at=\(failurePosition) skip=\(skip)")
            return skip
        }
        decoderBadSpots.append((failurePosition, 0))
        return nil
    }
    @discardableResult private func recoverPlayback(reusePrepared: Bool = false, skipForward: Double = 0) -> Bool {
        guard recovery == nil, recoveryAttempts < 2, !selectingDiscTitle,
              preparation == nil || engine.mediaID == generation.uuidString,
              let selected = playing ?? sourceChannel else { return false }
        let source: Channel
        if !reusePrepared, let room = sourceChannel, LiveCatalog.isRoom(room.url) { source = room }
        else { source = selected }
        if reusePrepared, currentPrepared == nil { return false }
        if let lastRecovery, Date().timeIntervalSince(lastRecovery) < 2 { return false }
        saveHistory()
        cancelDiscSelection()
        preparation?.cancel(); preparation = nil; discardUpcoming()
        recoveryAttempts += 1; lastRecovery = Date()
        Diagnostics.shared.record(.info, "player.recovery", "event=begin reuseInput=\(reusePrepared) attempt=\(recoveryAttempts) \(engine.failureDiagnostic)")
        let savedPosition = (pendingResume ?? max(position, engine.displayPosition)) + skipForward, savedTimeline = engine.timelineRevision
        // Build 68: judged at the death, like the auto re-resolve —
        // a live-form play that died at its edge reopens at the
        // edge, not at the position the death interrupted (the
        // reopened resume=10–15 s landings in the build-65 export).
        let asLive = rescueAsLive
        generation = UUID(); let active = generation
        restoringPosition = false; seekingSegment = false; pendingResume = nil
        preparationStarted = Date()
        error = nil; loading = true; buffering = false
        steps = [reusePrepared ? "正在恢复视频解码" : "正在重新解析播放地址"]
        recovery = Task { [weak self] in
            guard let self, self.generation == active, !Task.isCancelled else { return }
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
                let wasPaused = self.paused
                let resume = self.engine.seeking || self.engine.timelineRevision != savedTimeline ? self.position : savedPosition
                let selections = self.engine.selections
                self.externalSubtitles.prepareForReopen()
                self.engine.shutdown()
                if !reusePrepared, let previous = self.currentPrepared { Self.release(source, previous) }
                self.currentPrepared = prepared; self.playing = channel
                self.pendingResume = asLive ? nil : resume; self.keepPausedAfterRestore = wasPaused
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
        var audioURL: URL?
        var audioHeaders: [String: String] = [:]
        var cacheIOURL: URL?
        var audioCacheIOURL: URL?
    }
    /// A replacement prepare waits for the outgoing episode's owner release
    /// (stored by stop()) to land in Node before it adds another owner, so
    /// owners — and their full-speed forward readers — can't pile up across
    /// a run of quick switches. The release RPC already times out at 3 s in
    /// the media service; this wait is capped the same way and proceeds
    /// regardless, so a stuck release can never hold up playback.
    private func drainOutgoingOwnerRelease() async {
        guard let pending = pendingOwnerRelease else { return }
        pendingOwnerRelease = nil
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let gate = ReleaseDrainGate(continuation)
            Task { await pending.value; gate.open() }
            Task { try? await Task.sleep(for: .seconds(3)); gate.open() }
        }
    }
    private func prepare(_ channel: Channel) async throws -> Prepared {
        await drainOutgoingOwnerRelease()
        var address = channel.url
        var headers = channel.headers
        try Task.checkCancellation()
        // Build 69: the address is resolved at use before anything else
        // sees it — a canonical address (a stored live entry, a
        // favourite, a history channel) against its bundle's current
        // base, waking the bundle when it has no live worker; a written
        // loopback address relocated as below. Session prefetch comes
        // through this same prepare, so the next episode's address is
        // resolved by the same rule. Resolution failing hands the
        // written address on, and the relocate/revive steps below keep
        // their say over it.
        address = await WorkerAddress.resolve(address, http: HTTPClient())
        // A source's HTTP URL is already a native FFmpeg input. Only relocate
        // a suspended local server; keep its path, selected quality and query.
        if address.scheme == "http", ["127.0.0.1", "localhost"].contains(address.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(address) { address = relocated }
        // Relocation cannot see a worker whose listening socket died
        // while the worker itself lived on: the host still believes the
        // port, so it maps the address onto itself. A /live route is
        // therefore probed on a fresh connection before it is handed
        // over; a dead one earns its owner a rebind, addressed by port,
        // and the address is rewritten onto the port the owner listens
        // on now and probed once more. A route still dead after that is
        // handed over as it stands — the failure chain and the site-play
        // recovery keep their own verified say over it.
        if Self.isWorkerLiveRoute(address) { address = await Self.reviveWorkerRouteIfDead(address) }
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
        if DiscPlayback.canHandle(url: address, format: channel.playback?.format) {
            let playlist = channel.playback?.discPlaylist.flatMap { $0 >= 0 && $0 <= Int(UInt32.max) ? UInt32($0) : nil }
            let disc = try await DiscPlayback.prepare(url: address, headers: headers, playlist: playlist)
            do { try Task.checkCancellation() }
            catch { disc.close(); throw error }
            return Prepared(url: disc.playbackURL, headers: [:], backingURL: address, backingHeaders: headers, disc: disc)
        }
        var descriptor = channel.playback
        // Build 69: the companion audio address resolves by the same
        // rule as the main address (the relocate below stays as the
        // second opinion it has always been).
        if let audio = descriptor?.audioURL { descriptor?.audioURL = await WorkerAddress.resolve(audio, http: HTTPClient()) }
        if let audio = descriptor?.audioURL, audio.scheme == "http", ["127.0.0.1", "localhost"].contains(audio.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(audio) { descriptor?.audioURL = relocated }
        let next = Channel(name: channel.name, group: channel.group, url: address, logo: channel.logo, headers: headers,
                           skipScope: channel.skipScope, historyContext: channel.historyContext, resumePosition: channel.resumePosition,
                           subtitles: channel.subtitles, playback: descriptor)
        let prepared = try await MobileMediaServices.preparePlayable(next,
            cacheEnabled: UserDefaults.standard.object(forKey: "local.videoCache.enabled") as? Bool ?? true,
            sizeGB: max(1, min(4, UserDefaults.standard.integer(forKey: "local.videoCache.sizeGB"))),
            adClean: UserDefaults.standard.object(forKey: "local.hlsAdClean") as? Bool ?? true, isLive: isLive)
        if let owner = prepared.ownerID {
            Self.liveOwnerIDs.insert(owner)
            Diagnostics.shared.record(.info, "cache.owners", "prepare live=\(Self.liveOwnerIDs.count)")
        }
        return Prepared(url: prepared.url, headers: prepared.headers, owner: prepared.ownerID, backingURL: address,
                        audioURL: prepared.audioURL, audioHeaders: prepared.audioHeaders,
                        cacheIOURL: prepared.cacheIOURL, audioCacheIOURL: prepared.audioCacheIOURL)
    }
    /// Media-cache owners this session has prepared and not yet released,
    /// behind the `cache.owners` diagnostic: if releases stopped landing in
    /// Node, this is the count that would pile up there.
    private static var liveOwnerIDs: Set<String> = []
    /// Releases a prepared episode: Node aborts the owner's downloads deeply
    /// once the release RPC lands. Returns the release task when the episode
    /// had an owner, so stop() can hold it for the next prepare to drain.
    @discardableResult
    private static func release(_ channel: Channel, _ prepared: Prepared) -> Task<Void, Never>? {
        var releaseTask: Task<Void, Never>?
        if let owner = prepared.owner {
            releaseTask = Task { _ = try? await MobileMediaServices.call("playback.release", ["id": .string(owner)]) }
            liveOwnerIDs.remove(owner)
            Diagnostics.shared.record(.info, "cache.owners", "release live=\(liveOwnerIDs.count)")
        }
        prepared.disc?.close()
        HongguoStreams.stop(channel.url)
        CloudStreams.stop(prepared.backingURL ?? prepared.url)
        return releaseTask
    }
    private static func episodeLabel(_ channel: Channel) -> String {
        channel.historyContext?.episodeName ?? channel.name
    }
    private func queueUpcomingIfDue() {
        let enabled = (UserDefaults.standard.object(forKey: "local.playback.prefetchNext") as? Bool ?? true) && DiagToggles.prefetch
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
        // Arm once this episode has played healthily for 20 s — not in its
        // last seconds, and not while the viewer is surfing: the next episode
        // is resolved, prepared and head-warmed while this one plays, so a
        // manual switch can reuse it like an automatic one.
        guard Date().timeIntervalSince(healthyPrefetchSince!) >= 20, !upcomingAttempted, !looping, !isLive,
              duration > 0, let upcomingEpisode else { return }
        SpikeMarks.mark("prefetchArm")
        upcomingAttempted = true; let active = generation
        upcomingTask = Task { [weak self] in
            guard let next = await upcomingEpisode(), let self, self.generation == active, !Task.isCancelled else { return }
            Diagnostics.shared.record(.info, "prefetch.fate", "armed ep=\(Self.episodeLabel(next))")
            do {
                let prepared = try await self.prepare(next)
                guard self.generation == active, !Task.isCancelled else {
                    Self.release(next, prepared)
                    Diagnostics.shared.record(.info, "prefetch.fate", "discarded ep=\(Self.episodeLabel(next)) warm=none")
                    return
                }
                self.upcoming = (next, prepared); self.prefetchComplete = false; self.warmUpcomingIfSafe()
            } catch { Diagnostics.shared.record(.warning, "player", "KS next preparation: \(error.localizedDescription)") }
        }
    }
    private func warmUpcomingIfSafe() {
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
        var fate: String?
        if let (channel, _) = upcoming {
            fate = "discarded ep=\(Self.episodeLabel(channel)) warm=\(prefetchComplete ? "done" : (prefetchWarm != nil ? "pending" : "none"))"
        }
        prefetchWarmID = UUID(); prefetchWarm?.cancel(); prefetchWarm = nil; prefetchComplete = false
        upcomingTask?.cancel(); upcomingTask = nil
        if let (channel, prepared) = upcoming { Self.release(channel, prepared) }; upcoming = nil
        if let fate { Diagnostics.shared.record(.info, "prefetch.fate", fate) }
    }
    /// True when `channel` is the prepared upcoming episode (same video, episode
    /// and line; the freshly resolved copy need not be the same object or URL)
    /// and it has been taken over for playback.
    private func consumeUpcoming(for channel: Channel) -> Bool {
        guard let (next, _) = upcoming else { return false }
        if next == channel { return playUpcoming() }
        guard let wanted = channel.historyContext, let prepared = next.historyContext,
              wanted.id == prepared.id, WorkerAddress.matchingKey(wanted.episodeID) == WorkerAddress.matchingKey(prepared.episodeID),
              wanted.episodeFlag == prepared.episodeFlag else { return false }
        return playUpcoming()
    }
    func playUpcoming(auto: Bool = false) -> Bool {
        guard let (channel, prepared) = upcoming, !advancing else { return false }
        advancing = true; upcoming = nil
        Diagnostics.shared.record(.info, "prefetch.fate", "consumed ep=\(Self.episodeLabel(channel)) entry=\(auto ? "autoNext" : "episode")")
        let advance = onAdvance, end = onPlaybackEnded, resolve = upcomingEpisode, shouldPlay = playsOn
        saveHistory()
        stop(); begin(channel); sourceChannel = channel
        onAdvance = advance; onPlaybackEnded = end; upcomingEpisode = resolve; playsOn = shouldPlay
        playing = channel; currentPrepared = prepared; automatic = prepared.url; activeChannelID = channel.id
        open(prepared, channel: channel)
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

/// Resumes a continuation exactly once, whichever of the two racing tasks in
/// `drainOutgoingOwnerRelease` arrives first: the release landing, or the cap.
private final class ReleaseDrainGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private let continuation: CheckedContinuation<Void, Never>
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func open() {
        lock.lock(); defer { lock.unlock() }
        if !opened { opened = true; continuation.resume() }
    }
}
#endif
