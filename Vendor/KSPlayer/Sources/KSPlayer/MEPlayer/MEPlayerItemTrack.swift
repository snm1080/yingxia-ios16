//
//  Decoder.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//
import AVFoundation
import CoreMedia
import FFmpegKit
protocol PlayerItemTrackProtocol: CapacityProtocol, AnyObject {
    init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions)
    // 是否无缝循环
    var isLoopModel: Bool { get set }
    var isEndOfFile: Bool { get set }
    var isDecoderDrained: Bool { get }
    var delegate: CodecCapacityDelegate? { get set }
    func decode()
    func seek(time: TimeInterval)
    func putPacket(packet: Packet)
//    func getOutputRender<Frame: ObjectQueueItem>(where predicate: ((Frame) -> Bool)?) -> Frame?
    func shutdown()
    func shutdownAndWait()
}

class SyncPlayerItemTrack<Frame: MEFrame>: PlayerItemTrackProtocol, CustomStringConvertible {
    var seekTime = 0.0
    fileprivate let options: KSOptions
    private let decoderLock = NSLock()
    private var ownedDecoders = [Int32: DecodeProtocol]()
    fileprivate var decoderMap: [Int32: DecodeProtocol] {
        get { decoderLock.withLock { ownedDecoders } }
        set { decoderLock.withLock { ownedDecoders = newValue } }
    }
    private func isCurrentDecoder(_ decoder: DecodeProtocol, trackID: Int32) -> Bool {
        decoderLock.withLock { ownedDecoders[trackID] === decoder }
    }
    /// Synchronous FFmpeg callbacks run on the demux/decode owner. The async
    /// track overrides this to wake its existing worker; native VT callbacks
    /// must never create or feed another codec themselves.
    fileprivate func scheduleDecoderFailure(_ decoder: DecodeProtocol, generation: UInt64,
                                             work: @escaping () -> Void) { work() }
    fileprivate var state = MECodecState.idle {
        didSet {
            if state == .finished {
                seekTime = 0
            }
        }
    }

    var isEndOfFile: Bool = false
    var isDecoderDrained: Bool {
        guard isEndOfFile, state == .decoding || state == .finished else { return false }
        return !decoderMap.values.contains { ($0 as? VideoToolboxDecode)?.hasPendingFrames == true }
    }
    var packetCount: Int { 0 }
    var packetByteCount: Int64 { 0 }
    var loadedTime: TimeInterval { TimeInterval(frameCount) / TimeInterval(fps) }
    let description: String
    weak var delegate: CodecCapacityDelegate?
    var packetCapacityChanged: (() -> Void)?
    /// Build 92 diagnostic: PTS of each decoded video frame, reported
    /// before the (possibly blocking) queue push.
    var onVideoFrameDecoded: ((TimeInterval) -> Void)?
    let mediaType: AVFoundation.AVMediaType
    let outputRenderQueue: CircularBuffer<Frame>
    var isLoopModel = false
    var frameCount: Int { outputRenderQueue.count }
    var frameMaxCount: Int {
        outputRenderQueue.maxCount
    }

    var fps: Float {
        outputRenderQueue.fps
    }

