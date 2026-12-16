//
//  VideoToolboxDecode.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/10.
//

import FFmpegKit
#if canImport(VideoToolbox)
import VideoToolbox

class VideoToolboxDecode: DecodeProtocol {
    private final class SubmissionSlots {
        private let condition = NSCondition()
        private let maximum: Int
        private var available: Int
        init(value: Int) { maximum = value; available = value }
        var hasPendingFrames: Bool {
            condition.lock(); defer { condition.unlock() }
            return available < maximum
        }
        func wait() {
            condition.lock(); defer { condition.unlock() }
            while available == 0 { condition.wait() }
            available -= 1
        }
        func signal() {
            condition.lock(); defer { condition.unlock() }
            available += 1
            condition.signal()
        }
    }

    private var session: DecompressionSession {
        didSet {
            VTDecompressionSessionInvalidate(oldValue.decompressionSession)
            // Invalidation may retire old callbacks. Their captured permits
            // belong to that session, never to the replacement's new slots.
            diagnosticLock.withLock {
                submissionSlots = SubmissionSlots(value: maximumSubmitted)
                reportedSlowCallback = false
            }
        }
    }

    private let options: KSOptions
    private var startTime = Int64(0)
    private var lastPosition = Int64(0)
    private var needReconfig = false
    private var awaitingLiveKeyFrame = false
    private let maximumSubmitted: Int
    private var submissionSlots: SubmissionSlots
    private let diagnosticLock = NSLock()
    private var reportedSlowCallback = false
    var hasPendingFrames: Bool {
        diagnosticLock.withLock { submissionSlots }.hasPendingFrames
    }

