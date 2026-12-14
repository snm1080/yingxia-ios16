import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Where the comic section keeps its files, and the viewer's shelf: favorites and reading history.
public enum MangaLibrary {
    private static let persistence = ReadingLibraryPersistence()
    public static var root: URL {
        #if os(tvOS)
        // tvOS apps have no persistent Application Support; Caches is what they keep.
        URL.cachesDirectory.appending(path: "com.tvbox.yingxia/Manga", directoryHint: .isDirectory)
        #else
        URL.applicationSupportDirectory.appending(path: "com.tvbox.yingxia/Manga", directoryHint: .isDirectory)
        #endif
    }

    /// Where reading stopped in one comic.
    public struct Progress: Codable, Hashable, Sendable, Identifiable {
        public var comic: MangaComic
        public var chapterID: String?
        public var chapterTitle: String
        public var chapterIndex: Int
        public var chapterCount: Int
        public var page: Int
        public var pageCount: Int
        public var updated: Date
        public var id: String { comic.identity }
        public init(comic: MangaComic, chapterID: String?, chapterTitle: String, chapterIndex: Int, chapterCount: Int, page: Int, pageCount: Int, updated: Date = Date()) {
            self.comic = comic; self.chapterID = chapterID; self.chapterTitle = chapterTitle; self.chapterIndex = chapterIndex
            self.chapterCount = chapterCount; self.page = page; self.pageCount = pageCount; self.updated = updated
        }
        /// Keep the stable chapter ID when catalogs reorder; old/renamed IDs
        /// still resume at a valid saved position, including one-shot comics.
        public func position(in chapters: [MangaChapter], fromBeginning: Bool = false) -> (chapter: Int, page: Int) {
            guard !fromBeginning else { return (0, 0) }
            let chapter = chapters.firstIndex { $0.id == chapterID } ?? min(max(0, chapterIndex), max(0, chapters.count - 1))
            return (chapter, max(0, page))
        }
    }

    public struct Favorite: Codable, Hashable, Sendable, Identifiable {
        public var comic: MangaComic
        public var added: Date
        public var id: String { comic.identity }
        public init(comic: MangaComic, added: Date = Date()) { self.comic = comic; self.added = added }
    }

    public static func load<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        let file = root.appendingPathComponent(name)
        if let latest = persistence.latest(at: file, as: type) { return latest }
        return try? JSONDecoder().decode(type, from: Data(contentsOf: file))
    }
    public static func save<T: Encodable & Sendable>(_ value: T, as name: String) {
        persistence.save(value, to: root.appendingPathComponent(name))
    }
    public static func flushPersistence() async -> Bool { await persistence.flush() }
    public static func prepareForBackupRestore() async -> Bool { await persistence.prepareForBackupRestore() }
    public static func finishBackupRestore() { persistence.finishBackupRestore() }
}

