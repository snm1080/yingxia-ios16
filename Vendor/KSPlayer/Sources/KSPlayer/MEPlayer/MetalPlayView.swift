//
//  MetalPlayView.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/11.
//

import AVFoundation
import Combine
import CoreMedia
#if canImport(MetalKit)
import MetalKit
#endif
public protocol DisplayLayerDelegate: NSObjectProtocol {
    func change(displayLayer: AVSampleBufferDisplayLayer)
}

public protocol VideoOutput: FrameOutput {
    var displayLayerDelegate: DisplayLayerDelegate? { get set }
    var options: KSOptions { get set }
    var displayLayer: AVSampleBufferDisplayLayer { get }
    var pixelBuffer: PixelBufferProtocol? { get }
    var playbackRate: Float { get set }
    init(options: KSOptions)
    func invalidate()
    func discardPendingFrame()
    @discardableResult func readNextFrame() -> Bool
}

public extension VideoOutput {
    var playbackRate: Float {
        get { 1 }
        set {}
    }
    func discardPendingFrame() {}
}

public final class MetalPlayView: UIView, VideoOutput {
    /// A separate PiP presenter consumes the same decoded frame. When it owns presentation,
    /// accepting that frame must not wait for an offscreen inline Metal drawable.
    public var pictureInPictureFrame: ((PixelBufferProtocol, CMTime) -> Bool)?
    public var pictureInPictureActive = false {
        didSet { if oldValue != pictureInPictureActive { updatePictureInPictureTimer() } }
    }
    private var pictureInPictureTimer: DispatchSourceTimer?
    private var outputPlaying = false
    public var displayLayer: AVSampleBufferDisplayLayer {
        displayView.displayLayer
    }

    private var isDovi: Bool = false
    private var formatDescription: CMFormatDescription? {
        didSet {
            options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
        }
    }

    private var fps = Float(60) {
        didSet {
            if fps != oldValue {
                updateDisplayCadence()
                options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
            }
        }
    }

    public var playbackRate: Float = 1 {
        didSet { if playbackRate != oldValue { updateDisplayCadence() } }
    }
    private var displayCadence: VideoDisplayCadence?
    /// Build 92 diagnostic: previous display-link tick time.
    private var lastTickTime: CFTimeInterval?
    private var pendingFrame: VideoVTBFrame?
    private var pendingForcedPicture = false
    private var forcedPictureAccepted = false
    private var forcedPictureRetry: DispatchWorkItem?
    private var forcedPictureRetryDeadline: CFTimeInterval?
    private var forcedPictureRetryEpoch: UInt64 = 0
    private var outputInvalidated = false
    private var outputUsesDisplayLayer: Bool?
    private var outputDisplay: DisplayEnum?
    private let nativeEnhancement = KSNativeVideoEnhancement()
    private var lastPresentedPTS = -Double.infinity
    public var nativeEnhancementStatus: KSNativeVideoEnhancementStatus { nativeEnhancement.status }

    public private(set) var pixelBuffer: PixelBufferProtocol?
    /// 用displayLink会导致锁屏无法draw，
    /// 用DispatchSourceTimer的话，在播放4k视频的时候repeat的时间会变长,
    /// 用MTKView的draw(in:)也是不行，会卡顿
    private var displayLink: CADisplayLink!
//    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    public var options: KSOptions
    public weak var renderSource: OutputRenderSourceDelegate? {
        didSet { discardPendingFrame() }
    }
    // AVSampleBufferAudioRenderer AVSampleBufferRenderSynchronizer AVSampleBufferDisplayLayer
    var displayView = AVSampleBufferDisplayView() {
        didSet {
            displayLayerDelegate?.change(displayLayer: displayView.displayLayer)
        }
    }