    init(options: KSOptions, session: DecompressionSession) {
        self.options = options
        self.session = session
        maximumSubmitted = min(8, max(2, Int(options.videoFrameMaxCount(fps: session.assetTrack.nominalFrameRate,
            naturalSize: session.assetTrack.naturalSize, isLive: options.isLiveStreaming))))
        submissionSlots = SubmissionSlots(value: maximumSubmitted)
        options.onDolbyDiagnostic?("stage=vt-submission mode=incremental maximum=\(maximumSubmitted)")
    }

    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        if needReconfig {
            // 解决从后台切换到前台，解码失败的问题
            guard let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options,
                formatDescription: session.formatDescription) else {
                completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: kVTInvalidSessionErr)))
                return
            }
            session = replacement
            doFlushCodec()
            needReconfig = false
        }
        guard let corePacket = packet.corePacket?.pointee, let data = corePacket.data else {
            return
        }
        if options.isLiveStreaming, corePacket.flags & AV_PKT_FLAG_CORRUPT != 0 {
            // Known TS loss is not a hardware capability failure. Leave this
            // decoder selected, retire its references, then resume at the next
            // clean keyframe. The output watchdog bounds a missing keyframe.
            awaitingLiveKeyFrame = true
            return
        }
        if awaitingLiveKeyFrame {
            guard packet.isKeyFrame else { return }
            VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
            guard let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options,
                formatDescription: session.formatDescription) else {
                completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: kVTInvalidSessionErr)))
                return
            }
            session = replacement
            awaitingLiveKeyFrame = false
        }
        do {
            if packet.isKeyFrame, session.assetTrack.isAnnexB, corePacket.size > 0,
               let updated = VideoNALFormat.updatedFormatDescription(sample: Data(bytesNoCopy: data, count: Int(corePacket.size), deallocator: .none),
                    current: session.formatDescription) {
                // Drain old callbacks before invalidating their native session.
                // They keep their own format/timing metadata; the current packet
                // must be decoded exactly once with the new SPS/PPS.
                VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
                guard let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options,
                    formatDescription: updated) else {
                    throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: kVTVideoDecoderUnsupportedDataFormatErr)
                }
                session = replacement
            }
            let decodingSession = session
            let sampleBuffer = try decodingSession.formatDescription.getSampleBuffer(annexB: decodingSession.assetTrack.isAnnexB,
                lengthFieldBytes: decodingSession.assetTrack.nalLengthFieldBytes, isConvertNALSize: decodingSession.assetTrack.isConvertNALSize,
                data: data, size: Int(corePacket.size), storage: corePacket.buf)
            let flags: VTDecodeFrameFlags = [
                ._EnableAsynchronousDecompression,
            ]
            var flagOut = VTDecodeInfoFlags.frameDropped
            let timestamp = packet.timestamp
            let packetFlags = corePacket.flags
            let duration = corePacket.duration
            let size = corePacket.size
            // Refill one bounded native slot as each callback completes. A
            // wait-for-all barrier every eight inputs drains decoder overlap
            // even when earlier callbacks have already returned their slots.
            // Only this decode worker waits; callbacks hold no gate lock while
            // delivering output into the bounded picture queue.
            let submissionSlots = diagnosticLock.withLock { self.submissionSlots }
            submissionSlots.wait()
            let submittedAt = options.onDolbyDiagnostic == nil ? 0 : ProcessInfo.processInfo.systemUptime
            let status = VTDecompressionSessionDecodeFrame(decodingSession.decompressionSession, sampleBuffer: sampleBuffer, flags: flags, infoFlagsOut: &flagOut) { [weak self] status, infoFlags, imageBuffer, _, _ in
                defer { submissionSlots.signal() }
                guard let self else {
                    return
                }
                self.diagnoseCallbackLatency(since: submittedAt)
                guard status == noErr else {
                    completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)))
                    return
                }
                guard !infoFlags.contains(.frameDropped), let imageBuffer else { return }
                // The decoder may still use the surface as a reference picture.
                if infoFlags.contains(.imageBufferModifiable) {
                    VideoColorMetadata.fillDisplayEdges(imageBuffer)
                }
                decodingSession.applyOutputMetadata(to: imageBuffer)
                let frame = VideoVTBFrame(fps: decodingSession.assetTrack.nominalFrameRate, isDovi: decodingSession.assetTrack.dovi != nil)
                if !self.options.isLiveStreaming, let timeline = packet.nativePresentationTimeline {
                    frame.nativePresentationTimeline = timeline
                    frame.nativePresentationPTS = packet.nativePresentationPTS
                    frame.nativePresentationRun = packet.nativePresentationRun
                    frame.nativePresentationReorderDepth = max(0, Int(decodingSession.assetTrack.codecpar.video_delay))
                }
                frame.corePixelBuffer = imageBuffer
                frame.timebase = decodingSession.assetTrack.timebase
                if packet.isKeyFrame, packetFlags & AV_PKT_FLAG_DISCARD != 0, self.lastPosition > 0 {
                    self.startTime = self.lastPosition - timestamp
                }
                self.lastPosition = max(self.lastPosition, timestamp)
                frame.position = packet.position
                frame.timestamp = self.startTime + timestamp
                frame.duration = duration
                frame.size = size
                self.lastPosition += frame.duration
                completionHandler(.success(frame))
            }
            guard status != noErr else { return }
            // VideoToolbox guarantees no output callback when submission
            // itself fails, so this path owns the permit's single release.
            submissionSlots.signal()
            if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                if packet.isKeyFrame {
                    throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
                } else {
                    // 解决从后台切换到前台，解码失败的问题
                    needReconfig = true
                }
            } else {
                throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
            }
        } catch {
            completionHandler(.failure(error))
        }
    }

    private func diagnoseCallbackLatency(since submittedAt: TimeInterval) {
        guard submittedAt > 0 else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - submittedAt
        guard elapsed >= 0.25 else { return }
        let shouldReport = diagnosticLock.withLock { () -> Bool in
            guard !reportedSlowCallback else { return false }
            reportedSlowCallback = true
            return true
        }
        // This includes native scheduling and preceding client callbacks; it
        // does not assert that the hardware decoder alone consumed the time.
        if shouldReport {
            options.onDolbyDiagnostic?("stage=vt-callback-latency seconds=\(elapsed) maximum=\(maximumSubmitted)")
        }
    }

    func drainFrames() {
        VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
    }

    func doFlushCodec() {
        // Build 107 root fix: a seek flush must retire the VT session, not
        // merely wait for its asynchronous frames. Waiting keeps the old
        // reference pictures; a backward seek near the head (target 0 from
        // ~4.7s, diagnostics 2026-12-16) can wedge the session so no
        // callback ever returns and the wait itself never completes.
        // Recreating the session clears references; didSet invalidates the
        // old session and resets submission slots. Stale callbacks are
        // dropped by the track's generation guard.
        if let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options,
            formatDescription: session.formatDescription) {
            session = replacement
        } else {
            VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
        }
        lastPosition = 0
        startTime = 0
        awaitingLiveKeyFrame = false
    }

    func shutdown() {
        VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
        VTDecompressionSessionInvalidate(session.decompressionSession)
    }

    func decode() {
        lastPosition = 0
        startTime = 0
    }
}