/// Covers and pages: requests the way each source asks (onImageLoad / onThumbnailLoad), its response and
/// unscrambling hooks, then a disk cache, so a chapter opens again at once and pages read offline.
public actor MangaImages {
    public static let shared = MangaImages()
    public enum Kind: Sendable, Hashable { case page, cover }

    private struct Request: Hashable, Sendable {
        let source: String
        let url: String
        let kind: Kind
        let comic: String?
        let chapter: String?
        var cacheKey: String { source + "\n" + url }
        var maximumBytes: Int { kind == .cover ? 8 * 1024 * 1024 : 64 * 1024 * 1024 }
    }
    private struct Pending {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Data, Error>]
    }
    private struct Loaded: Sendable { let data: Data; let stored: Bool }
    /// A source's onLoadFailed hook and the list's automatic retry share one allowance.
    private final class CoverRetryBudget: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func take() -> Bool {
            lock.withLock { guard !used else { return false }; used = true; return true }
        }
    }
    private var pending: [Request: Pending] = [:]
    private var queued: [(request: Request, id: UUID)] = []
    private var running = 0
    private let concurrentLimit = 6
    private var thumbnailRequests: [String: (url: String, headers: [String: String])] = [:]
    private var thumbnailOrder: [String] = []
    private var thumbnailBytes = 0
    private var writes = 0
    private static var folder: URL { URL.cachesDirectory.appending(path: "com.tvbox.yingxia/MangaImages", directoryHint: .isDirectory) }
    private static let limit: Int64 = 1_000_000_000

    private static func file(_ key: String) -> URL { folder.appendingPathComponent(PluginChecksum.sha256(Data(key.utf8))) }

    /// Covers on a list: asks the source for their request headers in one call.
    public func prepareCovers(source: String, urls: [String]) async {
        let missing = urls.filter { thumbnailRequests[source + "\n" + $0] == nil && !$0.isEmpty }
        guard !missing.isEmpty else { return }
        let answers = await MangaRuntime.shared.thumbnailRequests(source, urls: missing)
        for url in missing {
            let key = source + "\n" + url
            let value = answers[url] ?? (url, [:])
            if let previous = thumbnailRequests.removeValue(forKey: key) {
                thumbnailBytes -= Self.thumbnailCost(key, previous)
                thumbnailOrder.removeAll { $0 == key }
            }
            let cost = Self.thumbnailCost(key, value)
            guard cost <= 2 << 20 else { continue }
            while thumbnailOrder.count >= 512 || thumbnailBytes > (2 << 20) - cost {
                guard !thumbnailOrder.isEmpty else { break }
                let oldest = thumbnailOrder.removeFirst()
                if let removed = thumbnailRequests.removeValue(forKey: oldest) {
                    thumbnailBytes -= Self.thumbnailCost(oldest, removed)
                }
            }
            thumbnailRequests[key] = value; thumbnailOrder.append(key); thumbnailBytes += cost
        }
    }

    private static func thumbnailCost(_ key: String, _ request: (url: String, headers: [String: String])) -> Int {
        key.utf8.count + request.url.utf8.count + request.headers.reduce(128) { $0 + $1.key.utf8.count + $1.value.utf8.count + 64 }
    }

    public func cached(source: String, url: String) -> Data? {
        try? Data(contentsOf: Self.file(source + "\n" + url))
    }

    public func data(source: String, url: String, kind: Kind, comic: String? = nil, chapter: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        let request = Request(source: source, url: url, kind: kind, comic: comic, chapter: chapter)
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                if var active = pending[request] {
                    active.waiters[waiter] = continuation
                    pending[request] = active
                } else {
                    let id = UUID()
                    pending[request] = Pending(id: id, task: nil, waiters: [waiter: continuation])
                    queued.append((request, id))
                    startQueued()
                }
            }
            try Task.checkCancellation()
            return data
        } onCancel: {
            Task { await self.cancel(request, waiter: waiter) }
        }
    }

    private func cancel(_ request: Request, waiter: UUID) {
        guard var active = pending[request], let continuation = active.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if active.waiters.isEmpty {
            pending[request] = nil
            active.task?.cancel()
            queued.removeAll { $0.id == active.id }
        } else { pending[request] = active }
    }

    private func startQueued() {
        while running < concurrentLimit, !queued.isEmpty {
            // A visible reader page takes the next free slot before queued covers.
            let index = queued.firstIndex { $0.request.kind == .page } ?? queued.startIndex
            let next = queued.remove(at: index)
            guard var active = pending[next.request], active.id == next.id else { continue }
            let thumbnail = next.request.kind == .cover ? thumbnailRequests[next.request.cacheKey] : nil
            running += 1
            active.task = Task.detached(priority: .utility) {
                let result: Result<Loaded, Error>
                do { result = .success(try await Self.read(next.request, thumbnail: thumbnail)) }
                catch { result = .failure(error) }
                await self.finish(next.request, id: next.id, result: result)
            }
            pending[next.request] = active
        }
    }

    private func finish(_ request: Request, id: UUID, result: Result<Loaded, Error>) {
        running -= 1
        defer { startQueued() }
        if case .success(let loaded) = result, loaded.stored {
            writes += 1
            if writes % 80 == 0 { Task.detached(priority: .background) { Self.trim() } }
        }
        guard let active = pending[request], active.id == id else { return }
        pending[request] = nil
        for waiter in active.waiters.values { waiter.resume(with: result.map(\.data)) }
    }

    private nonisolated static func read(_ request: Request, thumbnail: (url: String, headers: [String: String])?) async throws -> Loaded {
        let retry = CoverRetryBudget()
        do { return try await readOnce(request, thumbnail: thumbnail, reload: false, retry: retry) }
        catch {
            try Task.checkCancellation()
            guard request.kind == .cover, !(error is CancellationError), (error as? URLError)?.code != .cancelled,
                  retry.take() else { throw error }
            // Shared ownership includes the one delayed retry. Leaving the list
            // cancels both the wait and the native image/source work it would start.
            try await Task.sleep(for: .milliseconds(450))
            try Task.checkCancellation()
            return try await readOnce(request, thumbnail: thumbnail, reload: true, retry: retry)
        }
    }

    private nonisolated static func readOnce(_ request: Request, thumbnail: (url: String, headers: [String: String])?,
                                            reload: Bool, retry: CoverRetryBudget) async throws -> Loaded {
        try Task.checkCancellation()
        let cachedFile = file(request.cacheKey)
        if !reload, let size = try? cachedFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > request.maximumBytes {
            throw URLError(.dataLengthExceedsMaximum)
        }
        if !reload, let data = try? Data(contentsOf: cachedFile) {
            guard data.count <= request.maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
            if request.kind == .cover {
                guard Self.coverBitmap(data, maxPixels: 1) != nil else {
                    try? FileManager.default.removeItem(at: cachedFile)
                    throw URLError(.cannotDecodeContentData)
                }
            }
            try Task.checkCancellation()
            return Loaded(data: data, stored: false)
        }
        let data = try await download(source: request.source, url: request.url, kind: request.kind,
                                      comic: request.comic, chapter: request.chapter, thumbnail: thumbnail,
                                      maximumBytes: request.maximumBytes, retry: retry)
        try Task.checkCancellation()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: cachedFile, options: .atomic)
        return Loaded(data: data, stored: true)
    }

    private static func download(source: String, url: String, kind: Kind, comic: String?, chapter: String?,
                                 thumbnail: (url: String, headers: [String: String])?, maximumBytes: Int, retry: CoverRetryBudget) async throws -> Data {
        let runtime = MangaRuntime.shared
        let lease = try await runtime.imageLease(source, cover: kind == .cover)
        let result: Result<Data, Error>
        var config: MangaRuntime.ImageConfig?
        do {
            let value = try await downloadInLease(lease, url: url, kind: kind, comic: comic, chapter: chapter,
                                                  thumbnail: thumbnail, maximumBytes: maximumBytes, config: &config, retryBudget: retry)
            result = .success(value)
        } catch { result = .failure(error) }
        let completedConfig = config
        // Both config release and native VM teardown belong to this image slot.
        await Task.detached(priority: .utility) { await runtime.closeImageLease(lease, config: completedConfig) }.value
        return try result.get()
    }

    private static func downloadInLease(_ lease: MangaRuntime.ImageLease, url: String, kind: Kind,
                                        comic: String?, chapter: String?, thumbnail: (url: String, headers: [String: String])?,
                                        maximumBytes: Int, config: inout MangaRuntime.ImageConfig?, retryBudget: CoverRetryBudget) async throws -> Data {
        let runtime = MangaRuntime.shared
        let info = lease.info
        try Task.checkCancellation()
        var request: MangaHTTP.Request
        if kind == .page, info.hasImageConfig {
            config = try await runtime.imageConfig(lease, kind: "image", url: url, comic: comic, chapter: chapter)
            request = config!.request
        } else if kind == .cover, info.hasThumbnailConfig {
            config = try await runtime.imageConfig(lease, kind: "thumbnail", url: url, comic: comic, chapter: chapter)
            request = config!.request
        } else if let thumbnail, let target = URL(string: thumbnail.url) {
            request = MangaHTTP.Request(url: target, headers: thumbnail.headers)
        } else {
            guard let target = URL(string: url) ?? url.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)) else {
                throw TVError.unsupported(L10n.text("The page address is invalid."))
            }
            request = MangaHTTP.Request(url: target)
        }
        try Task.checkCancellation()
        request.cookies = MangaCookieJar.forSource(info.key)
        var (data, response) = try await MangaHTTP.data(request, maximumBytes: maximumBytes)
        try Task.checkCancellation()
        if !(200..<300).contains(response.statusCode), let config, config.onLoadFailed,
           let retry = await runtime.retryRequest(lease, config: config.id), kind != .cover || retryBudget.take() {
            try Task.checkCancellation()
            (data, response) = try await MangaHTTP.data(retry, maximumBytes: maximumBytes)
        }
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else { throw TVError.http(response.statusCode) }
        if let config, config.onResponse { data = try await runtime.transformResponse(lease, config: config.id, data: data) }
        try Task.checkCancellation()
        guard data.count <= maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
        if let config, config.modifyImage, let image = decode(data) {
            let modified = try await runtime.modify(lease, config: config.id, image: image)
            try Task.checkCancellation()
            if let encoded = encode(modified) { data = encoded }
        }
        guard data.count <= maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
        // A recognizable header can still have no decodable pixels (for example
        // a PNG truncated after IHDR). Validate inside the shared retry worker,
        // using a one-pixel thumbnail so validation never retains a full bitmap.
        let validImage = kind == .cover ? coverBitmap(data, maxPixels: 1) != nil
            : CGImageSourceCreateWithData(data as CFData, nil).map({ CGImageSourceGetCount($0) > 0 }) == true
        guard validImage else {
            throw TVError.unsupported(L10n.text("The source sent something that is not an image."))
        }
        return data
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Oldest files first until the cache is under its limit.
    nonisolated static func trim() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var entries = files.compactMap { file -> (URL, Int64, Date)? in
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (file, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > limit * 8 / 10 {
            try? manager.removeItem(at: entry.0)
            total -= entry.1
        }
    }

    public nonisolated static func clearCache() { try? FileManager.default.removeItem(at: folder) }
    public nonisolated static func cacheSize() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// The image scaled to `width` pixels wide (never up), for display; tall strips keep their full length.
    public nonisolated static func bitmap(_ data: Data, width: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let longest = max(pixelWidth, pixelHeight)
        let scale = pixelWidth > 0 ? min(1, Double(width) / pixelWidth) : 1
        let maximum = longest > 0 ? max(64, longest * scale) : Double(width) * 3
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maximum, 16000),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// Search covers use a longest-side bound; reader strips retain bitmap(width:).
    public nonisolated static func coverBitmap(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixels),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}
