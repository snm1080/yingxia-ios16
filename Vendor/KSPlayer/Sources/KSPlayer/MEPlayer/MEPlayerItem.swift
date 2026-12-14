//
//  MEPlayerItem.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import AVFoundation
import FFmpegKit
public final class MEPlayerItem: Sendable {
    private let url: URL
    private let options: KSOptions
    private let operationQueue = OperationQueue()
    private let readState = MEPlaybackReadState()
    private let packetBudget = MEPlaybackPacketBudget()
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    private let seekabilityLock = NSLock()
    private var publishedSeekable = false
    private let cacheInputIO: PlaybackInputIO
    private let cacheTimelineLock = NSLock()
    private var publishedCacheTimeline: [PlaybackCacheTimeline] = []
    private var cacheIndexCounts: [Int32: Int32] = [:]
    private var cacheIndexPoints: [Int32: [PlaybackCacheTimeline.Point]] = [:]
    private var cacheIndexTails: [Int32: (position: Int64, timestamp: Int64)] = [:]
    private var packetCacheIndexes: [Int32: PlaybackPacketCacheIndex] = [:]
    private var packetCacheChanged = false
    private var observeTransportPackets = false
    private var observeMatroskaKeyframes = false
    private var nextCacheIndexSample = 0.0
    var cacheTimeline: [PlaybackCacheTimeline] { cacheTimelineLock.withLock { publishedCacheTimeline } }
    private var outputFormatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var outputPacket: UnsafeMutablePointer<AVPacket>?
    private var streamMapping = [Int: Int]()
    private var openOperation: BlockOperation?
    private var readOperation: BlockOperation?
    private var closeOperation: BlockOperation?
    private let closeLock = NSLock()
    private var closeFinished = false
    private var closeCompletions: [() -> Void] = []
    /// Register after shutdown; completion means demux, decode and native
    /// callbacks have stopped and the old format context has been released.
    func whenClosed(_ completion: @escaping () -> Void) {
        let finished = closeLock.withLock { () -> Bool in
            if closeFinished { return true }
            closeCompletions.append(completion)
            return false
        }
        if finished { completion() }
    }
    private var seekingCompletionHandler: ((Bool) -> Void)?
    // 没有音频数据可以渲染
    private var isAudioStalled = true
    private var audioClock = KSClock()
    private let audioClockLock = NSLock()
    private var audioClockGeneration: UInt64 = 0
    private var audioClockUpdatesEnabled = true
    private var lastRenderedAudioTime: (seconds: TimeInterval, hostTime: TimeInterval)?
    /// Companion audio supplies a relative media clock; decoded video PTS stays
    /// in this input's original container epoch.
    var externalAudioClock: (() -> KSClock?)?
    var suppressEmbeddedAudio = false
    private var videoClock = KSClock()
    private var isFirst = true
    private var isSeek = false
    private var allPlayerItemTracks = [PlayerItemTrackProtocol]()
    private var maxFrameDuration = 10.0
    private var videoAudioTracks = [CapacityProtocol]()
    private var videoTrack: SyncPlayerItemTrack<VideoVTBFrame>?
    private var audioTrack: SyncPlayerItemTrack<AudioFrame>?
    private(set) var assetTracks = [FFmpegAssetTrack]()
    private var videoAdaptation: VideoAdaptationState?
    private var videoDisplayCount = UInt8(0)
    private var seekByBytes = false
    private var lastVideoDisplayTime = CACurrentMediaTime()
    public private(set) var chapters: [Chapter] = []
    public var currentPlaybackTime: TimeInterval {
        state == .seeking ? seekTime : (mainClock().time - startTime).seconds
    }

    /// 最近一帧绘制到 display layer 的 PTS——即画面上正在显示的那一帧。每次
    /// `setVideo(time:position:)` 渲染时更新；暂停 / stall 时无新帧绘制即冻结在最后一帧。
    /// 与 `currentPlaybackTime` 的差别：后者跟 audioClock，而 audioClock 在 prefill /
    /// cold-start / seek 后会瞬间被推到音频 buffer 头，跑在画面之前。
    public var displayedVideoTime: TimeInterval {
        state == .seeking ? seekTime : (videoClock.time - startTime).seconds
    }
    func relativeVideoTime(for timestamp: CMTime) -> TimeInterval { (timestamp - startTime).seconds }

    private var seekTime = TimeInterval(0)
    private var subtitlePrerollDeadline: CFTimeInterval?
    private var injectedSubtitlePackets: [Packet] = []
    private var colorProbeDeadline: TimeInterval?
    private var colorProbeIOProgress: DolbyVisionIOProgress?
    private var colorProbeGeneration: UInt64?
    private var nextInputProgressSample: TimeInterval = 0
    // Set and read only by the active native I/O call. This bounds HTTP
    // reconnects and demux probing even when bytes never yield a usable packet.
    private var liveReadDeadline: TimeInterval?
    private var colorProbePackets: [DolbyVisionProbePacket] = []
    private var colorProbePacketIndex = 0
    private var dolbyPacketPairer: DolbyVisionPacketPairer?
    private var ignoredDolbyEnhancementTrackID: Int32?
    private var inlineDolbyConverters: [Int32: DolbyVisionInlineConverter] = [:]
    private var startTime = CMTime.zero
    public private(set) var duration: TimeInterval = 0
    public var hasReachedEndOfInput: Bool { state == .finished }
    #if DEBUG
    public var renderDiagnostic: String {
        "reader=\(state) videoPackets=\(videoTrack?.packetCount ?? 0) videoFrames=\(videoTrack?.frameCount ?? 0) audioPackets=\(audioTrack?.packetCount ?? 0) audioFrames=\(audioTrack?.frameCount ?? 0) audioPTS=\(audioClockLock.withLock { audioClock.time.seconds }) videoPTS=\(videoClock.time.seconds) startPTS=\(startTime.seconds) videoFilter=\(videoTrack?.seekTime ?? -1) audioFilter=\(audioTrack?.seekTime ?? -1)"
    }
    public var subtitleDiagnostic: String {
        assetTracks.filter { $0.mediaType == .subtitle }.prefix(4).map { track in
            let frames = track.subtitle?.outputRenderQueue.search(removing: { _ in false }, where: { _ in true }) ?? []
            return "id=\(track.trackID),enabled=\(track.isEnabled),codec=\(track.codecName),frames=\(frames.count),cues=" + frames.prefix(4).map {
                "\($0.part.start)-\($0.part.end):chars=\($0.part.text?.length ?? 0)"
            }.joined(separator: "/")
        }.joined(separator: ";")
    }
    #endif
    public private(set) var fileSize: Double = 0
    public private(set) var naturalSize = CGSize.zero
    private var error: NSError? {
        didSet {
            if error != nil {
                state = .failed
            }
        }
    }

    private var state: MESourceState {
        get { readState.value }
        set {
            guard readState.set(newValue) else { return }
            switch newValue {
            case .opened:
                // Publish readiness after readThread can accept an immediate resume seek.
                break
            case .reading:
                timer.fireDate = Date.distantPast
            case .closed:
                timer.invalidate()
            case .failed:
                delegate?.sourceDidFailed(error: error)
                timer.fireDate = Date.distantFuture
            case .idle, .opening, .seeking, .paused, .finished:
                break
            }
        }
    }

    private lazy var timer: Timer = .scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
        self?.codecDidChangeCapacity()
    }

    lazy var dynamicInfo = DynamicInfo { [weak self] in
        // metadata可能会实时变化。所以把它放在DynamicInfo里面
        toDictionary(self?.formatCtx?.pointee.metadata)
    } bytesRead: { [weak self] in
        self?.cacheInputIO.bytesRead ?? 0
    } audioBitrate: { [weak self] in
        Int(8 * (self?.audioTrack?.bitrate ?? 0))
    } videoBitrate: { [weak self] in
        Int(8 * (self?.videoTrack?.bitrate ?? 0))
    }

    private static var onceInitial: Void = {
        var result = avformat_network_init()
        av_log_set_callback { ptr, level, format, args in
            guard let format else {
                return
            }
            var filterOptions: KSOptions?
            if let ptr {
                let avclass = ptr.assumingMemoryBound(to: UnsafePointer<AVClass>.self).pointee
                if avclass == avfilter_get_class() {
                    let context = ptr.assumingMemoryBound(to: AVFilterContext.self).pointee
                    if let opaque = context.graph?.pointee.opaque {
                        filterOptions = Unmanaged<KSOptions>.fromOpaque(opaque).takeUnretainedValue()
                    }
                }
            }
            // FFmpeg calls custom callbacks before applying its log threshold.
            // Demux/decoder TRACE lines are emitted for every packet/NAL: skip
            // their String/varargs formatting when nobody consumes the message.
            // idet's DEBUG output still drives automatic interlace detection.
            let parserMissing = strncmp(format, "parser not found for codec", 26) == 0
            guard level <= KSOptions.logLevel.rawValue || filterOptions?.autoDeInterlace == true || parserMissing else { return }
            var log = String(cString: format)
            let arguments: CVaListPointer? = args
            if let arguments {
                log = NSString(format: log, arguments: arguments) as String
            }
            filterOptions?.filter(log: log)
            // 找不到解码器
            if parserMissing {
                KSLog(level: .error, log)
            }
            KSLog(level: LogLevel(rawValue: level) ?? .warning, log)
        }
    }()

    weak var delegate: MEPlayerDelegate?
    public init(url: URL, options: KSOptions) {
        self.url = url
        self.options = options
        cacheInputIO = PlaybackInputIO(originalURL: url, transportURL: options.cacheIOURL ?? url, makeInput: { options.process(url: url)?.ownedInput() })
        timer.fireDate = Date.distantFuture
        operationQueue.name = "KSPlayer_" + String(describing: self).components(separatedBy: ".").last!
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .userInteractive
        _ = MEPlayerItem.onceInitial
    }

    func select(track: some MediaPlayerTrack, performSeek: Bool = true) -> Bool {
        if (track as? FFmpegAssetTrack)?.isDolbyVisionEnhancementLayer == true { return false }
        if track.isEnabled {
            return false
        }
        assetTracks.filter { $0.mediaType == track.mediaType }.forEach {
            $0.isEnabled = track === $0
        }
        guard let assetTrack = track as? FFmpegAssetTrack else {
            return false
        }
        if assetTrack.mediaType == .video {
            findBestAudio(videoTrack: assetTrack)
        } else if assetTrack.mediaType == .subtitle {
            if assetTrack.isImageSubtitle {
                if !options.isSeekImageSubtitle {
                    return false
                }
            } else {
                return false
            }
        }
        if performSeek {
            seek(time: currentPlaybackTime) { _ in }
        }
        return true
    }
}

// MARK: private functions

extension MEPlayerItem {
    private func openThread() {
        liveReadDeadline = options.isLiveStreaming ? ProcessInfo.processInfo.systemUptime + 25 : nil
        defer { liveReadDeadline = nil }
        avformat_close_input(&self.formatCtx)
        formatCtx = avformat_alloc_context()
        guard let formatCtx else {
            error = NSError(errorCode: .formatCreate)
            return
        }
        var interruptCB = AVIOInterruptCB()
        interruptCB.opaque = Unmanaged.passUnretained(self).toOpaque()
        interruptCB.callback = { ctx -> Int32 in
            guard let ctx else {
                return 0
            }
            let formatContext = Unmanaged<MEPlayerItem>.fromOpaque(ctx).takeUnretainedValue()
            switch formatContext.state {
            case .finished, .closed, .failed:
                return 1
            default:
                break
            }
            if let deadline = formatContext.subtitlePrerollDeadline, CACurrentMediaTime() >= deadline { return 1 }
            if formatContext.isColorProbeInterrupted() { return 1 }
            if let deadline = formatContext.liveReadDeadline, ProcessInfo.processInfo.systemUptime >= deadline { return 1 }
            return 0
        }
        formatCtx.pointee.interrupt_callback = interruptCB
        cacheInputIO.install(on: formatCtx)
        setHttpProxy()
        var avOptions = options.formatContextOptions.avOptions
        let urlString: String
        if url.isFileURL {
            urlString = url.path
        } else {
            urlString = url.absoluteString
        }
        let inputFormat = options.inputFormat.flatMap { av_find_input_format($0) }
        var result = avformat_open_input(&self.formatCtx, urlString, inputFormat, &avOptions)
        av_dict_free(&avOptions)
        if result == AVError.eof.code {
            state = .finished
            delegate?.sourceDidFinished()
            return
        }
        guard result == 0 else {
            error = .init(errorCode: .formatOpenInput, avErrorCode: result)
            avformat_close_input(&self.formatCtx)
            return
        }
        options.openTime = CACurrentMediaTime()
        formatCtx.pointee.flags |= AVFMT_FLAG_GENPTS
        if options.nobuffer {
            formatCtx.pointee.flags |= AVFMT_FLAG_NOBUFFER
        }
        if let probesize = options.probesize {
            formatCtx.pointee.probesize = probesize
        }
        if let maxAnalyzeDuration = options.maxAnalyzeDuration {
            formatCtx.pointee.max_analyze_duration = maxAnalyzeDuration
        }
        result = avformat_find_stream_info(formatCtx, nil)
        cacheInputIO.publishBytes()
        guard result == 0 else {
            error = .init(errorCode: .formatFindStreamInfo, avErrorCode: result)
            avformat_close_input(&self.formatCtx)
            return
        }
        // FIXME: hack, ffplay maybe should not use avio_feof() to test for the end
        formatCtx.pointee.pb?.pointee.eof_reached = 0
        let flags = formatCtx.pointee.iformat.pointee.flags
        maxFrameDuration = flags & AVFMT_TS_DISCONT == AVFMT_TS_DISCONT ? 10.0 : 3600.0
        options.findTime = CACurrentMediaTime()
        options.formatName = String(cString: formatCtx.pointee.iformat.pointee.name)
        observeTransportPackets = options.formatName == "mpegts" || options.formatName == "mpeg"
        observeMatroskaKeyframes = options.formatName.contains("matroska")
        // Average-bitrate byte estimates can miss VBR transport-stream targets
        // by minutes. Accurate mode must let the demuxer locate timestamp/keyframes.
        seekByBytes = !options.isAccurateSeek && (flags & AVFMT_NO_BYTE_SEEK == 0) && (flags & AVFMT_TS_DISCONT != 0) && options.formatName != "ogg"
        if formatCtx.pointee.start_time != Int64.min {
            startTime = CMTime(value: formatCtx.pointee.start_time, timescale: AV_TIME_BASE)
            videoClock.time = startTime
            audioClockLock.withLock { audioClock.time = startTime }
        }
        duration = TimeInterval(max(formatCtx.pointee.duration, 0)) / TimeInterval(AV_TIME_BASE)
        fileSize = Double(formatCtx.pointee.bit_rate) * duration / 8
        publishSeekability(formatCtx)
        createCodec(formatCtx: formatCtx)
        publishCacheTimeline()
        if state == .failed || state == .closed { return }
        if formatCtx.pointee.nb_chapters > 0 {
            chapters.removeAll()
            for i in 0 ..< formatCtx.pointee.nb_chapters {
                if let chapter = formatCtx.pointee.chapters[Int(i)]?.pointee {
                    let timeBase = Timebase(chapter.time_base)
                    let start = timeBase.cmtime(for: chapter.start).seconds
                    let end = timeBase.cmtime(for: chapter.end).seconds
                    let metadata = toDictionary(chapter.metadata)
                    let title = metadata["title"] ?? ""
                    chapters.append(Chapter(start: start, end: end, title: title))
                }
            }
        }

        if let outputURL = options.outputURL {
            startRecord(url: outputURL)
        }
        if videoTrack == nil, audioTrack == nil {
            error = NSError(description: "FFmpeg found no playable audio or video tracks.")
        } else {
            state = .opened
            read()
        }
    }