    required init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions) {
        self.options = options
        self.mediaType = mediaType
        description = mediaType.rawValue
        // 默认缓存队列大小跟帧率挂钩,经测试除以4，最优
        if mediaType == .audio {
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), expanding: false)
        } else if mediaType == .video {
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), sorted: true, expanding: false)
        } else {
            // 有的图片字幕不按顺序来输出，所以要排序下。
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), sorted: true)
        }
    }

    func decode() {
        isEndOfFile = false
        state = .decoding
    }

    func seek(time: TimeInterval) {
        // Changing the timeline and accepting a decoded frame share the output
        // queue lock. Its blocking producer wait releases that lock normally.
        outputRenderQueue.flush(advanceGeneration: true) {
            // Subtitles have intervals (including indefinite bitmap updates),
            // and a cue can begin before the target while remaining visible.
            // Their SubtitlePart search owns expiry/selection; MEFrame's zero
            // duration must not discard the active cue during decode pre-roll.
            self.seekTime = self.options.isAccurateSeek && self.mediaType != .subtitle ? time : 0
            self.isEndOfFile = false
            self.state = .flush
        }
        isLoopModel = false
    }

    func putPacket(packet: Packet) {
        let generation = packet.decodeGeneration ?? outputRenderQueue.generation
        guard outputRenderQueue.generation == generation else { return }
        packet.decodeGeneration = generation
        if state == .flush {
            decoderMap.values.forEach { $0.doFlushCodec() }
            guard outputRenderQueue.perform(ifGeneration: generation, { self.state = .decoding }) else { return }
        }
        if state == .decoding {
            doDecode(packet: packet)
        }
    }

    func getOutputRender(where predicate: ((Frame, Int) -> Bool)?) -> Frame? {
        let outputFecthRender = outputRenderQueue.pop(where: predicate)
        if outputFecthRender == nil {
            if isDecoderDrained, frameCount == 0 {
                delegate?.codecDidFinished(track: self)
            }
        }
        return outputFecthRender
    }

    func shutdown() {
        state = .closed
        outputRenderQueue.shutdown()
    }

    /// Called only on the reader's closing worker, after demuxing has stopped.
    func shutdownAndWait() {
        shutdown()
        decoderMap.values.forEach { $0.shutdown() }
        decoderMap.removeAll()
    }

    private var lastPacketBytes = Int32(0)
    private var lastPacketSeconds = Double(-1)
    var bitrate = Double(0)
    fileprivate func doDecode(packet: Packet) {
        let generation = packet.decodeGeneration ?? outputRenderQueue.generation
        if packet.isKeyFrame, packet.assetTrack.mediaType != .subtitle {
            let seconds = packet.seconds
            let diff = seconds - lastPacketSeconds
            if lastPacketSeconds < 0 || diff < 0 {
                bitrate = 0
                lastPacketBytes = 0
                lastPacketSeconds = seconds
            } else if diff > 1 {
                bitrate = Double(lastPacketBytes) / diff
                lastPacketBytes = 0
                lastPacketSeconds = seconds
            }
        }
        lastPacketBytes += packet.size
        let decoder = decoderLock.withLock {
            ownedDecoders.value(for: packet.assetTrack.trackID, default: makeDecode(assetTrack: packet.assetTrack))
        }
//        var startTime = CACurrentMediaTime()
        decoder.decodeFrame(from: packet) { [weak self] result in
            guard let self else {
                return
            }
            guard self.state != .closed, self.state != .failed,
                  self.outputRenderQueue.generation == generation,
                  self.isCurrentDecoder(decoder, trackID: packet.assetTrack.trackID) else { return }
            do {
//                if packet.assetTrack.mediaType == .video {
//                    print("[video] decode time: \(CACurrentMediaTime()-startTime)")
//                    startTime = CACurrentMediaTime()
//                }
                let frame = try result.get()
                if self.state == .flush || self.state == .closed {
                    return
                }
                if let frame = frame as? Frame {
                    if self.mediaType == .video { self.onVideoFrameDecoded?(frame.seconds) }
                    let timestamp = frame.timestamp + frame.duration
                    let endTime = frame.timebase.cmtime(for: timestamp).seconds
                    self.outputRenderQueue.push(frame, generation: generation) {
                        guard self.state != .flush, self.state != .closed, self.state != .failed,
                              self.isCurrentDecoder(decoder, trackID: packet.assetTrack.trackID) else { return false }
                        if self.seekTime > 0 {
                            guard timestamp > 0, endTime >= self.seekTime else { return false }
                            // VT does not promise callbacks in display order.
                            // Retain this generation's lower bound so a late
                            // pre-target B picture cannot follow an accepted P
                            // picture back into the seek's new output queue.
                        }
                        return true
                    }
                    self.outputRenderQueue.fps = packet.assetTrack.nominalFrameRate
                }
            } catch {
                self.scheduleDecoderFailure(decoder, generation: generation) { [weak self] in
                    guard let self, self.state != .closed, self.state != .failed,
                          self.outputRenderQueue.generation == generation,
                          self.isCurrentDecoder(decoder, trackID: packet.assetTrack.trackID) else { return }
                    KSLog("Decoder did Failed : \(error)")
                    if self.mediaType == .video {
                        let failure = error as NSError
                        // AVError is a Swift value: bridging it directly to NSError
                        // loses its native status. Preserve that numeric code only.
                        var details: [String: Any] = [:]
                        if let cause = failure.userInfo[NSUnderlyingErrorKey] as? AVError {
                            details[NSUnderlyingErrorKey] = NSError(domain: "KSPlayer.NativeCodec", code: Int(cause.code))
                        } else if let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError {
                            details[NSUnderlyingErrorKey] = NSError(domain: cause.domain, code: cause.code)
                        }
                        self.options.onVideoDecoderError?(NSError(domain: failure.domain, code: failure.code, userInfo: details))
                    }
                    if decoder is VideoToolboxDecode, !packet.assetTrack.requiresNativeDolbyVision {
                        // Local deviation (build 25, Sam-approved): omit
                        // hardwareDecode:false so the replacement may use
                        // VideoToolbox hwaccel; disabling it caused permanent
                        // software decode (~99% CPU on 4K60) on A12/iOS 16.6.
                        let replacement = FFmpegDecode(assetTrack: packet.assetTrack, options: self.options)
                        var replaced = false
                        let changed = self.outputRenderQueue.perform(ifGeneration: generation) {
                            self.decoderLock.withLock {
                                guard self.ownedDecoders[packet.assetTrack.trackID] === decoder else { return }
                                self.ownedDecoders[packet.assetTrack.trackID] = replacement
                                replaced = true
                            }
                        }
                        guard changed, replaced else { replacement.shutdown(); return }
                        // A prior native success callback can still be waiting
                        // on a full/paused output queue. Retire those pictures
                        // before joining VT callbacks; identity checks reject
                        // any late frame without invalidating queued packets.
                        self.outputRenderQueue.flush()
                        decoder.shutdown()
                        self.options.onVideoDecoderChanged?("FFmpeg")
                        KSLog("VideoCodec switch to software decompression")
                        if self.outputRenderQueue.generation == generation { self.doDecode(packet: packet) }
                    } else {
                        guard self.outputRenderQueue.perform(ifGeneration: generation, { self.state = .failed }) else { return }
                        if self.mediaType == .video {
                            let message = packet.assetTrack.requiresNativeDolbyVision
                                ? "当前设备无法解码这条杜比视界视频，请选择其他画质或线路。" : "视频解码失败，请切换解码方式或线路。"
                            self.options.onVideoDecoderFailed?(message)
                        } else if self.mediaType == .audio {
                            // A dead audio queue otherwise keeps common readiness
                            // false while the demuxer continues downloading video.
                            let failure = NSError(
                                domain: KSPlayerErrorDomain, code: KSPlayerErrorCode.codecAudioReceiveFrame.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "音频解码失败，请切换音轨或线路。",
                                           NSUnderlyingErrorKey: error as NSError])
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.state == .failed,
                                      self.outputRenderQueue.generation == generation else { return }
                                self.delegate?.codecDidFailed(track: self, error: failure)
                            }
                        }
                    }
                }
            }
        }
        if options.decodeAudioTime == 0, mediaType == .audio {
            options.decodeAudioTime = CACurrentMediaTime()
        }
        if options.decodeVideoTime == 0, mediaType == .video {
            options.decodeVideoTime = CACurrentMediaTime()
        }
    }
}

