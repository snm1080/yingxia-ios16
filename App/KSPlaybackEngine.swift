#if os(iOS)
import Foundation
import Perception
import UIKit
import AVFoundation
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
/// media identity and serializes seeks because FFmpeg accepts only one seek at a time.
@MainActor @Perceptible final class KSPlaybackEngine: NSObject, MediaPlayerDelegate {
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var bufferedPosition = 0.0
    private(set) var presentationSize = CGSize.zero
    /// The most recent non-zero picture size. A switch zeroes presentationSize
    /// until the new input reports its own; the waiting layer keeps laying its
    /// placeholder out in this shape instead of falling back to 16:9.
    private(set) var lastPresentationSize = CGSize.zero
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
    // Build 99: 1 Hz telemetry is read on the OSD/info panels' own refresh;
    // publishing it re-evaluated observers every second for no visual gain.
    @PerceptionIgnored private(set) var bytesRead: Int64 = 0
    @PerceptionIgnored private(set) var bitrate: Double = 0
    @PerceptionIgnored private(set) var frameRate: Double = 0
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
    /// Build 106: a VideoToolbox seek near the head can wedge forever —
    /// the core seek completion never returns (diagnostics 2026-12-16:
    /// seek to 0 from 4.7 s, then to 3.9 s after a manual soft/hard
    /// switch, both silent while buffering froze at the target).
    /// Fired once when a hardware seek outlives the watchdog; the
    /// session reopens in software at the target.
    var onSeekStalled: ((Double) -> Void)?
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
    var boostVideoLag: Double? {
        guard let core, hasPresentedPicture, !seeking, core.loadState == .playable,
              let diff = core.dynamicInfo?.audioVideoSyncDiff, diff.isFinite else { return nil }
        return max(0, -diff)
    }
    /// Build 91 frame-drop diagnosis: cumulative counters from the core,
    /// differenced by the session's 10-second summary. Nil before an input
    /// opens; a reopened input starts its counters from zero again.
    var frameCounters: (rendered: UInt64, droppedFrames: UInt32, droppedPackets: UInt32,
                        displayFPS: Double, syncDiff: Double,
                        droppedCatchUp: UInt32, droppedTimeline: UInt32,
                        droppedFlush: UInt32, droppedOther: UInt32,
                        catchUpDiff40: UInt32, catchUpDiff60: UInt32, catchUpDiff100: UInt32,
                        ticks: UInt32, ticksLate25: UInt32, tickSpike50: UInt32, tickMaxMs: Double,
                        decoded: UInt32, lateArrival40: UInt32,
                        lateArrival60: UInt32, lateArrival100: UInt32,
                        tickSchedLateSumMs: Double, tickSchedLateCount: UInt32,
                        tickSchedLateMaxMs: Double, drawMaxMs: Double)? {
        guard let info = core?.dynamicInfo else { return nil }
        // Window maxima are per-window values: consume and reset them
        // here, the one reader that runs on the summary cadence.
        let tickMaxMs = info.displayTickMaxIntervalMs
        info.displayTickMaxIntervalMs = 0
        let tickSchedLateMaxMs = info.displayTickScheduleLateMaxMs
        info.displayTickScheduleLateMaxMs = 0
        let drawMaxMs = info.displayDrawMaxMs
        info.displayDrawMaxMs = 0
        return (info.displayedVideoFrameCount, info.droppedVideoFrameCount,
                info.droppedVideoPacketCount, info.displayFPS, info.audioVideoSyncDiff,
                info.droppedCatchUpFrameCount, info.droppedTimelineFrameCount,
                info.droppedFlushFrameCount, info.droppedOtherFrameCount,
                info.catchUpDiff40To60Count, info.catchUpDiff60To100Count,
                info.catchUpDiffOver100Count,
                info.displayTickCount, info.displayTickLate25Count, info.displayTickSpike50Count, tickMaxMs,
                info.decodedVideoFrameCount, info.lateArrival40To60Count,
                info.lateArrival60To100Count, info.lateArrivalOver100Count,
                info.displayTickScheduleLateSumMs, info.displayTickScheduleLateCount,
                tickSchedLateMaxMs, drawMaxMs)
    }
    /// Direct picture time avoids a prefilling audio queue advancing danmaku ahead of the frame.
    var displayPosition: Double {
        guard let core else { return position }
        let value = core.displayedVideoTime
        return value.isFinite && value >= 0 ? value : position
    }
    @PerceptionIgnored private var core: KSMEPlayer?
    @PerceptionIgnored private var pipPresenter: KSCompositedPictureInPicture?
    @PerceptionIgnored private var openID = UUID()
    @PerceptionIgnored private var options: KSOptions?
    @PerceptionIgnored private var suppliedChapters: [KSPlaybackChapter] = []
    @PerceptionIgnored private weak var observedPiP: AVPictureInPictureController?
    @PerceptionIgnored private var clock: Task<Void, Never>?
    @PerceptionIgnored private var thumbnailReader: PlaybackThumbnailReader?
    @PerceptionIgnored private weak var externalHost: UIView?
    @PerceptionIgnored private var audioOff = false
    @PerceptionIgnored private var defaultTracks: [String: String] = [:]
    @PerceptionIgnored private var subtitlePolicy = SubtitleTrackSelection()
    @PerceptionIgnored private var externalSubtitleDocuments: [String: KSExternalSubtitleDocument] = [:]
    @PerceptionIgnored private var externalSubtitleOrder: [String] = []
    @PerceptionIgnored private let primaryASSRenderer = LibASSSubtitleRenderer()
    @PerceptionIgnored private let secondaryASSRenderer = LibASSSubtitleRenderer()
    @PerceptionIgnored private var pendingTrackSelections: [(KSPlaybackTrack.Kind, String?)] = []
    @PerceptionIgnored private var wantsPlaying = false
    @PerceptionIgnored private var failedVideo = false
    @PerceptionIgnored private var decoderDiagnosticCount = 0
    @PerceptionIgnored private var decoderStartLogged = false
    @PerceptionIgnored private var pictureWatchdog = PlaybackPictureWatchdog()
    @PerceptionIgnored private var startupStages = Set<String>()
    @PerceptionIgnored private var nextPlaybackInfoSample = 0.0
    @PerceptionIgnored private var lastStoppedPicture: Double?
    @PerceptionIgnored private var primarySubtitleOutputSnapshot: KSPlaybackSubtitleOutputSnapshot?
    @PerceptionIgnored private var secondarySubtitleOutputSnapshot: KSPlaybackSubtitleOutputSnapshot?
    #if DEBUG
    @PerceptionIgnored private var nextRenderDiagnostic = 0.0
    #endif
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

