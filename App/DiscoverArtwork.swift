import SwiftUI
import Perception
import CoreImage
import ImageIO
import TVCore

/// A bounded, off-main-thread paint pass. The bottom of a cover gradually loses detail and
/// merges into its own colour, so the full-screen background and the scrolling shelves join.
struct DiscoverPaint: @unchecked Sendable {
    let image: CGImage
    let red: Double
    let green: Double
    let blue: Double
    var color: Color { Color(red: red, green: green, blue: blue) }
    var isDark: Bool { red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.58 }
}

actor DiscoverPainter {
    static let shared = DiscoverPainter()
    private nonisolated let renderer = DiscoverPaintRenderer()
    private var cache: [String: DiscoverPaint] = [:]
    private var order: [String] = []
    private var cachedBytes = 0
    private let byteLimit = 32 * 1024 * 1024
    private struct Pending {
        let id: UUID
        let url: URL
        let headers: [String: String]
        let soft: Bool
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<DiscoverPaint?, Never>]
    }
    private var pending: [String: Pending] = [:]
    private var queued: [(key: String, id: UUID)] = []
    private var running = 0

    /// Shared visible artwork owns at most two render/download jobs. Abandoned
    /// hero/detail requests release their waiter immediately, including while
    /// ImageIO/CoreImage is finishing an uncancellable native operation.
    func paint(_ source: URL, headers: [String: String] = [:], soft: Bool = false) async -> DiscoverPaint? {
        guard !Task.isCancelled else { return nil }
        let source = TMDBServiceSettings.artworkURL(source)
        let url = ["images.tmdb.org", "image.tmdb.org"].contains(source.host ?? "")
            ? URL(string: source.absoluteString.replacingOccurrences(of: "/w500/", with: "/w1280/").replacingOccurrences(of: "/w780/", with: "/w1280/")) ?? source : source
        let headerKey = headers.sorted { $0.key < $1.key }.map { [$0.key, $0.value] }
        let key = (soft ? "soft|" : "") + url.absoluteString + "|" +
            ((try? JSONEncoder().encode(headerKey))?.base64EncodedString() ?? "")
        if let cached = cache[key] {
            order.removeAll { $0 == key }; order.append(key)
            return cached
        }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            let result: DiscoverPaint? = await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if var request = pending[key] {
                    request.waiters[waiter] = continuation
                    pending[key] = request
                } else {
                    let id = UUID()
                    pending[key] = Pending(id: id, url: url, headers: headers, soft: soft,
                                           task: nil, waiters: [waiter: continuation])
                    queued.append((key, id))
                    startQueued()
                }
            }
            return Task.isCancelled ? nil : result
        } onCancel: {
            Task { await self.cancel(key, waiter: waiter) }
        }
    }

    private func cancel(_ key: String, waiter: UUID) {
        guard var request = pending[key], let continuation = request.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if request.waiters.isEmpty {
            pending[key] = nil
            request.task?.cancel()
            queued.removeAll { $0.id == request.id }
        } else { pending[key] = request }
    }

    private func startQueued() {
        while running < 2, !queued.isEmpty {
            let next = queued.removeFirst()
            guard var request = pending[next.key], request.id == next.id else { continue }
            let url = request.url, headers = request.headers, soft = request.soft
            running += 1
            request.task = Task.detached(priority: .utility) {
                let result = await self.render(url, headers: headers, soft: soft)
                await self.finish(next.key, id: next.id, result: result)
            }
            pending[next.key] = request
        }
    }

    private func finish(_ key: String, id: UUID, result: DiscoverPaint?) {
        running -= 1
        defer { startQueued() }
        guard let request = pending[key], request.id == id else { return }
        pending[key] = nil
        if let result {
            let bytes = result.image.bytesPerRow * result.image.height
            if bytes <= byteLimit {
                while !order.isEmpty && (order.count >= 12 || cachedBytes > byteLimit - bytes) {
                    if let removed = cache.removeValue(forKey: order.removeFirst()) {
                        cachedBytes -= removed.image.bytesPerRow * removed.image.height
                    }
                }
                cache[key] = result; order.append(key); cachedBytes += bytes
            }
        }
        for continuation in request.waiters.values { continuation.resume(returning: result) }
    }

    private nonisolated func render(_ url: URL, headers: [String: String], soft: Bool) async -> DiscoverPaint? {
        await renderer.render(url, headers: headers, soft: soft)
    }
}