final class AsyncPlayerItemTrack<Frame: MEFrame>: SyncPlayerItemTrack<Frame> {
    private let ordersNativeVideoPTS: Bool
    override var isEndOfFile: Bool {
        didSet { if isEndOfFile { packetQueue.wake() } }
    }
    override var isDecoderDrained: Bool { state == .finished }
    private let operationQueue = OperationQueue()
    private var decodeOperation: BlockOperation!
    private let decoderWorkLock = NSLock()
    private var decoderWork: [ObjectIdentifier: (UInt64, () -> Void)] = [:]
    override fileprivate func scheduleDecoderFailure(_ decoder: DecodeProtocol, generation: UInt64,
                                                       work: @escaping () -> Void) {
        decoderWorkLock.withLock {
            let key = ObjectIdentifier(decoder)
            if decoderWork[key]?.0 != generation { decoderWork[key] = (generation, work) }
        }
        packetQueue.wake()
    }
    private func drainDecoderWork() {
        let work = decoderWorkLock.withLock { () -> [() -> Void] in
            let pending = decoderWork.values.map { $0.1 }
            decoderWork.removeAll()
            return pending
        }
        for body in work { body() }
    }
    // 无缝播放使用的PacketQueue
    private var loopPacketQueue: CircularBuffer<Packet>?
    var packetQueue = AsyncPlayerItemTrack<Frame>.makePacketQueue()
    var decodeCatchUpClock: (() -> TimeInterval?)?
    var onDroppedPackets: ((Int) -> Void)?
    override var packetCount: Int { packetQueue.count }
    override var packetByteCount: Int64 { packetQueue.byteCount + (loopPacketQueue?.byteCount ?? 0) }
    override var loadedTime: TimeInterval { packetQueue.bufferedDuration + super.loadedTime }
    private static func makePacketQueue() -> CircularBuffer<Packet> {
        CircularBuffer<Packet>(sizeOf: { Int64($0.size) }, durationOf: { packet in
            let duration = packet.timebase.cmtime(for: packet.duration).seconds
            if duration.isFinite, duration > 0 { return duration }
            let fps = packet.assetTrack.nominalFrameRate
            return fps.isFinite && fps > 0 ? 1 / TimeInterval(fps) : 0
        })
    }
    override var isLoopModel: Bool {
        didSet {
            if isLoopModel {
                loopPacketQueue = Self.makePacketQueue()
                isEndOfFile = true
            } else {
                if let loopPacketQueue {
                    packetQueue.shutdown()
                    packetQueue = loopPacketQueue
                    self.loopPacketQueue = nil
                    if decodeOperation.isFinished {
                        decode()
                    }
                }
            }
        }
    }