    private let metalView = MetalView()
    public weak var displayLayerDelegate: DisplayLayerDelegate?
    public init(options: KSOptions) {
        self.options = options
        super.init(frame: .zero)
        addSubview(displayView)
        addSubview(metalView)
        metalView.isHidden = true
        metalView.onDrawableReady = { [weak self] in self?.retryPendingPicture() }
        metalView.onClearRequested = { [weak self] in
            self?.cancelForcedPictureRetry()
            self?.pendingFrame = nil; self?.pendingForcedPicture = false; self?.forcedPictureAccepted = false
        }
        //        displayLink = CADisplayLink(block: renderFrame)
        displayLink = CADisplayLink(target: self, selector: #selector(renderFrame))
        // 一定要用common。不然在视频上面操作view的话，那就会卡顿了。
        displayLink.add(to: .main, forMode: .common)
        pause()
    }

    public func play() {
        lastTickTime = nil
        outputPlaying = true
        cancelForcedPictureRetry()
        metalView.invalidateDrawable()
        forcedPictureAccepted = false
        updateDisplayCadence()
        displayLink.isPaused = false
        updatePictureInPictureTimer()
    }

    public func pause() {
        lastTickTime = nil
        outputPlaying = false
        nativeEnhancement.invalidate()
        updatePictureInPictureTimer()
        cancelForcedPictureRetry()
        displayLink.isPaused = true
        pendingForcedPicture = false
        metalView.invalidateDrawable()
        forcedPictureAccepted = false
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        metalView.invalidateDrawable()
        if window == nil { pendingForcedPicture = false; cancelForcedPictureRetry() }
        updateDisplayCadence()
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        subview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            subview.leftAnchor.constraint(equalTo: leftAnchor),
            subview.topAnchor.constraint(equalTo: topAnchor),
            subview.bottomAnchor.constraint(equalTo: bottomAnchor),
            subview.rightAnchor.constraint(equalTo: rightAnchor),
        ])
    }

    override public var contentMode: UIViewContentMode {
        didSet {
            metalView.contentMode = contentMode
            switch contentMode {
            case .scaleToFill:
                displayView.displayLayer.videoGravity = .resize
            case .scaleAspectFit, .center:
                displayView.displayLayer.videoGravity = .resizeAspect
            case .scaleAspectFill:
                displayView.displayLayer.videoGravity = .resizeAspectFill
            default:
                break
            }
        }
    }

    #if canImport(UIKit)
    override public func touchesMoved(_ touches: Set<UITouch>, with: UIEvent?) {
        if options.display == .plane {
            super.touchesMoved(touches, with: with)
        } else {
            options.display.touchesMoved(touch: touches.first!)
        }
    }
    #else
    override public func touchesMoved(with event: NSEvent) {
        if options.display == .plane {
            super.touchesMoved(with: event)
        } else {
            options.display.touchesMoved(touch: event.allTouches().first!)
        }
    }
    #endif

    public func flush() {
        discardPendingFrame()
        pixelBuffer = nil
        if displayView.isHidden {
            metalView.clear()
        } else {
            displayView.displayLayer.flushAndRemoveImage()
        }
    }

    public func invalidate() {
        outputInvalidated = true
        outputPlaying = false
        updatePictureInPictureTimer()
        discardPendingFrame()
        displayLink.invalidate()
    }

    public func discardPendingFrame() {
        cancelForcedPictureRetry()
        nativeEnhancement.invalidate()
        lastPresentedPTS = -.infinity
        pendingFrame = nil; pendingForcedPicture = false; forcedPictureAccepted = false
        metalView.invalidateDrawable()
    }

    @discardableResult public func readNextFrame() -> Bool {
        if forcedPictureAccepted { forcedPictureAccepted = false; return true }
        return draw(force: true)
    }

//    deinit {
//        print()
//    }
}