class DecompressionSession {
    fileprivate let formatDescription: CMFormatDescription
    fileprivate let decompressionSession: VTDecompressionSession
    fileprivate var assetTrack: FFmpegAssetTrack
    private let preserveInputColor: Bool
    init?(assetTrack: FFmpegAssetTrack, options: KSOptions, formatDescription replacement: CMFormatDescription? = nil) {
        self.assetTrack = assetTrack
        guard let pixelFormatType = assetTrack.pixelFormatType, let formatDescription = replacement ?? assetTrack.formatDescription else {
            return nil
        }
        self.formatDescription = formatDescription
        #if os(macOS)
        VTRegisterProfessionalVideoWorkflowVideoDecoders()
        if #available(macOS 11.0, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(formatDescription.mediaSubType.rawValue)
        }
        #endif
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let attributes: NSMutableDictionary = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormatType,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferWidthKey: dimensions.width,
            kCVPixelBufferHeightKey: dimensions.height,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var session: VTDecompressionSession?
        // swiftlint:disable line_length
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: formatDescription, decoderSpecification: CMFormatDescriptionGetExtensions(formatDescription), imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session)
        // swiftlint:enable line_length
        guard status == noErr, let decompressionSession = session else {
            return nil
        }
        if #available(iOS 14.0, tvOS 14.0, macOS 11.0, *) {
            VTSessionSetProperty(decompressionSession, key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                                 value: kCFBooleanTrue)
        }
        if let destinationDynamicRange = options.availableDynamicRange(nil) {
            let pixelTransferProperties = [kVTPixelTransferPropertyKey_DestinationColorPrimaries: destinationDynamicRange.colorPrimaries,
                                           kVTPixelTransferPropertyKey_DestinationTransferFunction: destinationDynamicRange.transferFunction,
                                           kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: destinationDynamicRange.yCbCrMatrix]
            VTSessionSetProperty(decompressionSession,
                                 key: kVTDecompressionPropertyKey_PixelTransferProperties,
                                 value: pixelTransferProperties as CFDictionary)
            preserveInputColor = false
        } else {
            preserveInputColor = assetTrack.dovi?.dv_profile != 5
        }
        self.decompressionSession = decompressionSession
    }

    fileprivate func applyOutputMetadata(to pixelBuffer: CVPixelBuffer) {
        // P5 is converted by the Dolby native decoder. Never tag unconverted
        // IPT samples as ordinary BT2020 YUV by copying container labels.
        guard preserveInputColor else { return }
        func currentColor(_ key: CFString) -> CFString? {
            (CMFormatDescriptionGetExtension(formatDescription, extensionKey: key) as? String).map { $0 as CFString }
        }
        VideoColorMetadata.applyMissing(pixelBuffer: pixelBuffer,
            primaries: currentColor(kCMFormatDescriptionExtension_ColorPrimaries) ?? assetTrack.codecpar.color_primaries.colorPrimaries,
            transfer: currentColor(kCMFormatDescriptionExtension_TransferFunction) ?? assetTrack.codecpar.color_trc.transferFunction,
            matrix: currentColor(kCMFormatDescriptionExtension_YCbCrMatrix) ?? assetTrack.codecpar.color_space.ycbcrMatrix)
        let description = formatDescription
        for (formatKey, bufferKey) in [
            (kCMFormatDescriptionExtension_MasteringDisplayColorVolume, kCVImageBufferMasteringDisplayColorVolumeKey),
            (kCMFormatDescriptionExtension_ContentLightLevelInfo, kCVImageBufferContentLightLevelInfoKey),
        ] {
            if CVBufferGetAttachment(pixelBuffer, bufferKey, nil) == nil,
               let value = CMFormatDescriptionGetExtension(description, extensionKey: formatKey) {
                CVBufferSetAttachment(pixelBuffer, bufferKey, value, .shouldPropagate)
            }
        }
    }
}
#endif