    required init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions) {
        ordersNativeVideoPTS = mediaType == .video && !options.isLiveStreaming &&
            options.formatName.split(separator: ",").contains { $0 == "mov" || $0 == "mp4" }
        super.init(mediaType: mediaType, frameCapacity: frameCapacity, options: options)
        operationQueue.name = "KSPlayer_" + mediaType.rawValue
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .userInteractive
    }

    override func putPacket(packet: Packet) {
        guard state != .failed, state != .closed else { return }
        let generation = packet.decodeGeneration ?? outputRenderQueue.generation
        guard outputRenderQueue.generation == generation else { return }
        packet.decodeGeneration = generation
        guard let destination = isLoopModel ? loopPacketQueue : packetQueue else { return }
        if ordersNativeVideoPTS, packet.needsNativePresentationOrder, let timeline = destination.videoPresentationTimeline {
            packet.nativePresentationTimeline = timeline
            packet.nativePresentationRun = timeline.inputRun(for: packet.nativePresentationDTS)
        }
        destination.push(packet)
    }

    override func decode() {
        isEndOfFile = false
        guard operationQueue.operationCount == 0 else { return }
        decodeOperation = BlockOperation { [weak self] in
            guard let self else { return }
            Thread.current.name = self.operationQueue.name
            Thread.current.stackSize = KSOptions.stackSize
            self.decodeThread()
        }
        decodeOperation.queuePriority = .veryHigh
        decodeOperation.qualityOfService = .userInteractive
        operationQueue.addOperation(decodeOperation)
    }

    private func decodeThread() {
        defer {
            decoderMap.values.forEach { $0.shutdown() }
            decoderMap.removeAll()
            decoderWorkLock.withLock { decoderWork.removeAll() }
        }
        guard state != .closed else { return }
        state = .decoding
        isEndOfFile = false
        decoderMap.values.forEach { $0.decode() }
        outerLoop: while !decodeOperation.isCancelled {
            drainDecoderWork()
            switch state {
            case .idle:
                break outerLoop
            case .finished, .closed, .failed:
                break outerLoop
            case .flush:
                let generation = outputRenderQueue.generation
                decoderMap.values.forEach { $0.doFlushCodec() }
                outputRenderQueue.perform(ifGeneration: generation) { self.state = .decoding }
            case .decoding:
                if isEndOfFile, packetQueue.count == 0 {
                    let generation = outputRenderQueue.generation
                    // Native callbacks may still own the final submitted
                    // pictures. Publish EOF only after they have reached the
                    // output queue; a concurrent seek/close keeps its state.
                    for case let decoder as VideoToolboxDecode in decoderMap.values {
                        decoder.drainFrames()
                    }
                    outputRenderQueue.perform(ifGeneration: generation) {
                        if self.state == .decoding, self.isEndOfFile { self.state = .finished }
                    }
                } else {
                    let queuedPacket = packetQueue.pop(wait: true)
                    // pop has released the packet queue lock before notifying
                    // the demux admission gate, avoiding lock-order inversion.
                    packetCapacityChanged?()
                    guard let packet = queuedPacket, state != .closed,
                          let generation = packet.decodeGeneration,
                          outputRenderQueue.generation == generation else {
                        continue
                    }
                    // A seek can occur while pop sleeps. Its first new packet
                    // may wake that call while the decoder still needs flushing.
                    // Keep that packet (especially a GOP keyframe), flush, and
                    // reject it only if another seek has superseded its timeline.
                    if state == .flush {
                        decoderMap.values.forEach { $0.doFlushCodec() }
                        guard outputRenderQueue.perform(ifGeneration: generation, { self.state = .decoding }) else { continue }
                    }
                    guard state == .decoding, outputRenderQueue.generation == generation else { continue }
                    let currentPacket = catchUpToQueuedKeyframe(from: packet, generation: generation)
                    autoreleasepool {
                        doDecode(packet: currentPacket)
                    }
                }
            }
        }
    }

    /// When a pure I/P ultra-high-rate video stream (such as 8K120) exceeds the
    /// hardware decoder's frame-rate ceiling, skipping stale non-keyframe packets
    /// directly to an already-queued clean keyframe on the sole decode worker
    /// keeps audio synchronized and prevents 128 MiB packet-budget starvation.
    private func catchUpToQueuedKeyframe(from packet: Packet, generation: UInt64) -> Packet {
        guard mediaType == .video,
              !packet.isKeyFrame,
              !isLoopModel,
              packet.assetTrack.codecpar.video_delay == 0,
              packet.seconds.isFinite,
              packet.seconds >= seekTime,
              let clock = decodeCatchUpClock?(),
              clock.isFinite
        else { return packet }
        let fps = packet.assetTrack.nominalFrameRate
        let maxDimension = max(packet.assetTrack.codecpar.width, packet.assetTrack.codecpar.height)
        guard fps.isFinite, (fps > 65 && maxDimension >= 3840) || (fps > 45 && maxDimension >= 7000) else {
            return packet
        }
        let lag = clock - packet.seconds
        let threshold = outputRenderQueue.count == 0 ? 0.15 : 0.25
        guard lag >= threshold,
              let caughtUp = packetQueue.skipToLatest(where: { candidate in
                  guard candidate.decodeGeneration == generation,
                        candidate.isKeyFrame,
                        candidate.seconds.isFinite,
                        candidate.seconds > packet.seconds,
                        candidate.seconds <= clock + 0.04,
                        let raw = candidate.corePacket?.pointee,
                        raw.flags & (AV_PKT_FLAG_DISCARD | AV_PKT_FLAG_CORRUPT) == 0,
                        raw.pts != .min
                  else { return false }
                  return true
              }) else {
            return packet
        }
        onDroppedPackets?(caughtUp.skipped + 1)
        packetCapacityChanged?()
        return caughtUp.item
    }

    override func seek(time: TimeInterval) {
        if decodeOperation.isFinished {
            decode()
        }
        packetQueue.flush()
        super.seek(time: time)
        loopPacketQueue = nil
    }

    override func shutdown() {
        operationQueue.cancelAllOperations()
        super.shutdown()
        packetQueue.shutdown()
    }

    override func shutdownAndWait() {
        // A native completion may be blocked on the bounded picture queue.
        // Release both waits before joining its sole decode worker.
        shutdown()
        operationQueue.waitUntilAllOperationsAreFinished()
        decoderMap.values.forEach { $0.shutdown() }
        decoderMap.removeAll()
        decoderWorkLock.withLock { decoderWork.removeAll() }
    }
}