extension MetalPlayView {
    private func updatePictureInPictureTimer() {
        let enabled = pictureInPictureActive && outputPlaying && !outputInvalidated
        // PiP's background-capable timer owns presentation while active. The
        // inline display link would otherwise wake at 60/120 Hz only to return.
        displayLink?.isPaused = !outputPlaying || pictureInPictureActive || outputInvalidated
        guard enabled else {
            pictureInPictureTimer?.setEventHandler {}
            pictureInPictureTimer?.cancel(); pictureInPictureTimer = nil
            return
        }
        guard pictureInPictureTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.pictureInPictureActive, self.outputPlaying, !self.outputInvalidated else { return }
            self.draw(force: false)
        }
        pictureInPictureTimer = timer
        timer.resume()
    }

    private func updateDisplayCadence() {
        guard KSOptions.preferredFrame, displayLink != nil else { return }
        #if canImport(UIKit)
        let screenMaximum = window?.screen.maximumFramesPerSecond ?? 60
        #else
        let screenMaximum = 60
        #endif
        let cadence = VideoDisplayCadence(sourceFPS: fps, playbackRate: playbackRate, screenMaximum: screenMaximum)
        guard cadence != displayCadence else { return }
        displayCadence = cadence
        let refreshRate = Float(cadence.framesPerSecond)
        if #available(iOS 15.0, tvOS 15.0, macOS 14.0, *) {
            displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: refreshRate, maximum: refreshRate, __preferred: refreshRate)
        } else {
            displayLink.preferredFramesPerSecond = cadence.framesPerSecond
        }
    }

    @objc private func renderFrame() {
        // Build 93: PiP timer owns presentation; reset the tick baseline
        // so the first tick after PiP does not count the whole PiP span.
        guard pictureInPictureTimer == nil else { lastTickTime = nil; return }
        // Build 92/93: tick interval plus scheduling lateness (callback
        // time minus the link's frame timestamp) and draw() duration
        // separate a blocked main thread from a slow draw. Pauses reset
        // the baseline in play()/pause() so idle gaps never count.
        let now = CACurrentMediaTime()
        let interval = lastTickTime.map { now - $0 }
        lastTickTime = now
        draw(force: false)
        if let interval {
            renderSource?.recordDisplayTick(interval: interval,
                                            scheduleLate: max(0, now - displayLink.timestamp),
                                            drawDuration: CACurrentMediaTime() - now)
        }
    }

    private func retryPendingPicture() {
        guard !outputInvalidated, pendingFrame != nil,
              !displayLink.isPaused || pendingForcedPicture else { return }
        let forced = pendingForcedPicture
        if draw(force: forced), forced { forcedPictureAccepted = true }
    }

    private func cancelForcedPictureRetry() {
        forcedPictureRetryEpoch &+= 1
        forcedPictureRetry?.cancel(); forcedPictureRetry = nil
        forcedPictureRetryDeadline = nil
    }

    private func scheduleForcedPictureRetry() {
        guard !outputInvalidated, displayLink.isPaused, pendingForcedPicture,
              let picture = pendingFrame, forcedPictureRetry == nil,
              let deadline = forcedPictureRetryDeadline, CACurrentMediaTime() < deadline else { return }
        let epoch = forcedPictureRetryEpoch
        let retry = DispatchWorkItem { [weak self, weak picture] in
            guard let self, let picture, self.forcedPictureRetryEpoch == epoch,
                  self.pendingFrame === picture else { return }
            self.forcedPictureRetry = nil
            guard self.displayLink.isPaused, self.pendingForcedPicture,
                  !self.outputInvalidated, CACurrentMediaTime() < deadline else { return }
            self.retryPendingPicture()
        }
        forcedPictureRetry = retry
        // A paused seek has no display tick after a nil drawable or layer
        // backpressure. Retry its same picture for at most one second; native
        // drawable-ready events can still deliver it after that deadline.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: retry)
    }

    private func nextOriginalFrame(force: Bool) -> VideoVTBFrame? {
        // The native decoder admits at most eight packets at once. Never spin
        // against a producer that keeps refilling the decoded frame queue.
        for _ in 0..<8 {
            guard let frame = pendingFrame ?? renderSource?.getVideoOutputRender(force: force) else { return nil }
            if frame.nativePresentationTimeline?.allows(frame.nativePresentationPTS, run: frame.nativePresentationRun) != false { return frame }
            pendingFrame = nil
            renderSource?.didDiscardLateVideoFrame()
        }
        return nil
    }

    @discardableResult private func draw(force: Bool) -> Bool {
        autoreleasepool {
            guard !outputInvalidated else { return false }
            defer { scheduleForcedPictureRetry() }
            #if canImport(UIKit)
            let scale = window?.screen.scale ?? 1
            let localDisplay = window?.screen === UIScreen.main
            #else
            let scale: CGFloat = 1
            let localDisplay = true
            #endif
            nativeEnhancement.configure(allowed: !force && outputPlaying && !pictureInPictureActive &&
                localDisplay && window != nil && options.display == .plane,
                playbackRate: playbackRate, target: CGSize(width: bounds.width * scale, height: bounds.height * scale))
            let snapshot = force ? nil : renderSource?.videoEnhancementSnapshot()
            nativeEnhancement.prepare(snapshot: snapshot, pending: pendingFrame)
            // The Metal renderer accepts both decoder NV12 and processed BGRA
            // without rebuilding a sample-buffer display layer every frame.
            let usesDisplayLayer = options.isUseDisplayLayer() && !nativeEnhancement.usesNativeSurface
            if outputUsesDisplayLayer != usesDisplayLayer || outputDisplay != options.display {
                metalView.invalidateDrawable()
                outputUsesDisplayLayer = usesDisplayLayer; outputDisplay = options.display
            }
            let sourceFrame = nextOriginalFrame(force: force)
            pendingFrame = sourceFrame
            let intermediate = snapshot.flatMap { nativeEnhancement.intermediate(at: $0.mediaTime,
                after: lastPresentedPTS, before: sourceFrame?.seconds) }
            let isIntermediate = intermediate != nil && (sourceFrame == nil || sourceFrame!.seconds > (snapshot?.mediaTime ?? 0) + 0.002)
            guard let frame = isIntermediate ? intermediate : sourceFrame.map({ nativeEnhancement.replacement(for: $0) ?? $0 }) else { return false }
            if force && !pendingForcedPicture {
                cancelForcedPictureRetry()
                forcedPictureRetryDeadline = CACurrentMediaTime() + 1
            }
            pendingForcedPicture = pendingForcedPicture || force
            guard let pixelBuffer = frame.corePixelBuffer else {
                pendingFrame = nil
                pendingForcedPicture = false
                cancelForcedPictureRetry()
                return false
            }
            isDovi = frame.isDovi
            fps = frame.fps
            let cmtime = frame.cmtime
            let par = pixelBuffer.size
            let sar = pixelBuffer.aspectRatio
            if !isIntermediate, let sourceFrame, sourceFrame.nativePresentationTimeline?.allows(sourceFrame.nativePresentationPTS, run: sourceFrame.nativePresentationRun) == false {
                pendingFrame = nil
                renderSource?.didDiscardLateVideoFrame()
                return false
            }
            if pictureInPictureActive, let pictureInPictureFrame {
                guard pictureInPictureFrame(pixelBuffer, cmtime) else { return false }
            } else if let pixelBuffer = pixelBuffer.cvPixelBuffer, usesDisplayLayer {
                if let dar = options.customizeDar(sar: sar, par: par) {
                    pixelBuffer.aspectRatio = CGSize(width: dar.width, height: dar.height * par.width / par.height)
                }
                checkFormatDescription(pixelBuffer: pixelBuffer)
                guard set(pixelBuffer: pixelBuffer, time: cmtime) else { return false }
                if displayView.isHidden {
                    displayView.isHidden = false
                    metalView.isHidden = true
                    metalView.clear()
                }
            } else {
                let size: CGSize
                if options.display == .plane {
                    if let dar = options.customizeDar(sar: sar, par: par) {
                        size = CGSize(width: par.width, height: par.width * dar.height / dar.width)
                    } else {
                        size = CGSize(width: par.width, height: par.height * sar.height / sar.width)
                    }
                } else {
                    size = KSOptions.sceneSize
                }
                checkFormatDescription(pixelBuffer: pixelBuffer)
                guard metalView.draw(pixelBuffer: pixelBuffer, display: options.display, size: size, frame: frame) else { return false }
                if !displayView.isHidden {
                    displayView.isHidden = true
                    metalView.isHidden = false
                    displayView.displayLayer.flushAndRemoveImage()
                }
            }
            if !isIntermediate {
                pendingFrame = nil
                if let sourceFrame {
                    // A seek/loop can retire the frame during native submission.
                    // Its old timestamp must not advance the replacement clock.
                    guard sourceFrame.nativePresentationTimeline?.didPresent(sourceFrame.nativePresentationPTS, run: sourceFrame.nativePresentationRun) != false else {
                        renderSource?.didDiscardLateVideoFrame()
                        return false
                    }
                    nativeEnhancement.acceptedSource(sourceFrame)
                }
            } else {
                // Switching display surfaces may clear the pending slot. The
                // future real frame remains owned until its own PTS is shown.
                pendingFrame = sourceFrame
                nativeEnhancement.acceptedIntermediate()
            }
            pendingForcedPicture = false
            cancelForcedPictureRetry()
            self.pixelBuffer = pixelBuffer
            lastPresentedPTS = cmtime.seconds
            renderSource?.setVideo(time: cmtime, position: frame.position)
            if !pictureInPictureActive { _ = pictureInPictureFrame?(pixelBuffer, cmtime) }
            return true
        }
    }

    private func checkFormatDescription(pixelBuffer: PixelBufferProtocol) {
        if formatDescription == nil || !pixelBuffer.matche(formatDescription: formatDescription!) {
            if formatDescription != nil, !displayView.isHidden {
                metalView.invalidateDrawable()
                let gravity = displayView.displayLayer.videoGravity
                displayView.removeFromSuperview()
                displayView = AVSampleBufferDisplayView()
                // A decoder format change must retain the host's explicit,
                // pixel-aligned aperture instead of fitting the picture again.
                displayView.displayLayer.videoGravity = gravity
                displayView.frame = bounds
                addSubview(displayView)
            }
            formatDescription = pixelBuffer.formatDescription
        }
    }

    private func set(pixelBuffer: CVPixelBuffer, time: CMTime) -> Bool {
        guard let formatDescription else { return false }
        return displayView.enqueue(imageBuffer: pixelBuffer, formatDescription: formatDescription, time: time)
    }
}

