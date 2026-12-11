import Foundation
import CoreVideo
import Metal
import QuartzCore

public enum KSNativeVideoEnhancementCapabilities {
    public static var available: Bool { MTLCreateSystemDefaultDevice() != nil }
    public static let maximumSuperResolutionInput = CGSize(width: 640, height: 360)
}

public struct KSNativeVideoEnhancementStatus {
    public fileprivate(set) var generatedFrames = 0
    public fileprivate(set) var presentedFrames = 0
    public fileprivate(set) var superResolutionFrames = 0
    public fileprivate(set) var note = "关闭"
}

/// Main-thread scheduling only. A single worker owns image processing and the
/// ML model; generation checks discard stale work without blocking a seek.
@MainActor final class KSNativeVideoEnhancement {
    private let worker = DispatchQueue(label: "KSPlayer.NativeVideoEnhancement", qos: .userInitiated)
    private let processor = KSNativeVideoEnhancementProcessor()
    private var generation: UInt64 = 0
    private var decoderGeneration: UInt64?
    private var busy = false
    private var enabled = false
    private var smooth = false
    private var upscale = false
    private var rate = 1.0
    private var lastSource: VideoVTBFrame?
    private var lastSubmittedEnd = -Double.infinity
    private var outputs: [VideoVTBFrame] = []
    private var sourceReplacements: [Double: VideoVTBFrame] = [:]
    private var lastSettingsRead = -Double.infinity
    private var sourceSmooth = false
    private var sourceUpscale = false
    private var slowJobs = 0
    private var configuredTarget = CGSize.zero
    private(set) var usesNativeSurface = false
    private(set) var status = KSNativeVideoEnhancementStatus()

    init() {
        processor.modelURL = Bundle.module.url(forResource: "FSRCNNx2", withExtension: "mlmodelc")
    }

    func invalidate() {
        generation &+= 1
        decoderGeneration = nil
        lastSource = nil; outputs.removeAll(); sourceReplacements.removeAll()
        usesNativeSurface = false
        lastSubmittedEnd = -.infinity
        // A running job keeps its permit until its completion. Repeated seeks
        // can never accumulate a queue of expensive old-episode jobs.
    }

    func configure(allowed: Bool, playbackRate: Float, target: CGSize) {
        let now = CACurrentMediaTime()
        if now - lastSettingsRead > 0.25 {
            lastSettingsRead = now
            sourceSmooth = UserDefaults.standard.bool(forKey: "videoSmoothMotion")
            sourceUpscale = UserDefaults.standard.bool(forKey: "videoUpscale")
        }
        let powerAllowed: Bool
        #if os(iOS)
        powerAllowed = !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState == .nominal
        #else
        powerAllowed = ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        #endif
        let nextEnabled = allowed && powerAllowed && (sourceSmooth || sourceUpscale)
        let nextRate = Double(playbackRate)
        if nextEnabled != enabled || sourceSmooth != smooth || sourceUpscale != upscale || rate != nextRate || target != configuredTarget {
            invalidate()
        }
        enabled = nextEnabled; smooth = sourceSmooth; upscale = sourceUpscale; rate = nextRate; configuredTarget = target
        if !enabled {
            status.note = !powerAllowed ? "低电量或温控暂停增强" : "关闭"
        }
    }

    var wantsSmoothing: Bool { enabled && smooth }

