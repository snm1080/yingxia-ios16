#if os(iOS)
import Foundation
import Perception
import UIKit
import AVKit
import TVCore
import KSPlayer

struct KSPlaybackFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct KSPlaybackTrack: Identifiable, Equatable {
    enum Kind: String { case video, audio, subtitle }
    let id: String
    let kind: Kind
    let title: String
    var codec: String?
    var language: String?
    var selected: Bool
    var width: Int? = nil
    var height: Int? = nil
}
struct KSPlaybackSubtitleBitmap: Identifiable, Equatable {
    let id: Int
    let image: UIImage
    let origin: CGPoint
    let canvasSize: CGSize
    var isPGS = false
    var isASS = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.image === rhs.image && lhs.origin == rhs.origin && lhs.canvasSize == rhs.canvasSize && lhs.isPGS == rhs.isPGS && lhs.isASS == rhs.isASS
    }
}


/// Cached parts keep stable identities between clock ticks, including overlapping ASS cues.
private final class KSExternalSubtitleDocument {
    let document: SubtitleDocument
    var timing: SubtitleTiming
    private let plain: Index
    private lazy var authored: Index = {
        guard let text = document.sourceText else { return plain }
        let parser = AssParse(), scanner = Scanner(string: text)
        _ = scanner.scanCharacters(from: .controlCharacters)
        guard parser.canParse(scanner: scanner) else { return plain }
        let parts = parser.parse(scanner: scanner)
        return parts.isEmpty ? plain : Index(parts)
    }()

    init(_ document: SubtitleDocument, timing: SubtitleTiming) {
        self.document = document
        self.timing = timing
        plain = Index(document.cues.map { SubtitlePart(Double($0.start) / 1_000_000, Double($0.end) / 1_000_000, $0.text) })
    }

    func parts(at time: Double, attributedFallback: Bool = false) -> [SubtitlePart] {
        let index = attributedFallback && document.format.isStyled ? authored : plain
        return index.parts(at: time)
    }

    private struct Index {
        let cues: [SubtitlePart]
        let reach: [Double]

        init(_ parts: [SubtitlePart]) {
            cues = parts.sorted { $0.start < $1.start }
            var latest = -Double.infinity
            reach = cues.map { latest = max(latest, $0.end); return latest }
        }

        func parts(at time: Double) -> [SubtitlePart] {
            var low = 0, high = cues.count
            while low < high {
                let middle = (low + high) / 2
                if cues[middle].start <= time { low = middle + 1 } else { high = middle }
            }
            var index = low - 1, result: [SubtitlePart] = []
            while index >= 0, reach[index] > time {
                if cues[index].end > time { result.append(cues[index]) }
                index -= 1
            }
            return result.reversed()
        }
    }
}

private struct KSPlaybackSubtitleCueSnapshot: Equatable {
    let identity: ObjectIdentifier
    let start: Double
    let end: Double
    let image: ObjectIdentifier?
    let origin: CGPoint
    let canvasSize: CGSize
    let animation: ASSAnimation

    init(_ part: SubtitlePart) {
        identity = ObjectIdentifier(part); start = part.start; end = part.end
        image = part.image.map(ObjectIdentifier.init); origin = part.origin
        canvasSize = part.canvasSize; animation = part.animation
    }
}

private struct KSPlaybackSubtitleOutputSnapshot: Equatable {
    let trackID: String?
    let pictureSize: CGSize
    let styled: Bool
    let cues: [KSPlaybackSubtitleCueSnapshot]

    init(trackID: String?, pictureSize: CGSize, styled: Bool, parts: [SubtitlePart]) {
        self.trackID = trackID; self.pictureSize = pictureSize; self.styled = styled
        cues = parts.map(KSPlaybackSubtitleCueSnapshot.init)
    }
}
struct KSPlaybackChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let start: Double
    var end: Double? = nil
}

