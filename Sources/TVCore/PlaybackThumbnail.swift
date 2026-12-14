import Foundation
import CoreGraphics
import TVMedia

/// An independent, bounded decoder for the scrubber. Pass the final playback URL so local Range/cache
/// endpoints remain in use. This reader never borrows the playing decoder or changes its seek position.
public final class PlaybackThumbnailReader: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "yingxia.scrub-preview", qos: .utility)
    private let disc: DiscPlaybackResource?
    private let isHLS: Bool
    private let url: URL
    private let headers: String
    private let requiresCacheCoverage: Bool
    private var coverage: [ClosedRange<Double>] = []
    private var lastImage: CGImage?
    private var lastKey: Int64?
    private let lock = NSLock()
    private var active: Request?
    private var pending: Request?
    private var working = false
    private var closed = false
    private var cache: [Int64: CGImage] = [:]
    private var recent: [Int64] = []

    public init(url: URL, headers: [String: String] = [:], disc: DiscPlaybackResource? = nil, isHLS: Bool = false) {
        self.disc = disc
        self.isHLS = isHLS
        if disc == nil, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host?.lowercased() ?? ""),
           (url.path.hasPrefix("/media-cache/") || url.path.hasPrefix("/playback/") || url.path.hasPrefix("/hls/") || url.path.hasPrefix("/dash-cache/")),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var query = components.queryItems ?? []
            query.removeAll { $0.name == "cacheOnly" }
            query.append(URLQueryItem(name: "cacheOnly", value: "1"))
            components.queryItems = query
            self.url = components.url ?? url
            requiresCacheCoverage = true
        } else {
            self.url = url
            requiresCacheCoverage = false
        }
        self.headers = headers.sorted { $0.key.lowercased() < $1.key.lowercased() }.compactMap { name, value in
            guard !name.isEmpty, !name.contains(":"), !name.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !value.contains("\r"), !value.contains("\n") else { return nil }
            return "\(name): \(value)\r\n"
        }.joined()
    }

    deinit { cancel() }

    /// Quarter-second cache entries keep repeated scrub events cheap. A newer request cancels both the
    /// active read and the one pending request, so rapid dragging cannot accumulate network/decode tasks.
    public func image(at seconds: Double) async -> CGImage? {
        guard seconds.isFinite, seconds >= 0, seconds <= 1e9 else { return nil }
        let request = Request(key: Int64((seconds * 4).rounded()))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.install(continuation)
                submit(request)
            }
        } onCancel: { request.cancel() }
    }

    private func covered(_ key: Int64, by ranges: [ClosedRange<Double>]) -> Bool {
        let time = Double(key) / 4
        return ranges.contains { $0.lowerBound <= time && time < $0.upperBound }
    }

    /// Only time islands that remain available can supply a memoized image.
    /// Unindexed media can still decode from the cache-only transport on demand.
    @discardableResult public func updateCoverage(_ ranges: [ClosedRange<Double>], invalidating: Bool = false) -> Bool {
        guard requiresCacheCoverage else { return false }
        return lock.withLock {
            guard !closed, invalidating || ranges != coverage else { return false }
            let previous = coverage
            coverage = ranges
            func removed(_ key: Int64) -> Bool {
                invalidating || (covered(key, by: previous) && !covered(key, by: ranges))
            }
            for key in recent where removed(key) { cache.removeValue(forKey: key) }
            recent.removeAll { cache[$0] == nil }
            if let key = active?.key, removed(key) { active?.cancel() }
            if let key = pending?.key, removed(key) { pending?.cancel(); pending = nil }
            if let lastKey, removed(lastKey) {
                self.lastKey = nil; lastImage = nil
                return true
            }
            return invalidating
        }
    }

    public func isCurrent(_ image: CGImage) -> Bool {
        lock.withLock { !closed && (!requiresCacheCoverage || lastImage === image) }
    }

    /// Permanently closes this media's reader and promptly resumes any waiting callers with nil.
    public func cancel() {
        lock.withLock {
            closed = true
            active?.cancel(); pending?.cancel(); pending = nil
            cache.removeAll(); recent.removeAll(); lastImage = nil; lastKey = nil
        }
    }

    private func submit(_ request: Request) {
        lock.withLock {
            guard !closed, !request.isCancelled else { request.cancel(); return }
            active?.cancel(); pending?.cancel(); pending = nil
            if let image = cache[request.key] {
                lastImage = image; lastKey = request.key
                recent.removeAll { $0 == request.key }; recent.append(request.key)
                request.finish(image)
                return
            }
            pending = request
            guard !working else { return }
            working = true
            Self.worker.async { [self] in drain() }
        }
    }

    private func drain() {
        while let request = lock.withLock({ () -> Request? in
            guard let next = pending else { working = false; active = nil; return nil }
            pending = nil; active = next
            return next
        }) {
            let image = request.isCancelled ? nil : decode(request)
            lock.withLock {
                if !closed, !request.isCancelled, let image {
                    lastImage = image; lastKey = request.key
                    if !requiresCacheCoverage || covered(request.key, by: coverage) {
                        cache[request.key] = image
                        recent.removeAll { $0 == request.key }; recent.append(request.key)
                        while recent.count > 24 { cache.removeValue(forKey: recent.removeFirst()) }
                    }
                }
                request.finish(request.isCancelled || closed ? nil : image)
                if active === request { active = nil }
            }
        }
    }

    private func decode(_ request: Request) -> CGImage? {
        var thumbnail = TVMThumbnail()
        defer { tvm_thumbnail_free(&thumbnail) }
        let address = url.isFileURL ? url.path : url.absoluteString
        let status = address.withCString { address in
            headers.withCString { headers in
                DiscMediaInput.withSource(disc, cancellation: request.discCancellation, timeout: 1.5) { source in
                    tvm_thumbnail_source(address, headers, Double(request.key) / 4, 640, 640,
                        Unmanaged.passUnretained(request).toOpaque(), thumbnailInterrupted, &thumbnail, source, isHLS ? 1 : 0)
                }
            }
        }
        guard status == 0, !request.isCancelled, let pixels = thumbnail.pixels,
              thumbnail.width > 0, thumbnail.height > 0, thumbnail.stride >= thumbnail.width * 4 else { return nil }
        let data = Data(bytes: pixels, count: Int(thumbnail.stride) * Int(thumbnail.height))
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: Int(thumbnail.width), height: Int(thumbnail.height), bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: Int(thumbnail.stride), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    fileprivate final class Request: @unchecked Sendable {
        let key: Int64
        let discCancellation = DiscCancellation()
        private let lock = NSLock()
        private var cancelled = false
        private var finished = false
        private var continuation: CheckedContinuation<CGImage?, Never>?
        init(key: Int64) { self.key = key }
        var isCancelled: Bool { lock.withLock { cancelled } }

        func install(_ continuation: CheckedContinuation<CGImage?, Never>) {
            let immediate = lock.withLock {
                if finished { return true }
                self.continuation = continuation
                return false
            }
            if immediate { continuation.resume(returning: nil) }
        }

        func finish(_ image: CGImage?) {
            let continuation = lock.withLock { () -> CheckedContinuation<CGImage?, Never>? in
                guard !finished else { return nil }
                finished = true
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: image)
        }

        func cancel() {
            discCancellation.cancel()
            let continuation = lock.withLock { () -> CheckedContinuation<CGImage?, Never>? in
                cancelled = true
                guard !finished else { return nil }
                finished = true
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: nil)
        }
    }
}

private func thumbnailInterrupted(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context else { return 1 }
    return Unmanaged<PlaybackThumbnailReader.Request>.fromOpaque(context).takeUnretainedValue().isCancelled ? 1 : 0
}