    func startRecord(url: URL) {
        stopRecord()
        let filename = url.isFileURL ? url.path : url.absoluteString
        var ret = avformat_alloc_output_context2(&outputFormatCtx, nil, nil, filename)
        guard let outputFormatCtx, let formatCtx else {
            KSLog(NSError(errorCode: .formatOutputCreate, avErrorCode: ret))
            return
        }
        var index = 0
        var audioIndex: Int?
        var videoIndex: Int?
        let formatName = outputFormatCtx.pointee.oformat.pointee.name.flatMap { String(cString: $0) }
        for i in 0 ..< Int(formatCtx.pointee.nb_streams) {
            if let inputStream = formatCtx.pointee.streams[i] {
                // Same NULL-codecpar hazard as FFmpegAssetTrack.init(stream:);
                // this loop also visits every stream in the container.
                guard let inputCodecpar = inputStream.pointee.codecpar else { continue }
                let codecType = inputCodecpar.pointee.codec_type
                if [AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_VIDEO, AVMEDIA_TYPE_SUBTITLE].contains(codecType) {
                    if codecType == AVMEDIA_TYPE_AUDIO {
                        if let audioIndex {
                            streamMapping[i] = audioIndex
                            continue
                        } else {
                            audioIndex = index
                        }
                    } else if codecType == AVMEDIA_TYPE_VIDEO {
                        if let videoIndex {
                            streamMapping[i] = videoIndex
                            continue
                        } else {
                            videoIndex = index
                        }
                    }
                    if let outStream = avformat_new_stream(outputFormatCtx, nil) {
                        streamMapping[i] = index
                        index += 1
                        avcodec_parameters_copy(outStream.pointee.codecpar, inputStream.pointee.codecpar)
                        if codecType == AVMEDIA_TYPE_SUBTITLE, formatName == "mp4" || formatName == "mov" {
                            outStream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_MOV_TEXT
                        }
                        if inputStream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC {
                            outStream.pointee.codecpar.pointee.codec_tag = CMFormatDescription.MediaSubType.hevc.rawValue.bigEndian
                        } else {
                            outStream.pointee.codecpar.pointee.codec_tag = 0
                        }
                    }
                }
            }
        }
        avio_open(&(outputFormatCtx.pointee.pb), filename, AVIO_FLAG_WRITE)
        ret = avformat_write_header(outputFormatCtx, nil)
        guard ret >= 0 else {
            KSLog(NSError(errorCode: .formatWriteHeader, avErrorCode: ret))
            avformat_close_input(&self.outputFormatCtx)
            return
        }
        outputPacket = av_packet_alloc()
    }

