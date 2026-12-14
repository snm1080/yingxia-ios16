import Foundation
import ImageIO
import TVCore

/// One reader's image requests. Its bounded memory cache includes per-page headers in the
/// identity; closing the reader cancels outstanding requests and leaves no image files behind.
actor LocalReadingImages {
    private struct Request {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Data, Error>]
    }
    private let session: URLSession
    private var pending: [ReadingMedia.Image: Request] = [:]
    private var cache: [ReadingMedia.Image: Data] = [:]
    private var order: [ReadingMedia.Image] = []
    private var bytes = 0
    private var closed = false
    private let limit = 32 << 20

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration)
    }

    func data(_ image: ReadingMedia.Image) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if let data = cache[image] {
            order.removeAll { $0 == image }; order.append(image)
            return data
        }
        guard let url = URL(string: image.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw URLError(.unsupportedURL)
        }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                if var request = pending[image] {
                    request.waiters[waiter] = continuation
                    pending[image] = request
                } else {
                    let id = UUID()
                    pending[image] = Request(id: id, task: nil, waiters: [waiter: continuation])
                    let session = session
                    pending[image]?.task = Task.detached(priority: .userInitiated) {
                        let result: Result<Data, Error>
                        do { result = .success(try await Self.read(image, url: url, session: session)) }
                        catch { result = .failure(error) }
                        await self.finish(image, id: id, result: result)
                    }
                }
            }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            return data
        } onCancel: { Task { await self.cancel(image, waiter: waiter) } }
    }

    private nonisolated static func read(_ image: ReadingMedia.Image, url: URL, session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        for (field, value) in image.headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw ImageError.http(http.statusCode) }
        guard !data.isEmpty else { throw ImageError.empty }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 16,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) != nil else { throw ImageError.invalidImage }
        try Task.checkCancellation()
        return data
    }

    private func cancel(_ image: ReadingMedia.Image, waiter: UUID) {
        guard var request = pending[image], let continuation = request.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if request.waiters.isEmpty {
            pending[image] = nil
            request.task?.cancel()
        } else { pending[image] = request }
    }

    private func finish(_ image: ReadingMedia.Image, id: UUID, result: Result<Data, Error>) {
        guard !closed, let request = pending[image], request.id == id else { return }
        pending[image] = nil
        if case .success(let data) = result { retain(data, for: image) }
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    private func retain(_ data: Data, for image: ReadingMedia.Image) {
        if data.count <= limit {
            while bytes + data.count > limit || order.count >= 24 {
                guard !order.isEmpty else { break }
                let oldest = order.removeFirst()
                bytes -= cache.removeValue(forKey: oldest)?.count ?? 0
            }
            cache[image] = data; order.append(image); bytes += data.count
        }
    }

    func close() {
        closed = true
        for request in pending.values {
            request.task?.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        pending.removeAll(); cache.removeAll(); order.removeAll(); bytes = 0
        session.invalidateAndCancel()
    }

    private enum ImageError: LocalizedError {
        case http(Int), empty, invalidImage
        var errorDescription: String? {
            switch self {
            case .http(let code): "图片请求失败（HTTP \(code)），请重试。"
            case .empty: "图片内容为空，请重试。"
            case .invalidImage: "源返回的内容不是有效图片，请重试。"
            }
        }
    }
}