/// CIContext supports concurrent rendering; its immutable owner is shared by
/// the two bounded workers, outside the scheduler actor and the main actor.
private final class DiscoverPaintRenderer: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    func render(_ url: URL, headers: [String: String], soft: Bool) async -> DiscoverPaint? {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard !Task.isCancelled, let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled,
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        guard !Task.isCancelled else { return nil }
        let rgb = palette(decoded)
        let image = CIImage(cgImage: decoded)
        let rect = image.extent
        let blurred = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: rect.width * (soft ? 0.09 : 0.055)]).cropped(to: rect)
        let mask = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: rect.height * 0.62),
            "inputPoint1": CIVector(x: 0, y: rect.height * 0.38),
            "inputColor0": CIColor.black, "inputColor1": CIColor.white,
        ])!.outputImage!.cropped(to: rect)
        let progressive = soft ? blurred : blurred.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask])
        let tint = CIColor(red: rgb.0, green: rgb.1, blue: rgb.2)
        let fade = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: rect.height * 0.52),
            "inputPoint1": CIVector(x: 0, y: rect.height * 0.015),
            "inputColor0": CIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0),
            "inputColor1": tint,
        ])!.outputImage!.cropped(to: rect)
        let composited = fade.composited(over: progressive)
        guard !Task.isCancelled, let result = context.createCGImage(composited, from: rect),
              !Task.isCancelled else { return nil }
        return DiscoverPaint(image: result, red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    private func palette(_ image: CGImage) -> (Double, Double, Double) {
        let width = 24, height = 36
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let bitmap = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return (0.08, 0.08, 0.08)
        }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        struct Bin { var weight = 0.0; var r = 0.0; var g = 0.0; var b = 0.0 }
        var bins: [Int: Bin] = [:]
        // CGContext's first row is the image's bottom. Prefer the lower half; ignore printed
        // white credits and near-black letterboxing when choosing a surrounding surface.
        for y in 0..<22 {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
                let high = max(r, g, b), low = min(r, g, b)
                guard high > 0.055, low < 0.88 else { continue }
                let saturation = high > 0 ? (high - low) / high : 0
                let weight = (0.35 + saturation * 1.65) * (1 - Double(y) / 45)
                let key = Int(r * 5) * 36 + Int(g * 5) * 6 + Int(b * 5)
                var bin = bins[key, default: Bin()]
                bin.weight += weight; bin.r += r * weight; bin.g += g * weight; bin.b += b * weight
                bins[key] = bin
            }
        }
        guard let dominant = bins.values.max(by: { $0.weight < $1.weight }), dominant.weight > 0 else { return (0.08, 0.08, 0.08) }
        return (dominant.r / dominant.weight, dominant.g / dominant.weight, dominant.b / dominant.weight)
    }
}

/// A static native cover for details with no usable artwork. The lower edge uses the same
/// surface as the entire page, so short artwork containers never leave a visible colour seam.
struct DetailArtworkPlaceholder: View {
    static let surface = Color(white: 0.06)
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            Self.surface
            RadialGradient(colors: [Brand.indigo.opacity(0.20), Brand.cyan.opacity(0.055), .clear],
                           center: UnitPoint(x: 0.5, y: 0.26), startRadius: 0, endRadius: max(width * 0.8, 1))
                .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                             .init(color: .black, location: 0.5),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// The emblem belongs to the scrolling header, so it cannot sit behind lower sections on iOS 16.
struct DetailArtworkEmblem: View {
    var compact = false
    private var size: CGFloat { compact ? 62 : 100 }

    var body: some View {
        VStack(spacing: compact ? 8 : 14) {
            Image(systemName: "film")
                .font(.system(size: size * 0.44, weight: .light))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: size, height: size)
                .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 1)
                }
            Text("暂无海报").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.5))
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("暂无海报")
        .allowsHitTesting(false)
    }
}