    private func createCodec(formatCtx: UnsafeMutablePointer<AVFormatContext>) {
        allPlayerItemTracks.removeAll()
        assetTracks.removeAll()
        videoAdaptation = nil
        videoTrack = nil
        audioTrack = nil
        videoAudioTracks.removeAll()
        colorProbePackets.removeAll()
        colorProbePacketIndex = 0
        dolbyPacketPairer = nil
        ignoredDolbyEnhancementTrackID = nil
        inlineDolbyConverters.removeAll()
        var colorLayerPair: DolbyVisionLayerProbe.Pair?
        var retimesDolbyMetadata = false
        // Generic/live inputs never enter this probe. Only an authored HDMV
        // program with both UHD PIDs permits a bounded RPU inspection.
        if duration > 0, options.formatName == "mpegts", DolbyVisionLayerProbe.candidate(in: formatCtx) != nil {
            colorProbeDeadline = ProcessInfo.processInfo.systemUptime + 1.0
            let probe = DolbyVisionLayerProbe.inspect(format: formatCtx, deadline: colorProbeDeadline!)
            colorProbeDeadline = nil
            colorLayerPair = probe.pair
            colorProbePackets = probe.packets
            retimesDolbyMetadata = probe.retimesMetadata
        }
        if let pair = colorLayerPair, let base = formatCtx.pointee.streams[Int(pair.baseTrackID)],
           let enhancement = formatCtx.pointee.streams[Int(pair.enhancementTrackID)],
           let parameters = base.pointee.codecpar {
            do {
                let converter = try DolbyVisionRPUConverter()
                dolbyPacketPairer = DolbyVisionPacketPairer(baseTrackID: pair.baseTrackID,
                    enhancementTrackID: pair.enhancementTrackID, baseTimebase: base.pointee.time_base,
                    enhancementTimebase: enhancement.pointee.time_base,
                    retimesMetadata: retimesDolbyMetadata,
                    convert: { try converter.convert($0) }, flush: { converter.flush() })
                try DolbyVisionConfiguration.configureP81(parameters, frameRate: base.pointee.avg_frame_rate)
                if retimesDolbyMetadata {
                    KSLog("Dolby Vision P7→P8.1: resampling 59.94 fps RPU on the original 60 fps base presentation clock.")
                }
            } catch {
                self.error = NSError(description: "杜比视界 P7 转 P8.1 初始化失败，请切换线路。")
                return
            }
        }
        // Copy font attachments before the format context can be closed. All ASS
        // tracks share the immutable Data storage; libass owns copies only for the
        // two selected renderers. Never retain arbitrary binary attachments.
        var subtitleFonts: [ASSSubtitleData.Font] = []
        var subtitleFontBytes = 0
        for index in 0 ..< Int(formatCtx.pointee.nb_streams) {
            guard let stream = formatCtx.pointee.streams[index], let parameters = stream.pointee.codecpar,
                  parameters.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
                  let bytes = parameters.pointee.extradata else { continue }
            let metadata = toDictionary(stream.pointee.metadata)
            let name = metadata["filename"] ?? "font-\(index)"
            let mime = (metadata["mimetype"] ?? "").lowercased()
            let fontExtension = ["ttf", "otf", "ttc"].contains((name as NSString).pathExtension.lowercased())
            let size = Int(parameters.pointee.extradata_size)
            guard fontExtension || mime.contains("font"), size > 0, size <= 16 * 1024 * 1024,
                  subtitleFonts.count < 64, subtitleFontBytes + size <= 32 * 1024 * 1024 else { continue }
            subtitleFonts.append(.init(name: name, data: Data(bytes: bytes, count: size)))
            subtitleFontBytes += size
        }
        assetTracks = (0 ..< Int(formatCtx.pointee.nb_streams)).compactMap { i in
            if let coreStream = formatCtx.pointee.streams[i] {
                coreStream.pointee.discard = AVDISCARD_ALL
                var inlineP7 = false
                if coreStream.pointee.index != ignoredDolbyEnhancementTrackID,
                   let parameters = coreStream.pointee.codecpar, DolbyVisionConfiguration.isProfile7(parameters.pointee) {
                    let original = parameters.pointee
                    do {
                        let converter = try DolbyVisionRPUConverter()
                        let extra = original.extradata.map { Data(bytes: $0, count: max(0, Int(original.extradata_size))) } ?? Data()
                        let annexB = VideoNALFormat.isAnnexB(extra)
                        let length = !annexB && extra.count > 21 ? Int(extra[21] & 3) + 1 : 4
                        let hdr10 = original.color_trc == AVCOL_TRC_SMPTE2084 && original.color_primaries == AVCOL_PRI_BT2020
                        inlineDolbyConverters[coreStream.pointee.index] = DolbyVisionInlineConverter(annexB: annexB,
                            lengthFieldBytes: length, allowsHDR10Base: hdr10,
                            convert: { try converter.convert($0) }, flush: { converter.flush() })
                        try DolbyVisionConfiguration.configureP81(parameters, frameRate: coreStream.pointee.avg_frame_rate)
                        inlineP7 = true
                    } catch {
                        self.error = NSError(description: "杜比视界 P7 单层转换初始化失败，请切换线路。")
                        return nil
                    }
                }
                if let assetTrack = FFmpegAssetTrack(stream: coreStream) {
                    assetTrack.isDolbyVisionEnhancementLayer = coreStream.pointee.index == colorLayerPair?.enhancementTrackID
                    assetTrack.hasDolbyVisionEnhancementLayer = coreStream.pointee.index == colorLayerPair?.baseTrackID
                    assetTrack.convertsDolbyVisionP7ToP81 = inlineP7 || (assetTrack.hasDolbyVisionEnhancementLayer && dolbyPacketPairer != nil)
                    if assetTrack.isDolbyVisionEnhancementLayer, dolbyPacketPairer != nil {
                        // The reader needs its RPU packets, never its residual
                        // pixels. Keep the demux stream while excluding UI/decode.
                        coreStream.pointee.discard = AVDISCARD_DEFAULT
                    }
                    if assetTrack.mediaType == .subtitle {
                        assetTrack.subtitleTimelineOrigin = startTime.seconds
                        if ["ass", "ssa"].contains(assetTrack.codecName.lowercased()) {
                            assetTrack.assSubtitleData.setFonts(subtitleFonts)
                        }
                        let subtitle = SyncPlayerItemTrack<SubtitleFrame>(mediaType: .subtitle, frameCapacity: 255, options: options)
                        assetTrack.subtitle = subtitle
                        allPlayerItemTracks.append(subtitle)
                    }
                    assetTrack.seekByBytes = seekByBytes
                    return assetTrack
                }
            }
            return nil
        }
        var videoIndex: Int32 = -1
        if !options.videoDisable {
            let videos = assetTracks.filter { $0.mediaType == .video && !$0.isDolbyVisionEnhancementLayer }
            let wantedStreamNb: Int32
            if !videos.isEmpty, let index = options.wantedVideo(tracks: videos), videos.indices.contains(index) {
                wantedStreamNb = videos[index].trackID
            } else if let colorLayerPair {
                // av_find_best_stream ranks packet counts, not base/enhancement
                // semantics. The exact UHD title otherwise chooses its residual.
                wantedStreamNb = colorLayerPair.baseTrackID
            } else if options.formatName.contains("matroska") {
                // MKV remuxes can mark both the main UHD picture and a
                // smaller auxiliary picture as default. Resolve that tie.
                let defaults = videos.filter(\.isDefaultVideo)
                let largest = defaults.max {
                    Int64($0.codecpar.width) * Int64($0.codecpar.height) < Int64($1.codecpar.width) * Int64($1.codecpar.height)
                }
                if defaults.count > 1, let largest,
                   defaults.filter({ $0.codecpar.width == largest.codecpar.width && $0.codecpar.height == largest.codecpar.height }).count == 1 {
                    wantedStreamNb = largest.trackID
                } else {
                    wantedStreamNb = -1
                }
            } else {
                wantedStreamNb = -1
            }
            videoIndex = av_find_best_stream(formatCtx, AVMEDIA_TYPE_VIDEO, wantedStreamNb, -1, nil, 0)
            if let first = videos.first(where: { $0.trackID == videoIndex }) {
                first.isEnabled = true
                let rotation = first.rotation
                if rotation > 0, options.autoRotate {
                    options.hardwareDecode = false
                    if abs(rotation - 90) <= 1 {
                        options.videoFilters.append("transpose=clock")
                    } else if abs(rotation - 180) <= 1 {
                        options.videoFilters.append("hflip")
                        options.videoFilters.append("vflip")
                    } else if abs(rotation - 270) <= 1 {
                        options.videoFilters.append("transpose=cclock")
                    } else if abs(rotation) > 1 {
                        options.videoFilters.append("rotate=\(rotation)*PI/180")
                    }
                }
                naturalSize = abs(rotation - 90) <= 1 || abs(rotation - 270) <= 1 ? first.naturalSize.reverse : first.naturalSize
                options.process(assetTrack: first)
                let frameCapacity = options.videoFrameMaxCount(fps: first.nominalFrameRate, naturalSize: naturalSize, isLive: duration == 0)
                let track = options.syncDecodeVideo ? SyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: frameCapacity, options: options) : AsyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: frameCapacity, options: options)
                track.delegate = self
                track.packetCapacityChanged = { [weak self] in self?.packetBudget.wake() }
                track.onVideoFrameDecoded = { [weak self] seconds in self?.recordDecodedVideoFrame(seconds: seconds) }
                if let asyncVideoTrack = track as? AsyncPlayerItemTrack<VideoVTBFrame>,
                   !options.isLiveStreaming, dolbyPacketPairer == nil, inlineDolbyConverters.isEmpty {
                    asyncVideoTrack.decodeCatchUpClock = { [weak self] in
                        guard let self,
                              self.state == .reading,
                              !self.isFirst,
                              !self.isSeek,
                              !self.options.isLoopPlay,
                              self.options.loopRange == nil
                        else { return nil }
                        let clockSeconds: TimeInterval?
                        if let external = self.externalAudioClock?() {
                            clockSeconds = external.shifted(by: self.startTime.seconds).getTime()
                        } else if !self.isAudioStalled {
                            clockSeconds = self.audioClockLock.withLock {
                                self.audioClockUpdatesEnabled && self.lastRenderedAudioTime != nil
                                    ? self.audioClock.getTime() : nil
                            }
                        } else {
                            clockSeconds = nil
                        }
                        guard let clockSeconds else { return nil }
                        let desire = clockSeconds - self.options.videoDelay
                        return desire.isFinite ? desire : nil
                    }
                    asyncVideoTrack.onDroppedPackets = { [weak self] count in
                        guard let self, count > 0 else { return }
                        self.dynamicInfo.droppedVideoPacketCount &+= UInt32(count)
                    }
                }
                allPlayerItemTracks.append(track)
                videoTrack = track
                if first.codecpar.codec_id != AV_CODEC_ID_MJPEG {
                    videoAudioTracks.append(track)
                }
                let bitRates = videos.map(\.bitRate).filter {
                    $0 > 0
                }
                // Matroska BPS describes tracks in the same physical file,
                // including auxiliary layers. Switching cannot save bandwidth.
                if bitRates.count > 1, options.videoAdaptable, !first.hasDolbyVisionEnhancementLayer,
                   !options.formatName.contains("matroska") {
                    let bitRateState = VideoAdaptationState.BitRateState(bitRate: first.bitRate, time: CACurrentMediaTime())
                    videoAdaptation = VideoAdaptationState(bitRates: bitRates.sorted(by: <), duration: duration, fps: first.nominalFrameRate, bitRateStates: [bitRateState])
                }
            }
        }

        let audios = assetTracks.filter { $0.mediaType == .audio }
        let wantedStreamNb: Int32
        if !audios.isEmpty, let index = options.wantedAudio(tracks: audios) {
            wantedStreamNb = audios[index].trackID
        } else {
            wantedStreamNb = -1
        }
        let index = av_find_best_stream(formatCtx, AVMEDIA_TYPE_AUDIO, wantedStreamNb, videoIndex, nil, 0)
        if !options.audioDisable, !suppressEmbeddedAudio, let first = audios.first(where: {
            index > 0 ? $0.trackID == index : true
        }), first.codecpar.codec_id != AV_CODEC_ID_NONE {
            first.isEnabled = true
            options.process(assetTrack: first)
            // 音频要比较所有的音轨，因为truehd的fps是1200，跟其他的音轨差距太大了
            let fps = audios.map(\.nominalFrameRate).max() ?? 44
            let frameCapacity = options.audioFrameMaxCount(fps: fps, channelCount: Int(first.audioDescriptor?.audioFormat.channelCount ?? 2))
            let track = options.syncDecodeAudio ? SyncPlayerItemTrack<AudioFrame>(mediaType: .audio, frameCapacity: frameCapacity, options: options) : AsyncPlayerItemTrack<AudioFrame>(mediaType: .audio, frameCapacity: frameCapacity, options: options)
            track.delegate = self
            track.packetCapacityChanged = { [weak self] in self?.packetBudget.wake() }
            allPlayerItemTracks.append(track)
            audioTrack = track
            videoAudioTracks.append(track)
            isAudioStalled = false
        }
    }

    private func read() {
        readOperation = BlockOperation { [weak self] in
            guard let self else { return }
            Thread.current.name = (self.operationQueue.name ?? "") + "_read"
            Thread.current.stackSize = KSOptions.stackSize
            self.readThread()
        }
        readOperation?.queuePriority = .veryHigh
        readOperation?.qualityOfService = .userInteractive
        if let readOperation {
            operationQueue.addOperation(readOperation)
        }
    }

    private func readThread() {
        let notifyReady = state == .opened
        if state == .opened {
            if options.startPlayTime > 0 {
                colorProbePackets.removeAll(); colorProbePacketIndex = 0
                dolbyPacketPairer?.reset()
                inlineDolbyConverters.values.forEach { $0.reset() }
                let timestamp = startTime + CMTime(seconds: options.startPlayTime)
                let flags = seekByBytes ? AVSEEK_FLAG_BYTE : 0
                let seekStartTime = CACurrentMediaTime()
                let result = seekIndexedDolbyInput(at: options.startPlayTime)
                    ?? avformat_seek_file(formatCtx, -1, Int64.min, timestamp.value, Int64.max, flags)
                if result >= 0, dolbyPacketPairer != nil || !inlineDolbyConverters.isEmpty {
                    let anchor: Int64?
                    do { anchor = try warmDolbyMetadata(at: options.startPlayTime) }
                    catch {
                        if state == .closed { return }
                        KSLog(level: .error, "Dolby Vision resume metadata: \(error)")
                        options.onDolbyDiagnostic?("stage=resume-result reason=\(error)")
                        self.error = NSError(description: "杜比视界 P8.1 续播元数据恢复失败，请从头播放或切换线路。")
                        return
                    }
                    let restored = anchor.map { restoreDolbySeekPosition($0) }
                        ?? avformat_seek_file(formatCtx, -1, Int64.min, timestamp.value, Int64.max, flags)
                    guard restored >= 0 else {
                        if state == .closed { return }
                        self.error = NSError(description: "杜比视界续播输入位置恢复失败，请重新播放。")
                        return
                    }
                    if anchor != nil {
                        // Decode the preceding keyframe before publishing audio
                        // or video at the saved resume time.
                        videoTrack?.seekTime = timestamp.seconds
                        audioTrack?.seekTime = timestamp.seconds
                    }
                }
                audioClockLock.withLock { audioClock.time = timestamp }
                videoClock.time = timestamp
                KSLog("start PlayTime: \(timestamp.seconds) spend Time: \(CACurrentMediaTime() - seekStartTime)")
            }
            state = .reading
        }
        allPlayerItemTracks.forEach { $0.decode() }
        if notifyReady, state == .reading { delegate?.sourceDidOpened() }
        while [MESourceState.paused, .seeking, .reading].contains(state) {
            readState.waitWhilePaused()
            if state == .seeking {
                colorProbePackets.removeAll(); colorProbePacketIndex = 0
                dolbyPacketPairer?.reset()
                inlineDolbyConverters.values.forEach { $0.reset() }
                var request: (TimeInterval, UInt64)?
                guard readState.transition(from: .seeking, to: .seeking, preparing: {
                    request = (self.seekTime, self.audioClockLock.withLock { self.audioClockGeneration })
                }), let (seekToTime, clockGeneration) = request else { continue }
                // Cover the initial native timestamp search as well as the
                // Dolby primer. A newer gesture must cancel both phases.
                colorProbeGeneration = clockGeneration
                defer { colorProbeGeneration = nil }
                // A superseded title read returned ECANCELED. Clear only this
                // transient AVIO state on the demux thread before the next seek.
                if cacheInputIO.hasCustomInput, let io = formatCtx?.pointee.pb, io.pointee.error == -ECANCELED {
                    io.pointee.error = 0
                    io.pointee.eof_reached = 0
                }
                injectedSubtitlePackets = []
                let subtitlePreroll = readSubtitlePreroll(at: seekToTime)
                let time = mainClock().time
                var increase = Int64(seekToTime + startTime.seconds - time.seconds)
                var seekFlags = options.seekFlags
                let timeStamp: Int64
                if seekByBytes {
                    seekFlags |= AVSEEK_FLAG_BYTE
                    if let bitRate = formatCtx?.pointee.bit_rate {
                        increase = increase * bitRate / 8
                    } else {
                        increase *= 180_000
                    }
                    var position = Int64(-1)
                    if position < 0 {
                        position = videoClock.position
                    }
                    if position < 0 {
                        position = audioClockLock.withLock { audioClock.position }
                    }
                    if position < 0 {
                        position = avio_tell(formatCtx?.pointee.pb)
                    }
                    timeStamp = position + increase
                } else {
                    // Convert the complete absolute target once. Separately
                    // truncating current and delta seconds lost up to two seconds.
                    timeStamp = Int64(((seekToTime + startTime.seconds) * Double(AV_TIME_BASE)).rounded())
                    increase = timeStamp - Int64((time.seconds * Double(AV_TIME_BASE)).rounded())
                }
                // seek_file clears BACKWARD and derives direction from bounds.
                // Accurate seeking must decode forward from a preceding keyframe,
                // never jump to the next HLS segment/keyframe after the target.
                let seekMin = options.isAccurateSeek ? Int64.min : (increase > 0 ? timeStamp - increase + 2 : Int64.min)
                let seekMax = options.isAccurateSeek ? timeStamp : (increase < 0 ? timeStamp - increase - 2 : Int64.max)
                // can not seek to key frame
                let seekStartTime = CACurrentMediaTime()
                var result = seekIndexedDolbyInput(at: seekToTime)
                    ?? avformat_seek_file(formatCtx, -1, seekMin, timeStamp, seekMax, seekFlags)
                if state == .closed { return }
                if audioClockLock.withLock({ audioClockGeneration != clockGeneration }) { continue }
//                var result = av_seek_frame(formatCtx, -1, timeStamp, seekFlags)
                // When seeking before the beginning of the file, and seeking fails,
                // try again without the backwards flag to make it seek to the
                // beginning.
                if result < 0, seekFlags & AVSEEK_FLAG_BACKWARD == AVSEEK_FLAG_BACKWARD {
                    KSLog("seek to \(seekToTime) failed. seekFlags remove BACKWARD")
                    options.seekFlags &= ~AVSEEK_FLAG_BACKWARD
                    seekFlags &= ~AVSEEK_FLAG_BACKWARD
                    result = avformat_seek_file(formatCtx, -1, seekMin, timeStamp, seekMax, seekFlags)
                }
                if result >= 0, dolbyPacketPairer != nil || !inlineDolbyConverters.isEmpty {
                    let anchor: Int64?
                    do {
                        anchor = try warmDolbyMetadata(at: seekToTime) {
                            self.state == .seeking && self.seekTime == seekToTime
                                && self.audioClockLock.withLock { self.audioClockGeneration == clockGeneration }
                        }
                    } catch {
                        if state == .closed { return }
                        if seekToTime != seekTime || audioClockLock.withLock({ audioClockGeneration != clockGeneration }) {
                            continue
                        }
                        KSLog(level: .error, "Dolby Vision seek metadata: \(error)")
                        options.onDolbyDiagnostic?("stage=seek-result reason=\(error)")
                        self.error = NSError(description: "杜比视界 P8.1 跳转元数据恢复失败，请从头播放或切换线路。")
                        return
                    }
                    if seekToTime != seekTime || audioClockLock.withLock({ audioClockGeneration != clockGeneration }) {
                        continue
                    }
                    result = anchor.map { restoreDolbySeekPosition($0) }
                        ?? avformat_seek_file(formatCtx, -1, seekMin, timeStamp, seekMax, seekFlags)
                    if result < 0 {
                        if state == .closed { return }
                        if seekToTime != seekTime || audioClockLock.withLock({ audioClockGeneration != clockGeneration }) {
                            continue
                        }
                        self.error = NSError(description: "杜比视界跳转输入位置恢复失败，请重新播放。")
                        return
                    }
                }
                KSLog("seek to \(seekToTime) spend Time: \(CACurrentMediaTime() - seekStartTime)")
                if state == .closed {
                    break
                }
                if seekToTime != seekTime || audioClockLock.withLock({ audioClockGeneration != clockGeneration }) {
                    continue
                }
                isSeek = true
                assetTracks.forEach { $0.assSubtitleData.resetEvents() }
                allPlayerItemTracks.forEach { $0.seek(time: seekToTime + startTime.seconds) }
                if result >= 0 {
                    injectedSubtitlePackets = subtitlePreroll
                    for packet in subtitlePreroll { packet.assetTrack.subtitle?.putPacket(packet: packet) }
                }
                let seekClockTime = CMTime(seconds: seekToTime, preferredTimescale: time.timescale) + startTime
                var completion: ((Bool) -> Void)?
                // A new seek/close can arrive while tracks release old output.
                // Commit only this request under the same short gate used by
                // seek acceptance. Native drains and track work stay outside it.
                guard readState.transition(from: .seeking, to: .reading, when: {
                    self.seekTime == seekToTime && self.audioClockLock.withLock { self.audioClockGeneration == clockGeneration }
                }, preparing: {
                    completion = self.seekingCompletionHandler
                    self.seekingCompletionHandler = nil
                    self.audioClockLock.withLock { self.audioClock.time = seekClockTime }
                    self.videoClock.time = seekClockTime
                }) else { continue }
                timer.fireDate = Date.distantPast
                let succeeded = result >= 0
                DispatchQueue.main.async {
                    guard self.state != .closed, self.state != .failed,
                          self.audioClockLock.withLock({ self.audioClockGeneration == clockGeneration }) else { return }
                    // KSMEPlayer flushes the old audio output during completion.
                    // Keep audio callbacks disabled until that flush has happened,
                    // and only the current seek generation may re-enable them.
                    completion?(succeeded)
                    self.finishAudioClockSeek(time: seekClockTime, generation: clockGeneration)
                }
            } else if state == .reading {
                readNextPacket()
            }
        }
    }

    private func isColorProbeInterrupted() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextInputProgressSample {
            nextInputProgressSample = now + 0.25
            // Native seeks/probes may transfer UHD data without returning a
            // playback packet. Publish on this owning thread; UI reads scalars.
            cacheInputIO.publishBytes()
        }
        if let generation = colorProbeGeneration,
           audioClockLock.withLock({ audioClockGeneration != generation }) { return true }
        guard var deadline = colorProbeDeadline else { return false }
        if let progress = colorProbeIOProgress {
            deadline = progress.deadline(now: now, bytesRead: formatCtx?.pointee.pb?.pointee.bytes_read ?? 0)
            colorProbeDeadline = deadline
        }
        return now >= deadline
    }

    /// Start the source RPU parser from a preceding keyframe before restoring
    /// the requested demux position. Output RPUs are full/uncompressed, so the
    /// native decoder never receives a reference to the previous seek epoch.
    private func warmDolbyMetadata(at target: TimeInterval, isCurrent: () -> Bool = { true }) throws -> Int64? {
        if dolbyPacketPairer == nil {
            try warmInlineDolbyMetadata(at: target)
            return nil
        }
        guard let pairer = dolbyPacketPairer, let formatCtx,
              let enhancement = formatCtx.pointee.streams[Int(pairer.enhancementTrackID)],
              let base = formatCtx.pointee.streams[Int(pairer.baseTrackID)] else { return nil }
        if target <= 0 { return 0 }
        let timebase = enhancement.pointee.time_base
        let baseTimebase = base.pointee.time_base
        guard timebase.num > 0, timebase.den > 0, baseTimebase.num > 0, baseTimebase.den > 0 else {
            throw DolbyVisionPacketPairer.Failure.invalidTimestamp
        }
        // Finite work/byte caps bound normal reads; this overall ceiling
        // also stops an input that keeps delivering tiny packets forever.
        let probeStarted = ProcessInfo.processInfo.systemUptime
        let initialIOBytes = formatCtx.pointee.pb?.pointee.bytes_read ?? 0
        let progress = DolbyVisionIOProgress(now: probeStarted, bytesRead: initialIOBytes)
        colorProbeIOProgress = progress
        let enclosingGeneration = colorProbeGeneration
        colorProbeGeneration = enclosingGeneration ?? audioClockLock.withLock { audioClockGeneration }
        let totalProbeDeadline = progress.totalDeadline
        func deadline(_ interval: TimeInterval) -> TimeInterval {
            // The disc source allows eight seconds for a silent CDN request.
            // Its loopback AVIO cannot show bytes until a validated page is
            // available. Do not abort that legitimate request after 2–4s.
            progress.beginRead(idleInterval: max(10, interval), now: ProcessInfo.processInfo.systemUptime,
                bytesRead: formatCtx.pointee.pb?.pointee.bytes_read ?? 0)
        }
        var phase = "anchor", nativeStatus: Int32 = 0
        var count = 0, bytes = 0
        colorProbeDeadline = deadline(3)
        var seeded = false
        defer {
            options.onDolbyDiagnostic?("stage=\(phase) result=\(seeded ? "ready" : "failed") target=\(target) status=\(nativeStatus) packets=\(count) packetBytes=\(bytes) ioBytes=\(max(0, (formatCtx.pointee.pb?.pointee.bytes_read ?? initialIOBytes) - initialIOBytes)) elapsed=\(ProcessInfo.processInfo.systemUptime - probeStarted)")
            colorProbeDeadline = nil
            colorProbeIOProgress = nil
            colorProbeGeneration = enclosingGeneration
            if !seeded { pairer.discardQueuedPackets() }
        }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let packet else { throw DolbyVisionPacketPairer.Failure.allocation }
        let baseTicksPerSecond = Double(baseTimebase.den) / Double(baseTimebase.num)
        let absoluteTarget = target + startTime.seconds
        let targetTicks = Int64((absoluteTarget * baseTicksPerSecond).rounded())
        var anchor: (pts: Int64, dts: Int64, position: Int64)?
        var previousStart: Int64?
        // MPEG-TS indexes can report an inter picture as a seek point. Find
        // the actual preceding random-access NAL before priming its metadata.
        for lead in [0.0, 1.5, 3.0] {
            guard isCurrent() else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < totalProbeDeadline else { throw DolbyVisionPacketPairer.Failure.missingRPU }
            if lead > 0 {
                let start = Int64((max(startTime.seconds, absoluteTarget - lead) * baseTicksPerSecond).rounded())
                if start == previousStart { break }
                previousStart = start
                // A failed positioning attempt can consume its idle window.
                // Every retry starts fresh, within the same overall ceiling.
                colorProbeDeadline = deadline(3)
                nativeStatus = seekIndexedDolbyInput(at: max(0, target - lead))
                    ?? avformat_seek_file(formatCtx, pairer.baseTrackID, Int64.min, start, start, AVSEEK_FLAG_BACKWARD)
                guard nativeStatus >= 0 else { continue }
            }
            let maximumPackets = lead == 0 ? 512 : 6144
            let maximumBytes = (lead == 0 ? 4 : 32) * 1024 * 1024
            while count < maximumPackets, bytes < maximumBytes,
                  ProcessInfo.processInfo.systemUptime < (colorProbeDeadline ?? 0) {
                guard isCurrent() else { throw CancellationError() }
                nativeStatus = av_read_frame(formatCtx, packet)
                guard nativeStatus >= 0 else { break }
                // Bound a stalled read, not the total time to receive a
                // bounded UHD window over a slower but progressing link.
                colorProbeDeadline = deadline(3)
                defer { av_packet_unref(packet) }
                let value = packet.pointee
                count += 1; bytes += max(0, Int(value.size))
                guard value.stream_index == pairer.baseTrackID else { continue }
                let presentation = value.pts != .min ? value.pts : value.dts
                let decoding = value.dts != .min ? value.dts : value.pts
                if decoding != .min, decoding > targetTicks { break }
                if presentation != .min, presentation <= targetTicks, value.pos >= 0,
                   isDolbyRandomAccessPacket(value) {
                    anchor = (value.pts, value.dts, value.pos)
                    // This is already a valid preceding decode start. Reading
                    // onward just to find a newer IDR can consume tens of MB
                    // on a UHD disc; the output seek bound clips pre-target
                    // pictures after decoding from this point.
                    break
                }
                if lead == 0 { break }
            }
            if anchor != nil { break }
        }
        guard let anchor else { throw DolbyVisionPacketPairer.Failure.invalidTimestamp }
        let firstPTS = anchor.pts, firstDTS = anchor.dts
        let timestamp = firstDTS != .min ? firstDTS : firstPTS
        let firstSeconds = Double(timestamp) / baseTicksPerSecond
        // The matching EL often immediately follows the base random-access
        // AU and carries an independent RPU. Try that existing forward read
        // position before seeking backward and rereading a UHD GOP. A prior
        // EL or unresolved reference still uses the bounded primer below.
        phase = "metadata-adjacent"
        colorProbeDeadline = deadline(2)
        count = 0; bytes = 0
        // Different BL/EL reorder depths can place metadata for a later
        // retimed base picture physically before this base access point.
        // Those streams must recover the earlier EL window below.
        while !pairer.retimesMetadata, count < 512, bytes < 4 * 1024 * 1024,
              ProcessInfo.processInfo.systemUptime < (colorProbeDeadline ?? 0) {
            guard isCurrent() else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < totalProbeDeadline else { throw DolbyVisionPacketPairer.Failure.missingRPU }
            nativeStatus = av_read_frame(formatCtx, packet)
            guard nativeStatus >= 0 else { break }
            colorProbeDeadline = deadline(2)
            defer { av_packet_unref(packet) }
            count += 1; bytes += max(0, Int(packet.pointee.size))
            guard packet.pointee.stream_index == pairer.enhancementTrackID else { continue }
            do {
                let matchesPTS = firstPTS != .min && packet.pointee.pts != .min
                    && av_compare_ts(firstPTS, baseTimebase, packet.pointee.pts, timebase) == 0
                let matchesDTS = (firstPTS == .min || packet.pointee.pts == .min)
                    && firstDTS != .min && packet.pointee.dts != .min
                    && av_compare_ts(firstDTS, baseTimebase, packet.pointee.dts, timebase) == 0
                guard matchesPTS || matchesDTS else { break }
                try pairer.seedFirstMetadata(packet: packet)
                seeded = true
                return anchor.position
            } catch { break }
        }
        pairer.reset()
        colorProbeDeadline = deadline(4)
        count = 0; bytes = 0
        // A five-second window of UHD transport packets can exhaust the
        // read budget before reaching the first AU. Try nearby metadata
        // first, then look farther back if an earlier RPU is required.
        var previousProbeTime: Int64?
        var failure: Error = DolbyVisionPacketPairer.Failure.missingRPU
        for lead in [0.0, 1.0, 5.0] {
            guard isCurrent() else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < totalProbeDeadline else { throw DolbyVisionPacketPairer.Failure.missingRPU }
            let probeTime = Int64(max(startTime.seconds, firstSeconds - lead) * Double(timebase.den) / Double(timebase.num))
            if probeTime == previousProbeTime { break }
            let isFallback = lead == 5.0
            if previousProbeTime != nil {
                pairer.reset()
                colorProbeDeadline = deadline(2)
                count = 0; bytes = 0
            }
            phase = isFallback ? "metadata-far" : "metadata-near"
            colorProbeDeadline = deadline(isFallback ? 2 : 4)
            let indexed = seekIndexedDolbyInput(at: max(0, firstSeconds - lead - startTime.seconds))
            // CLPI already selects the preceding access point. Backing up a
            // second before applying that index can skip an extra UHD GOP and
            // exhaust the bounded metadata scan. Try the nearest index first.
            if lead == 0 {
                guard let indexed else { continue }
                nativeStatus = indexed
            } else {
                nativeStatus = indexed
                    ?? avformat_seek_file(formatCtx, pairer.enhancementTrackID, Int64.min, probeTime, probeTime, AVSEEK_FLAG_BACKWARD)
            }
            previousProbeTime = probeTime
            guard nativeStatus >= 0 else {
                failure = DolbyVisionPacketPairer.Failure.invalidTimestamp
                continue
            }
            let maximumPackets = isFallback ? 4096 : 2048
            let maximumBytes = 32 * 1024 * 1024
            while count < maximumPackets, bytes < maximumBytes,
                  ProcessInfo.processInfo.systemUptime < (colorProbeDeadline ?? 0) {
                guard isCurrent() else { throw CancellationError() }
                nativeStatus = av_read_frame(formatCtx, packet)
                guard nativeStatus >= 0 else { break }
                colorProbeDeadline = deadline(isFallback ? 2 : 4)
                defer { av_packet_unref(packet) }
                count += 1; bytes += max(0, Int(packet.pointee.size))
                guard packet.pointee.stream_index == pairer.enhancementTrackID else { continue }
                if pairer.retimesMetadata {
                    do {
                        if try pairer.primeRetimedMetadata(packet: packet, firstPTS: firstPTS, firstDTS: firstDTS) {
                            seeded = true
                            return anchor.position
                        }
                    } catch { failure = error }
                    continue
                }
                let matchesPTS = firstPTS != .min && packet.pointee.pts != .min
                    && av_compare_ts(firstPTS, base.pointee.time_base, packet.pointee.pts, timebase) == 0
                let matchesDTS = (firstPTS == .min || packet.pointee.pts == .min)
                    && firstDTS != .min && packet.pointee.dts != .min
                    && av_compare_ts(firstDTS, base.pointee.time_base, packet.pointee.dts, timebase) == 0
                if matchesPTS || matchesDTS {
                    // A generic TS seek can begin at the base after its EL
                    // was physically passed. Retain this exact converted RPU
                    // to pair after restore, and skip one identical reread.
                    do {
                        try pairer.seedFirstMetadata(packet: packet)
                        seeded = true
                        return anchor.position
                    } catch {
                        failure = error
                    }
                    break
                }
                // An arbitrary prior keyframe can begin with an unresolved
                // previous reference; a later full source RPU restores it.
                do { _ = try pairer.warmMetadata(packet: packet) }
                catch { }
            }
        }
        options.onDolbyDiagnostic?("stage=\(phase) reason=\(failure)")
        throw failure
    }

    private func isDolbyRandomAccessPacket(_ packet: AVPacket) -> Bool {
        guard packet.flags & AV_PKT_FLAG_KEY != 0, packet.flags & AV_PKT_FLAG_CORRUPT == 0,
              packet.size > 0, let data = packet.data else { return false }
        return VideoNALFormat.startsWithHEVCRandomAccessPicture(Data(bytesNoCopy: data, count: Int(packet.size), deallocator: .none))
    }

    private func seekIndexedDolbyInput(at time: TimeInterval) -> Int32? {
        guard dolbyPacketPairer != nil, time.isFinite, time >= 0,
              let lookup = options.dolbySeekPosition else { return nil }
        if isColorProbeInterrupted() { return AVError.exit.code }
        let started = ProcessInfo.processInfo.systemUptime
        let generation = colorProbeGeneration ?? audioClockLock.withLock { audioClockGeneration }
        let position = lookup(time + startTime.seconds) { [weak self] in
            guard let self else { return false }
            return self.audioClockLock.withLock { self.audioClockGeneration == generation }
        }
        if isColorProbeInterrupted() { return AVError.exit.code }
        guard let position, position >= 0 else {
            options.onDolbyDiagnostic?("stage=disc-index target=\(time) result=unavailable elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
            return nil
        }
        let result = av_seek_frame(formatCtx, -1, position, AVSEEK_FLAG_BYTE)
        let exact = result >= 0 && avio_tell(formatCtx?.pointee.pb) == position
        options.onDolbyDiagnostic?("stage=disc-index target=\(time) position=\(position) result=\(exact ? "ready" : "fallback") elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
        // An unavailable/invalid byte hint leaves the generic timestamp path
        // available. Packet probing still validates the actual RAP and RPU.
        return exact ? 0 : nil
    }

    private func restoreDolbySeekPosition(_ position: Int64) -> Int32 {
        let started = ProcessInfo.processInfo.systemUptime
        let result = av_seek_frame(formatCtx, -1, position, AVSEEK_FLAG_BYTE)
        let status = result < 0 ? result : avio_tell(formatCtx?.pointee.pb) == position ? 0 : AVError.invalidData.code
        options.onDolbyDiagnostic?("stage=restore status=\(status) elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
        return status
    }

    /// Inline P7 can reference an earlier RPU even on a video keyframe.
    /// Rebuild source references in decode order, retain the exact first
    /// converted AU, then let the caller restore its original demux seek.
    private func warmInlineDolbyMetadata(at target: TimeInterval) throws {
        guard target > 0, let formatCtx,
              let track = assetTracks.first(where: { $0.mediaType == .video && $0.isEnabled }),
              let converter = inlineDolbyConverters[track.trackID],
              let stream = formatCtx.pointee.streams[Int(track.trackID)] else { return }
        let timebase = stream.pointee.time_base
        guard timebase.num > 0, timebase.den > 0 else { throw DolbyVisionPacketPairer.Failure.invalidTimestamp }
        colorProbeDeadline = ProcessInfo.processInfo.systemUptime + 2
        defer { colorProbeDeadline = nil }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        guard let packet else { throw DolbyVisionPacketPairer.Failure.allocation }
        var firstPTS = Int64.min, firstDTS = Int64.min, firstPos = Int64(-1)
        var firstData = Data(), count = 0, bytes = 0
        while count < 512, bytes < 4 * 1024 * 1024, ProcessInfo.processInfo.systemUptime < (colorProbeDeadline ?? 0) {
            guard av_read_frame(formatCtx, packet) >= 0 else { break }
            count += 1; bytes += max(0, Int(packet.pointee.size))
            if packet.pointee.stream_index == track.trackID, packet.pointee.size > 0, let source = packet.pointee.data {
                firstPTS = packet.pointee.pts; firstDTS = packet.pointee.dts; firstPos = packet.pointee.pos
                guard firstPTS != .min || firstDTS != .min else {
                    throw DolbyVisionPacketPairer.Failure.invalidTimestamp
                }
                // A full RPU already carries this AU's mapping and color metadata.
                // Only a reference RPU needs an earlier cluster from the CDN.
                if (try? converter.seedFirst(packet: packet)) != nil { return }
                converter.reset()
                firstData = Data(bytes: source, count: Int(packet.pointee.size))
                av_packet_unref(packet)
                break
            }
            av_packet_unref(packet)
        }
        let time = firstDTS != .min ? firstDTS : firstPTS
        guard time != .min else { throw DolbyVisionPacketPairer.Failure.invalidTimestamp }
        let seconds = Double(time) * Double(timebase.num) / Double(timebase.den)
        let before = Int64(max(startTime.seconds, seconds - 5) * Double(timebase.den) / Double(timebase.num))
        guard avformat_seek_file(formatCtx, track.trackID, Int64.min, before, before, AVSEEK_FLAG_BACKWARD) >= 0 else {
            throw DolbyVisionPacketPairer.Failure.invalidTimestamp
        }
        while count < 4096, bytes < 32 * 1024 * 1024, ProcessInfo.processInfo.systemUptime < (colorProbeDeadline ?? 0) {
            guard av_read_frame(formatCtx, packet) >= 0 else { break }
            count += 1; bytes += max(0, Int(packet.pointee.size))
            if packet.pointee.stream_index == track.trackID, packet.pointee.size > 0, let source = packet.pointee.data {
                let ptsMatch = firstPTS != .min && packet.pointee.pts == firstPTS
                let dtsMatch = (firstPTS == .min || packet.pointee.pts == .min) && packet.pointee.dts == firstDTS
                let positionMatch = firstPos < 0 || packet.pointee.pos < 0 || packet.pointee.pos == firstPos
                if (ptsMatch || dtsMatch), positionMatch,
                   Data(bytes: source, count: Int(packet.pointee.size)) == firstData {
                    try converter.seedFirst(packet: packet)
                    av_packet_unref(packet)
                    return
                }
                // An unresolved reference at the arbitrary prior keyframe can
                // recover at the next source full RPU. Never output probe AUs.
                do { try converter.warm(packet: packet) } catch { }
            }
            av_packet_unref(packet)
        }
        throw DolbyVisionPacketPairer.Failure.missingRPU
    }

    /// Matroska's video-index seek skips long subtitle cues beginning in an
    /// earlier cluster. Fetch only the selected cue through its subtitle index,
    /// then let the ordinary video seek restore the demuxer. No A/V pre-roll is
    /// decoded or queued here, and all reads share the existing authenticated IO.
    private func readSubtitlePreroll(at target: TimeInterval) -> [Packet] {
        let requestedTrackIDs = options.subtitlePrerollTrackIDs
        guard options.isAccurateSeek, options.formatName.contains("matroska"),
              !requestedTrackIDs.isEmpty, let formatCtx else { return [] }
        let selected = assetTracks.filter {
            $0.mediaType == .subtitle && !$0.isImageSubtitle && requestedTrackIDs.contains($0.trackID)
        }.prefix(2)
        let absoluteTarget = target + startTime.seconds
        var packets: [Packet] = [], bytes = 0, attempts = 0
        let deadline = CACurrentMediaTime() + 2
        defer { subtitlePrerollDeadline = nil }
        func current() -> Bool { state == .seeking && seekTime == target }
        func samePacket(_ lhs: Packet, _ rhs: Packet) -> Bool {
            guard let first = lhs.corePacket?.pointee, let second = rhs.corePacket?.pointee,
                  first.stream_index == second.stream_index, first.pts == second.pts, first.dts == second.dts,
                  first.pos == second.pos, first.duration == second.duration, first.size == second.size,
                  first.size > 0, let left = first.data, let right = second.data else { return false }
            return memcmp(left, right, Int(first.size)) == 0
        }
        for (offset, track) in selected.enumerated() {
            let now = CACurrentMediaTime(), remaining = selected.count - offset
            guard current(), attempts < 512, bytes < 4 * 1024 * 1024, now < deadline else { break }
            let maxAttempts = attempts + (512 - attempts) / remaining
            let maxBytes = bytes + (4 * 1024 * 1024 - bytes) / remaining
            let trackDeadline = now + (deadline - now) / Double(remaining)
            subtitlePrerollDeadline = trackDeadline
            guard let stream = formatCtx.pointee.streams[Int(track.trackID)],
                  avformat_index_get_entries_count(stream) > 0 else { continue }
            let codec = stream.pointee.codecpar.pointee.codec_id
            let layered = codec == AV_CODEC_ID_ASS || codec == AV_CODEC_ID_SSA
            let timestamp = Int64((absoluteTarget * Double(track.timebase.den) / Double(track.timebase.num)).rounded())
            var visited = Set<Int64>()
            var position = timestamp
            repeat {
                guard current(), attempts < maxAttempts, bytes < maxBytes, CACurrentMediaTime() < trackDeadline,
                      avformat_seek_file(formatCtx, track.trackID, Int64.min, position, position, AVSEEK_FLAG_BACKWARD) >= 0 else { break }
                var anchor = position
                if layered {
                    let index = av_index_search_timestamp(stream, position, AVSEEK_FLAG_BACKWARD)
                    if index >= 0, let entry = avformat_index_get_entry(stream, index) { anchor = entry.pointee.timestamp }
                }
                guard visited.insert(anchor).inserted else { break }
                while current(), attempts < maxAttempts, bytes < maxBytes, CACurrentMediaTime() < trackDeadline {
                    let packet = Packet()
                    guard let native = packet.corePacket, av_read_frame(formatCtx, native) >= 0 else { break }
                    attempts += 1
                    let size = max(0, Int(native.pointee.size))
                    guard size <= maxBytes - bytes else { bytes = maxBytes; break }
                    bytes += size
                    guard native.pointee.stream_index == track.trackID else { continue }
                    packet.assetTrack = track
                    let start = packet.seconds, duration = track.timebase.cmtime(for: packet.duration).seconds
                    if start <= absoluteTarget, duration > 0, start + duration >= absoluteTarget,
                       !packets.contains(where: { samePacket($0, packet) }) { packets.append(packet) }
                    if !layered || start > absoluteTarget { break }
                }
                guard layered, anchor > Int64.min,
                      av_index_search_timestamp(stream, anchor - 1, AVSEEK_FLAG_BACKWARD) >= 0 else { break }
                position = anchor - 1
            } while visited.count < 32
        }
        return packets.sorted { $0.seconds < $1.seconds }
    }

    private func consumesInjectedSubtitleDuplicate(_ packet: Packet) -> Bool {
        guard let incoming = packet.corePacket?.pointee, let data = incoming.data, incoming.size > 0,
              let index = injectedSubtitlePackets.firstIndex(where: { saved in
                  guard let previous = saved.corePacket?.pointee, let bytes = previous.data else { return false }
                  return previous.stream_index == incoming.stream_index && previous.pts == incoming.pts
                      && previous.dts == incoming.dts && previous.pos == incoming.pos
                      && previous.duration == incoming.duration && previous.size == incoming.size
                      && Data(bytes: bytes, count: Int(previous.size)) == Data(bytes: data, count: Int(incoming.size))
              }) else { return false }
        injectedSubtitlePackets.remove(at: index)
        return true
    }

    /// Demux on the reader thread. Dolby EL access units supply only RPU;
    /// the output contains the unchanged base AU and converted single-layer RPU.
    private func readColorPacket(into packet: UnsafeMutablePointer<AVPacket>) throws -> Int32 {
        liveReadDeadline = options.isLiveStreaming ? ProcessInfo.processInfo.systemUptime + 12 : nil
        defer { liveReadDeadline = nil }
        while true {
            if let ready = try dolbyPacketPairer?.takeReady() {
                av_packet_move_ref(packet, ready.packet)
                return 0
            }
            let status: Int32
            if colorProbePacketIndex < colorProbePackets.count {
                colorProbePackets[colorProbePacketIndex].move(to: packet)
                colorProbePacketIndex += 1
                if colorProbePacketIndex == colorProbePackets.count {
                    colorProbePackets.removeAll(); colorProbePacketIndex = 0
                }
                status = 0
            } else {
                status = av_read_frame(formatCtx, packet)
            }
            guard status == 0 else {
                if status == AVError.eof.code, let pairer = dolbyPacketPairer, pairer.hasUnmatchedBase {
                    if let ready = try pairer.takeReady(endOfStream: true) {
                        av_packet_move_ref(packet, ready.packet)
                        return 0
                    }
                    throw DolbyVisionPacketPairer.Failure.missingRPU
                }
                return status
            }
            if packet.pointee.stream_index == ignoredDolbyEnhancementTrackID {
                av_packet_unref(packet)
                continue
            }
            if let converter = inlineDolbyConverters[packet.pointee.stream_index] {
                try converter.convert(packet: packet)
                return status
            }
            guard let pairer = dolbyPacketPairer,
                  packet.pointee.stream_index == pairer.baseTrackID || packet.pointee.stream_index == pairer.enhancementTrackID
            else { return status }
            try pairer.append(packet: packet)
            av_packet_unref(packet)
        }
    }

    private var compressedPacketBytes: Int64 {
        allPlayerItemTracks.reduce(Int64(0)) { $0 + $1.packetByteCount }
    }

    private func readNextPacket() {
        switch packetBudget.wait(queuedBytes: { self.compressedPacketBytes }, isReading: { self.state == .reading }) {
        case .allowed:
            guard state == .reading else { return }
            autoreleasepool { _ = reading() }
        case .interrupted:
            return
        case .timedOut:
            failPacketBudget("音视频缓冲未能及时释放，请重试或切换线路。")
        }
    }

    private func failPacketBudget(_ message: String) {
        guard readState.transition(from: .reading, to: .failed) else { return }
        // One bounded snapshot before recovery releases the queues. These are
        // independently synchronized counters, not an atomic track transaction.
        // Distinguish a starved stream from a full decoded queue without URLs.
        let tracks = allPlayerItemTracks.prefix(8).enumerated().map { index, track in
            "track=\(index):\(track.mediaType.rawValue),bytes=\(track.packetByteCount),packets=\(track.packetCount),frames=\(track.frameCount)/\(track.frameMaxCount),loaded=\(track.loadedTime),fps=\(track.fps),eof=\(track.isEndOfFile)"
        }.joined(separator: ";")
        options.onDolbyDiagnostic?("stage=packet-budget-timeout reader=reading->failed bytes=\(compressedPacketBytes) pressure=\(packetBudget.isUnderPressure) time=\(currentPlaybackTime) picture=\(displayedVideoTime) audioStalled=\(isAudioStalled) seek=\(isSeek) tracks=[\(tracks)]")
        timer.fireDate = Date.distantFuture
        delegate?.sourceDidFailed(error: NSError(description: message))
    }

    private func reading() -> Int32 {
        // A seek can flush decoder queues while av_read_frame is still inside
        // old-timeline I/O. Keep the generation from before that call; tagging
        // its result at enqueue time would feed an old P/B packet to fresh VT.
        let readGeneration = audioClockLock.withLock { audioClockGeneration }
        let videoGeneration = videoTrack?.outputRenderQueue.generation
        let audioGeneration = audioTrack?.outputRenderQueue.generation
        let subtitleGenerations = assetTracks.compactMap { track -> (Int32, UInt64)? in
            guard let subtitle = track.subtitle else { return nil }
            return (track.trackID, subtitle.outputRenderQueue.generation)
        }
        defer {
            cacheInputIO.publishBytes()
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextCacheIndexSample { nextCacheIndexSample = now + 1; publishCacheTimeline() }
        }
        let packet = Packet()
        guard let corePacket = packet.corePacket else {
            return 0
        }
        let readResult: Int32
        do { readResult = try readColorPacket(into: corePacket) }
        catch {
            guard [MESourceState.reading, .paused].contains(state),
                  audioClockLock.withLock({ audioClockGeneration == readGeneration }) else { return 0 }
            KSLog(level: .error, "Dolby Vision packet conversion: \(error)")
            failRead(NSError(description: "杜比视界 P7 转 P8.1 失败：原始 RPU 或对应视频帧不可用，请切换线路。"), generation: readGeneration)
            return AVError.invalidData.code
        }
        guard [MESourceState.reading, .paused].contains(state),
              audioClockLock.withLock({ audioClockGeneration == readGeneration }) else { return 0 }
        if readResult == 0 {
            // The gate runs before each read, so at most this one packet can
            // exceed the aggregate ceiling. Reject malformed/huge single AUs.
            guard packetBudget.acceptsPacket(size: Int(corePacket.pointee.size)) else {
                failRead(NSError(description: "视频数据包过大，请切换线路。"), generation: readGeneration)
                return AVError.invalidData.code
            }
            if let outputFormatCtx, let formatCtx {
                let index = Int(corePacket.pointee.stream_index)
                if let outputIndex = streamMapping[index],
                   let inputTb = formatCtx.pointee.streams[index]?.pointee.time_base,
                   let outputTb = outputFormatCtx.pointee.streams[outputIndex]?.pointee.time_base,
                   let outputPacket
                {
                    av_packet_ref(outputPacket, corePacket)
                    outputPacket.pointee.stream_index = Int32(outputIndex)
                    av_packet_rescale_ts(outputPacket, inputTb, outputTb)
                    outputPacket.pointee.pos = -1
                    let ret = av_interleaved_write_frame(outputFormatCtx, outputPacket)
                    if ret < 0 {
                        KSLog("can not av_interleaved_write_frame")
                    }
                }
            }
            if corePacket.pointee.size <= 0 {
                return 0
            }
            let first = assetTracks.first { $0.trackID == corePacket.pointee.stream_index }
            if let first, first.isEnabled {
                // 区间无缝循环触发（与下方 isLoopPlay EOF 触发平行）：
                // packet PTS 越过 loopRange.upperBound 即把 audio/video track 切到 loopModel，
                // av_seek_frame 回 lowerBound——后续 packet 进 loopPacketQueue，等当前
                // packetQueue 播完由 codecDidFinished swap，实现区间无 decode-forward 循环。
                //
                // 触发判断只看 audio/video 的 isLoopModel：subtitle 用 SyncPlayerItemTrack，
                // 没有 loopPacketQueue 与 swap，其 isLoopModel 一旦被置 true 也没有路径翻回 false——
                // 用 allPlayerItemTracks.allSatisfy 会让带内嵌字幕的视频在第二圈无法重触发。
                if let loopRange = options.loopRange,
                   !options.isLoopPlay,
                   first.mediaType == .video || first.mediaType == .audio,
                   corePacket.pointee.pts != .min,  // AV_NOPTS_VALUE
                   audioTrack?.isLoopModel != true,
                   videoTrack?.isLoopModel != true
                {
                    let tb = first.timebase
                    let pktPlaybackSec = Double(corePacket.pointee.pts) * Double(tb.num) / Double(tb.den) - startTime.seconds
                    if pktPlaybackSec > loopRange.upperBound {
                        audioTrack?.isLoopModel = true
                        videoTrack?.isLoopModel = true
                        let target = startTime + CMTime(seconds: loopRange.lowerBound, preferredTimescale: CMTimeScale(AV_TIME_BASE))
                        do { try seekLoopDemux(to: target, relativeTime: loopRange.lowerBound) }
                        catch {
                            failRead(NSError(description: "杜比视界循环元数据恢复失败，请重新播放。"), generation: readGeneration)
                            return AVError.invalidData.code
                        }
                        return readResult  // 当前 packet 已越界，丢弃；下一次 read 从 lowerBound 关键帧开始
                    }
                }
                packet.assetTrack = first
                observeCachePacket(packet, generation: readGeneration)
                if first.mediaType == .video {
                    packet.decodeGeneration = videoGeneration
                    if options.readVideoTime == 0 {
                        options.readVideoTime = CACurrentMediaTime()
                    }
                    videoTrack?.putPacket(packet: packet)
                } else if first.mediaType == .audio {
                    packet.decodeGeneration = audioGeneration
                    if options.readAudioTime == 0 {
                        options.readAudioTime = CACurrentMediaTime()
                    }
                    audioTrack?.putPacket(packet: packet)
                } else {
                    packet.decodeGeneration = subtitleGenerations.first { $0.0 == first.trackID }?.1
                    if !consumesInjectedSubtitleDuplicate(packet) { first.subtitle?.putPacket(packet: packet) }
                }
            }
        } else {
            // AVIO also sets eof_reached after transport/seek errors. Preserve
            // the demuxer's error so recovery can reopen a failed Range read;
            // otherwise a partial MP4 before its first packet waits forever.
            if readResult == AVError.eof.code {
                if options.isLoopPlay, allPlayerItemTracks.allSatisfy({ !$0.isLoopModel }) {
                    allPlayerItemTracks.forEach { $0.isLoopModel = true }
                    do { try seekLoopDemux(to: startTime, relativeTime: 0) }
                    catch {
                        failRead(NSError(description: "杜比视界循环元数据恢复失败，请重新播放。"), generation: readGeneration)
                        return AVError.invalidData.code
                    }
                } else {
                    readState.transition(from: [.reading, .paused], to: .finished, when: {
                        self.audioClockLock.withLock { self.audioClockGeneration == readGeneration }
                    }, preparing: { _ in
                        self.allPlayerItemTracks.forEach { $0.isEndOfFile = true }
                    })
                }
            } else {
                //                        if IS_AVERROR_INVALIDDATA(readResult)
                failRead(.init(errorCode: .readFrame, avErrorCode: readResult), generation: readGeneration)
            }
        }
        return readResult
    }

    private func failRead(_ failure: NSError, generation: UInt64) {
        // Seek acceptance uses the same state→clock lock order. Do not let an
        // old I/O failure overwrite a seek accepted after result validation.
        guard readState.transition(from: [.reading, .paused], to: .failed, when: {
            self.audioClockLock.withLock { self.audioClockGeneration == generation }
        }, preparing: { _ in }) != nil else { return }
        timer.fireDate = Date.distantFuture
        delegate?.sourceDidFailed(error: failure)
    }

    private func observeCachePacket(_ packet: Packet, generation: UInt64) {
        guard options.cacheIOURL != nil, let track = packet.assetTrack,
              observeTransportPackets || (observeMatroskaKeyframes && track.mediaType == .video) || (cacheIndexCounts[track.trackID] ?? 0) < 2,
              track.mediaType == .audio || (track.mediaType == .video && packet.isKeyFrame),
              let native = packet.corePacket?.pointee, native.pos >= 0,
              native.flags & (AV_PKT_FLAG_DISCARD | AV_PKT_FLAG_CORRUPT) == 0 else { return }
        let stamp = native.pts == .min ? native.dts : native.pts
        guard stamp != .min else { return }
        let time = track.timebase.cmtime(for: stamp).seconds - startTime.seconds
        if packetCacheIndexes[track.trackID, default: PlaybackPacketCacheIndex()].record(
            position: native.pos, time: time, generation: generation) { packetCacheChanged = true }
    }

    /// No network/probe work is performed for the bar. Full indexes (MP4) and
    /// incrementally learned indexes (Matroska) are sampled only when their
    /// selected track/count changes, with at most 20,001 points per track.
    private func publishCacheTimeline() {
        guard let transport = options.cacheIOURL,
              transport.path.hasPrefix("/media-cache/"), let formatCtx else { return }
        let resourceID = String(transport.lastPathComponent.split(separator: ".").first ?? "")
        let selected = assetTracks.filter { $0.isEnabled && ($0.mediaType == .video || $0.mediaType == .audio) }
        var counts: [Int32: Int32] = [:]
        for track in selected {
            if let stream = formatCtx.pointee.streams[Int(track.trackID)] {
                counts[track.trackID] = avformat_index_get_entries_count(stream)
            }
        }
        guard counts != cacheIndexCounts || packetCacheChanged else { return }
        packetCacheChanged = false
        let previousCounts = cacheIndexCounts
        cacheIndexCounts = counts
        var indexes: [PlaybackCacheTimeline] = []
        var nextPoints: [Int32: [PlaybackCacheTimeline.Point]] = [:]
        for track in selected {
            var points = cacheIndexPoints[track.trackID] ?? []
            if counts[track.trackID] == previousCounts[track.trackID] {
                // A growing companion index never rescans an unchanged movie.
            } else if let stream = formatCtx.pointee.streams[Int(track.trackID)],
               let count = counts[track.trackID], count > 1 {
                let step = max(1, (Int(count) + 19_999) / 20_000)
                let previous = Int(previousCounts[track.trackID] ?? 0)
                let oldStep = max(1, (previous + 19_999) / 20_000)
                // FFmpeg inserts by timestamp. A backward seek may discover
                // entries in the middle rather than extend the previous tail.
                var extends = false
                if previous > 1, Int(count) > previous, oldStep == step, !points.isEmpty,
                   let oldTail = cacheIndexTails[track.trackID],
                   let entry = avformat_index_get_entry(stream, Int32(previous - 1)) {
                    extends = oldTail.position == entry.pointee.pos && oldTail.timestamp == entry.pointee.timestamp
                }
                if !extends { points.removeAll(keepingCapacity: true) }
                else if (previous - 1) % step != 0 { points.removeLast() }
                let first = extends ? ((previous + step - 1) / step) * step : 0
                var positions = Array(stride(from: first, to: Int(count), by: step))
                if positions.last != Int(count) - 1 { positions.append(Int(count) - 1) }
                for offset in positions {
                    guard let entry = avformat_index_get_entry(stream, Int32(offset)),
                          entry.pointee.timestamp != .min, entry.pointee.pos >= 0 else { points = []; break }
                    if offset == Int(count) - 1 {
                        cacheIndexTails[track.trackID] = (entry.pointee.pos, entry.pointee.timestamp)
                    }
                    var timestamp = entry.pointee.timestamp
                    if options.formatName.contains("matroska"), offset > 0,
                       let prior = avformat_index_get_entry(stream, Int32(offset - 1)),
                       prior.pointee.pos == entry.pointee.pos {
                        // Raw entry sampling can land in the middle of an audio
                        // cluster. Its earliest timestamp is the exact boundary;
                        // a later sample would paint uncached bytes in that cluster.
                        var low = 0, high = offset
                        while low < high {
                            let middle = low + (high - low) / 2
                            guard let candidate = avformat_index_get_entry(stream, Int32(middle)) else { break }
                            if candidate.pointee.pos < entry.pointee.pos { low = middle + 1 }
                            else { high = middle }
                        }
                        if let boundary = avformat_index_get_entry(stream, Int32(low)),
                           boundary.pointee.pos == entry.pointee.pos { timestamp = boundary.pointee.timestamp }
                    }
                    guard timestamp != .min else { points = []; break }
                    let time = track.timebase.cmtime(for: timestamp).seconds - startTime.seconds
                    guard time.isFinite else { points = []; break }
                    points.append(.init(position: entry.pointee.pos, time: time))
                }
            } else { points = [] }
            nextPoints[track.trackID] = points
            indexes.append(PlaybackCacheTimeline(resourceID: resourceID, points: points,
                                                  duration: duration, timeOrigin: startTime.seconds,
                                                  observed: packetCacheIndexes[track.trackID]?.segments ?? []))
        }
        cacheIndexPoints = nextPoints
        cacheTimelineLock.withLock { publishedCacheTimeline = indexes }
    }

    /// The seamless-loop queues keep their existing ownership. Only the
    /// demux/RPU epoch resets when the input jumps backwards.
    private func seekLoopDemux(to target: CMTime, relativeTime: TimeInterval) throws {
        for track in packetCacheIndexes.keys { packetCacheIndexes[track]?.beginDiscontinuity() }
        guard dolbyPacketPairer != nil || !inlineDolbyConverters.isEmpty else {
            _ = av_seek_frame(formatCtx, -1, target.value, AVSEEK_FLAG_BACKWARD)
            return
        }
        colorProbePackets.removeAll(); colorProbePacketIndex = 0
        dolbyPacketPairer?.reset()
        inlineDolbyConverters.values.forEach { $0.reset() }
        guard av_seek_frame(formatCtx, -1, target.value, AVSEEK_FLAG_BACKWARD) >= 0 else {
            throw DolbyVisionPacketPairer.Failure.invalidTimestamp
        }
        let anchor = try warmDolbyMetadata(at: relativeTime)
        let restored = anchor.map { restoreDolbySeekPosition($0) }
            ?? av_seek_frame(formatCtx, -1, target.value, AVSEEK_FLAG_BACKWARD)
        guard restored >= 0 else {
            throw DolbyVisionPacketPairer.Failure.invalidTimestamp
        }
    }

    private func pause() {
        readState.transition(from: .reading, to: .paused)
        packetBudget.wake()
    }

    private func resume() {
        if readState.transition(from: .paused, to: .reading) {
            timer.fireDate = Date.distantPast
            packetBudget.wake()
        }
    }
}

// MARK: MediaPlayback

extension MEPlayerItem: MediaPlayback {
    var seekable: Bool {
        seekabilityLock.withLock { publishedSeekable }
    }

    /// Only the reader inspects native storage. UI queries may outlive native
    /// failure while its main-thread notification is still queued.
    private func publishSeekability(_ formatCtx: UnsafeMutablePointer<AVFormatContext>) {
        let canSeek: Bool
        // HLS/DASH seek in their segment demuxers. The manifest's HTTP AVIO
        // may be a streamed/chunked response and cannot answer byte seeks.
        if formatCtx.pointee.ctx_flags & AVFMTCTX_UNSEEKABLE != 0 {
            canSeek = false
        } else if options.formatName == "hls" || options.formatName == "dash" {
            canSeek = duration.isFinite && duration > 0
        } else {
            canSeek = formatCtx.pointee.pb.map { $0.pointee.seekable > 0 } ?? true
        }
        seekabilityLock.withLock {
            // Close may win while the open worker is preparing this value.
            guard state != .closed else { return }
            publishedSeekable = canSeek
        }
    }

    private func invalidateSeekability() {
        seekabilityLock.withLock { publishedSeekable = false }
    }

    public func prepareToPlay() {
        state = .opening
        openOperation = BlockOperation { [weak self] in
            guard let self else { return }
            Thread.current.name = (self.operationQueue.name ?? "") + "_open"
            Thread.current.stackSize = KSOptions.stackSize
            self.openThread()
        }
        openOperation?.queuePriority = .veryHigh
        openOperation?.qualityOfService = .userInteractive
        if let openOperation {
            operationQueue.addOperation(openOperation)
        }
    }

    public func shutdown() {
        guard state != .closed else { return }
        invalidateAudioClockUpdates()
        state = .closed
        cacheInputIO.interrupt()
        packetBudget.reset()
        invalidateSeekability()
        // 故意循环引用。等结束了。才释放
        let closeOperation = BlockOperation {
            Thread.current.name = (self.operationQueue.name ?? "") + "_close"
            self.allPlayerItemTracks.forEach { $0.shutdown() }
            self.allPlayerItemTracks.forEach { $0.shutdownAndWait() }
            self.assetTracks.forEach { $0.invalidateStream() }
            // Open/read may still own the recording packet and muxer when
            // shutdown returns. Retire them only after those workers finish,
            // and keep native trailer I/O off the caller's (usually UI) thread.
            self.stopRecord()
            av_packet_free(&self.outputPacket)
            self.colorProbePackets.removeAll(); self.colorProbePacketIndex = 0
            self.dolbyPacketPairer = nil
            self.inlineDolbyConverters.removeAll()
            KSLog("清空formatCtx")
            self.formatCtx?.pointee.interrupt_callback.opaque = nil
            self.formatCtx?.pointee.interrupt_callback.callback = nil
            avformat_close_input(&self.formatCtx)
            avformat_close_input(&self.outputFormatCtx)
            self.duration = 0
            self.closeOperation = nil
            self.operationQueue.cancelAllOperations()
            let completions = self.closeLock.withLock { () -> [() -> Void] in
                self.closeFinished = true
                let pending = self.closeCompletions
                self.closeCompletions.removeAll()
                return pending
            }
            completions.forEach { $0() }
        }
        closeOperation.queuePriority = .veryHigh
        closeOperation.qualityOfService = .userInteractive
        if let readOperation {
            readOperation.cancel()
            closeOperation.addDependency(readOperation)
        } else if let openOperation {
            openOperation.cancel()
            closeOperation.addDependency(openOperation)
        }
        // Publish ownership before enqueueing: a fast close can finish before
        // addOperation returns and must be able to break this retain cycle.
        self.closeOperation = closeOperation
        operationQueue.addOperation(closeOperation)
        if options.syncDecodeVideo || options.syncDecodeAudio {
            DispatchQueue.global().async { [weak self] in
                self?.allPlayerItemTracks.forEach { $0.shutdown() }
            }
        }
    }

    func stopRecord() {
        if let outputFormatCtx {
            av_write_trailer(outputFormatCtx)
        }
    }

    public func seek(time: TimeInterval, completion: @escaping ((Bool) -> Void)) {
        let previous = readState.transition(from: [.reading, .paused, .finished, .seeking], to: .seeking) { previous in
            self.invalidateAudioClockUpdates()
            self.seekTime = time
            self.cacheInputIO.interruptPendingRead()
            self.seekingCompletionHandler = completion
            if previous != .seeking {
                self.allPlayerItemTracks.forEach { $0.seek(time: time + self.startTime.seconds) }
            }
            // Seek payload and queue generations are ready before waking a
            // reader stopped at the high-water buffer threshold.
        }
        guard let previous else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        packetBudget.reset()
        if previous == .finished { read() }
        isAudioStalled = audioTrack == nil
    }
}

extension MEPlayerItem: CodecCapacityDelegate {
    func codecDidFailed(track: some CapacityProtocol, error: NSError) {
        // Decoder callbacks run independently of demuxing and may arrive after
        // close. Atomically stop the reader before notifying its owner, which
        // closes both inputs and enters the application's bounded recovery.
        guard track.mediaType == .audio,
              readState.transition(from: [.opened, .reading, .paused, .seeking, .finished],
                                   to: .failed, preparing: { _ in }) != nil else { return }
        timer.fireDate = Date.distantFuture
        delegate?.sourceDidFailed(error: error)
    }

    func codecDidChangeCapacity() {
        let loadingState = options.playable(capacitys: videoAudioTracks, isFirst: isFirst, isSeek: isSeek,
                                           underMemoryPressure: packetBudget.isUnderPressure)
        delegate?.sourceDidChange(loadingState: loadingState)
        if loadingState.isPlayable {
            isFirst = false
            isSeek = false
            let packetBytes = videoAudioTracks.reduce(Int64(0)) { $0 + $1.packetByteCount }
            let byteLimited = options.maxBufferSize > 0
            if loadingState.loadedTime > options.maxBufferDuration
                || (byteLimited && packetBytes >= options.maxBufferSize) {
                adaptableVideo(loadingState: loadingState)
                pause()
            } else if loadingState.loadedTime < options.maxBufferDuration / 2,
                      !byteLimited || packetBytes < options.maxBufferSize / 2 {
                resume()
            }
        } else {
            resume()
            adaptableVideo(loadingState: loadingState)
        }
    }

    func codecDidFinished(track: some CapacityProtocol) {
        if track.mediaType == .audio {
            isAudioStalled = true
        }
        let allSatisfy = videoAudioTracks.allSatisfy {
            ($0 as? PlayerItemTrackProtocol)?.isDecoderDrained == true
                && $0.isEndOfFile && $0.frameCount == 0 && $0.packetCount == 0
        }
        if allSatisfy {
            audioClockLock.withLock { lastRenderedAudioTime = nil }
            // 区间循环 swap：当前 iteration 的 packet/frame 全播完，把 loopPacketQueue 切换为活动 queue。
            // 与 isLoopPlay 整文件循环的差异：
            // 1. 不调 delegate?.sourceDidFinished()——避免上层把 playbackState 翻成 .finished
            // 2. 不停 capacity timer（timer.fireDate = .distantFuture）——下一圈仍要继续工作
            // 3. 设 track.seekTime 让 decoder 丢弃 loopPacketQueue 头部不需要的预滚帧
            //
            // 判断条件用 audioTrack?.isLoopModel / videoTrack?.isLoopModel 而非 options.loopRange != nil：
            // 调用方中途清空 loopRange 时，若刚好处于"trigger 已发生 swap 还没发生"窗口内，
            // tracks 仍处 loopModel——此时若不走本分支，会掉到下方 delegate?.sourceDidFinished()
            // 把 playbackState 置为 .finished，且无法通过 play() 恢复（所有 track 已 EOF 无帧可解）。
            if !options.isLoopPlay && (audioTrack?.isLoopModel == true || videoTrack?.isLoopModel == true) {
                isAudioStalled = audioTrack == nil
                let trimSec: TimeInterval
                if let loopRange = options.loopRange {
                    // 仍在循环：trim 到 lowerBound（AVSEEK_FLAG_BACKWARD 落到 ≤ lowerBound 的关键帧，
                    // 不设 seekTime decoder 会把 lowerBound 之前的内容也播出来）
                    trimSec = loopRange.lowerBound + startTime.seconds
                } else {
                    // 已退出循环：trim 到当前播放点，让 decoder 跳过 loopPacketQueue 里
                    // lowerBound→当前位置 的预读，从当前位置接续往后播（避免回跳到 lowerBound）
                    trimSec = currentPlaybackTime + startTime.seconds
                }
                audioTrack?.seekTime = trimSec
                videoTrack?.seekTime = trimSec
                audioTrack?.isLoopModel = false
                videoTrack?.isLoopModel = false
                return
            }
            delegate?.sourceDidFinished()
            timer.fireDate = Date.distantFuture
            if options.isLoopPlay {
                isAudioStalled = audioTrack == nil
                audioTrack?.isLoopModel = false
                videoTrack?.isLoopModel = false
                if state == .finished {
                    seek(time: 0) { _ in }
                }
            }
        }
    }

    private func adaptableVideo(loadingState: LoadingState) {
        if options.videoDisable || videoAdaptation == nil || loadingState.isEndOfFile || loadingState.isSeek || state == .seeking {
            return
        }
        guard let track = videoTrack else {
            return
        }
        videoAdaptation?.loadedCount = track.packetCount + track.frameCount
        videoAdaptation?.currentPlaybackTime = currentPlaybackTime
        videoAdaptation?.isPlayable = loadingState.isPlayable
        guard let (oldBitRate, newBitrate) = options.adaptable(state: videoAdaptation), oldBitRate != newBitrate,
              let newFFmpegAssetTrack = assetTracks.first(where: { $0.mediaType == .video && $0.bitRate == newBitrate })
        else {
            return
        }
        assetTracks.first { $0.mediaType == .video && $0.bitRate == oldBitRate }?.isEnabled = false
        newFFmpegAssetTrack.isEnabled = true
        findBestAudio(videoTrack: newFFmpegAssetTrack)
        let bitRateState = VideoAdaptationState.BitRateState(bitRate: newBitrate, time: CACurrentMediaTime())
        videoAdaptation?.bitRateStates.append(bitRateState)
        delegate?.sourceDidChange(oldBitRate: oldBitRate, newBitrate: newBitrate)
    }

    private func findBestAudio(videoTrack: FFmpegAssetTrack) {
        guard videoAdaptation != nil, let first = assetTracks.first(where: { $0.mediaType == .audio && $0.isEnabled }) else {
            return
        }
        let index = av_find_best_stream(formatCtx, AVMEDIA_TYPE_AUDIO, -1, videoTrack.trackID, nil, 0)
        if index != first.trackID {
            first.isEnabled = false
            assetTracks.first { $0.mediaType == .audio && $0.trackID == index }?.isEnabled = true
        }
    }
}

extension MEPlayerItem: OutputRenderSourceDelegate {
    /// Timeline-expired discards from the render view (build 92 split).
    public func didDiscardLateVideoFrame() {
        dynamicInfo.droppedVideoFrameCount &+= 1
        dynamicInfo.droppedTimelineFrameCount &+= 1
    }
    public func recordDisplayTick(interval: TimeInterval, scheduleLate: TimeInterval, drawDuration: TimeInterval) {
        guard interval.isFinite, interval > 0 else { return }
        dynamicInfo.displayTickCount &+= 1
        if interval > 0.025 { dynamicInfo.displayTickLate25Count &+= 1 }
        if interval > 0.05 { dynamicInfo.displayTickSpike50Count &+= 1 }
        dynamicInfo.displayTickMaxIntervalMs = max(dynamicInfo.displayTickMaxIntervalMs, interval * 1000)
        if scheduleLate.isFinite, scheduleLate >= 0 {
            dynamicInfo.displayTickScheduleLateSumMs += scheduleLate * 1000
            dynamicInfo.displayTickScheduleLateCount &+= 1
            dynamicInfo.displayTickScheduleLateMaxMs = max(dynamicInfo.displayTickScheduleLateMaxMs, scheduleLate * 1000)
        }
        if drawDuration.isFinite, drawDuration >= 0 {
            dynamicInfo.displayDrawMaxMs = max(dynamicInfo.displayDrawMaxMs, drawDuration * 1000)
        }
    }
    /// Build 92: a decoded frame whose PTS is already behind the audio
    /// clock arrived too late to ever be shown on time — delivery-side
    /// lateness, as opposed to a late display tick.
    func recordDecodedVideoFrame(seconds: TimeInterval) {
        // Build 93: the reader pauses when the buffer is full, so decoded
        // frames are usually consumed while .paused; the build 92 guard
        // (.reading only) counted nothing. Denominator first, then the
        // clock guard for the lateness buckets.
        guard state == .reading || state == .paused, !isFirst, !isSeek, !options.isLoopPlay, options.loopRange == nil else { return }
        dynamicInfo.decodedVideoFrameCount &+= 1
        let clockSeconds: TimeInterval?
        if let external = externalAudioClock?() {
            clockSeconds = external.shifted(by: startTime.seconds).getTime()
        } else if !isAudioStalled {
            clockSeconds = audioClockLock.withLock {
                audioClockUpdatesEnabled && lastRenderedAudioTime != nil ? audioClock.getTime() : nil
            }
        } else {
            clockSeconds = nil
        }
        guard let clockSeconds else { return }
        let lateness = clockSeconds - options.videoDelay - seconds
        guard lateness.isFinite else { return }
        if lateness > 0.1 {
            dynamicInfo.lateArrivalOver100Count &+= 1
        } else if lateness > 0.06 {
            dynamicInfo.lateArrival60To100Count &+= 1
        } else if lateness > 0.04 {
            dynamicInfo.lateArrival40To60Count &+= 1
        }
    }
    public func videoEnhancementSnapshot() -> KSVideoEnhancementSnapshot? {
        // Audio remains the master. Silent-video fallback retains its existing
        // presentation clock rather than introducing a second free-running one.
        guard let videoTrack, !isAudioStalled || externalAudioClock?() != nil else { return nil }
        let snapshot = videoTrack.outputRenderQueue.prefixSnapshot(limit: 3)
        return KSVideoEnhancementSnapshot(generation: snapshot.generation,
            mediaTime: mainClock().getTime() - options.videoDelay, frames: snapshot.items)
    }

    func mainClock() -> KSClock {
        if let clock = externalAudioClock?() { return clock.shifted(by: startTime.seconds) }
        return isAudioStalled ? videoClock : audioClockLock.withLock { audioClock }
    }

    func relativeAudioClock() -> KSClock? {
        guard !isAudioStalled else { return nil }
        return audioClockLock.withLock { audioClock.shifted(by: -startTime.seconds) }
    }

    public func setVideo(time: CMTime, position: Int64) {
//        print("[video] video interval \(CACurrentMediaTime() - videoClock.lastMediaTime) video diff \(time.seconds - videoClock.time.seconds)")
        videoClock.time = time
        videoClock.position = position
        videoDisplayCount += 1
        dynamicInfo.displayedVideoFrameCount &+= 1
        let diff = videoClock.lastMediaTime - lastVideoDisplayTime
        if diff > 1 {
            dynamicInfo.displayFPS = Double(videoDisplayCount) / diff
            videoDisplayCount = 0
            lastVideoDisplayTime = videoClock.lastMediaTime
        }
    }

    public func setAudio(time: CMTime, position: Int64) {
        // The PTS describes this render callback, not a later main-queue task.
        // Publish a value snapshot under the existing short clock lock; no UI
        // work, decoding, waiting for queues or task allocation belongs here.
        audioClockLock.lock(); defer { audioClockLock.unlock() }
        guard audioClockUpdatesEnabled else { return }
        audioClock.time = time
        audioClock.position = position
        lastRenderedAudioTime = (time.seconds, ProcessInfo.processInfo.systemUptime)
    }

    func updateAudioClockPlayback(isPlaying: Bool, rate: Double) {
        audioClockLock.lock(); defer { audioClockLock.unlock() }
        audioClock.updatePlayback(isPlaying: isPlaying, rate: rate)
    }

    private func invalidateAudioClockUpdates() {
        audioClockLock.lock(); defer { audioClockLock.unlock() }
        audioClockGeneration &+= 1
        audioClockUpdatesEnabled = false
        lastRenderedAudioTime = nil
    }

    private func finishAudioClockSeek(time: CMTime, generation: UInt64) {
        audioClockLock.lock(); defer { audioClockLock.unlock() }
        guard audioClockGeneration == generation else { return }
        audioClock.time = time
        audioClockUpdatesEnabled = true
    }

    /// While both outputs are paused for audio starvation, a full decoded
    /// video ring can block the decoder that must free compressed admission
    /// for the next real audio packet. Keep the newest due picture queued.
    func discardSupersededVideoForAudio() {
        guard state == .reading, !isFirst, !isSeek, !isAudioStalled,
              !options.isLoopPlay, options.loopRange == nil,
              let videoTrack, let audioTrack,
              !videoTrack.isLoopModel, !audioTrack.isLoopModel,
              !videoTrack.isEndOfFile, !audioTrack.isEndOfFile,
              audioTrack.frameCount == 0, audioTrack.packetCount == 0,
              packetBudget.isUnderPressure, videoTrack.packetByteCount >= MEPlaybackPacketBudget.maximumBytes
        else { return }
        let queue = videoTrack.outputRenderQueue
        // Capture output epoch before the audio anchor. A seek invalidates
        // that anchor before flushing the queue into its next generation.
        let generation = queue.generation
        guard let rendered = audioClockLock.withLock({ audioClockUpdatesEnabled ? lastRenderedAudioTime : nil }) else { return }
        let due = rendered.seconds - options.videoDelay
        guard due.isFinite else { return }
        if queue.discardSupersededHead(generation: generation, when: { head, next in
            guard let timeline = head.nativePresentationTimeline, timeline === next.nativePresentationTimeline,
                  head.nativePresentationRun == next.nativePresentationRun,
                  let first = head.nativePresentationPTS, let second = next.nativePresentationPTS, first < second,
                  head.seconds < next.seconds, next.seconds < due else { return false }
            return timeline.hasPresented(in: head.nativePresentationRun, by: rendered.hostTime)
        }) {
            dynamicInfo.droppedVideoFrameCount &+= 1
            dynamicInfo.droppedOtherFrameCount &+= 1
        }
    }

    public func getVideoOutputRender(force: Bool) -> VideoVTBFrame? {
        guard let videoTrack else {
            return nil
        }
        var type: ClockProcessType = force ? .next : .remain
        var recoveryFrameCount = 0
        let predicate: ((VideoVTBFrame, Int) -> Bool)? = force ? nil : { [weak self] frame, count -> Bool in
            guard let self else { return true }
            recoveryFrameCount = max(0, count - 1)
            (self.dynamicInfo.audioVideoSyncDiff, type) = self.options.videoClockSync(main: self.mainClock(), nextVideoTime: frame.seconds, fps: Double(frame.fps), frameCount: count, videoOnly: self.isAudioStalled && self.externalAudioClock?() == nil)
            return type != .remain
        }
        let orderedPredicate = predicate.map { accepts in
            { (frame: VideoVTBFrame, count: Int) -> Bool in
                guard frame.nativePresentationReorderDepth > 0, let timeline = frame.nativePresentationTimeline,
                      let pts = frame.nativePresentationPTS, frame.duration > 0, frame.fps.isFinite, frame.fps > 0
                      else { return accepts(frame, count) }
                // Leave a producer slot free even if a stream declares a
                // reorder depth larger than this track's surface budget.
                let depth = min(frame.nativePresentationReorderDepth, videoTrack.frameMaxCount - 1)
                if videoTrack.isDecoderDrained { return accepts(frame, max(1, count - depth)) }
                let available = timeline.availablePictures(count, depth: depth, pts: pts, duration: frame.duration,
                                                          run: frame.nativePresentationRun, fps: frame.fps)
                return available > 0 && accepts(frame, available)
            }
        }
        var frame = videoTrack.getOutputRender(where: orderedPredicate)
        switch type {
        case .remain:
            break
        case .next:
            // One or two missed display ticks leave a high-FPS stream behind
            // even after the UI recovers: showing one old frame on each new
            // tick never closes that gap. Within the normal clock tolerance,
            // select the newest already-due frame using the same bounded queue
            // snapshot as severe-delay recovery. Forced paused seeks keep their
            // exact requested picture and future frames remain queued.
            guard !force, let current = frame, recoveryFrameCount > 0 else { break }
            let sourceFPS = current.fps.isFinite && current.fps > 0 ? Double(current.fps) : 60
            guard dynamicInfo.audioVideoSyncDiff < -1 / sourceFPS - 0.000001,
                  dynamicInfo.audioVideoSyncDiff >= -4 / sourceFPS else { break }
            fallthrough
        case .dropNextFrame:
            // Catch up by replacing the stale picture with a newer due one.
            // Dropping the next picture while showing the old one reverses
            // recovery and can lose the only frame after a segment/PTS gap.
            // Reuse the clock snapshot that classified the stale picture;
            // a future candidate stays in the queue until it becomes due.
            let desiredTime = frame.map { $0.seconds - dynamicInfo.audioVideoSyncDiff }
            // Build 92: bucket every frame this catch-up discards by the
            // classification diff that condemned the head frame.
            let catchUpDiff = dynamicInfo.audioVideoSyncDiff
            if let desiredTime {
                // A missed display tick can leave several already-decoded
                // pictures behind audio. Replacing only one cannot recover a
                // 60 fps source at 30 Hz and eventually flushes the backlog.
                // Limit work to the queue snapshot so a refilling decoder
                // cannot keep this display callback spinning indefinitely.
                // The first predicate captured the count under the queue lock.
                for _ in 0 ..< recoveryFrameCount {
                    guard let next = videoTrack.getOutputRender(where: { candidate, _ in
                        let fps = candidate.fps.isFinite && candidate.fps > 0 ? Double(candidate.fps) : 60
                        return candidate.seconds - desiredTime < 1 / fps / 2
                    }) else { break }
                    frame = next
                    dynamicInfo.audioVideoSyncDiff = next.seconds - desiredTime
                    dynamicInfo.droppedVideoFrameCount += 1
                    dynamicInfo.droppedCatchUpFrameCount &+= 1
                    if catchUpDiff < -0.1 {
                        dynamicInfo.catchUpDiffOver100Count &+= 1
                    } else if catchUpDiff < -0.06 {
                        dynamicInfo.catchUpDiff60To100Count &+= 1
                    } else if catchUpDiff < -0.04 {
                        dynamicInfo.catchUpDiff40To60Count &+= 1
                    }
                }
                if let frame {
                    options.videoClockDidCatchUp(diff: dynamicInfo.audioVideoSyncDiff, fps: Double(frame.fps))
                }
            }
        case .flush:
            let count = videoTrack.outputRenderQueue.count
            videoTrack.outputRenderQueue.flush()
            dynamicInfo.droppedVideoFrameCount += UInt32(count)
            dynamicInfo.droppedFlushFrameCount &+= UInt32(count)
        case .seek:
            videoTrack.outputRenderQueue.flush()
            videoTrack.seekTime = mainClock().time.seconds
        case .dropNextPacket:
            if let videoTrack = videoTrack as? AsyncPlayerItemTrack {
                let packet = videoTrack.packetQueue.pop { item, _ -> Bool in
                    !item.isKeyFrame
                }
                if packet != nil {
                    dynamicInfo.droppedVideoPacketCount += 1
                }
            }
        case .dropGOPPacket:
            if let videoTrack = videoTrack as? AsyncPlayerItemTrack {
                var packet: Packet? = nil
                repeat {
                    packet = videoTrack.packetQueue.pop { item, _ -> Bool in
                        !item.isKeyFrame
                    }
                    if packet != nil {
                        dynamicInfo.droppedVideoPacketCount += 1
                    }
                } while packet != nil
            }
        }
        return frame
    }

    public func getAudioOutputRender() -> AudioFrame? {
        if let frame = audioTrack?.getOutputRender(where: nil) {
            SubtitleModel.audioRecognizes.first {
                $0.isEnabled
            }?.append(frame: frame)
            return frame
        } else {
            return nil
        }
    }
}

extension AbstractAVIOContext {
    func ownedInput() -> PlaybackInputIO.CustomInput {
        return .init(allocate: getContext, interrupt: interrupt, close: { input in
            if let input {
                var context = Optional(input)
                av_free(input.pointee.buffer)
                input.pointee.buffer = nil
                avio_context_free(&context)
            }
            self.close()
        }, interruptPendingRead: interruptPendingRead)
    }

    func getContext() -> UnsafeMutablePointer<AVIOContext>? {
        guard bufferSize > 0, let buffer = av_malloc(Int(bufferSize)) else { return nil }
        let context = avio_alloc_context(buffer, bufferSize, writable ? 1 : 0, Unmanaged.passUnretained(self).toOpaque()) { opaque, buffer, size in
            let input = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            let count = input.read(buffer: buffer, size: size)
            return count == 0 && size > 0 ? AVError.eof.code : count
        } _: { opaque, buffer, size in
            let input = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            return input.write(buffer: buffer, size: size)
        } _: { opaque, offset, whence in
            let input = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            let mode = whence & ~AVSEEK_FORCE
            return mode == AVSEEK_SIZE ? input.fileSize() : input.seek(offset: offset, whence: mode)
        }
        if context == nil { av_free(buffer) }
        return context
    }
}