/// Rendering properties and nextDrawable have one owner: the acquisition queue.
/// In particular, replacing CAEDRMetadata while QuartzCore retains it inside
/// nextDrawable can crash on iOS 16. Main only creates immutable snapshots.
private final class MetalLayerDrawableProvider: @unchecked Sendable {
    struct Configuration: @unchecked Sendable {
        // The owner is retained only for identity, never read by the worker.
        // CGColorSpace and CAEDRMetadata are immutable retained snapshot values.
        let owner: AnyObject?
        let size: CGSize
        let pixelFormat: MTLPixelFormat
        let colorspace: CGColorSpace?
        let extended: Bool
        // Type erased to keep pre-iOS-16 declarations available in this package.
        let metadata: Any?

        func matches(owner: AnyObject, size: CGSize, pixelFormat: MTLPixelFormat,
                     colorspace: CGColorSpace?, extended: Bool) -> Bool {
            self.owner === owner && self.size == size && self.pixelFormat == pixelFormat &&
                self.colorspace == colorspace && self.extended == extended
        }

        func cleared() -> Configuration {
            Configuration(owner: nil, size: size, pixelFormat: pixelFormat,
                          colorspace: nil, extended: false, metadata: nil)
        }
    }

    private let layer: CAMetalLayer
    init(_ layer: CAMetalLayer) { self.layer = layer }