    func open(url: URL, headers: [String: String], mediaID: String, format: String? = nil,
              discPlaylist: Int? = nil, startTime: Double = 0, isLive: Bool = false,
              audioURL: URL? = nil, audioHeaders: [String: String] = [:],
              cacheIOURL: URL? = nil, audioCacheIOURL: URL? = nil, selections: KSPlaybackSelections? = nil) {
        shutdown()
        self.mediaID = mediaID
        openID = UUID(); let activeOpen = openID
        thumbnailReader = PlaybackThumbnailReader(url: cacheIOURL ?? url, headers: cacheIOURL == nil ? headers : [:])
        let options = KSPlaybackOptions()
        options.selections = selections
        options.preferredAudioTrackID = selections?.audio.flatMap(Int32.init)
        if let selections {
            videoSelection = selections.video; audioSelection = selections.audio
            subtitlePolicy.selectPrimary(selections.subtitle)
            subtitlePolicy.selectSecondary(selections.secondarySubtitle)
            subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
            audioOff = selections.audio == "no"
        }
        options.appendHeader(headers)
        options.cacheIOURL = cacheIOURL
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
        options.asynchronousDecompression = decoder != "software"
        options.autoDeInterlace = true
        options.videoDelay = -audioDelay
        options.startPlayTime = max(0, startTime)
        options.autoSelectEmbedSubtitle = true
        options.formatContextOptions["rw_timeout"] = 20_000_000
        if ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "") { options.formatContextOptions["rtsp_transport"] = "tcp" }
        if let discPlaylist { options.formatContextOptions["playlist"] = String(discPlaylist) }
        self.options = options
        let player = KSMEPlayer(url: url, options: options)
        let playerIdentity = ObjectIdentifier(player)
        core = player
        if let output = player.videoOutput as? MetalPlayView, AVPictureInPictureController.isPictureInPictureSupported() {
            let presenter = KSCompositedPictureInPicture(engine: self, player: player)
            pipPresenter = presenter
            player.applicationPictureInPictureController = presenter.controller
            output.pictureInPictureFrame = { [weak self, weak player, weak presenter, weak output] buffer, timestamp in
                guard let self, let player, let presenter, let output, self.core === player else { return false }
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
        // The core reports its own route-change handling (state, decision,
        // engine state) through this hook; observeAudioRouteChanges() below
        // covers the app's side of the same notification.
        player.audioRouteDiagnostic = { message in
            Diagnostics.shared.record(.info, "player.audio", message)
        }
        observeAudioRouteChanges()
        player.playbackRate = speed
        player.playbackVolume = volume
        player.isMuted = muted || audioOff
        player.view?.isHidden = videoSelection == "no"
        player.contentMode = .scaleAspectFit
        if let host = externalHost, let picture = player.view {
            picture.frame = host.bounds; picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(picture)
        }
        wantsPlaying = true; paused = false; buffering = true
        renderingRevision = UUID()
        player.prepareToPlay()
        let identity = mediaID
        clock = Task { [weak self, weak player] in
            while !Task.isCancelled {
                guard let self, let player, self.core === player, self.mediaID == identity else { return }
                self.sample()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
    func shutdown() {
        PictureInPicture.shared.stop(engine: self)
        openID = UUID()
        if let output = core?.videoOutput as? MetalPlayView {
            output.pictureInPictureFrame = nil; output.pictureInPictureActive = false
        }
        pipPresenter?.reset(); pipPresenter = nil
        core?.applicationPictureInPictureController = nil
        clock?.cancel(); clock = nil
        thumbnailReader?.cancel(); thumbnailReader = nil
        let cancelled = [currentSeek, pendingSeek].compactMap { $0 }
        currentSeek = nil; pendingSeek = nil; seekSequence += 1; renderingTimeline &+= 1
        core?.delegate = nil; core?.playbackCommand = nil; core?.seekCommand = nil; core?.audioRouteDiagnostic = nil
        #if !os(macOS)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        #endif
        core?.pipController?.stopPictureInPicture(); observedPiP = nil
        core?.shutdown(); core?.view?.removeFromSuperview(); core = nil; options = nil
        failedVideo = false; decoderDiagnosticCount = 0; decoderStartLogged = false; pictureWatchdog = PlaybackPictureWatchdog(); startupStages = []
        nextPlaybackInfoSample = 0
        videoBitDepth = nil
        mediaID = nil; position = 0; duration = 0; bufferedPosition = 0
        lastStoppedPicture = nil
        isReady = false; paused = true; buffering = false; wantsPlaying = false; hasPicture = false
        hasPresentedPicture = false
        externalSubtitleDocuments = [:]; externalSubtitleOrder = []
        primaryASSRenderer.reset(); secondaryASSRenderer.reset()
        tracks = []; chapters = []; clearSubtitleOutput()
        if presentationSize.width > 0, presentationSize.height > 0 { lastPresentationSize = presentationSize }
        presentationSize = .zero
        bytesRead = 0; bitrate = 0; frameRate = 0; audioOff = false
        videoSelection = nil; audioSelection = nil; subtitleSelection = nil; secondarySubtitleSelection = "no"; subtitlePolicy = SubtitleTrackSelection(); pendingTrackSelections = []; defaultTracks = [:]; suppliedChapters = []; playbackInfo = PlaybackInfo(); currentDecoder = "准备中"
        renderingRevision = UUID()
        for request in cancelled { request.completion(false) }
    }
    #if !os(macOS)
    /// The core logs its route-change handling only to KSLog, which never
    /// reaches the diagnostics export; its audioRouteDiagnostic hook covers
    /// the player's side. This app-side observer proves the system
    /// notification arrived at all, and what the route became: an app line
    /// with no matching player line means the notification never reached
    /// the player instance.
    private func observeAudioRouteChanges() {
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
    }

    @objc nonisolated private func audioRouteChanged(_ notification: Notification) {
        let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let previous = (notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?
            .outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",") ?? "none"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
                .map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ",")
            Diagnostics.shared.record(.info, "player.audio",
                "event=app-route-change reason=\(reason.map { "\(Self.audioRouteReasonName($0))(\($0))" } ?? "missing") outputs=\(outputs) previous=\(previous) core=\(core.map { "\($0.playbackState)" } ?? "none") wantsPlaying=\(wantsPlaying)")
        }
    }

    private static func audioRouteReasonName(_ raw: UInt) -> String {
        switch AVAudioSession.RouteChangeReason(rawValue: raw) {
        case .unknown: return "unknown"
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        default: return "unrecognized"
        }
    }
    #endif
    func play() {
        guard !failedVideo else { return }
        wantsPlaying = true; paused = false
        if isReady, duration > 0, position >= duration - 0.1 {
            seek(to: 0)
        } else if currentSeek == nil { core?.play() }
        synchronizePictureInPictureClock()
    }
    func pause() { wantsPlaying = false; paused = true; core?.pause(); synchronizePictureInPictureClock() }
    func resumeAfterForeground() {
        guard let core else { return }
        core.enterForeground()
        core.view?.setNeedsLayout()
        core.view?.layoutIfNeeded()
        sample()
    }
    func attachPictureInPicture(to view: UIView) { pipPresenter?.attach(to: view) }
    func detachPictureInPicture(from view: UIView) { pipPresenter?.detach(from: view) }
    func retainPictureInPictureSource() { pipPresenter?.retainSource() }
    func setPictureInPictureActive(_ active: Bool) {
        (core?.videoOutput as? MetalPlayView)?.pictureInPictureActive = active
        pipPresenter?.setActive(active)
    }
    func preparePictureInPicture() { pipPresenter?.prepareToStart() }
    private func synchronizePictureInPictureClock() {
        pipPresenter?.synchronizeClock(time: seeking ? position : displayPosition,
            rate: paused || buffering || seeking ? 0 : Double(speed))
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
        guard requested.isFinite, let core, isReady, core.seekable else { completion(false); return }
        seekSequence += 1
        renderingTimeline &+= 1
        let target = min(max(0, requested), duration > 0 ? max(0, duration - 0.05) : max(0, requested))
        let request = SeekRequest(sequence: seekSequence, time: target, completion: completion)
        if let previous = pendingSeek { previous.completion(false) }
        pendingSeek = request
        clearSubtitleOutput()
        position = target
        pipPresenter?.invalidatePicture(at: target)
        if currentSeek == nil { performNextSeek() }
    }
    private func performNextSeek() {
        guard let request = pendingSeek, let player = core, let identity = mediaID else { return }
        let opening = openID, playerIdentity = ObjectIdentifier(player), sequence = request.sequence
        pendingSeek = nil; currentSeek = request
        Diagnostics.shared.record(.info, "player.seek", "stage=request sequence=\(sequence) target=\(request.time) native=\(Self.finite(player.currentPlaybackTime)) picture=\(Self.finite(player.displayedVideoTime))")
        if decoder != "software" {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, self.currentSeek?.sequence == sequence,
                      self.mediaID == identity, self.openID == opening,
                      self.decoder != "software" else { return }
                Diagnostics.shared.record(.warning, "player.seek", "stage=stalled sequence=\(sequence) target=\(request.time) decoder=\(self.currentDecoder)")
                self.onSeekStalled?(request.time)
            }
        }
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
                else if self.wantsPlaying { player.play() }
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
        if subtitlePolicy.primary == id { subtitlePolicy.selectPrimary("no") }
        if subtitlePolicy.secondary == id { subtitlePolicy.selectSecondary("no") }
        subtitleSelection = subtitlePolicy.primary; secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); refreshTracks(); onTick?()
    }
    func setExternalSubtitleTiming(_ timing: SubtitleTiming) {
        for document in externalSubtitleDocuments.values { document.timing = timing }
        clearSubtitleOutput(); onTick?()
    }
    func selectSubtitle(id: String?) {
        guard core != nil else { return }
        subtitlePolicy.selectPrimary(id)
        subtitleSelection = subtitlePolicy.primary
        secondarySubtitleSelection = subtitlePolicy.secondary
        clearSubtitleOutput(); onTick?()
        select(.subtitle, id: subtitleSelection)
    }
    func selectSecondarySubtitle(id: String?) {
        guard core != nil else { return }
        subtitlePolicy.selectSecondary(id)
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
        else if wantsPlaying { player.play() }
        else { player.pause() }
    }
    /// Build 93: worst single sample() duration in the summary window,
    /// consumed by the session's player.frames line.
    @PerceptionIgnored private var sampleMaxMs = 0.0
    func consumeSampleMaxMs() -> Double {
        defer { sampleMaxMs = 0 }
        return sampleMaxMs
    }
    /// Build 98: position publications per diagnostic window. The 20 Hz
    /// sample used to assign every perceptible property unconditionally;
    /// Perception notifies on same-value sets too, so the whole player
    /// surface body re-evaluated 20x/s (mainCpuMs ~2.7 s per 10 s window
    /// in build 97). Position now publishes at most every 0.2 s of media
    /// time (danmaku reads displayedVideoTime directly, unaffected), and
    /// every other property only on change.
    @PerceptionIgnored private var positionPublishCount = 0
    func consumePositionPublishCount() -> Int {
        defer { positionPublishCount = 0 }
        return positionPublishCount
    }
    private func sample() {
        let sampleStarted = ProcessInfo.processInfo.systemUptime
        defer {
            sampleMaxMs = max(sampleMaxMs,
                              (ProcessInfo.processInfo.systemUptime - sampleStarted) * 1000)
        }
        guard let player = core else { return }
        let nextPaused = !wantsPlaying
        if !seeking {
            let nextPosition = Self.finite(player.currentPlaybackTime)
            // Publish at 5 Hz of media time, and immediately on transport
            // transitions so pause/seek landings show the exact position.
            if abs(nextPosition - position) >= 0.2 || nextPaused != paused {
                position = nextPosition
                positionPublishCount += 1
            }
        }
        let nextDuration = Self.finite(player.duration)
        if nextDuration != duration { duration = nextDuration }
        let nextBuffered = max(position, Self.finite(player.playableTime))
        if abs(nextBuffered - bufferedPosition) >= 0.5 || nextBuffered < bufferedPosition {
            bufferedPosition = nextBuffered
        }
        if player.naturalSize != presentationSize { presentationSize = player.naturalSize }
        if presentationSize.width > 0, presentationSize.height > 0,
           presentationSize != lastPresentationSize { lastPresentationSize = presentationSize }
        let nextHasPicture = player.videoOutput?.pixelBuffer != nil || (player.isReadyToPlay && player.tracks(mediaType: .video).isEmpty)
        if nextHasPicture != hasPicture { hasPicture = nextHasPicture }
        if hasPicture { hasPresentedPicture = true }
        if player.isReadyToPlay != isReady { isReady = player.isReadyToPlay }
        let nextBuffering = wantsPlaying && !failedVideo && player.loadState != .playable
        if nextBuffering != buffering { buffering = nextBuffering }
        if nextPaused != paused { paused = nextPaused }
        sampleStoppedPicture(player.displayedVideoTime)
        let sampleTime = ProcessInfo.processInfo.systemUptime
        // Decode bitrate and display FPS change on the native one-second window.
        // Keep the 50 ms picture/subtitle clock free of repeated format/track work.
        if sampleTime >= nextPlaybackInfoSample {
            nextPlaybackInfoSample = sampleTime + 1
            let nextBytes = max(0, player.dynamicInfo?.bytesRead ?? 0)
            if nextBytes != bytesRead { bytesRead = nextBytes }
            let nextBitrate = Double((player.dynamicInfo?.audioBitrate ?? 0) + (player.dynamicInfo?.videoBitrate ?? 0))
            if nextBitrate != bitrate { bitrate = nextBitrate }
            let nextFrameRate = Self.finite(player.dynamicInfo?.displayFPS ?? 0)
            if nextFrameRate != frameRate { frameRate = nextFrameRate }
            refreshPlaybackInfo()
        }
        // One line per open naming the decoder that actually started, with the
        // stream's shape, so a single Diag screenshot settles whether a title
        // is hardware- or software-decoded.
        if !decoderStartLogged, currentDecoder != "准备中",
           presentationSize.width > 0, presentationSize.height > 0,
           let videoTrack = player.tracks(mediaType: .video).first(where: { $0.isEnabled }) {
            decoderStartLogged = true
            let depth = (videoTrack as? FFmpegAssetTrack).map { Int($0.bitDepth) } ?? 0
            Diagnostics.shared.record(.info, "player.decoder",
                "decoder=\(currentDecoder) size=\(Int(presentationSize.width))x\(Int(presentationSize.height)) fps=\(Self.finite(Double(videoTrack.nominalFrameRate))) bitDepth=\(depth)")
        }
        #if DEBUG
        let diagnosticTime = ProcessInfo.processInfo.systemUptime
        if diagnosticTime >= nextRenderDiagnostic {
            nextRenderDiagnostic = diagnosticTime + 3
            let output = player.videoOutput
            let buffer = output?.pixelBuffer?.cvPixelBuffer
            var values: [Int] = []
            var pixelFormat: OSType = 0
            if let buffer {
                pixelFormat = CVPixelBufferGetPixelFormatType(buffer)
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                let planar = CVPixelBufferIsPlanar(buffer)
                let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
                let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
                let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
                let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
                if let base, width > 0, height > 0, stride > 0 {
                    let depth = output?.pixelBuffer?.bitDepth ?? 8
                    for row in 1...4 { for column in 1...4 {
                        let x = min(width - 1, width * column / 5), y = min(height - 1, height * row / 5)
                        let pixel = base.advanced(by: y * stride)
                        if planar && depth > 8 { values.append(Int(pixel.assumingMemoryBound(to: UInt16.self)[x])) }
                        else if planar { values.append(Int(pixel.assumingMemoryBound(to: UInt8.self)[x])) }
                    } }
                }
            }
            let layer = output?.displayLayer
            let viewBounds = player.view?.bounds ?? .zero
            let windowBounds = player.view?.window?.bounds ?? .zero
            let layerBounds = layer?.bounds ?? .zero
            let minimum = values.min() ?? -1, maximum = values.max() ?? -1
            Diagnostics.shared.record(.debug, "player.render", "position=\(position) picture=\(player.displayedVideoTime) ready=\(player.isReadyToPlay) load=\(player.loadState) format=\(pixelFormat) buffer=\(buffer.map { "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))" } ?? "none") luma16=\(minimum)...\(maximum) fps=\(frameRate) view=\(viewBounds) window=\(windowBounds) layer=\(layerBounds) layerState=\(layer?.status.rawValue ?? -1) layerError=\(layer?.error.map { ($0 as NSError).code } ?? 0) surfaceHidden=\(player.view?.isHidden ?? true)")
            Diagnostics.shared.record(.debug, "player.render", player.renderDiagnostic)
            let subtitlePair = resolvedSubtitleTracks(player)
            Diagnostics.shared.record(.debug, "player.subtitle", "selected=\(subtitlePair.primary ?? "none")/\(subtitlePair.secondary ?? "none") sampleTime=\(displayPosition - subtitleDelay) lines=\(subtitleLines.count)/\(secondarySubtitleLines.count) chars=\(subtitleLines.reduce(0) { $0 + $1.count }) \(player.subtitleDiagnostic)")
        }
        #endif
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
            picture: hasPicture, playing: !paused, seeking: seeking,
            decoderStarted: (options?.decodeVideoTime ?? 0) > 0 && (options?.readVideoTime ?? 0) > 0,
            bytes: bytesRead, position: position, inputEnded: player.hasReachedEndOfInput) {
            failVideo("视频没有输出可显示的画面，请切换解码方式或线路。")
        }
        let pip = pipController
        if observedPiP !== pip { observedPiP = pip; renderingRevision = UUID() }
        sampleSubtitles(player)
        synchronizePictureInPictureClock()
        onTick?()
        if pictureInPictureActive, !seeking, paused || buffering { pipPresenter?.refreshPaused() }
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
        // Build 99: most Hongguo/VOD inputs carry no subtitle stream at all.
        // The 20 Hz sample still resolved tracks and rebuilt snapshots;
        // bail out when there is nothing to sample and output is empty.
        if externalSubtitleDocuments.isEmpty,
           (player.subtitleDataSouce?.infos ?? []).isEmpty,
           subtitleLines.isEmpty, secondarySubtitleLines.isEmpty,
           subtitleStyledParts.isEmpty, secondarySubtitleStyledParts.isEmpty,
           subtitleBitmaps.isEmpty, secondarySubtitleBitmaps.isEmpty {
            return
        }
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
        // Build 99: called every sample while seeking; same-value sets
        // still notify Perception observers.
        if subtitleASSRendered { subtitleASSRendered = false }
        if secondarySubtitleASSRendered { secondarySubtitleASSRendered = false }
        if subtitleSourceTime != 0 { subtitleSourceTime = 0 }
        if secondarySubtitleSourceTime != 0 { secondarySubtitleSourceTime = 0 }
        if !subtitleLines.isEmpty { subtitleLines = [] }
        if !subtitleImages.isEmpty { subtitleImages = [] }
        if !subtitleBitmaps.isEmpty { subtitleBitmaps = [] }
        if !subtitleStyledParts.isEmpty { subtitleStyledParts = [] }
        if !secondarySubtitleLines.isEmpty { secondarySubtitleLines = [] }
        if !secondarySubtitleImages.isEmpty { secondarySubtitleImages = [] }
        if !secondarySubtitleBitmaps.isEmpty { secondarySubtitleBitmaps = [] }
        if !secondarySubtitleStyledParts.isEmpty { secondarySubtitleStyledParts = [] }
    }
    private func refreshTracks() {
        guard let player = core else { return }
        nextPlaybackInfoSample = 0
        let subtitleTracks = player.tracks(mediaType: .subtitle)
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
                                selected: kind == .subtitle ? String(track.trackID) == subtitlePair.primary : track.isEnabled,
                                width: kind == .video && track.naturalSize.width > 0 ? Int(track.naturalSize.width) : nil,
                                height: kind == .video && track.naturalSize.height > 0 ? Int(track.naturalSize.height) : nil)
            }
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
        let nextDepth = (video as? FFmpegAssetTrack).map { Int($0.bitDepth) }.flatMap { $0 > 0 ? $0 : nil }
        if nextDepth != videoBitDepth { videoBitDepth = nextDepth }
        let audio = player.tracks(mediaType: .audio).first { $0.isEnabled }
        var info = PlaybackInfo()
        info.width = Int(presentationSize.width.rounded()); info.height = Int(presentationSize.height.rounded())
        info.videoCodec = video?.formatDescription.map(CMFormatDescriptionGetMediaSubType)
        info.hardwareDecoding = currentDecoder.contains("VideoToolbox") ? true : currentDecoder == "FFmpeg software" ? false : nil
        info.audioCodec = audio?.formatDescription.map(CMFormatDescriptionGetMediaSubType)
        info.dolbyVisionProfile = video?.dovi.map { Int($0.dv_profile) }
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
        // Bucketed so playbackInfo does not republish every second.
        info.bitrate = bitrate > 0 ? (bitrate / 100_000).rounded() * 100_000 : nil
        if info != playbackInfo { playbackInfo = info }
    }
    func thumbnail(at time: Double) async -> CGImage? {
        guard time.isFinite, time >= 0, let reader = thumbnailReader, let identity = mediaID else { return nil }
        let image = await reader.image(at: time)
        guard mediaID == identity, thumbnailReader === reader else { return nil }
        return image
    }
    func setDiscChapters(_ chapters: [KSPlaybackChapter]) {
        suppliedChapters = chapters
        if !chapters.isEmpty { self.chapters = chapters }
    }
    private static func finite(_ value: Double) -> Double { value.isFinite ? max(0, value) : 0 }
    var failureDiagnostic: String {
        let layer = core?.videoOutput?.displayLayer
        return "decoder=\(currentDecoder) ready=\(isReady) picture=\(hasPicture) everPicture=\(hasPresentedPicture) time=\(position) displayed=\(displayPosition) seeking=\(seeking) playing=\(wantsPlaying) bytes=\(bytesRead) size=\(presentationSize) layer=\(layer?.status.rawValue ?? -1) layerCode=\(layer?.error.map { ($0 as NSError).code } ?? 0)"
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
        isReady = true; refreshTracks()
        for track in tracks where track.selected && track.kind != .subtitle { defaultTracks[track.kind.rawValue] = track.id }
        sample(); renderingRevision = UUID(); onReady?()
        if wantsPlaying, !seeking { core?.play() }
    }
    func changeLoadState(player: some MediaPlayerProtocol) { if owns(player) { sample() } }
    func changeBuffering(player: some MediaPlayerProtocol, progress: Int) { if owns(player) { sample() } }
    func playBack(player: some MediaPlayerProtocol, loopCount: Int) {}
    func finish(player: some MediaPlayerProtocol, error: Error?) {
        guard owns(player) else { return }
        if error == nil { position = duration; wantsPlaying = false; paused = true; buffering = false }
        onFinish?(error)
    }
}
#endif