/// The sole active iOS playback core. The facade keeps every consumer on the same
/// media identity and forwards the latest seek immediately; the native worker
/// cancels obsolete work while serializing FFmpeg access.
@MainActor @Perceptible final class KSPlaybackEngine: NSObject, MediaPlayerDelegate {
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var bufferedPosition = 0.0
    private(set) var presentationSize = CGSize.zero
    private(set) var mediaID: String?
    private(set) var isReady = false
    private(set) var paused = true
    private(set) var buffering = false
    private(set) var hasPicture = false
    @PerceptionIgnored private(set) var hasPresentedPicture = false
    private(set) var tracks: [KSPlaybackTrack] = []
    private(set) var chapters: [KSPlaybackChapter] = []
    private(set) var subtitleLines: [String] = []
    private(set) var subtitleImages: [UIImage] = []
    private(set) var subtitleBitmaps: [KSPlaybackSubtitleBitmap] = []
    private(set) var subtitleStyledParts: [SubtitlePart] = []
    private(set) var subtitleASSRendered = false
    private(set) var secondarySubtitleLines: [String] = []
    private(set) var secondarySubtitleImages: [UIImage] = []
    private(set) var secondarySubtitleBitmaps: [KSPlaybackSubtitleBitmap] = []
    private(set) var secondarySubtitleStyledParts: [SubtitlePart] = []
    private(set) var secondarySubtitleASSRendered = false
    var companionBytesRead: Int64 { core?.companionBytesRead ?? 0 }
    private(set) var bytesRead: Int64 = 0
    private(set) var bitrate: Double = 0
    private(set) var frameRate: Double = 0
    private(set) var decoder = "auto"
    private(set) var currentDecoder = "准备中"
    private(set) var videoSelection: String?
    private(set) var audioSelection: String?
    private(set) var subtitleSelection: String?
    private(set) var secondarySubtitleSelection: String? = "no"
    private(set) var subtitleDelay = 0.0
    private(set) var subtitleSourceTime = 0.0
    private(set) var secondarySubtitleSourceTime = 0.0
    private(set) var playbackInfo = PlaybackInfo()
    private(set) var videoBitDepth: Int?
    private(set) var audioDelay = 0.0
    private(set) var muted = false
    private(set) var volume: Float = 1
    var speed: Float = 1 { didSet { core?.playbackRate = min(8, max(0.25, speed)); synchronizePictureInPictureClock() } }
    var onReady: (() -> Void)?
    var onTick: (() -> Void)?
    var onFinish: ((Error?) -> Void)?
    var onDecoderChange: (() -> Void)?
    var onAudioInterruption: (() -> Void)?
    /// External and AI cues remain owned by the session; PiP samples them at the decoded frame time.
    var pictureInPictureSubtitleProvider: ((Double) -> (primary: PlayerSubtitlePresentation, secondary: PlayerSubtitlePresentation))?
    private(set) var renderingRevision = UUID()
    var renderView: UIView? { externalHost == nil ? core?.view : nil }
    /// Read by the enhancement panel on its one-second refresh, without adding
    /// renderer statistics to the high-frequency playback observation clock.
    var videoEnhancementStatus: KSNativeVideoEnhancementStatus? {
        (core?.videoOutput as? MetalPlayView)?.nativeEnhancementStatus
    }
    var pipController: AVPictureInPictureController? { pipPresenter?.controller ?? core?.pipController }
    var pictureInPictureActive: Bool { pipController?.isPictureInPictureActive == true }
    var inputRevision: UUID { openID }
    private(set) var transportRevision = UUID()
    var seeking: Bool { currentSeek != nil || pendingSeek != nil }
    var timelineRevision: Int { renderingTimeline }
    /// The first actual picture can arrive after a paused seek's completion.
    /// Publish only stopped-picture changes so an idle overlay can settle once.
    private(set) var stoppedPictureRevision = 0
    var selections: KSPlaybackSelections {
        var snapshot = KSPlaybackSelections(video: videoSelection, audio: audioSelection,
                                            subtitle: subtitleSelection, secondarySubtitle: secondarySubtitleSelection)
        for (kind, id) in pendingTrackSelections {
            switch kind {
            case .video: snapshot.video = id
            case .audio: snapshot.audio = id
            case .subtitle: snapshot.subtitle = id
            }
        }
        return snapshot
    }
    var seekable: Bool { core?.seekable == true }
    var liveOutputWasStable: Bool { liveWatchdog.hadSustainedOutput }
    var boostVideoLag: Double? {
        guard let core, hasPresentedPicture, !seeking, core.loadState == .playable,
              let diff = core.dynamicInfo?.audioVideoSyncDiff, diff.isFinite else { return nil }
        return max(0, -diff)
    }
    /// Upstream-diag control build: cumulative counters from the core,
    /// differenced by the session's 10-second summary. Nil before an
    /// input opens; a reopened input starts its counters from zero.
    var frameCounters: (rendered: UInt64, droppedFrames: UInt32,
                        tickMaxMs: Double, displayFPS: Double)? {
        guard let info = core?.dynamicInfo else { return nil }
        // tickMaxMs is a per-window maximum: consume and reset it here,
        // the one reader that runs on the summary cadence.
        let tickMaxMs = info.displayTickMaxIntervalMs
        info.displayTickMaxIntervalMs = 0
        return (info.displayedVideoFrameCount, info.droppedVideoFrameCount,
                tickMaxMs, info.displayFPS)
    }
    func cachedTimeRanges(_ coverage: [MobileMediaServices.VideoCacheCoverage]) -> [ClosedRange<Double>] {
        var bytes: [String: [Range<Int64>]] = [:]
        var lengths: [String: Int64] = [:]
        var segments: [String: [PlaybackCacheTimeline.Segment]] = [:]
        for item in coverage {
            bytes[item.resourceID] = item.ranges
            lengths[item.resourceID] = item.total
            segments[item.resourceID] = item.segments.map { .init(bytes: $0.bytes, time: $0.time) }
        }
        return PlaybackCacheTimeline.coveredRanges(indexes: core?.cacheTimeline ?? [], coverage: bytes,
                                                   lengths: lengths, segments: segments)
    }
    /// Direct picture time avoids a prefilling audio queue advancing danmaku ahead of the frame.
    var displayPosition: Double {
        guard let core else { return position }
        let value = core.displayedVideoTime
        return value.isFinite && value >= 0 ? value : position
    }
    @PerceptionIgnored private var core: KSMEPlayer?
    // The facade has one native player/output owner, even while the session
    // resets between episodes. Its reader is closed and its buffers are empty.
    @PerceptionIgnored private var idleCore: KSMEPlayer?
    @PerceptionIgnored private var pipPresenter: KSCompositedPictureInPicture?
    @PerceptionIgnored private var openID = UUID()
    @PerceptionIgnored private var options: KSOptions?
    @PerceptionIgnored private var suppliedChapters: [KSPlaybackChapter] = []
    @PerceptionIgnored private weak var observedPiP: AVPictureInPictureController?
    @PerceptionIgnored private var clock: Task<Void, Never>?
    @PerceptionIgnored private var thumbnailReader: PlaybackThumbnailReader?
    private(set) var thumbnailInvalidation = UUID()
    @PerceptionIgnored private weak var externalHost: UIView?
    @PerceptionIgnored private var audioOff = false
    @PerceptionIgnored private var defaultTracks: [String: String] = [:]
    @PerceptionIgnored private var subtitlePolicy = SubtitleTrackSelection()
    @PerceptionIgnored private var subtitlePreferences = SubtitleTrackPreferenceSession(scope: nil)
    @PerceptionIgnored private var externalSubtitleDocuments: [String: KSExternalSubtitleDocument] = [:]
    @PerceptionIgnored private var externalSubtitleOrder: [String] = []
    @PerceptionIgnored private var pendingTrackSelections: [(KSPlaybackTrack.Kind, String?)] = []
    @PerceptionIgnored private var wantsPlaying = false
    @PerceptionIgnored private var replacementPlaybackIntent: Bool?
    @PerceptionIgnored private var replacementCommandID: UUID?
    @PerceptionIgnored private var backgroundSuspended = false
    @PerceptionIgnored private var audioInterruptionObserver: PlayerAudioInterruption?
    @PerceptionIgnored private var audioInterrupted = false
    @PerceptionIgnored private var resumeAfterAudioInterruption = false
    @PerceptionIgnored private var needsAudioReactivation = false
    // Retain a denied/manual interruption pause through an async input open,
    // even if the call ended before the URL or native tracks became ready.
    @PerceptionIgnored private var interruptionPausePending = false
    // A replacement decoder/input for the same item inherits the lock pause.
    @PerceptionIgnored var pausedForDeviceLock = false
    @PerceptionIgnored private var failedVideo = false
    @PerceptionIgnored private var decoderDiagnosticCount = 0
    @PerceptionIgnored private var pictureWatchdog = PlaybackPictureWatchdog()
    @PerceptionIgnored private var liveWatchdog = LivePlaybackWatchdog()
    @PerceptionIgnored private var foregroundRecovery = PlaybackForegroundRecovery()
    @PerceptionIgnored private var startupStages = Set<String>()
    @PerceptionIgnored private var nextPlaybackInfoSample = 0.0
    @PerceptionIgnored private var nextPlaybackPerformanceSample = 0.0
    @PerceptionIgnored private var lastStoppedPicture: Double?
    @PerceptionIgnored private var primarySubtitleOutputSnapshot: KSPlaybackSubtitleOutputSnapshot?
    @PerceptionIgnored private var secondarySubtitleOutputSnapshot: KSPlaybackSubtitleOutputSnapshot?
    @PerceptionIgnored private let primaryASSRenderer = LibASSSubtitleRenderer()
    @PerceptionIgnored private let secondaryASSRenderer = LibASSSubtitleRenderer()
    @PerceptionIgnored private var seekSequence = 0
    // A suspended overlay must wake for a paused seek even when the sampled
    // position is unchanged. This changes only at explicit transport boundaries.
    private var renderingTimeline = 0
    private struct SeekRequest {
        let sequence: Int
        let time: Double
        let completion: (Bool) -> Void
    }
    @PerceptionIgnored private var currentSeek: SeekRequest?
    @PerceptionIgnored private var pendingSeek: SeekRequest?

    override init() {
        super.init()
        audioInterruptionObserver = PlayerAudioInterruption { [weak self] began, shouldResume in
            self?.handleAudioInterruption(began: began, shouldResume: shouldResume)
        }
    }

    func beginPlaybackRequest() {
        // A fresh user selection after a call may play. A preparation callback
        // for an older request must not clear the interruption's pause.
        if acceptAudioForPlaybackRequest() { interruptionPausePending = false }
    }

