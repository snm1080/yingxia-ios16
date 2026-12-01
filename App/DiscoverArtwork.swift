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
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var cache: [String: DiscoverPaint] = [:]
    private var order: [String] = []
    private var pending: [String: Task<DiscoverPaint?, Never>] = [:]

    /// `headers` for a source's poster; `soft` blurs the whole cover, for a poster standing in for a backdrop (Watch Now's
    /// Up Next), whose sharp half would show its low resolution at the size of the screen.
    func paint(_ source: URL, headers: [String: String] = [:], soft: Bool = false) async -> DiscoverPaint? {
        let source = TMDBServiceSettings.artworkURL(source)
        let key = (soft ? "soft|" : "") + source.absoluteString
        if let cached = cache[key] { return cached }
        if let task = pending[key] { return await task.value }
        // The rails use w500; the full-width cover needs enough pixels for the phone's display.
        let url = ["images.tmdb.org", "image.tmdb.org"].contains(source.host ?? "")
            ? URL(string: source.absoluteString.replacingOccurrences(of: "/w500/", with: "/w1280/").replacingOccurrences(of: "/w780/", with: "/w1280/")) ?? source : source
        let task = Task { await self.render(url, headers: headers, soft: soft) }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        if let result {
            cache[key] = result
            order.append(key)
            if order.count > 12 { cache.removeValue(forKey: order.removeFirst()) }
        }
        return result
    }

    private func render(_ url: URL, headers: [String: String], soft: Bool) async -> DiscoverPaint? {
        // Build 76: a worker's own artwork (a live spider's channel logos
        // among them) reaches the painter in canonical form, and URLSession
        // cannot open that scheme — every such paint came back nil and the
        // detail hero stayed black, while the same poster rendered on the
        // cards, whose loader resolves at fetch. Resolve at fetch here too,
        // under the caller's canonical cache key, so one paint keeps working
        // across worker generations the way the poster cache's does. Any
        // other address is returned untouched, as before.
        let target = await WorkerAddress.resolve(url, http: HTTPClient())
        var request = URLRequest(url: target)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else {
            // A worker-served paint failure leaves a record, like the
            // poster loader's since build 72; remote artwork stays silent.
            if WorkerAddress.isCanonical(url) || WorkerAddress.isLoopbackWorker(url) {
                Diagnostics.shared.record(.warning, "artwork", "event=paint-failed url=\(url.absoluteString) target=\(target.absoluteString)")
            }
            return nil
        }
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
        guard let result = context.createCGImage(composited, from: rect) else { return nil }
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
        var alpha = 0.0
        // CGContext's first row is the image's bottom. Prefer the lower half; ignore printed
        // white credits and near-black letterboxing when choosing a surrounding surface.
        for y in 0..<22 {
            for x in 0..<width {
                let i = (y * width + x) * 4
                alpha += Double(pixels[i + 3]) / 255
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
        // The header renders the artwork over a black base, so scale the
        // dominant colour by the sampled coverage: a mostly transparent image
        // (a station logo standing in for a poster) must sample as the dark
        // surface it actually shows as, not as its few bright marks alone —
        // those alone can read as a light surface and put a black back chevron
        // on a black header. Opaque artwork has coverage 1 and is unchanged.
        let coverage = alpha / Double(22 * width)
        return (dominant.r / dominant.weight * coverage, dominant.g / dominant.weight * coverage, dominant.b / dominant.weight * coverage)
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
    /// Width-driven cover: a portrait poster renders at its natural height for the hero's
    /// full width (edge to edge, no side bars); a height-capped hero crops it centred,
    /// taking the overflow off the top and bottom equally.
    var fitImage = false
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
                    if let trailer, playsTrailer {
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
            .appOnChange(of: playsTrailer) { _, plays in if !plays { videoReady = false } }
            #endif
        }
    }
    #if !os(tvOS)
    private var paintedBackdrop: some View {
        ZStack(alignment: .top) {
            (paint?.color ?? Color(white: 0.06))
            if let paint {
                poster(paint)
            }
            if let trailer, playsTrailer {
                trailerLayer(trailer)
            }
        }
    }

    private func poster(_ paint: DiscoverPaint) -> some View {
        let fade: CGFloat = max(0, 1 - max(0, scrollY - heroHeight * 0.45) / (heroHeight * 0.55))
        // Fit mode is width-driven (MiraPlay-style): the poster renders at its natural
        // height for the full hero width, so it always spans edge to edge. When the
        // caller's height cap shortened the hero below that natural height, the
        // centred clipped frame below crops the overflow off both ends equally —
        // top and bottom — instead of pillarboxing the poster between paint-colour
        // bars on both sides (build 39: centred crop, Sam's call; build 38 cropped
        // the bottom only).
        let imageHeight: CGFloat = (fitImage && paint.image.width > 0)
            ? width * CGFloat(paint.image.height) / CGFloat(paint.image.width)
            : heroHeight
        return Image(decorative: paint.image, scale: 1).resizable()
            .aspectRatio(contentMode: fitImage ? .fit : .fill)
            .frame(width: width, height: imageHeight)
            .scaleEffect((fitImage ? 1 : 1.2) + max(0, -scrollY) / max(heroHeight, 1), anchor: .center)
            .offset(y: -scrollY * 0.78)
            .opacity(Double(fade))
            .opacity(videoReady ? 0 : 1)
            .frame(width: width, height: heroHeight, alignment: fitImage ? .center : .top).clipped()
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