extension CMFormatDescription {
    fileprivate func getSampleBuffer(annexB: Bool, lengthFieldBytes: Int, isConvertNALSize: Bool,
                                    data: UnsafeMutablePointer<UInt8>, size: Int, storage: UnsafeMutablePointer<AVBufferRef>?) throws -> CMSampleBuffer {
        guard size > 0 else { throw VideoNALFormat.InvalidSample.malformedNAL }
        if annexB || isConvertNALSize {
            // Conversion reads the packet synchronously. The block passed to
            // asynchronous VideoToolbox still owns its converted payload.
            let native = try VideoNALFormat.sampleData(Data(bytesNoCopy: data, count: size, deallocator: .none), annexB: annexB,
                                                       lengthFieldBytes: lengthFieldBytes)
            return try createSampleBuffer(owned: native as NSData)
        }
        if let storage, let base = storage.pointee.data {
            // FFmpeg packets can point into their allocation. Keep a separate
            // FFmpeg reference for the native block, including past a seek or
            // packet unref. Borrowed bytes outside that allocation need a copy.
            let offset = UInt(bitPattern: data) &- UInt(bitPattern: base)
            let capacity = UInt(storage.pointee.size)
            if offset <= capacity, UInt(size) <= capacity - offset, let reference = av_buffer_ref(storage) {
                let owned = NSData(bytesNoCopy: data, length: size) { _, _ in
                    var retained: UnsafeMutablePointer<AVBufferRef>? = reference
                    av_buffer_unref(&retained)
                }
                return try createSampleBuffer(owned: owned)
            }
        }
        return try createSampleBuffer(data: data, size: size)
    }

    private func createSampleBuffer(data: UnsafeRawPointer?, size: Int) throws -> CMSampleBuffer {
        var blockBuffer: CMBlockBuffer?
        // swiftlint:disable line_length
        // This packet has no backing reference covering the submitted bytes.
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &blockBuffer)
        if status == noErr, let blockBuffer, let data {
            status = CMBlockBufferReplaceDataBytes(with: data, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: size)
        }
        guard status == noErr, let blockBuffer else {
            throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
        }
        return try createSampleBuffer(block: blockBuffer)
        // swiftlint:enable line_length
    }

    private func createSampleBuffer(owned: NSData) throws -> CMSampleBuffer {
        // The block retains the bytes independently of the output callback.
        let bytes = UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(mutating: owned.bytes), count: owned.length)
        let block = try CMBlockBuffer(buffer: bytes, deallocator: { _, _ in withExtendedLifetime(owned) {} })
        return try createSampleBuffer(block: block)
    }

    private func createSampleBuffer(block: CMBlockBuffer) throws -> CMSampleBuffer {
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: self, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 0,
            sampleSizeArray: nil, sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else {
            throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
        }
        return sampleBuffer
    }
}

extension CMVideoCodecType {
    var avc: String {
        switch self {
        case kCMVideoCodecType_MPEG4Video:
            return "esds"
        case kCMVideoCodecType_H264:
            return "avcC"
        case kCMVideoCodecType_HEVC:
            return "hvcC"
        case kCMVideoCodecType_VP9:
            return "vpcC"
        case kCMVideoCodecType_AV1:
            return "av1C"
        default: return "avcC"
        }
    }
}