/// Lives behind the scroll view. Only the cover responds to scroll; the sampled surface stays
/// screen-sized. The image is already progressively blurred, avoiding live full-screen blur passes.
struct DiscoverBackdrop: View {
    let paint: DiscoverPaint?
    let width: CGFloat
    let heroHeight: CGFloat
    let scrollY: CGFloat
    let trailer: TMDBMatch.Trailer?
    let playsTrailer: Bool
    var showsArtworkPlaceholder = false
    #if os(iOS)
    @AppStorage(LocalTrailerPreferences.autoplayKey) private var autoplayTrailers = true
    private var showsTrailer: Bool { autoplayTrailers && playsTrailer }
    #else
    private var showsTrailer: Bool { playsTrailer }
    #endif
    @State private var videoReady = false
    /// Mac: the floating sidebar's width, which the split view reports as a leading inset.
    @State private var leadingInset: CGFloat = 0
    var body: some View {
        WithPerceptionTracking {
            #if os(tvOS)
            ZStack(alignment: .top) {
                Color(red: 0.018, green: 0.028, blue: 0.035)
                ZStack {
                    if let paint {
                        Image(decorative: paint.image, scale: 1).resizable().scaledToFill()
                            .frame(width: width, height: heroHeight).clipped()
                    }
                    if let trailer, showsTrailer {
                        DiscoverTrailer(trailer: trailer).frame(width: width, height: heroHeight).clipped()
                    }
                    LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .leading, endPoint: .trailing)
                    LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: Color(red: 0.018, green: 0.028, blue: 0.035), location: 1)], startPoint: .top, endPoint: .bottom)
                }
                .frame(width: width, height: heroHeight)
                .offset(y: -max(0, scrollY) * 0.6)
                .opacity(max(0, 1 - max(0, scrollY) / heroHeight))
            }.ignoresSafeArea().accessibilityHidden(true).allowsHitTesting(false)
            #else
            paintedBackdrop
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.leading } action: { leadingInset = $0 }
            #endif
            .discoverFullBleed()
            .accessibilityHidden(true)
            .appOnChange(of: trailer?.key) { _, _ in videoReady = false }
            .appOnChange(of: showsTrailer) { _, plays in if !plays { videoReady = false } }
            #endif
        }
    }
    #if !os(tvOS)
    private var paintedBackdrop: some View {
        ZStack(alignment: .top) {
            (paint?.color ?? DetailArtworkPlaceholder.surface)
            if let paint {
                poster(paint)
            } else if showsArtworkPlaceholder {
                DetailArtworkPlaceholder(width: width, height: heroHeight)
            }
            if let trailer, showsTrailer {
                trailerLayer(trailer)
            }
        }
    }

    private func poster(_ paint: DiscoverPaint) -> some View {
        let fade: CGFloat = max(0, 1 - max(0, scrollY - heroHeight * 0.45) / (heroHeight * 0.55))
        return Image(decorative: paint.image, scale: 1).resizable().scaledToFill()
            .frame(width: width, height: heroHeight)
            .scaleEffect(1.2 + max(0, -scrollY) / max(heroHeight, 1), anchor: .center)
            .offset(y: -scrollY * 0.78)
            .opacity(Double(fade))
            .opacity(showsTrailer && videoReady ? 0 : 1)
            .frame(width: width, height: heroHeight, alignment: .top).clipped()
            .mask {
                WithPerceptionTracking {
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.72),
                                           .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                }
            }
    }

    private func trailerLayer(_ trailer: TMDBMatch.Trailer) -> some View {
        let fade: CGFloat = max(0, 1 - max(0, scrollY) / (heroHeight * 0.35))
        // On the Mac the video runs on under the sidebar, mirrored there, while staying centred on the page
        // (the inset is 0 elsewhere). An overlay, so the wider video doesn't widen the page.
        return Color.clear.frame(width: width, height: heroHeight).overlay(alignment: .trailing) {
            WithPerceptionTracking {
                DiscoverTrailer(trailer: trailer, mirrorWidth: leadingInset) { ready in
                    withAnimation(.easeOut(duration: 0.4)) { videoReady = ready }
                }
                    .frame(width: width + leadingInset, height: heroHeight)
                    .clipped()
            }
        }
            .offset(y: -max(0, scrollY) * 0.78)
            .opacity(Double(fade))
            .allowsHitTesting(false)
    }
    #endif

}
