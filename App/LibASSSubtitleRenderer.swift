#if os(iOS)
import UIKit
import TVCore
import TVMedia
import KSPlayer

/// One renderer per selected slot. libass owns all shaping, fonts, drawings,
/// clipping, transforms and karaoke; UIKit only displays its premultiplied image.
/// The playback facade shares each slot's images with PiP. External files draw on their own actor.
@MainActor final class LibASSSubtitleRenderer {
    private var ownedRenderer: ASSDrawingContext?
    private var renderer: OpaquePointer? { ownedRenderer?.pointer }
    private var identity: String?
    private var source: ObjectIdentifier?
    private var generation: UInt64?
    private var revision: UInt64?
    private var lastSequence: UInt64 = 0
    private var documentData: Data?
    private var documentEncoding: SubtitleEncoding?
    private var external: ExternalASSDrawing?
    private var frames: [ExternalASSFrame] = []
    private var pending: Task<Void, Never>?
    private var failed = false

    func reset() {
        pending?.cancel()
        pending = nil
        external = nil
        frames.removeAll()
        failed = false
        ownedRenderer = nil
        identity = nil; source = nil; generation = nil; revision = nil
        lastSequence = 0; documentData = nil; documentEncoding = nil
    }

    /// nil: renderer unavailable (use attributed text fallback); []: valid ASS,
    /// currently transparent. Keeping those cases separate avoids ghost captions.
    func render(document: SubtitleDocument, time: Double, pictureSize: CGSize) -> [KSPlaybackSubtitleBitmap]? {
        guard document.format.isStyled, time.isFinite, abs(time) < 1e12 else { reset(); return nil }
        if identity != document.id || documentData != document.data || documentEncoding != document.encoding {
            reset()
            identity = document.id
            documentData = document.data
            documentEncoding = document.encoding
            external = ExternalASSDrawing(document: document)
        }
        guard !failed, let external else { return nil }
        let milliseconds = Int64((time * 1000).rounded())
        let current = frames.last { $0.size == pictureSize && $0.interval.contains(milliseconds) }
        let needsFrame = current.map { $0.animated && $0.time != milliseconds } ?? true
        var requested: Int64?
        if needsFrame {
            requested = milliseconds
        } else if let current, current.interval.upperBound < milliseconds + 500,
                  !frames.contains(where: { $0.size == pictureSize && $0.interval.contains(current.interval.upperBound) }) {
            // Prepare the following line just before it is due, without showing it early.
            requested = current.interval.upperBound
        }
        if let requested, pending == nil {
            pending = Task { [weak self] in
                guard !Task.isCancelled else { return }
                let frame = await external.draw(at: requested, size: pictureSize)
                guard let self, self.external === external, !Task.isCancelled else { return }
                self.pending = nil
                guard let frame else { self.failed = true; return }
                self.frames.removeAll { $0.interval == frame.interval && $0.size == frame.size }
                if self.frames.count >= 3 { self.frames.removeFirst() }
                self.frames.append(frame)
            }
        }
        guard let current, !current.animated || abs(current.time - milliseconds) <= 120 else { return [] }
        return current.bitmaps
    }

    func render(track: FFmpegAssetTrack, time: Double, pictureSize: CGSize) -> [KSPlaybackSubtitleBitmap]? {
        guard ["ass", "ssa"].contains(track.codecName.lowercased()) else { reset(); return nil }
        if external != nil { reset() }
        let snapshot = track.assSubtitleData.snapshot()
        guard !snapshot.header.isEmpty else { return nil }
        if source != ObjectIdentifier(track) || generation != snapshot.generation {
            reset()
            guard let handle = tvs_ass_create() else { return nil }
            for font in snapshot.fonts {
                font.name.withCString { name in
                    font.data.withUnsafeBytes { bytes in
                        tvs_ass_add_font(handle, name, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count))
                    }
                }
            }
            let status = snapshot.header.withUnsafeBytes { bytes in
                tvs_ass_begin(handle, bytes.bindMemory(to: CChar.self).baseAddress, Int32(bytes.count))
            }
            guard status == 0 else { tvs_ass_free(handle); return nil }
            ownedRenderer = ASSDrawingContext(handle); source = ObjectIdentifier(track); generation = snapshot.generation
        }
        if revision != snapshot.revision, let renderer {
            for event in snapshot.events where event.sequence > lastSequence {
                event.data.withUnsafeBytes { bytes in
                    tvs_ass_event(renderer, bytes.bindMemory(to: CChar.self).baseAddress,
                                  Int32(bytes.count), event.start, event.duration)
                }
                lastSequence = event.sequence
            }
            revision = snapshot.revision
        }
        return ownedRenderer?.draw(time: time, pictureSize: pictureSize)
    }
}