    func open(url: URL, headers: [String: String], mediaID: String, isHLS: Bool = false,
              discPlaylist: Int? = nil, disc: DiscPlaybackResource? = nil,
              startTime: Double = 0, isLive: Bool = false,
              audioURL: URL? = nil, audioHeaders: [String: String] = [:],
              cacheIOURL: URL? = nil, audioCacheIOURL: URL? = nil, selections: KSPlaybackSelections? = nil,
              preservingPictureInPicture: Bool = false) {
        let replacementIntent = preservingPictureInPicture ? replacementPlaybackIntent : nil
        let replacementCommands = preservingPictureInPicture ? replacementCommandID : nil
        shutdown(preservingPictureInPicture: preservingPictureInPicture)
        // Restore can deactivate PiP while a transport callback is queued.
        // Opening its selected input still owns that command; explicit stop
        // already invalidated the token before this request could be reached.
        replacementCommandID = replacementCommands
        self.mediaID = mediaID
        openID = UUID(); let activeOpen = openID
        thumbnailReader = PlaybackThumbnailReader(url: cacheIOURL ?? url, headers: cacheIOURL == nil ? headers : [:], disc: disc, isHLS: isHLS)
        let options = KSPlaybackOptions()
        options.selections = selections
        options.preferredAudioTrackID = selections?.audio.flatMap(Int32.init)
        if let selections {
            videoSelection = selections.video; audioSelection = selections.audio
            subtitlePolicy.selectPrimary(selections.subtitle)
            subtitlePolicy.selectSecondary(selections.secondarySubtitle)
            subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
            subtitlePreferences = SubtitleTrackPreferenceSession(scope: nil, preserving: subtitlePolicy)
            audioOff = selections.audio == "no"
        }
        options.appendHeader(headers)
        options.cacheIOURL = cacheIOURL
        if let disc {
            options.disc = disc
            options.inputFormat = disc.format == .dvd ? "mpeg" : "mpegts"
            options.dolbySeekPosition = { @Sendable time, isCurrent in
                disc.seekPosition(at: time, isCurrent: isCurrent)
            }
        }
        if isHLS { options.inputFormat = "hls" }
        options.companionAudioURL = audioURL
        options.companionAudioHeaders = audioHeaders.isEmpty ? headers : audioHeaders
        options.companionAudioCacheIOURL = audioCacheIOURL
        options.isAccurateSeek = true
        options.isSeekedAutoPlay = false
        options.registerRemoteControll = false
        options.preferredForwardBufferDuration = isLive ? 1 : 5
        options.isSecondOpen = true
        options.maxBufferDuration = 45
        // Native workers enter these callbacks before they can hop to the UI.
        // Sendable keeps that outer entry from inheriting MainActor isolation.
        options.onVideoDecoderChanged = { @Sendable [weak self] decoderName in
            Task { @MainActor [weak self] in
                guard let self, self.mediaID == mediaID, self.openID == activeOpen else { return }
                self.currentDecoder = decoderName
                self.refreshPlaybackInfo()
            }
        }
        options.onVideoDecoderFailed = { @Sendable [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.mediaID == mediaID, self.openID == activeOpen else { return }
                self.failVideo(message)
            }
        }
        options.onVideoDecoderError = { @Sendable [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.mediaID == mediaID, self.openID == activeOpen,
                      self.decoderDiagnosticCount < 4 else { return }
                self.decoderDiagnosticCount += 1
                Diagnostics.shared.record(.warning, "player.decoder", "error=\(PlaybackFailureDiagnostics.codes(error)) \(self.failureDiagnostic)")
            }
        }
        options.onDolbyDiagnostic = { @Sendable [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.mediaID == mediaID, self.openID == activeOpen else { return }
                Diagnostics.shared.record(.info, "player.dolby", message)
            }
        }
        options.hardwareDecode = decoder != "software"
        options.isLiveStreaming = isLive
        options.asynchronousDecompression = decoder != "software"
        options.autoDeInterlace = true
        options.videoDelay = -audioDelay
        options.startPlayTime = max(0, startTime)
        options.autoSelectEmbedSubtitle = true
        // URL inputs (including companion audio) use this deadline. Custom disc I/O owns its Range timeout.
        options.formatContextOptions["rw_timeout"] = 20_000_000
        // A live TS already lists its programs in PAT/PMT. Forcing further PMT
        // scanning prevents FFmpeg from finishing once those tracks are known.
        if isLive { options.formatContextOptions["scan_all_pmts"] = 0 }
        if ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "") { options.formatContextOptions["rtsp_transport"] = "tcp" }
        if let discPlaylist { options.formatContextOptions["playlist"] = String(discPlaylist) }
        self.options = options
        let player = acquirePlayer(url: url, options: options)
        let playerIdentity = ObjectIdentifier(player)
        core = player
        if let output = player.videoOutput as? MetalPlayView, AVPictureInPictureController.isPictureInPictureSupported() {
            // Input replacement reuses the same concrete KSMEPlayer, which is
            // AVKit's playback delegate. Keep its active controller/layer lease.
            let presenter = pipPresenter ?? KSCompositedPictureInPicture(engine: self, player: player)
            pipPresenter = presenter
            player.applicationPictureInPictureController = presenter.controller
            output.pictureInPictureActive = presenter.controller.isPictureInPictureActive
            output.pictureInPictureFrame = { [weak self, weak player, weak presenter, weak output] buffer, timestamp in
                guard let self, let player, let presenter, let output, self.core === player,
                      self.openID == activeOpen else { return false }
                return presenter.submit(buffer, time: player.relativeVideoTime(for: timestamp),
                                        active: output.pictureInPictureActive)
            }
        }
        player.delegate = self
        player.playbackCommand = { @Sendable [weak self] playing in
            Task { @MainActor [weak self] in
                guard let self, let player = self.core,
                      ObjectIdentifier(player) == playerIdentity, self.openID == activeOpen else { return }
                if playing { self.play() } else { self.pause() }
            }
        }
        player.seekCommand = { @Sendable [weak self] target in
            Task { @MainActor [weak self] in
                guard let self, let player = self.core,
                      ObjectIdentifier(player) == playerIdentity, self.openID == activeOpen else { return }
                self.seek(to: target)
            }
        }
        player.playbackRate = speed
        player.playbackVolume = volume
        player.isMuted = muted || audioOff
        player.view?.isHidden = videoSelection == "no"
        player.contentMode = .scaleAspectFit
        if let host = externalHost, let picture = player.view {
            picture.frame = host.bounds; picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(picture)
        }
        wantsPlaying = !pausedForDeviceLock && !audioInterrupted && !interruptionPausePending
            && (replacementIntent ?? true)
        paused = !wantsPlaying; buffering = wantsPlaying
        replacementPlaybackIntent = nil
        player.pictureInPicturePausedOverride = replacementCommands == nil ? nil : !wantsPlaying
        renderingRevision = UUID()
        player.prepareToPlay()
        let identity = mediaID
        clock = Task { [weak self, weak player] in
            while !Task.isCancelled {
                guard let self, let player, self.core === player, self.mediaID == identity,
                      self.openID == activeOpen else { return }
                self.sample()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
    private func acquirePlayer(url: URL, options: KSPlaybackOptions) -> KSMEPlayer {
        if let player = idleCore {
            idleCore = nil
            player.replace(url: url, options: options)
            return player
        }
        return KSMEPlayer(url: url, options: options)
    }
    func shutdown() {
        shutdown(preservingPictureInPicture: false)
    }
    func prepareForInputReplacement() {
        shutdown(preservingPictureInPicture: true)
        guard pipPresenter?.controller.isPictureInPictureActive == true, let player = idleCore else { return }
        let commandID = UUID(), playerIdentity = ObjectIdentifier(player)
        replacementCommandID = commandID
        replacementPlaybackIntent = true
        wantsPlaying = true; paused = false
        player.pictureInPicturePausedOverride = false
        // PiP keeps this native delegate while the next address is resolved.
        // Its commands belong to the next input, including an actor hop that
        // finishes after open() has made this same concrete player active.
        player.playbackCommand = { @Sendable [weak self] playing in
            Task { @MainActor [weak self] in
                guard let self, let player = self.core ?? self.idleCore,
                      self.replacementCommandID == commandID, ObjectIdentifier(player) == playerIdentity else { return }
                if playing { self.play() } else { self.pause() }
            }
        }
        // The closed input has no valid seek timeline. The new input installs
        // its own seek callback once its URL and tracks are being prepared.
        player.seekCommand = { _ in }
    }
    private func shutdown(preservingPictureInPicture: Bool) {
        // A session reset can precede asynchronous next-episode resolution.
        // The retained idle core still owns AVKit's playback delegate during it.
        let preservesPiP = preservingPictureInPicture && (core != nil || idleCore != nil)
            && pipPresenter?.controller.isPictureInPictureActive == true
        transportRevision = UUID()
        backgroundSuspended = false
        // Keep the active system interruption across decoder/input replacement,
        // but never carry an old item's automatic-resume intent into a new one.
        resumeAfterAudioInterruption = false
        if !preservesPiP {
            (core ?? idleCore)?.pictureInPicturePausedOverride = nil
            replacementPlaybackIntent = nil; replacementCommandID = nil
            PictureInPicture.shared.stop(engine: self)
        }
        openID = UUID()
        if let output = core?.videoOutput as? MetalPlayView {
            output.pictureInPictureFrame = nil; output.pictureInPictureActive = preservesPiP
        }
        if preservesPiP {
            pipPresenter?.prepareForInputReplacement()
        } else {
            pipPresenter?.reset(); pipPresenter = nil
            core?.applicationPictureInPictureController = nil
        }
        clock?.cancel(); clock = nil
        thumbnailReader?.cancel(); thumbnailReader = nil
        let cancelled = [currentSeek, pendingSeek].compactMap { $0 }
        currentSeek = nil; pendingSeek = nil; seekSequence += 1; renderingTimeline &+= 1
        core?.delegate = nil
        (core ?? idleCore)?.playbackCommand = nil; (core ?? idleCore)?.seekCommand = nil
        if !preservesPiP { core?.pipController?.stopPictureInPicture(); observedPiP = nil }
        if let core {
            core.shutdown()
            core.view?.removeFromSuperview()
            idleCore = core
        }
        core = nil; options = nil
        failedVideo = false; decoderDiagnosticCount = 0; pictureWatchdog = PlaybackPictureWatchdog(); startupStages = []
        liveWatchdog = LivePlaybackWatchdog()
        foregroundRecovery = PlaybackForegroundRecovery()
        nextPlaybackInfoSample = 0
        nextPlaybackPerformanceSample = 0
        videoBitDepth = nil
        mediaID = nil; position = 0; duration = 0; bufferedPosition = 0
        lastStoppedPicture = nil
        isReady = false; paused = true; buffering = false; wantsPlaying = false; hasPicture = false
        hasPresentedPicture = false
        externalSubtitleDocuments = [:]; externalSubtitleOrder = []
        primaryASSRenderer.reset(); secondaryASSRenderer.reset()
        tracks = []; chapters = []; clearSubtitleOutput(); presentationSize = .zero
        bytesRead = 0; bitrate = 0; frameRate = 0; audioOff = false
        videoSelection = nil; audioSelection = nil; subtitleSelection = nil; secondarySubtitleSelection = "no"; subtitlePolicy = SubtitleTrackSelection(); subtitlePreferences = SubtitleTrackPreferenceSession(scope: nil); pendingTrackSelections = []; defaultTracks = [:]; suppliedChapters = []; playbackInfo = PlaybackInfo(); currentDecoder = "准备中"
        renderingRevision = UUID()
        for request in cancelled { request.completion(false) }
    }
    func play() {
        transportRevision = UUID()
        guard core != nil || replacementPlaybackIntent != nil, acceptAudioForPlaybackRequest() else { return }
        if !failedVideo { guard reactivateInterruptedAudio() else { return } }
        interruptionPausePending = false
        pausedForDeviceLock = false
        wantsPlaying = true; paused = false
        if replacementPlaybackIntent != nil { replacementPlaybackIntent = true }
        if let player = core ?? idleCore, player.pictureInPicturePausedOverride != nil {
            player.pictureInPicturePausedOverride = false
        }
        guard core != nil else { return }
        // A foreground rebuild may still be deferred. Accept a newer explicit
        // resume as intent without restarting that failed/hidden native output.
        if failedVideo || backgroundSuspended { return }
        if isReady, duration > 0, position >= duration - 0.1 {
            seek(to: 0)
        } else if currentSeek == nil { core?.play() }
        synchronizePictureInPictureClock()
    }
    func pause() {
        transportRevision = UUID()
        resumeAfterAudioInterruption = false
        if replacementPlaybackIntent != nil { replacementPlaybackIntent = false }
        if let player = core ?? idleCore, player.pictureInPicturePausedOverride != nil {
            player.pictureInPicturePausedOverride = true
        }
        wantsPlaying = false; paused = true; core?.pause(); synchronizePictureInPictureClock()
    }
    func pauseForDeviceLock(resumePending: Bool) -> Bool {
        // Buffering and seeking can stop native output while the item still intends to play.
        guard wantsPlaying || resumeAfterAudioInterruption || resumePending, core != nil,
              videoSelection != "no",
              (!isReady && tracks.isEmpty) || tracks.contains(where: { $0.kind == .video && $0.selected }) else { return false }
        pausedForDeviceLock = true
        pause()
        return true
    }
    private func handleAudioInterruption(began: Bool, shouldResume: Bool) {
        if began {
            guard !audioInterrupted else { return }
            audioInterrupted = true
            needsAudioReactivation = true
            interruptionPausePending = true
            resumeAfterAudioInterruption = core != nil && wantsPlaying && !pausedForDeviceLock
            // Do not use pause(): it represents a user pause and cancels resume.
            wantsPlaying = false; paused = true; buffering = false
            core?.pause()
            synchronizePictureInPictureClock()
            if core != nil { onAudioInterruption?() }
            Diagnostics.shared.record(.info, "player.audio", "interruption=began resume=\(resumeAfterAudioInterruption)")
        } else {
            guard audioInterrupted else { return }
            audioInterrupted = false
            let resume = resumeAfterAudioInterruption && shouldResume && !pausedForDeviceLock
            resumeAfterAudioInterruption = false
            Diagnostics.shared.record(.info, "player.audio", "interruption=ended resume=\(resume)")
            if resume { play() }
        }
    }
    private func acceptAudioForPlaybackRequest() -> Bool {
        guard audioInterrupted else { return true }
        // An interruption end can be missed while the process is suspended.
        // Explicit Play/new selection may retry activation: an active call
        // rejects it, while success proves the stale latch can be released.
        guard reactivateInterruptedAudio() else { return false }
        audioInterrupted = false
        resumeAfterAudioInterruption = false
        return true
    }
    private func reactivateInterruptedAudio() -> Bool {
        guard needsAudioReactivation else { return true }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            // Interruption may invalidate queued sample buffers. Both native
            // outputs were paused at .began, so play() restarts their feeders.
            core?.audioOutput.flush()
            needsAudioReactivation = false
            return true
        } catch {
            wantsPlaying = false; paused = true; buffering = false
            core?.pause()
            synchronizePictureInPictureClock()
            Diagnostics.shared.failure("player.audio", "Reactivate interrupted audio", error)
            return false
        }
    }
    func resumeAfterForeground() {
        guard let core else { return }
        let resumeHeldOutput = backgroundSuspended && UIApplication.shared.applicationState == .active
        if UIApplication.shared.applicationState == .active, !failedVideo {
            let selectedVideo = videoSelection != "no" && tracks.contains { $0.kind == .video && $0.selected }
            foregroundRecovery.begin(now: ProcessInfo.processInfo.systemUptime,
                                     outputTime: selectedVideo ? core.displayedVideoTime : position)
        }
        if resumeHeldOutput { backgroundSuspended = false }
        core.enterForeground()
        if resumeHeldOutput, wantsPlaying, !failedVideo, !audioInterrupted, !seeking { core.play() }
        core.view?.setNeedsLayout()
        core.view?.layoutIfNeeded()
        sample()
    }
    func suspendForBackground() {
        guard UIApplication.shared.applicationState != .active, !pictureInPictureActive,
              core != nil, videoSelection != "no",
              !isReady || tracks.contains(where: { $0.kind == .video && $0.selected }) else { return }
        // A failed/declined PiP handoff may leave audio running while iOS has
        // suspended the inline display link. Hold outputs without changing the
        // viewer's latest play/pause intent or disc/cache reader ownership.
        backgroundSuspended = true
        core?.pause(); buffering = false
        synchronizePictureInPictureClock()
    }
    func pictureInPictureStartFailed() { suspendForBackground() }
    func attachPictureInPicture(to view: UIView) { pipPresenter?.attach(to: view) }
    func detachPictureInPicture(from view: UIView) { pipPresenter?.detach(from: view) }
    func retainPictureInPictureSource() { pipPresenter?.retainSource() }
    func setPictureInPictureActive(_ active: Bool) {
        (core?.videoOutput as? MetalPlayView)?.pictureInPictureActive = active
        pipPresenter?.setActive(active)
        if active, backgroundSuspended {
            backgroundSuspended = false
            if wantsPlaying, !failedVideo, !audioInterrupted, !seeking { core?.play() }
        }
    }
    func preparePictureInPicture() {
        pipPresenter?.prepareToStart()
        // AVKit's active KVO can arrive after CADisplayLink is suspended. Feed
        // its source throughout the pending start while retaining the inline
        // picture until the successful didStart handoff.
        setPictureInPictureActive(true)
    }
    private func synchronizePictureInPictureClock() {
        pipPresenter?.synchronizeClock(time: seeking ? position : displayPosition,
            rate: paused || buffering || seeking || failedVideo || backgroundSuspended ? 0 : Double(speed))
    }
    func pictureInPictureSubtitles(at time: Double) -> (primary: PlayerSubtitlePresentation, secondary: PlayerSubtitlePresentation, style: SubtitleStyle) {
        if let core { sampleSubtitles(core, at: time) }
        let values = pictureInPictureSubtitleProvider?(time)
        return (values?.primary ?? PlayerSubtitlePresentation(lines: subtitleLines, styledParts: subtitleStyledParts,
                    sourceTime: subtitleSourceTime, bitmaps: subtitleBitmaps, rendersASS: subtitleASSRendered),
                values?.secondary ?? PlayerSubtitlePresentation(lines: secondarySubtitleLines, styledParts: secondarySubtitleStyledParts,
                    sourceTime: secondarySubtitleSourceTime, bitmaps: secondarySubtitleBitmaps,
                    rendersASS: secondarySubtitleASSRendered), SubtitleStyle.load())
    }
    func setMuted(_ value: Bool) { muted = value; core?.isMuted = value || audioOff }
    func setVolume(_ value: Float) { volume = min(1, max(0, value)); core?.playbackVolume = volume }
    func setAudioDelay(_ value: Double) {
        guard value.isFinite else { return }
        audioDelay = min(10, max(-10, value)); options?.videoDelay = -audioDelay
    }
    func setSubtitleDelay(_ value: Double) {
        guard value.isFinite else { return }
        subtitleDelay = min(60, max(-60, value))
        sample()
    }
    func setDecoder(_ value: String) {
        let next = ["auto", "hardware", "software"].contains(value) ? value : "auto"
        guard decoder != next else { return }
        decoder = next; onDecoderChange?()
    }
    func setContentMode(_ mode: UIView.ContentMode) { core?.contentMode = mode }
    func showOnExternalDisplay(_ host: UIView?) {
        guard externalHost !== host else { return }
        core?.view?.removeFromSuperview(); externalHost = host
        if let host, let picture = core?.view {
            picture.frame = host.bounds; picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(picture)
        }
        renderingRevision = UUID()
    }
    func seek(to requested: Double, completion: @escaping (Bool) -> Void = { _ in }) {
        transportRevision = UUID()
        guard requested.isFinite, let core, isReady, core.seekable else { completion(false); return }
        seekSequence += 1
        renderingTimeline &+= 1
        let target = min(max(0, requested), duration > 0 ? max(0, duration - 0.05) : max(0, requested))
        let request = SeekRequest(sequence: seekSequence, time: target, completion: completion)
        let superseded = [currentSeek, pendingSeek].compactMap { $0 }
        currentSeek = nil
        pendingSeek = request
        clearSubtitleOutput()
        bufferedPosition = target
        position = target
        pipPresenter?.invalidatePicture(at: target)
        // Submit before notifying old callers: their completions can seek again,
        // pause, or replace the input. They must see the new request as its owner.
        performNextSeek()
        for previous in superseded { previous.completion(false) }
    }
    private func performNextSeek() {
        guard let request = pendingSeek, let player = core, let identity = mediaID else { return }
        let opening = openID, playerIdentity = ObjectIdentifier(player), sequence = request.sequence
        pendingSeek = nil; currentSeek = request
        Diagnostics.shared.record(.info, "player.seek", "stage=request sequence=\(sequence) target=\(request.time) native=\(Self.finite(player.currentPlaybackTime)) picture=\(Self.finite(player.displayedVideoTime))")
        player.seek(time: request.time) { @Sendable [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self, let player = self.core, ObjectIdentifier(player) == playerIdentity,
                      self.mediaID == identity, self.openID == opening,
                      let request = self.currentSeek, request.sequence == sequence else { return }
                self.currentSeek = nil
                let superseded = self.pendingSeek != nil
                Diagnostics.shared.record(.info, "player.seek", "stage=complete sequence=\(sequence) success=\(succeeded) superseded=\(superseded) target=\(request.time) native=\(Self.finite(player.currentPlaybackTime)) picture=\(Self.finite(player.displayedVideoTime))")
                if !superseded {
                    self.position = Self.finite(player.currentPlaybackTime)
                    // The request epoch may have been drawn at the old picture
                    // time while the native seek was still in flight.
                    self.renderingTimeline &+= 1
                }
                request.completion(succeeded && !superseded)
                // Client completion can replace the media or begin another seek.
                // The old callback must not resume that seek's transport early.
                guard self.core === player, self.mediaID == identity, self.openID == opening, !self.failedVideo,
                      self.currentSeek == nil else { return }
                if self.pendingSeek != nil { self.performNextSeek() }
                else if !self.pendingTrackSelections.isEmpty { self.applyPendingTrackSelections() }
                else if self.wantsPlaying && !self.backgroundSuspended { player.play() }
                else { player.pause() }
                self.sample()
            }
        }
    }
    func selectVideo(id: String?) { select(.video, id: id) }
    func selectAudio(id: String?) { select(.audio, id: id) }
    func resolvedSubtitleSelection(_ target: SubtitleTrackSelection.Target) -> String? {
        guard let core else { return nil }
        let pair = resolvedSubtitleTracks(core)
        return target == .primary ? pair.primary : pair.secondary
    }
    func registerExternalSubtitle(_ document: SubtitleDocument, timing: SubtitleTiming) {
        guard core != nil else { return }
        if externalSubtitleDocuments[document.id] == nil { externalSubtitleOrder.append(document.id) }
        externalSubtitleDocuments[document.id] = KSExternalSubtitleDocument(document, timing: timing)
        clearSubtitleOutput(); refreshTracks(); onTick?()
    }
    func removeExternalSubtitle(_ id: String) {
        guard externalSubtitleDocuments.removeValue(forKey: id) != nil else { return }
        externalSubtitleOrder.removeAll { $0 == id }
        if subtitlePolicy.primary == id { subtitlePreferences.select("no", for: .primary, tracks: [], remember: false) }
        if subtitlePolicy.secondary == id { subtitlePreferences.select("no", for: .secondary, tracks: [], remember: false) }
        subtitlePolicy = subtitlePreferences.selection
        subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); refreshTracks(); onTick?()
    }
    func setExternalSubtitleTiming(_ timing: SubtitleTiming) {
        for document in externalSubtitleDocuments.values { document.timing = timing }
        clearSubtitleOutput(); onTick?()
    }
    /// Called once per open, before source subtitle files begin arriving. Recovery snapshots
    /// describe this exact input and outrank the saved semantic preference.
    func configureSubtitlePreferences(scope: String?, preservingSelection: Bool = false) {
        subtitlePreferences = SubtitleTrackPreferenceSession(scope: scope,
            preserving: preservingSelection ? subtitlePolicy : nil)
        subtitlePreferences.restore(tracks: semanticSubtitleTracks())
        subtitlePolicy = subtitlePreferences.selection
        subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); refreshTracks()
    }
    var allowsAutomaticExternalSubtitle: Bool { subtitlePreferences.allowsAutomaticExternalPrimary }
    private func semanticSubtitleTracks() -> [SubtitleSemanticTrack] {
        let native = (core?.tracks(mediaType: .subtitle) ?? []).map { track in
            SubtitleSemanticTrack(id: String(track.trackID), title: track.name, language: track.languageCode,
                format: (track as? FFmpegAssetTrack)?.codecName,
                rendition: (track as? FFmpegAssetTrack)?.subtitleRendition ?? "embedded")
        }
        return native + externalSubtitleOrder.compactMap { id in
            guard let document = externalSubtitleDocuments[id]?.document else { return nil }
            return SubtitleSemanticTrack(id: id, title: document.name, language: document.language,
                format: document.format.rawValue, rendition: "external")
        }
    }
    func selectSubtitle(id: String?, remember: Bool = true) {
        selectSubtitle(id: id, target: .primary, remember: remember)
    }
    func selectSecondarySubtitle(id: String?, remember: Bool = true) {
        selectSubtitle(id: id, target: .secondary, remember: remember)
    }
    private func selectSubtitle(id: String?, target: SubtitleTrackSelection.Target, remember: Bool) {
        guard core != nil else { return }
        subtitlePreferences.select(id, for: target, tracks: semanticSubtitleTracks(), remember: remember)
        subtitlePolicy = subtitlePreferences.selection
        subtitleSelection = subtitlePolicy.primary
        secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); onTick?()
        select(.subtitle, id: subtitleSelection)
    }
    private func select(_ kind: KSPlaybackTrack.Kind, id: String?) {
        guard core != nil else { return }
        pendingTrackSelections.removeAll { $0.0 == kind }
        pendingTrackSelections.append((kind, id))
        if !seeking { applyPendingTrackSelections() }
    }
    private func applyPendingTrackSelections() {
        guard let player = core, !seeking else { return }
        let selections = pendingTrackSelections
        pendingTrackSelections = []
        var needsSeek = false
        let currentPosition = position
        for (kind, id) in selections {
            if kind == .subtitle {
                needsSeek = applySubtitleDecoding(player) || needsSeek
                continue
            }
            let media: AVMediaType = kind == .video ? .video : .audio
            let candidates = player.tracks(mediaType: media)
            switch kind { case .video: videoSelection = id; case .audio: audioSelection = id; case .subtitle: break }
            if kind == .audio { audioOff = id == "no"; player.isMuted = muted || audioOff }
            if kind == .video { player.view?.isHidden = id == "no" }
            if id != "no", let selected = id.flatMap({ value in candidates.first { String($0.trackID) == value } })
                        ?? defaultTracks[kind.rawValue].flatMap({ value in candidates.first { String($0.trackID) == value } })
                        ?? candidates.first(where: { $0.isEnabled }) ?? candidates.first {
                // select requires a currently disabled track to switch decoder queues.
                if !selected.isEnabled { needsSeek = player.selectTrackWithoutSeeking(track: selected) || needsSeek }
            }
        }
        refreshTracks()
        if needsSeek { seek(to: currentPosition) }
        else if wantsPlaying && !backgroundSuspended { player.play() }
        else { player.pause() }
    }
    private static func pictureSize(_ player: KSMEPlayer) -> CGSize {
        // A software decoder can display a frame even when CoreMedia cannot
        // describe its compressed codec. Decoded frames also reflect stream
        // resolution changes and any rotation already applied by FFmpeg.
        if let picture = player.videoOutput?.pixelBuffer, picture.width > 0, picture.height > 0 {
            let pixels = CGSize(width: picture.width, height: picture.height)
            let aspect = picture.aspectRatio
            if aspect.width.isFinite, aspect.height.isFinite, aspect.width > 0, aspect.height > 0 {
                let height = pixels.height * aspect.height / aspect.width
                if height.isFinite, height > 0 { return CGSize(width: pixels.width, height: height) }
            }
            return pixels
        }
        let size = player.naturalSize
        return size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 ? size : .zero
    }

    private func sample() {
        guard let player = core else { return }
        let sampleOpen = openID
        if !seeking { position = Self.finite(player.currentPlaybackTime) }
        duration = Self.finite(player.duration)
        bufferedPosition = seeking ? position : max(position, Self.finite(player.playableTime))
        presentationSize = Self.pictureSize(player)
        hasPicture = player.videoOutput?.pixelBuffer != nil || (player.isReadyToPlay && player.tracks(mediaType: .video).isEmpty)
        if hasPicture { hasPresentedPicture = true }
        isReady = player.isReadyToPlay
        buffering = wantsPlaying && !failedVideo && !backgroundSuspended && player.loadState != .playable
        paused = !wantsPlaying
        sampleStoppedPicture(player.displayedVideoTime)
        bytesRead = max(0, player.dynamicInfo?.bytesRead ?? 0)
        let sampleTime = ProcessInfo.processInfo.systemUptime
        // Decode bitrate and display FPS change on the native one-second window.
        // Keep the 50 ms picture/subtitle clock free of repeated format/track work.
        if sampleTime >= nextPlaybackInfoSample {
            nextPlaybackInfoSample = sampleTime + 1
            bitrate = Double((player.dynamicInfo?.audioBitrate ?? 0) + (player.dynamicInfo?.videoBitrate ?? 0))
            frameRate = Self.finite(player.dynamicInfo?.displayFPS ?? 0)
            refreshPlaybackInfo()
            // Sample existing counters without pausing the app or inspecting
            // pixel data. Submitted FPS describes the renderer's accepted
            // pictures, not the source's advertised rate or panel scanout.
            if hasPresentedPicture, wantsPlaying, !backgroundSuspended,
               sampleTime >= nextPlaybackPerformanceSample {
                nextPlaybackPerformanceSample = sampleTime + 10
                let info = player.dynamicInfo
                Diagnostics.shared.record(.info, "player.performance",
                    "input=\(openID.uuidString.prefix(8)) time=\(position) picture=\(Self.finite(player.displayedVideoTime)) submittedFPS=\(frameRate) sourceFPS=\(playbackInfo.frameRate ?? 0) avDiff=\(Self.signedFinite(info?.audioVideoSyncDiff ?? 0)) droppedFrames=\(info?.droppedVideoFrameCount ?? 0) droppedPackets=\(info?.droppedVideoPacketCount ?? 0) buffering=\(buffering) seeking=\(seeking) seekSequence=\(seekSequence) rate=\(speed) buffered=\(bufferedPosition) bytes=\(bytesRead)")
            }
        }
        if let options {
            for (stage, value) in [("open", options.openTime), ("streams", options.findTime), ("video-decode", options.decodeVideoTime)] where value > 0 {
                if startupStages.insert(stage).inserted {
                    Diagnostics.shared.record(.info, "player.startup", "stage=\(stage) elapsed=\(max(0, value - options.prepareTime))")
                }
            }
        }
        // A decoder producing zero frames never becomes loadState.playable, so
        // the deadline follows decode/input evidence, independently of buffering.
        if pictureWatchdog.update(now: ProcessInfo.processInfo.systemUptime, ready: isReady,
            selectedVideo: videoSelection != "no" && tracks.contains(where: { $0.kind == .video && $0.selected }),
            picture: hasPicture, playing: !paused && !backgroundSuspended, seeking: seeking,
            decoderStarted: (options?.decodeVideoTime ?? 0) > 0 && (options?.readVideoTime ?? 0) > 0,
            bytes: bytesRead, position: position, inputEnded: player.hasReachedEndOfInput) {
            failVideo("视频没有输出可显示的画面，请切换解码方式或线路。")
        }
        guard core === player, openID == sampleOpen else { return }
        sampleForegroundOutput(now: sampleTime, player: player)
        guard core === player, openID == sampleOpen else { return }
        sampleLiveOutput(now: sampleTime, player: player)
        // A live failure may synchronously replace the session's input/line.
        guard core === player, openID == sampleOpen else { return }
        let pip = pipController
        if observedPiP !== pip { observedPiP = pip; renderingRevision = UUID() }
        sampleSubtitles(player)
        // PiP entry primes its layer from the latest frame. During inline
        // playback, explicit transport changes own the PiP clock.
        if pip?.isPictureInPictureActive == true { synchronizePictureInPictureClock() }
        onTick?()
        if pictureInPictureActive, !seeking, paused || buffering { pipPresenter?.refreshPaused() }
    }
    private func sampleForegroundOutput(now: TimeInterval, player: KSMEPlayer) {
        guard options?.isLiveStreaming != true, !failedVideo else { return }
        let selectedVideo = videoSelection != "no" && tracks.contains { $0.kind == .video && $0.selected }
        guard let failure = foregroundRecovery.update(now: now,
            active: UIApplication.shared.applicationState == .active || pictureInPictureActive,
            ready: isReady, playing: !paused && !backgroundSuspended, seeking: seeking,
            outputTime: selectedVideo ? player.displayedVideoTime : position,
            position: position, bufferedPosition: bufferedPosition) else { return }
        if failure == .video {
            failVideo("返回应用后视频画面未恢复，正在尝试恢复播放。")
        } else {
            // Keep the latest play intent and let the existing connection retry
            // rebuild its native input/address once the read deadline expires.
            player.pause()
            onFinish?(URLError(.networkConnectionLost))
        }
    }
    private func sampleLiveOutput(now: TimeInterval, player: KSMEPlayer) {
        guard options?.isLiveStreaming == true, !failedVideo else { return }
        let selectedVideo = videoSelection != "no" && tracks.contains { $0.kind == .video && $0.selected }
        if liveWatchdog.update(now: now, playing: !paused && !backgroundSuspended && !seeking,
            ready: isReady, hasPicture: hasPicture, selectedVideo: selectedVideo,
            outputTime: selectedVideo ? player.displayedVideoTime : position) {
            failVideo("直播画面或声音长时间没有更新，请重试或切换线路。")
        }
    }
    private func sampleStoppedPicture(_ value: Double) {
        guard value.isFinite, value >= 0, lastStoppedPicture != value else { return }
        lastStoppedPicture = value
        guard paused || buffering || seeking else { return }
        stoppedPictureRevision &+= 1
    }
    private func resolvedSubtitleTracks(_ player: KSMEPlayer, available: [MediaPlayerTrack]? = nil) -> (primary: String?, secondary: String?) {
        let native = (available ?? player.tracks(mediaType: .subtitle)).map { String($0.trackID) }
        return subtitlePolicy.resolved(available: native + externalSubtitleOrder,
                                       preferred: defaultTracks[KSPlaybackTrack.Kind.subtitle.rawValue], automaticAvailable: native)
    }
    /// Bitmap streams must be enabled together; KS's exclusive track selector would switch the
    /// other subtitle off. Text streams intentionally stay decoded in KS and are filtered below.
    @discardableResult private func applySubtitleDecoding(_ player: KSMEPlayer) -> Bool {
        let pair = resolvedSubtitleTracks(player)
        let wanted = Set([pair.primary, pair.secondary].compactMap { $0 })
        options?.subtitlePrerollTrackIDs = Set(wanted.compactMap(Int32.init))
        var needsSeek = false
        for track in player.tracks(mediaType: .subtitle) {
            let enabled = wanted.contains(String(track.trackID))
            if enabled, !track.isEnabled, (track as? FFmpegAssetTrack)?.isImageSubtitle == true { needsSeek = true }
            track.isEnabled = enabled
        }
        return needsSeek
    }
    private func sampleSubtitles(_ player: KSMEPlayer, at frameTime: Double? = nil) {
        guard !seeking else { clearSubtitleOutput(); return }
        let pictureTime = frameTime ?? displayPosition
        let time = pictureTime - subtitleDelay
        let subtitleTracks = player.tracks(mediaType: .subtitle)
        let pair = resolvedSubtitleTracks(player, available: subtitleTracks)
        var primary: [SubtitlePart] = []
        var secondary: [SubtitlePart] = []
        var primaryTime = time, secondaryTime = time
        // Drain every decoded text stream, including hidden tracks. Retaining active cues in
        // the timed queue lets a newly selected track show its current line immediately.
        for info in player.subtitleDataSouce?.infos ?? [] {
            let parts = info.search(for: time - info.delay)
            if info.subtitleID == pair.primary { primary = parts; primaryTime = time - info.delay }
            else if info.subtitleID == pair.secondary { secondary = parts; secondaryTime = time - info.delay }
        }
        // External text keeps SubtitleCues' controls; full ASS uses the same
        // authored bitmap renderer in both slots and in PiP.
        if let id = pair.primary, let external = externalSubtitleDocuments[id] {
            primaryTime = Double(external.timing.source(at: pictureTime)) / 1_000_000
        }
        if let id = pair.secondary, let external = externalSubtitleDocuments[id] {
            secondaryTime = Double(external.timing.source(at: pictureTime)) / 1_000_000
        }
        func bitmaps(_ parts: [SubtitlePart], trackID: String?) -> [KSPlaybackSubtitleBitmap] {
            let codec = subtitleTracks.first { String($0.trackID) == trackID }.flatMap { ($0 as? FFmpegAssetTrack)?.codecName.lowercased() }
            let isPGS = codec == "hdmv_pgs_subtitle" || codec == "pgs"
            return parts.enumerated().compactMap { index, part in
                let canvas = part.canvasSize
                let validCanvas = canvas.width.isFinite && canvas.height.isFinite && canvas.width > 0 && canvas.height > 0
                return part.image.map { KSPlaybackSubtitleBitmap(id: index, image: $0, origin: part.origin,
                    canvasSize: validCanvas ? canvas : presentationSize, isPGS: isPGS) }
            }
        }
        func isASS(_ id: String?) -> Bool {
            if let id, let external = externalSubtitleDocuments[id] { return external.document.format.isStyled }
            guard let track = subtitleTracks.first(where: { String($0.trackID) == id }),
                  let codec = (track as? FFmpegAssetTrack)?.codecName.lowercased() else { return false }
            return codec == "ass" || codec == "ssa"
        }
        let overrideASS = SubtitleStyle.load().overrideAssStyle
        func renderASS(_ renderer: LibASSSubtitleRenderer, id: String?, time: Double) -> [KSPlaybackSubtitleBitmap]? {
            guard !overrideASS, let id, isASS(id) else { renderer.reset(); return nil }
            if let external = externalSubtitleDocuments[id] {
                return renderer.render(document: external.document, time: time, pictureSize: presentationSize)
            }
            guard let track = subtitleTracks.first(where: { String($0.trackID) == id }) as? FFmpegAssetTrack else {
                renderer.reset(); return nil
            }
            return renderer.render(track: track, time: time, pictureSize: presentationSize)
        }
        let primaryASS = renderASS(primaryASSRenderer, id: pair.primary, time: primaryTime)
        let secondaryASS = renderASS(secondaryASSRenderer, id: pair.secondary, time: secondaryTime)
        // Text for translation and style overrides comes from the parsed plain cues. Build
        // attributed fallback only if libass could not open an authored external track.
        if let id = pair.primary, let external = externalSubtitleDocuments[id] {
            primary = external.parts(at: primaryTime, attributedFallback: !overrideASS && primaryASS == nil)
        }
        if let id = pair.secondary, let external = externalSubtitleDocuments[id] {
            secondary = external.parts(at: secondaryTime, attributedFallback: !overrideASS && secondaryASS == nil)
        }
        if subtitleASSRendered != (primaryASS != nil) { subtitleASSRendered = primaryASS != nil }
        if secondarySubtitleASSRendered != (secondaryASS != nil) { secondarySubtitleASSRendered = secondaryASS != nil }
        let primarySnapshot = KSPlaybackSubtitleOutputSnapshot(trackID: pair.primary, pictureSize: presentationSize,
                                                              styled: isASS(pair.primary), parts: primary)
        let secondarySnapshot = KSPlaybackSubtitleOutputSnapshot(trackID: pair.secondary, pictureSize: presentationSize,
                                                                styled: isASS(pair.secondary), parts: secondary)
        // A static ASS cue still needs its new in-range time when selected,
        // replaced, or sought. Re-publishing identical text's age at 20 Hz
        // otherwise rebuilds the complete picture overlay and attributed label.
        if primarySnapshot != primarySubtitleOutputSnapshot || primary.contains(where: { $0.animation.requiresContinuousTime }) {
            subtitleSourceTime = primaryTime
        }
        if secondarySnapshot != secondarySubtitleOutputSnapshot || secondary.contains(where: { $0.animation.requiresContinuousTime }) {
            secondarySubtitleSourceTime = secondaryTime
        }
        if primarySnapshot != primarySubtitleOutputSnapshot {
            subtitleLines = SubtitleStyle.lines(primary.compactMap { $0.text?.string })
            subtitleImages = primary.compactMap(\.image)
            // KS SubtitlePart equality compares only start/end. A replacement
            // ASS cue can have the same times but a different styled text/image.
            if primarySnapshot.styled || !subtitleStyledParts.isEmpty {
                withMutation(keyPath: \.subtitleStyledParts) { subtitleStyledParts = primarySnapshot.styled ? primary : [] }
            }
            primarySubtitleOutputSnapshot = primarySnapshot
        }
        if secondarySnapshot != secondarySubtitleOutputSnapshot {
            secondarySubtitleLines = SubtitleStyle.lines(secondary.compactMap { $0.text?.string })
            secondarySubtitleImages = secondary.compactMap(\.image)
            if secondarySnapshot.styled || !secondarySubtitleStyledParts.isEmpty {
                withMutation(keyPath: \.secondarySubtitleStyledParts) { secondarySubtitleStyledParts = secondarySnapshot.styled ? secondary : [] }
            }
            secondarySubtitleOutputSnapshot = secondarySnapshot
        }
        // libass's change detector owns animated frames, independently of the
        // attributed fallback's cue identity (karaoke/clip/transform may change
        // while every SubtitlePart remains identical).
        let mainImages = primaryASS ?? bitmaps(primary, trackID: pair.primary)
        let secondImages = secondaryASS ?? bitmaps(secondary, trackID: pair.secondary)
        if subtitleBitmaps != mainImages { subtitleBitmaps = mainImages }
        if secondarySubtitleBitmaps != secondImages { secondarySubtitleBitmaps = secondImages }
    }
    private func clearSubtitleOutput() {
        primarySubtitleOutputSnapshot = nil; secondarySubtitleOutputSnapshot = nil
        subtitleASSRendered = false; secondarySubtitleASSRendered = false
        subtitleSourceTime = 0; secondarySubtitleSourceTime = 0
        subtitleLines = []; subtitleImages = []; subtitleBitmaps = []; subtitleStyledParts = []
        secondarySubtitleLines = []; secondarySubtitleImages = []; secondarySubtitleBitmaps = []; secondarySubtitleStyledParts = []
    }
    private func refreshTracks() {
        guard let player = core else { return }
        nextPlaybackInfoSample = 0
        let subtitleTracks = player.tracks(mediaType: .subtitle)
        subtitlePreferences.restore(tracks: semanticSubtitleTracks())
        subtitlePolicy = subtitlePreferences.selection
        subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
        if defaultTracks[KSPlaybackTrack.Kind.subtitle.rawValue] == nil,
           let first = subtitleTracks.first(where: { $0.isEnabled }) ?? subtitleTracks.first {
            defaultTracks[KSPlaybackTrack.Kind.subtitle.rawValue] = String(first.trackID)
        }
        applySubtitleDecoding(player)
        let subtitlePair = resolvedSubtitleTracks(player)
        tracks = [(KSPlaybackTrack.Kind.video, AVMediaType.video), (.audio, .audio), (.subtitle, .subtitle)].flatMap { kind, media in
            player.tracks(mediaType: media).filter { track in
                kind != .video || (track as? FFmpegAssetTrack)?.isDolbyVisionEnhancementLayer != true
            }.map { track in
                KSPlaybackTrack(id: String(track.trackID), kind: kind, title: track.name,
                                codec: (track as? FFmpegAssetTrack)?.codecName,
                                language: track.languageCode,
                                selected: kind == .subtitle ? String(track.trackID) == subtitlePair.primary
                                    : track.isEnabled && (kind == .video ? videoSelection : audioSelection) != "no",
                                width: kind == .video && track.naturalSize.width > 0 ? Int(track.naturalSize.width) : nil,
                                height: kind == .video && track.naturalSize.height > 0 ? Int(track.naturalSize.height) : nil)
            }
        }
        // Selection IDs describe the output actually enabled by the decoder,
        // including its initial/default choice and fallback after a reopen.
        // Keep the request while a newly opened player has no tracks yet.
        if videoSelection != "no", let active = tracks.first(where: { $0.kind == .video && $0.selected }) {
            videoSelection = active.id
        }
        if audioSelection != "no", let active = tracks.first(where: { $0.kind == .audio && $0.selected }) {
            audioSelection = active.id
        }
        tracks += externalSubtitleOrder.compactMap { id in
            guard let external = externalSubtitleDocuments[id] else { return nil }
            return KSPlaybackTrack(id: id, kind: .subtitle, title: external.document.name,
                                   codec: external.document.format.rawValue, language: external.document.language,
                                   selected: id == subtitlePair.primary)
        }
        chapters = suppliedChapters.isEmpty ? player.chapters.enumerated().map {
            KSPlaybackChapter(id: $0.offset, title: $0.element.title, start: $0.element.start,
                              end: $0.element.end > $0.element.start ? $0.element.end : nil)
        } : suppliedChapters
    }
    private func refreshPlaybackInfo() {
        guard let player = core else { return }
        let video = player.tracks(mediaType: .video).first { $0.isEnabled }
        videoBitDepth = (video as? FFmpegAssetTrack).map { Int($0.bitDepth) }.flatMap { $0 > 0 ? $0 : nil }
        let audio = player.tracks(mediaType: .audio).first { $0.isEnabled }
        var info = PlaybackInfo()
        info.width = Int(presentationSize.width.rounded()); info.height = Int(presentationSize.height.rounded())
        info.videoCodec = video?.formatDescription.map(CMFormatDescriptionGetMediaSubType)
        info.hardwareDecoding = currentDecoder.contains("VideoToolbox") ? true : currentDecoder == "FFmpeg software" ? false : nil
        info.audioCodec = audio?.formatDescription.map(CMFormatDescriptionGetMediaSubType)
        info.dolbyVisionProfile = video?.dovi.map { Int($0.dv_profile) }
        if (video as? FFmpegAssetTrack)?.usesHDR10BaseForRetimedDolbyVision == true {
            info.droppedDolbyVisionProfile = 7
        }
        // Media specifications describe the source; sampled presentation FPS
        // is telemetry and fluctuates even when the same source plays normally.
        let sourceFrameRate = video.map { Double($0.nominalFrameRate) }
        info.frameRate = sourceFrameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            ?? (frameRate.isFinite && frameRate > 0 ? frameRate : nil)
        if let format = video?.formatDescription {
            info.transferFunction = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        }
        if let format = audio?.formatDescription, let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            info.sampleRate = description.mSampleRate; info.channels = Int(description.mChannelsPerFrame)
        }
        info.bitrate = bitrate > 0 ? bitrate : nil
        if info != playbackInfo { playbackInfo = info }
    }
    func updateThumbnailCoverage(_ ranges: [ClosedRange<Double>], invalidating: Bool = false) {
        if thumbnailReader?.updateCoverage(ranges, invalidating: invalidating) == true { thumbnailInvalidation = UUID() }
    }
    func isCurrentThumbnail(_ image: CGImage) -> Bool {
        _ = thumbnailInvalidation
        return thumbnailReader?.isCurrent(image) == true
    }
    func thumbnail(at time: Double) async -> CGImage? {
        guard time.isFinite, time >= 0, let reader = thumbnailReader, let identity = mediaID else { return nil }
        let image = await reader.image(at: time)
        guard mediaID == identity, thumbnailReader === reader, let image, reader.isCurrent(image) else { return nil }
        return image
    }
    func setDiscChapters(_ chapters: [KSPlaybackChapter]) {
        suppliedChapters = chapters
        if !chapters.isEmpty { self.chapters = chapters }
    }
    private static func finite(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
    private static func signedFinite(_ value: Double) -> Double { value.isFinite ? value : 0 }
    var failureDiagnostic: String {
        let layer = core?.videoOutput?.displayLayer
        return "decoder=\(currentDecoder) ready=\(isReady) picture=\(hasPicture) everPicture=\(hasPresentedPicture) time=\(position) displayed=\(displayPosition) seeking=\(seeking) playing=\(wantsPlaying) backgroundHeld=\(backgroundSuspended) bytes=\(bytesRead) size=\(presentationSize) layer=\(layer?.status.rawValue ?? -1) layerCode=\(layer?.error.map { ($0 as NSError).code } ?? 0)"
    }
    private func failVideo(_ message: String) {
        guard !failedVideo else { return }
        // Stop the failed output, retaining the viewer's transport intent for a
        // bounded decoder rebuild. An actual user pause still updates that intent.
        failedVideo = true; core?.pause(); buffering = false
        Diagnostics.shared.record(.error, "player.video", "decoder=\(currentDecoder) \(message)")
        onFinish?(KSPlaybackFailure(message: message))
    }
    private func owns(_ player: some MediaPlayerProtocol) -> Bool { core === player }
    func readyToPlay(player: some MediaPlayerProtocol) {
        guard owns(player) else { return }
        let activeOpen = openID
        isReady = true; refreshTracks()
        for track in tracks where track.selected && track.kind != .subtitle { defaultTracks[track.kind.rawValue] = track.id }
        sample()
        guard owns(player), openID == activeOpen else { return }
        renderingRevision = UUID(); onReady?()
        guard owns(player), openID == activeOpen else { return }
        if wantsPlaying, !seeking, !backgroundSuspended { core?.play() }
        core?.pictureInPicturePausedOverride = nil
    }
    func changeLoadState(player: some MediaPlayerProtocol) { if owns(player) { sample() } }
    func changeBuffering(player: some MediaPlayerProtocol, progress: Int) { if owns(player) { sample() } }
    func playBack(player: some MediaPlayerProtocol, loopCount: Int) {}
    func finish(player: some MediaPlayerProtocol, error: Error?) {
        guard owns(player) else { return }
        if error == nil {
            // An EOF already queued before pause/interruption must not loop or
            // advance. The current transport intent owns this decision.
            guard wantsPlaying, !audioInterrupted, !pausedForDeviceLock, !backgroundSuspended else { return }
            if options?.isLiveStreaming == true {
                // A live response ending is a disconnect. Retain the viewer's
                // play intent so same-channel failover can reopen playing.
                onFinish?(KSPlaybackFailure(message: "直播连接已结束，请重试或切换线路。"))
                return
            }
            position = duration; wantsPlaying = false; paused = true; buffering = false
        }
        onFinish?(error)
    }
}
#endif