    // Called only inside MetalDrawableAcquisition's serial provider closure.
    func acquire(configuration: Configuration?) -> CAMetalDrawable? {
        // This GCD worker has no run loop to commit an implicit transaction.
        // Submit layer changes explicitly, without animating format changes.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let configuration {
            if layer.drawableSize != configuration.size { layer.drawableSize = configuration.size }
            if layer.pixelFormat != configuration.pixelFormat { layer.pixelFormat = configuration.pixelFormat }
            if layer.colorspace != configuration.colorspace {
                layer.colorspace = configuration.colorspace
                KSLog("[video] CAMetalLayer colorspace \(String(describing: configuration.colorspace))")
            }
        }
        #if !os(tvOS)
        if #available(iOS 16.0, *) {
            let extended = configuration?.extended ?? false
            if layer.wantsExtendedDynamicRangeContent != extended {
                layer.wantsExtendedDynamicRangeContent = extended
                KSLog("[video] CAMetalLayer wantsExtendedDynamicRangeContent \(extended)")
            }
            layer.edrMetadata = configuration?.metadata as? CAEDRMetadata
        }
        #endif
        CATransaction.commit()
        // Never keep a transaction open across the potentially blocking wait.
        return layer.nextDrawable()
    }
}

class MetalView: UIView {
    private let render = MetalRender()
    private let drawableAcquisition = MetalDrawableAcquisition<CAMetalDrawable>()
    private var drawableDisplay: DisplayEnum?
    private var drawableConfiguration: MetalLayerDrawableProvider.Configuration?
    private var pendingClear = false
    private var clearRetry: DispatchWorkItem?
    private var clearEpoch: UInt64 = 0
    var onDrawableReady: (() -> Void)?
    var onClearRequested: (() -> Void)?
    #if canImport(UIKit)
    override public class var layerClass: AnyClass { CAMetalLayer.self }
    #endif
    var metalLayer: CAMetalLayer {
        // swiftlint:disable force_cast
        layer as! CAMetalLayer
        // swiftlint:enable force_cast
    }