private final class UnavailableDolbyVisionDecode: DecodeProtocol {
    func decode() {}
    func doFlushCodec() {}
    func shutdown() {}
    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        completionHandler(.failure(NSError(domain: "KSPlayer.DolbyVision", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "This Dolby Vision stream requires a compatible native decoder."])))
    }
}

public extension Dictionary {
    mutating func value(for key: Key, default defaultValue: @autoclosure () -> Value) -> Value {
        if let value = self[key] {
            return value
        } else {
            let value = defaultValue()
            self[key] = value
            return value
        }
    }
}

protocol DecodeProtocol: AnyObject {
    func decode()
    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void)
    func doFlushCodec()
    func shutdown()
}

extension SyncPlayerItemTrack {
    func makeDecode(assetTrack: FFmpegAssetTrack) -> DecodeProtocol {
        autoreleasepool {
            if mediaType == .subtitle {
                return SubtitleDecode(assetTrack: assetTrack, options: options)
            } else {
                if mediaType == .video, self is AsyncPlayerItemTrack<Frame>,
                   options.asynchronousDecompression, options.hardwareDecode,
                   let session = DecompressionSession(assetTrack: assetTrack, options: options)
                {
                    options.onVideoDecoderChanged?("VideoToolbox")
                    return VideoToolboxDecode(options: options, session: session)
                } else if mediaType == .video, assetTrack.requiresNativeDolbyVision {
                    // P5 and converted P8.1 require their native Dolby/RPU
                    // processing; ordinary software HEVC would lose that work.
                    return UnavailableDolbyVisionDecode()
                } else {
                    if mediaType == .video { options.onVideoDecoderChanged?("FFmpeg") }
                    return FFmpegDecode(assetTrack: assetTrack, options: options)
                }
            }
        }
    }
}