    func prepare(snapshot: KSVideoEnhancementSnapshot?, pending: VideoVTBFrame?) {
        guard enabled else { return }
        guard let snapshot, snapshot.mediaTime.isFinite else { status.note = "等待音频主时钟与解码前瞻"; return }
        if decoderGeneration != snapshot.generation {
            invalidate(); decoderGeneration = snapshot.generation
        }
        guard !busy else { return }
        var seen = Set<ObjectIdentifier>()
        let frames = ([lastSource, pending].compactMap { $0 } + snapshot.frames)
            .filter { seen.insert(ObjectIdentifier($0)).inserted }.sorted { $0.seconds < $1.seconds }
        guard frames.count >= 2 else { return }
        for index in 0..<(frames.count - 1) {
            let previous = frames[index], current = frames[index + 1]
            let start = previous.seconds, end = current.seconds
            guard end > snapshot.mediaTime + 0.002, end > lastSubmittedEnd + 0.000001,
                  start <= snapshot.mediaTime + 0.08, end - start > 0.015, end - start < 0.085 else { continue }
            guard Self.supported(previous), Self.supported(current),
                  let a = previous.corePixelBuffer?.cvPixelBuffer, let b = current.corePixelBuffer?.cvPixelBuffer else {
                invalidate(); status.note = "HDR、10 位或特殊格式使用原画"; return
            }
            let width = CVPixelBufferGetWidth(a), height = CVPixelBufferGetHeight(a)
            guard width == CVPixelBufferGetWidth(b), height == CVPixelBufferGetHeight(b),
                  width <= 1920, height <= 1080 else {
                invalidate(); status.note = "格式切换或超出 1080p 预算，使用原画"; return
            }
            let pixels = width * height, now = CACurrentMediaTime()
            let motionBudget = KSNativeEnhancementBudget.shared.allows(pixels: pixels, superResolution: false, now: now)
            let modelBudget = KSNativeEnhancementBudget.shared.allows(pixels: pixels, superResolution: true, now: now)
            let shouldSmooth = smooth && motionBudget && Double(previous.fps) * rate < 47 && rate >= 0.5 && rate <= 2
            let shouldUpscale = upscale && width <= 640 && height <= 360 &&
                modelBudget &&
                (configuredTarget.width > CGFloat(width) * 1.05 || configuredTarget.height > CGFloat(height) * 1.05)
            guard shouldSmooth || shouldUpscale else {
                if !motionBudget || !modelBudget { status.note = "该尺寸处理超预算，暂用原画"; return }
                status.note = upscale ? "ML 超分限 640×360 以内且需要放大的 SDR 片源" : "当前帧率无需补帧"; return
            }
            usesNativeSurface = true
            let outputRate: Double = abs(Double(previous.fps) - 24_000.0 / 1001) < 0.02 || abs(Double(previous.fps) - 30_000.0 / 1001) < 0.02 ? 60_000.0 / 1001 : 60
            let times = shouldSmooth ? KSNativeEnhancementGrid.times(from: start, to: end, outputRate: outputRate, playbackRate: rate) : []
            let phases = times.map { ($0 - start) / (end - start) }
            busy = true; lastSubmittedEnd = end
            let epoch = generation
            let interval = (end - start) / max(rate, 0.25)
            let processor = self.processor
            worker.async { [weak self] in
                let begun = CACurrentMediaTime()
                let result = autoreleasepool { processor.process(previous: a, current: b, phases: phases, upscale: shouldUpscale) }
                let elapsed = CACurrentMediaTime() - begun
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.busy = false
                    guard self.generation == epoch, self.enabled else { return }
                    // A cold model load gets no unlimited retries. Three slow
                    // intervals lower the shared budget for the next episode.
                    if elapsed > min(0.045, interval * 0.9) { self.slowJobs += 1 } else { self.slowJobs = max(0, self.slowJobs - 1) }
                    if self.slowJobs >= 3 {
                        KSNativeEnhancementBudget.shared.recordSlow(pixels: pixels,
                            superResolution: shouldUpscale, now: CACurrentMediaTime())
                        self.slowJobs = 0
                        self.invalidate(); self.status.note = "处理超预算，暂用原画"; return
                    }
                    if result.sceneCut { self.status.note = "切镜使用原画"; return }
                    if result.frames.isEmpty && !result.usedSuperResolution {
                        self.usesNativeSurface = false
                        self.status.note = "增强后端未产出画面，使用原画"
                        return
                    }
                    for value in result.frames {
                        let pts = start + (end - start) * value.phase
                        self.outputs.append(Self.frame(buffer: value.buffer, time: pts, source: previous))
                    }
                    self.outputs.sort { $0.seconds < $1.seconds }
                    self.outputs = Array(self.outputs.suffix(6))
                    self.status.generatedFrames += result.frames.count
                    if let image = result.upscaledPrevious { self.sourceReplacements[start] = Self.frame(buffer: image, time: start, source: previous) }
                    if let image = result.upscaledCurrent { self.sourceReplacements[end] = Self.frame(buffer: image, time: end, source: current) }
                    for key in self.sourceReplacements.keys.sorted().dropLast(2) { self.sourceReplacements.removeValue(forKey: key) }
                    if result.usedSuperResolution { self.status.superResolutionFrames += 2 }
                    self.status.note = result.usedSuperResolution ? (shouldSmooth ? "运动补帧 + FSRCNN ×2" : "FSRCNN ML 超分 ×2") : "运动补偿插值"
                }
            }
            return
        }
    }

    func intermediate(at mediaTime: Double, after lastPresented: Double, before nextSource: Double?) -> VideoVTBFrame? {
        guard enabled, smooth, mediaTime.isFinite else { return nil }
        outputs.removeAll { $0.seconds <= lastPresented + 0.000001 || $0.seconds < mediaTime - 0.05 }
        return outputs.last { $0.seconds <= mediaTime + 0.002 && $0.seconds < (nextSource ?? .infinity) - 0.000001 }
    }

    func replacement(for frame: VideoVTBFrame) -> VideoVTBFrame? { enabled ? sourceReplacements[frame.seconds] : nil }
    func acceptedSource(_ frame: VideoVTBFrame) {
        if !Self.supported(frame), usesNativeSurface { invalidate() }
        lastSource = frame
    }
    func acceptedIntermediate() { status.presentedFrames += 1 }

    private static func supported(_ frame: VideoVTBFrame) -> Bool {
        guard !frame.isDovi, frame.edrMetaData == nil, let image = frame.corePixelBuffer, image.bitDepth <= 8 else { return false }
        return image.transferFunction != kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ &&
            image.transferFunction != kCVImageBufferTransferFunction_ITU_R_2100_HLG &&
            image.colorPrimaries != kCVImageBufferColorPrimaries_ITU_R_2020
    }

    private static func frame(buffer: CVPixelBuffer, time: Double, source: VideoVTBFrame) -> VideoVTBFrame {
        let frame = VideoVTBFrame(fps: source.fps, isDovi: false)
        frame.timebase = Timebase(num: 1, den: 1_000_000)
        frame.timestamp = Int64((time * 1_000_000).rounded())
        frame.duration = 0; frame.position = source.position; frame.corePixelBuffer = buffer
        if let ratio = source.corePixelBuffer?.aspectRatio { buffer.aspectRatio = ratio }
        return frame
    }
}