    init() {
        super.init(frame: .zero)
        #if !canImport(UIKit)
        layer = CAMetalLayer()
        #endif
        metalLayer.device = MetalRender.device
        metalLayer.framebufferOnly = true
//        metalLayer.displaySyncEnabled = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        onClearRequested?()
        invalidateDrawable()
        drawableConfiguration = drawableConfiguration?.cleared()
        pendingClear = true
        submitPendingClear()
    }

    func invalidateDrawable() {
        clearEpoch &+= 1
        clearRetry?.cancel(); clearRetry = nil
        pendingClear = false
        drawableAcquisition.invalidate()
    }

    private func drawableReady() {
        if pendingClear { submitPendingClear() }
        else { onDrawableReady?() }
    }

    private func nextReadyDrawable() -> CAMetalDrawable? {
        let provider = MetalLayerDrawableProvider(metalLayer)
        let configuration = drawableConfiguration
        return drawableAcquisition.takeOrRequest(acquire: { provider.acquire(configuration: configuration) },
                                                 completion: { [weak self] in self?.drawableReady() })
    }

    private func submitPendingClear() {
        guard pendingClear else { return }
        guard render.hasCapacity else { scheduleClearRetry(); return }
        if let drawable = nextReadyDrawable() {
            clearRetry?.cancel(); clearRetry = nil
            if render.clear(drawable: drawable) {
                pendingClear = false
            } else {
                scheduleClearRetry()
            }
        } else {
            scheduleClearRetry()
        }
    }

    private func scheduleClearRetry() {
        guard pendingClear, clearRetry == nil else { return }
        let epoch = clearEpoch
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.clearEpoch == epoch, self.pendingClear else { return }
            self.clearRetry = nil
            self.submitPendingClear()
        }
        clearRetry = retry
        // Paused/flush/stop has no display-link tick. One cancellable 50 ms
        // retry waits for GPU/drawable recovery without spinning or queuing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: retry)
    }

    func draw(pixelBuffer: PixelBufferProtocol, display: DisplayEnum, size: CGSize, frame: VideoVTBFrame? = nil) -> Bool {
        if pendingClear { invalidateDrawable() }
        guard render.hasCapacity else { return false }
        if drawableDisplay != display { invalidateDrawable(); drawableDisplay = display }
        let pixelFormat = KSOptions.colorPixelFormat(bitDepth: pixelBuffer.bitDepth)
        let colorspace = pixelBuffer.colorspace
        var extended = false
        #if !os(tvOS)
        if #available(iOS 16.0, *), let name = colorspace?.name, name != CGColorSpace.sRGB {
            #if os(macOS)
            extended = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0 > 1.0
            #else
            extended = true
            #endif
        }
        #endif
        let owner: AnyObject = frame.map { $0 as AnyObject } ?? pixelBuffer
        if drawableConfiguration?.matches(owner: owner, size: size, pixelFormat: pixelFormat,
                                           colorspace: colorspace, extended: extended) != true {
            invalidateDrawable()
            var metadata: Any?
            #if !os(tvOS)
            if #available(iOS 16.0, *) {
                metadata = frame?.edrMetadata
            }
            #endif
            // Retrying the same frame keeps its metadata snapshot and epoch.
            // Another frame must not consume a ready drawable with old metadata.
            drawableConfiguration = .init(owner: owner, size: size, pixelFormat: pixelFormat,
                                          colorspace: colorspace, extended: extended, metadata: metadata)
        }
        guard let drawable = nextReadyDrawable() else { return false }
        return render.draw(pixelBuffer: pixelBuffer, display: display, drawable: drawable)
    }
}