private struct ExternalASSFrame: Sendable {
    let interval: Range<Int64>
    let animated: Bool
    let time: Int64
    let size: CGSize
    let bitmaps: [KSPlaybackSubtitleBitmap]
}

// One serial owner per selected file. Font lookup and rasterization can take several
// video frames on a cold CoreText cache. Only finished immutable pictures leave this actor.
private actor ExternalASSDrawing {
    let document: SubtitleDocument
    private var context: ASSDrawingContext?
    private var interval: Range<Int64>?
    private var animated = false

    init(document: SubtitleDocument) { self.document = document }

    func draw(at time: Int64, size: CGSize) -> ExternalASSFrame? {
        if context == nil {
            guard let text = document.sourceText, let handle = tvs_ass_create() else { return nil }
            let owner = ASSDrawingContext(handle)
            let status = text.utf8CString.withUnsafeBufferPointer { bytes in
                tvs_ass_load(handle, bytes.baseAddress, Int32(bytes.count - 1))
            }
            guard status == 0 else { return nil }
            context = owner
        }
        guard let context else { return nil }
        if interval?.contains(time) != true {
            var start: Int64 = 0, end: Int64 = 0
            var changes: Int32 = 0
            tvs_ass_interval(context.pointer, time, &start, &end, &changes)
            interval = start..<end
            animated = changes != 0
        }
        guard let interval, let bitmaps = context.draw(time: Double(time) / 1000, pictureSize: size) else { return nil }
        return ExternalASSFrame(interval: interval, animated: animated, time: time, size: size, bitmaps: bitmaps)
    }
}

/// Each owner accesses this state on exactly one executor.
private final class ASSDrawingContext {
    let pointer: OpaquePointer
    private var bitmap: KSPlaybackSubtitleBitmap?
    private var outputID = 0
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { tvs_ass_free(pointer) }

    func draw(time: Double, pictureSize: CGSize) -> [KSPlaybackSubtitleBitmap]? {
        guard time.isFinite, abs(time) < 1e12 else { return nil }
        let sourceSize = pictureSize.width.isFinite && pictureSize.height.isFinite &&
            pictureSize.width > 0 && pictureSize.height > 0 ? pictureSize : CGSize(width: 1920, height: 1080)
        // Cap each slot at 1080p/2 MP. The overlay scales the authored canvas to
        // the actual picture, so 4K video does not allocate 4K subtitle buffers.
        let scale = min(1, 1920 / sourceSize.width, 1080 / sourceSize.height)
        let canvas = CGSize(width: max(1, (sourceSize.width * scale).rounded()),
                            height: max(1, (sourceSize.height * scale).rounded()))
        var image = TVSImage()
        let status = tvs_ass_render(pointer, Int64((time * 1000).rounded()),
            Int32(canvas.width), Int32(canvas.height), Int32(min(sourceSize.width, 32768)),
            Int32(min(sourceSize.height, 32768)), &image)
        guard status >= 0 else { bitmap = nil; return nil }
        if status == 1 {
            bitmap = nil
            if image.width > 0, image.height > 0, let pixels = image.pixels {
                let bytes = Data(bytes: pixels, count: Int(image.stride) * Int(image.height))
                if let provider = CGDataProvider(data: bytes as CFData),
                   let cgImage = CGImage(width: Int(image.width), height: Int(image.height),
                    bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(image.stride),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue |
                        CGBitmapInfo.byteOrder32Little.rawValue), provider: provider, decode: nil,
                    shouldInterpolate: true, intent: .defaultIntent) {
                    outputID &+= 1
                    bitmap = KSPlaybackSubtitleBitmap(id: outputID, image: UIImage(cgImage: cgImage),
                        origin: CGPoint(x: Int(image.x), y: Int(image.y)), canvasSize: canvas, isASS: true)
                }
            }
        }
        return bitmap.map { [$0] } ?? []
    }
}
#endif