class AVSampleBufferDisplayView: UIView {
    #if canImport(UIKit)
    override public class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    #endif
    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable force_cast
        layer as! AVSampleBufferDisplayLayer
        // swiftlint:enable force_cast
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if !canImport(UIKit)
        layer = AVSampleBufferDisplayLayer()
        #endif
        var controlTimebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &controlTimebase)
        if let controlTimebase {
            displayLayer.controlTimebase = controlTimebase
            CMTimebaseSetTime(controlTimebase, time: .zero)
            CMTimebaseSetRate(controlTimebase, rate: 1.0)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func enqueue(imageBuffer: CVPixelBuffer, formatDescription: CMVideoFormatDescription, time: CMTime) -> Bool {
        // Recover the layer before enqueueing: a post-enqueue flush would
        // discard the very picture whose PTS was just published to overlays.
        if #available(macOS 11.0, iOS 14, tvOS 14, *), displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
        }
        if displayLayer.status == .failed { displayLayer.flush() }
        guard displayLayer.isReadyForMoreMediaData else { return false }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        //        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescription: formatDescription, sampleTiming: [timing], sampleBufferOut: &sampleBuffer)
        if let sampleBuffer {
            if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary], let dic = attachmentsArray.first {
                dic[kCMSampleAttachmentKey_DisplayImmediately] = true
            }
            displayLayer.enqueue(sampleBuffer)
            return displayLayer.status != .failed
        }
        return false
    }
}

#if os(macOS)
import CoreVideo

class CADisplayLink {
    private let displayLink: CVDisplayLink
    private var runloop: RunLoop?
    private var mode = RunLoop.Mode.default
    public var preferredFramesPerSecond = 60
    @available(macOS 12.0, *)
    public var preferredFrameRateRange: CAFrameRateRange {
        get {
            CAFrameRateRange()
        }
        set {}
    }

    public var timestamp: TimeInterval {
        var timeStamp = CVTimeStamp()
        if CVDisplayLinkGetCurrentTime(displayLink, &timeStamp) == kCVReturnSuccess, (timeStamp.flags & CVTimeStampFlags.hostTimeValid.rawValue) != 0 {
            return TimeInterval(timeStamp.hostTime / NSEC_PER_SEC)
        }
        return 0
    }

    public var duration: TimeInterval {
        CVDisplayLinkGetActualOutputVideoRefreshPeriod(displayLink)
    }

    public var targetTimestamp: TimeInterval {
        duration + timestamp
    }

    public var isPaused: Bool {
        get {
            !CVDisplayLinkIsRunning(displayLink)
        }
        set {
            if newValue {
                CVDisplayLinkStop(displayLink)
            } else {
                CVDisplayLinkStart(displayLink)
            }
        }
    }

    public init(target: NSObject, selector: Selector) {
        var displayLink: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        self.displayLink = displayLink!
        CVDisplayLinkSetOutputHandler(self.displayLink) { [weak self] _, _, _, _, _ in
            guard let self else { return kCVReturnSuccess }
            self.runloop?.perform(selector, target: target, argument: self, order: 0, modes: [self.mode])
            return kCVReturnSuccess
        }
        CVDisplayLinkStart(self.displayLink)
    }

    public init(block: @escaping (() -> Void)) {
        var displayLink: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        self.displayLink = displayLink!
        CVDisplayLinkSetOutputHandler(self.displayLink) { _, _, _, _, _ in
            block()
            return kCVReturnSuccess
        }
        CVDisplayLinkStart(self.displayLink)
    }

    open func add(to runloop: RunLoop, forMode mode: RunLoop.Mode) {
        self.runloop = runloop
        self.mode = mode
    }

    public func invalidate() {
        isPaused = true
        runloop = nil
        CVDisplayLinkSetOutputHandler(displayLink) { _, _, _, _, _ in
            kCVReturnError
        }
    }
}
#endif
