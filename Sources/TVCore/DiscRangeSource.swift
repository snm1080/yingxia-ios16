import Foundation
// Ported from MacCat's HttpRangeDiscSource.swift. The HTTP identity, cancellation,
// bounded LRU and seek behavior stay aligned with the maintained local player.

/// Cancellation can be shared with a blocking open/read without retaining native handles.
public final class DiscCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var handlers: [UUID: () -> Void] = [:]
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    public func cancel() {
        lock.lock(); stopped = true; let callbacks = Array(handlers.values); handlers.removeAll(); lock.unlock()
        callbacks.forEach { $0() }
    }
    func observe(_ callback: @escaping () -> Void) -> UUID {
        let id = UUID(); lock.lock()
        if stopped { lock.unlock(); callback() } else { handlers[id] = callback; lock.unlock() }
        return id
    }
    func remove(_ id: UUID) { lock.lock(); handlers.removeValue(forKey: id); lock.unlock() }
    func check() throws { if isCancelled { throw DiscError.cancelled } }
}

public enum DiscError: Error, Equatable, LocalizedError, Sendable {
    case invalidRange, invalidURL, cancelled, timeout, network, http(Int), malformedRange, resourceChanged, readLimit
    case remoteDirectory, libraryUnavailable, invalidDisc, noTitles, playlistNotFound(Int), closed, activeStreams, registration(Int32)
    case invalidDVD, playableStream(isHLS: Bool)
    case menuUnavailable, menuJavaUnavailable, menuInputUnavailable, menuReadFailed, encryptedDisc
    public var errorDescription: String? {
        switch self {
        case .invalidRange: return "原盘读取范围无效。"
        case .invalidURL: return "原盘地址或请求头无效。"
        case .cancelled: return "原盘读取已取消。"
        case .timeout: return "原盘线路读取超时，请重试或切换线路。"
        case .network: return "原盘线路连接失败，请重试或切换线路。"
        case .http(403): return "网盘或线路拒绝读取原盘（HTTP 403），请检查资源访问权限或切换线路。"
        case .http(412): return "原盘线路返回 HTTP 412，请切换到快传或代理线路。"
        case .http(let code) where code == 408 || code == 429 || (500...599).contains(code):
            return "原盘线路暂时无法读取（HTTP \(code)），重试后仍未恢复，请稍后重试或切换线路。"
        case .http(let code): return "原盘需要随机读取，当前线路返回 HTTP \(code)，请切换支持 Range 的线路。"
        case .malformedRange: return "原盘服务器返回了不匹配的 Content-Range 或分块内容。"
        case .resourceChanged: return "原盘文件在播放期间发生变化，请重新解析播放地址。"
        case .readLimit: return "原盘诊断已达到读取字节上限。"
        case .remoteDirectory: return "远程 BDMV 需要完整目录访问，请选择 ISO 镜像或本地 BDMV 目录。"
        case .libraryUnavailable: return "蓝光读取组件不可用，请重新编译完整的映匣程序包。"
        case .playableStream: return "来源已返回可直接播放的媒体流。"
        case .invalidDVD: return "DVD 原盘的 UDF 或 VOB 标题组无法读取；仅支持未加密 DVD 的正片标题组。"
        case .invalidDisc: return "未找到可读取的蓝光原盘，请确认包含完整 BDMV 目录。"
        case .noTitles: return "原盘中没有可播放的影片标题，或需要交互式盘面菜单。"
        case .playlistNotFound(let number): return "原盘中没有标题 \(number)，请从默认标题重新播放。"
        case .closed: return "原盘读取已关闭。"
        case .activeStreams: return "上一个原盘的读取尚未结束。"
        case .registration: return "无法注册蓝光媒体读取接口。"
        case .menuUnavailable: return "当前原盘没有可用的盘面菜单，或蓝光菜单组件不可用。"
        case .menuJavaUnavailable: return "当前 iOS 版本不支持 BD-J 菜单，请选择可直接播放的正片标题。"
        case .menuInputUnavailable: return "当前原盘菜单暂不接受此操作。"
        case .menuReadFailed: return "原盘菜单读取失败，请重试或返回正片。"
        case .encryptedDisc: return "当前 iOS 蓝光组件不支持 AACS 或 BD+ 加密原盘。"
        }
    }
}

enum DiscInputRecognition {
    static let prefixSize = 1024

    static func isHLS(_ bytes: Data) -> Bool {
        var prefix = bytes.prefix(prefixSize)
        if prefix.starts(with: [0xef, 0xbb, 0xbf]) { prefix = prefix.dropFirst(3) }
        let line = prefix.drop { $0 == 9 || $0 == 10 || $0 == 13 || $0 == 32 }
        let magic = "#EXTM3U".utf8
        guard line.starts(with: magic), let end = line.dropFirst(magic.count).first else { return false }
        return end == 10 || end == 13
    }

    static func isPlayable(_ bytes: Data) -> Bool {
        let prefix = Array(bytes.prefix(prefixSize))
        let text = String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if isHLS(bytes) || text.hasPrefix("<MPD") || text.hasPrefix("<?xml") && text.contains("<MPD") { return true }
        if prefix.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) || prefix.starts(with: [0, 0, 1, 0xba]) ||
            prefix.starts(with: [0x46, 0x4c, 0x56, 1]) || prefix.dropFirst(4).starts(with: "ftyp".utf8) { return true }
        // Three transport packets distinguish a TS/M2TS stream from an arbitrary ISO sector.
        return [(0, 188), (4, 192)].contains { first, stride in
            prefix.count > first + 2 * stride && (0...2).allSatisfy { prefix[first + $0 * stride] == 0x47 }
        }
    }
}

/// Synchronous, serialized reads for libbluray's worker-thread callbacks. Never call on the main thread.
/// URLSession response delegates validate headers before accepting any body bytes (including a full-file 200).
public final class HttpRangeDiscSource: @unchecked Sendable {
    public static let pageSize = 1024 * 1024
    public static let maxPages = 64
    // Keep small random metadata reads, but amortize HTTP/CDN latency across
    // contiguous movie data without adding parallel upstream connections.
    private static let initialReadAheadPages = 16
    private let io = NSLock(), state = NSLock()
    private let url: URL, headers: [String: String], configuration: URLSessionConfiguration
    private let transport: DiscRangeTransport
    private let maximumDownloadedBytes: Int64?
    private let fetchQueue = DispatchQueue(label: "MacCat.disc-prefetch", qos: .userInitiated)
    private var stopped = false
    private var active: [UUID: DiscRangeRequest] = [:]
    private var pendingPages: [Int64: DiscPageRead] = [:]
    private var lastReadEnd: Int64?
    private var sequentialBytes = 0
    private var lastForwardSectorGap: Int64?
    private var titleBytesPerSecond: Double = 0
    private var windowPages = initialReadAheadPages
    private var canGrowWindow = true
    private var pageArrivalBudget: TimeInterval = 1
    private var readAheadSuspended = false
    // Only transient transport/server failures may probe again. A successful
    // small demand proves the source is usable, not that a large Range is safe.
    private struct ReadAheadRecovery {
        var retryAt: TimeInterval
        var failures: Int
        var successfulDemands = 0
        var probing = false
    }
    private var readAheadRecovery: ReadAheadRecovery?
    private let diagnosticID = String(UUID().uuidString.prefix(8))
    private var diagnosticCount = 0
    private var nextDiagnosticTime: TimeInterval = 0
    private var pages: [Int64: Data] = [:], lru: [Int64] = []
    private var fileLength: Int64?, validator: String?, validatorHeader: String?
    // Validators are scoped to a resource URI, not interchangeable across CDN targets.
    // Keep the complete final URL (including its query) private and require an explicit
    // reopen if it changes; we have no trusted cross-URI content identity from the source.
    private var resourceURL: String?
    private var received: Int64 = 0
    public var length: Int64? { io.lock(); defer { io.unlock() }; return fileLength }
    public var downloadedBytes: Int64 { state.lock(); defer { state.unlock() }; return received }
    public var cachedPages: Int { io.lock(); defer { io.unlock() }; return pages.count }

    private let recognizeStream: Bool

    public init(url: URL, headers: [String: String] = [:], configuration: URLSessionConfiguration = .ephemeral, maximumDownloadedBytes: Int64? = nil, recognizeStream: Bool = false) throws {
        self.recognizeStream = recognizeStream
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.user == nil, url.password == nil else { throw DiscError.invalidURL }
        if let maximumDownloadedBytes, maximumDownloadedBytes < 0 { throw DiscError.invalidRange }
        let forbidden = Set(["range", "if-range", "accept-encoding", "host", "connection", "content-length", "transfer-encoding"])
        var cleaned: [String: String] = [:]
        for (key, value) in headers {
            guard !key.isEmpty, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 && !"()<>@,;:\\\"/[]?={}".utf8.contains($0) }), !value.contains(where: { "\r\n\0".contains($0) }) else { throw DiscError.invalidURL }
            if !forbidden.contains(key.lowercased()) { cleaned[key] = value }
        }
        self.url = url; self.headers = cleaned
        self.maximumDownloadedBytes = maximumDownloadedBytes
        let prepared = configuration.copy() as! URLSessionConfiguration
        prepared.httpCookieStorage = nil; prepared.httpShouldSetCookies = false
        prepared.urlCredentialStorage = nil; prepared.urlCache = nil
        prepared.requestCachePolicy = .reloadIgnoringLocalCacheData
        prepared.httpMaximumConnectionsPerHost = 1
        // A silent CDN connection must not hold a seek for thirty seconds.
        // URLSession applies this idle timeout between response data packets;
        // a productive transfer still has the existing thirty-second budget.
        let timeout = prepared.timeoutIntervalForRequest
        prepared.timeoutIntervalForRequest = timeout.isFinite && timeout > 0 ? min(timeout, 8) : 8
        prepared.timeoutIntervalForResource = 30
        self.configuration = prepared
        transport = DiscRangeTransport(configuration: prepared)
    }
    public func cancel() {
        state.lock(); stopped = true; let requests = Array(active.values); state.unlock()
        requests.forEach { $0.cancel() }
        transport.close()
    }
    func selectedTitle(size: Int64, duration: TimeInterval) {
        io.lock(); defer { io.unlock() }
        titleBytesPerSecond = size > 0 && duration.isFinite && duration > 0 ? Double(size) / duration : 0
    }
    private func checkCancelled() throws {
        state.lock(); let value = stopped; state.unlock(); if value { throw DiscError.cancelled }
    }
    public func read(offset: Int64, count: Int, cancellation: DiscCancellation? = nil) throws -> Data {
        guard offset >= 0, count >= 0, count <= Self.pageSize * Self.maxPages, offset <= Int64.max - Int64(count) else { throw DiscError.invalidRange }
        io.lock(); defer { io.unlock() }
        try checkCancelled()
        try cancellation?.check()
        if lastReadEnd != offset {
            // libbluray can skip or revisit sectors while consuming the same
            // window. Keep that response when the move costs at most one
            // page of forward transfer; a distant seek must not wait for it.
            let index = offset / Int64(Self.pageSize)
            let distance = lastReadEnd.map { offset - $0 } ?? Int64.max
            // Some title extents consume 6 KiB then skip one 2 KiB UDF sector.
            // Count bytes actually requested, never the gaps. A sparse metadata scan
            // or a backward/large jump starts a fresh locality sample.
            let sectorGap = distance > 0 && distance <= min(2048, Int64(count))
            let sustained = sectorGap && sequentialBytes >= Self.pageSize && lastForwardSectorGap.map {
                offset >= $0 && offset - $0 <= Int64(Self.pageSize)
            } == true
            lastForwardSectorGap = sectorGap ? offset : nil
            let local = abs(distance) <= Int64(Self.pageSize) ? pendingPages.values.first { job in
                job.speculative && (!job.recoveryProbe || sustained) &&
                    (job.contains(index) || job.index == index + 1 && pages[index] != nil)
            } : nil
            if let local {
                // A cached sector may satisfy this call. Bound the wait when
                // the first uncached page is actually demanded.
                local.nextDemand = sustained ? .sectorRun : .seek
            } else {
                abandonRecoveryProbe()
                let ready = pendingPages.values.flatMap { $0.cancelAndTakeReady() }
                pendingPages.removeAll()
                try cache(ready.sorted { $0.start < $1.start })
            }
            if !sectorGap && (local == nil || distance < 0) {
                sequentialBytes = 0
                windowPages = Self.initialReadAheadPages
            }
        }
        sequentialBytes = min(Self.pageSize * 2, sequentialBytes + count)
        // Metadata probes jump around the ISO. Start speculative reads only
        // after sustained sequential access, and keep diagnostic byte caps exact.
        var streaming = maximumDownloadedBytes == nil && sequentialBytes >= Self.pageSize
        defer {
            if cancellation?.isCancelled == true {
                abandonRecoveryProbe()
                pendingPages.values.forEach { $0.cancel() }; pendingPages.removeAll(); lastReadEnd = nil
            }
        }
        var result = Data(); var position = offset
        while result.count < count {
            try checkCancelled()
            try cancellation?.check()
            if let length = fileLength, position >= length { break }
            let index = position / Int64(Self.pageSize)
            let bytes: Data
            if let cached = pages[index] { bytes = cached }
            else {
                var job = pageJob(index)
                if let demand = job.nextDemand {
                    job.nextDemand = nil
                    // A recurring one-sector skip belongs to the movie read. Give its
                    // response two measured page latencies, including time to first byte.
                    // A genuine seek can immediately replace a silent speculative window.
                    let allowance = demand == .sectorRun ? pageArrivalBudget : (downloadedBytes > job.downloadedAtStart ? 0.25 : 0)
                    if let ready = job.abandonUnlessReady(index, within: allowance, cancellation: cancellation) {
                        if demand == .sectorRun { suspendReadAhead(after: DiscError.timeout, job: job) }
                        pendingPages.removeValue(forKey: job.index)
                        sequentialBytes = 0
                        streaming = false
                        try cache(ready.sorted { $0.start < $1.start })
                        try checkCancelled(); try cancellation?.check()
                        job = pageJob(index)
                    }
                }
                let batch: (pages: [DiscRangeResponse], complete: Bool)
                do { batch = try job.value(index: index, cancellation: cancellation) }
                catch {
                    // A failed speculative read must not make an otherwise
                    // valid demand fail. Stop read-ahead and retry once.
                    let connectionFailure = (error as? DiscError) == .network || (error as? DiscError) == .timeout
                    let transientHTTP: Bool
                    if case .http(let code) = error as? DiscError {
                        transientHTTP = code == 408 || code == 429 || (500...599).contains(code)
                    } else { transientHTTP = false }
                    rangeDiagnostic("stage=range-failure code=\(Self.diagnosticCode(error)) speculative=\(job.speculative) probe=\(job.recoveryProbe) pages=\(job.pageCount) elapsed=\(ProcessInfo.processInfo.systemUptime - job.started)")
                    let rejectedLargerRange = job.pageCount > Self.initialReadAheadPages &&
                        (error is DiscRangeSizeLimit || (error as? DiscError) == .http(413) || (error as? DiscError) == .http(416))
                    guard connectionFailure || transientHTTP || job.speculative && Self.canRetrySerial(error) || rejectedLargerRange else {
                        pendingPages.removeValue(forKey: job.index)
                        throw error
                    }
                    try checkCancelled(); try cancellation?.check()
                    suspendReadAhead(after: error, job: job)
                    pendingPages.values.forEach { $0.cancel() }; pendingPages.removeAll()
                    if connectionFailure { transport.reconnect() }
                    // Cancellation releases client tasks before a cloud server
                    // releases its connection/rate-limit slot. Back off once.
                    let retryAt = Date().addingTimeInterval(0.35)
                    while Date() < retryAt { try checkCancelled(); try cancellation?.check(); Thread.sleep(forTimeInterval: 0.01) }
                    job = pageJob(index)
                    do { batch = try job.value(index: index, cancellation: cancellation) }
                    catch {
                        rangeDiagnostic("stage=serial-retry-failure code=\(Self.diagnosticCode(error)) pages=\(job.pageCount) elapsed=\(ProcessInfo.processInfo.systemUptime - job.started)")
                        suspendReadAhead(after: error, job: job)
                        pendingPages.removeValue(forKey: job.index); throw error
                    }
                }
                if batch.complete { pendingPages.removeValue(forKey: job.index) }
                try checkCancelled(); try cancellation?.check()
                // A queued response must also match the identity established
                // since it was created, before any bytes enter the cache.
                try cache(batch.pages)
                if batch.complete {
                    if !job.speculative {
                        pageArrivalBudget = min(8, max(0.25, 2 * (ProcessInfo.processInfo.systemUptime - job.started)))
                    }
                    if job.recoveryProbe {
                        // All pages and the final response length/identity were
                        // validated before returning to ordinary read-ahead.
                        readAheadSuspended = false; readAheadRecovery = nil
                        rangeDiagnostic("stage=recovered pages=\(job.pageCount)")
                    } else if job.speculative {
                        adaptWindow(after: job)
                    } else if !job.speculative, let recovery = readAheadRecovery {
                        readAheadRecovery?.successfulDemands = min(4, recovery.successfulDemands + 1)
                    }
                }
                guard let requested = pages[index] else { throw DiscError.malformedRange }
                bytes = requested
            }
            if streaming, pendingPages.isEmpty, let length = fileLength {
                // A subscription's returned proxy may already provide its own
                // concurrency; signed direct lines may forbid it. Fetch one
                // contiguous window on one connection, keeping the next window
                // in flight while the current cached pages are consumed.
                startReadAhead(after: index, length: length)
            }
            lru.removeAll { $0 == index }; lru.append(index)
            let within = Int(position % Int64(Self.pageSize)), available = min(count - result.count, bytes.count - within)
            guard available > 0 else { break }
            result.append(bytes[within..<(within + available)]); position += Int64(available)
        }
        lastReadEnd = position
        return result
    }
    private func cache(_ responses: [DiscRangeResponse]) throws {
        for response in responses {
            guard (fileLength == nil || fileLength == response.length),
                  (resourceURL == nil || resourceURL == response.resourceURL),
                  (validator == nil || (validator == response.validator && validatorHeader == response.validatorHeader)) else {
                pendingPages.values.forEach { $0.cancel() }; pendingPages.removeAll()
                throw DiscError.resourceChanged
            }
            fileLength = response.length; validator = response.validator; validatorHeader = response.validatorHeader
            resourceURL = response.resourceURL
            // Complete pages can feed the decoder while the same validated
            // response continues. Each page owns only its own storage.
            let page = response.start / Int64(Self.pageSize)
            pages[page] = response.data
            lru.removeAll { $0 == page }; lru.append(page)
            if pages.count > Self.maxPages, let oldest = lru.first { pages.removeValue(forKey: oldest); lru.removeFirst() }
        }
    }
    private static func canRetrySerial(_ error: Error) -> Bool {
        switch error as? DiscError {
        case .network, .timeout: return true
        case .http(let status): return [403, 408, 429].contains(status) || status >= 500
        default: return false
        }
    }
    private func suspendReadAhead(after error: Error, job: DiscPageRead) {
        windowPages = Self.initialReadAheadPages
        if job.pageCount > Self.initialReadAheadPages {
            // This title already completed a normal window. Retry the current
            // page, then keep using that proven size on this resource.
            canGrowWindow = false
            rangeDiagnostic("stage=normal-window code=\(Self.diagnosticCode(error))")
            return
        }
        guard job.speculative || readAheadRecovery != nil else { return }
        readAheadSuspended = true
        let transient: Bool
        switch error as? DiscError {
        case .network, .timeout: transient = true
        case .http(let code): transient = code == 408 || code == 429 || (500...599).contains(code)
        default: transient = false
        }
        if transient {
            let failures = min(5, (readAheadRecovery?.failures ?? 0) + 1)
            let cooldown = min(30.0, 2 * Double(1 << (failures - 1)))
            readAheadRecovery = ReadAheadRecovery(retryAt: ProcessInfo.processInfo.systemUptime + cooldown, failures: failures)
            rangeDiagnostic("stage=suspended code=\(Self.diagnosticCode(error)) recoverable=true cooldown=\(cooldown)")
        } else {
            // Preserve the existing one-page compatibility fallback for 403.
            // Invalid Range/identity errors never reach this retry path.
            readAheadRecovery = nil
            rangeDiagnostic("stage=suspended code=\(Self.diagnosticCode(error)) recoverable=false")
        }
    }
    private func abandonRecoveryProbe() {
        guard readAheadRecovery?.probing == true else { return }
        readAheadRecovery?.probing = false
        readAheadRecovery?.successfulDemands = 0
        readAheadRecovery?.retryAt = ProcessInfo.processInfo.systemUptime + 2
        rangeDiagnostic("stage=probe-cancelled")
    }
    private func adaptWindow(after job: DiscPageRead) {
        let usual = Self.initialReadAheadPages
        guard canGrowWindow, windowPages == usual, job.pageCount == usual, titleBytesPerSecond > 0,
              let timing = job.deliveryTiming else { return }
        // Separate the initial wait from the sustained cost of each validated
        // page. Only grow when starting another request costs useful play time.
        let pageTime = (timing.total - timing.firstPage) / Double(usual - 1)
        let startup = timing.firstPage - pageTime
        let playableSeconds = Double(usual * Self.pageSize) / titleBytesPerSecond
        guard pageTime > 0, startup > pageTime, timing.total + startup >= playableSeconds else { return }
        let budget = configuration.timeoutIntervalForResource - configuration.timeoutIntervalForRequest
        for count in [Self.maxPages, usual * 2] where startup + Double(count) * pageTime <= budget {
            windowPages = count
            rangeDiagnostic("stage=larger-window pages=\(count) firstPage=\(timing.firstPage) total=\(timing.total)")
            return
        }
    }
    private func startReadAhead(after index: Int64, length: Int64) {
        if readAheadSuspended {
            guard let recovery = readAheadRecovery, !recovery.probing,
                  recovery.successfulDemands >= 4,
                  ProcessInfo.processInfo.systemUptime >= recovery.retryAt else { return }
        }
        let last = (length - 1) / Int64(Self.pageSize)
        guard let next = (1...Self.initialReadAheadPages).lazy.map({ index + Int64($0) })
            .first(where: { $0 <= last && pages[$0] == nil }) else { return }
        if readAheadSuspended {
            // A cached-page gap or EOF may leave only one page. That is not a
            // larger Range probe and cannot establish read-ahead compatibility.
            guard next < last, pages[next + 1] == nil else { return }
            readAheadRecovery?.probing = true
            rangeDiagnostic("stage=recovery-probe attempt=\(readAheadRecovery?.failures ?? 0) successfulDemands=\(readAheadRecovery?.successfulDemands ?? 0)")
        }
        _ = pageJob(next, speculative: true, recoveryProbe: readAheadSuspended, retainingFrom: index)
    }
    private static func diagnosticCode(_ error: Error) -> String {
        if error is DiscRangeSizeLimit { return "short_prefix" }
        switch error as? DiscError {
        case .http(let code): return "http_\(code)"
        case .network: return "network"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .malformedRange: return "malformed_range"
        case .resourceChanged: return "resource_changed"
        case .readLimit: return "read_limit"
        default: return "other"
        }
    }
    private func rangeDiagnostic(_ message: String) {
        // Called under io only. No source URL, headers or arbitrary error text.
        // Bound repeated origin failures even during an hours-long playback.
        let now = ProcessInfo.processInfo.systemUptime
        guard diagnosticCount < 24 || now >= nextDiagnosticTime else { return }
        diagnosticCount += 1; nextDiagnosticTime = now + 30
        Diagnostics.shared.record(.info, "disc.range", "source=\(diagnosticID) \(message)")
    }
    private func pageJob(_ index: Int64, speculative: Bool = false, recoveryProbe: Bool = false, retainingFrom: Int64? = nil) -> DiscPageRead {
        if let job = pendingPages.values.first(where: { $0.contains(index) }) { return job }
        let available = fileLength.map { ($0 - 1) / Int64(Self.pageSize) - index + 1 } ?? 1
        let limit = max(1, Int(min(Int64(windowPages), available)))
        let pageCount = speculative
            ? 1 + (1..<limit).prefix(while: { pages[index + Int64($0)] == nil }).count : 1
        if let retainingFrom, pageCount > Self.initialReadAheadPages {
            // A fast response can finish while the decoder is paused. Reserve
            // its storage from older LRU pages, retaining every cached page
            // between the consumer and the new request. Total cache plus
            // unpublished pages stays within the original 64 + 16 page budget.
            var excess = pages.count + pageCount - Self.maxPages - Self.initialReadAheadPages
            if excess > 0 {
                for page in lru where !(retainingFrom..<index).contains(page) {
                    pages.removeValue(forKey: page)
                    excess -= 1
                    if excess == 0 { break }
                }
                lru.removeAll { pages[$0] == nil }
            }
        }
        let job = DiscPageRead(index: index, pageCount: pageCount, speculative: speculative,
                               recoveryProbe: recoveryProbe, downloadedAtStart: downloadedBytes)
        pendingPages[index] = job
        let length = fileLength, validator = validator, header = validatorHeader, resource = resourceURL
        fetchQueue.async { [self] in
            job.finish(Result { try fetch(index, pageCount: pageCount, length: length, validator: validator, validatorHeader: header, resourceURL: resource, cancellation: job.cancellation, progress: { job.publish($0) }) })
        }
        return job
    }
    private func fetch(_ index: Int64, pageCount: Int, length: Int64?, validator: String?, validatorHeader: String?, resourceURL: String?, cancellation: DiscCancellation, progress: @escaping (DiscRangeResponse) -> Void) throws -> DiscRangeResponse {
        try checkCancelled(); try cancellation.check()
        let start = index * Int64(Self.pageSize)
        let span = min(Int64(Self.pageSize * pageCount - 1), Int64.max - start)
        let end = min(start + span, length.map { $0 - 1 } ?? Int64.max)
        if let maximumDownloadedBytes, downloadedBytes > maximumDownloadedBytes - (end - start + 1) { throw DiscError.readLimit }
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        func perform(_ request: URLRequest) throws -> DiscRangeResponse {
            var request = request
            request.timeoutInterval = configuration.timeoutIntervalForRequest
            let operation = DiscRangeRequest(start: start, end: end, length: length, validator: validator, validatorHeader: validatorHeader, resourceURL: resourceURL,
                enlargedWindow: pageCount > Self.initialReadAheadPages, recognizeStream: recognizeStream && index == 0 && length == nil, progress: pageCount > 1 ? progress : nil, received: { [self] count in
                    // Partial attempts still spend the diagnostic byte budget.
                    state.lock(); received += Int64(count); state.unlock()
                })
            let id = UUID()
            state.lock()
            if stopped { state.unlock(); throw DiscError.cancelled }
            active[id] = operation; state.unlock()
            let observation = cancellation.observe { operation.cancel() }
            defer { cancellation.remove(observation); state.lock(); active.removeValue(forKey: id); state.unlock() }
            return try operation.run(request, transport: transport, timeout: configuration.timeoutIntervalForResource)
        }
        for _ in 0..<9 {
            let response = try perform(request)
            try checkCancelled(); try cancellation.check()
            if let redirect = response.redirect { request = redirect; continue }
            return response
        }
        throw DiscError.network
    }
    deinit { cancel() }
}

private final class DiscPageRead: @unchecked Sendable {
    let cancellation = DiscCancellation()
    let index: Int64, pageCount: Int
    let speculative: Bool
    let recoveryProbe: Bool
    let downloadedAtStart: Int64
    enum Demand { case seek, sectorRun }
    var nextDemand: Demand? // Only accessed while the source holds its io lock.
    let started = ProcessInfo.processInfo.systemUptime
    private let condition = NSCondition()
    private var ready: [Int64: DiscRangeResponse] = [:]
    private var completion: Result<Void, Error>?
    private var firstPageTime: TimeInterval?
    private var completionTime: TimeInterval?
    var deliveryTiming: (firstPage: TimeInterval, total: TimeInterval)? {
        condition.lock(); defer { condition.unlock() }
        guard let firstPageTime, let completionTime else { return nil }
        return (firstPageTime, completionTime)
    }
    init(index: Int64, pageCount: Int, speculative: Bool, recoveryProbe: Bool, downloadedAtStart: Int64) {
        self.index = index; self.pageCount = pageCount; self.speculative = speculative; self.recoveryProbe = recoveryProbe
        self.downloadedAtStart = downloadedAtStart
    }
    func contains(_ page: Int64) -> Bool { page >= index && page - index < Int64(pageCount) }
    func publish(_ page: DiscRangeResponse) {
        condition.lock(); defer { condition.unlock() }
        guard completion == nil else { return }
        if firstPageTime == nil { firstPageTime = ProcessInfo.processInfo.systemUptime - started }
        ready[page.start / Int64(HttpRangeDiscSource.pageSize)] = page
        condition.broadcast()
    }
    func finish(_ value: Result<DiscRangeResponse, Error>) {
        condition.lock(); defer { condition.unlock() }
        guard completion == nil else { return }
        switch value {
        case .success(let page):
            completionTime = ProcessInfo.processInfo.systemUptime - started
            ready[page.start / Int64(HttpRangeDiscSource.pageSize)] = page
            completion = .success(())
        case .failure(let error):
            ready.removeAll(); completion = .failure(error)
        }
        condition.broadcast()
    }
    func cancel() { finish(.failure(DiscError.cancelled)); cancellation.cancel() }
    func cancelAndTakeReady() -> [DiscRangeResponse] {
        condition.lock()
        return abandonLocked()
    }
    func abandonUnlessReady(_ index: Int64, within allowance: TimeInterval, cancellation caller: DiscCancellation?) -> [DiscRangeResponse]? {
        let observation = caller?.observe { self.cancel() }
        defer { if let observation { caller?.remove(observation) } }
        let deadline = Date().addingTimeInterval(allowance)
        condition.lock()
        while allowance > 0, ready[index] == nil, completion == nil {
            if !condition.wait(until: deadline) { break }
        }
        // Let value() surface a completed validation/transport error. The
        // readiness check and cancellation are a single publication boundary.
        if ready[index] != nil || completion != nil { condition.unlock(); return nil }
        return abandonLocked()
    }
    private func abandonLocked() -> [DiscRangeResponse] {
        let pages = Array(ready.values); ready.removeAll()
        completion = .failure(DiscError.cancelled)
        condition.broadcast(); condition.unlock()
        cancellation.cancel()
        return pages
    }
    func value(index: Int64, cancellation caller: DiscCancellation?) throws -> (pages: [DiscRangeResponse], complete: Bool) {
        let observation = caller?.observe { self.cancel() }
        defer { if let observation { caller?.remove(observation) } }
        condition.lock(); defer { condition.unlock() }
        while ready[index] == nil && completion == nil { condition.wait() }
        if let completion { try completion.get() }
        guard ready[index] != nil else { throw DiscError.malformedRange }
        let pages = ready.values.sorted { $0.start < $1.start }; ready.removeAll()
        return (pages, completion != nil)
    }
}

private struct DiscRangeResponse {
    let data: Data, length: Int64, validator: String?, validatorHeader: String?
    var resourceURL: String? = nil
    var redirect: URLRequest? = nil
    var start: Int64 = 0
}

/// A disc keeps its HTTP connection pool across uncached pages. Per-task routing
/// prevents a late response from a cancelled read reaching its replacement.
private final class DiscRangeTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private var session: URLSession?
    private var operations: [ObjectIdentifier: DiscRangeRequest] = [:]
    private var closed = false
    init(configuration: URLSessionConfiguration) { self.configuration = configuration; super.init() }
    func task(_ request: URLRequest, operation: DiscRangeRequest) throws -> URLSessionDataTask {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw DiscError.cancelled }
        if session == nil { session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil) }
        let task = session!.dataTask(with: request)
        operations[ObjectIdentifier(task)] = operation
        return task
    }
    func forget(_ task: URLSessionTask) {
        lock.lock(); operations.removeValue(forKey: ObjectIdentifier(task)); lock.unlock()
    }
    private func operation(_ task: URLSessionTask) -> DiscRangeRequest? {
        lock.lock(); defer { lock.unlock() }; return operations[ObjectIdentifier(task)]
    }
    func reconnect() {
        // Called only after the serialized request has failed. A fresh pool
        // avoids reusing its stalled HTTP/2 connection; object identity keeps
        // late callbacks separate when the new session reuses task numbers.
        lock.lock(); let old = session; session = nil; operations.removeAll(); lock.unlock()
        old?.invalidateAndCancel()
    }
    func close() {
        lock.lock(); closed = true; let current = session; session = nil; operations.removeAll(); lock.unlock()
        current?.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let operation = operation(dataTask) else { completionHandler(.cancel); return }
        operation.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        operation(dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let operation = operation(task); forget(task)
        operation?.urlSession(session, task: task, didCompleteWithError: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let operation = operation(task) else { completionHandler(nil); return }
        operation.urlSession(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: request, completionHandler: completionHandler)
    }
}

private struct DiscRangeSizeLimit: Error {}

private final class DiscRangeRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let condition = NSCondition()
    private let recognizeStream: Bool
    private let enlargedWindow: Bool
    private var fullResponsePrefix = false
    private var cappedRange = false
    private let start: Int64, end: Int64, previousLength: Int64?
    private let previousValidator: String?, previousValidatorHeader: String?
    private let previousResourceURL: String?
    private let progress: ((DiscRangeResponse) -> Void)?
    private let received: ((Int) -> Void)?
    private var task: URLSessionDataTask?, done = false, failure: DiscError?
    private var bytes = Data(), expected = 0, length: Int64 = 0, validator: String?, validatorHeader: String?
    private var receivedBytes = 0, publishedBytes = 0
    private var redirect: URLRequest?
    private var resourceURL: String?
    init(start: Int64, end: Int64, length: Int64?, validator: String?, validatorHeader: String?, resourceURL: String?, enlargedWindow: Bool, recognizeStream: Bool = false, progress: ((DiscRangeResponse) -> Void)? = nil, received: ((Int) -> Void)? = nil) {
        self.recognizeStream = recognizeStream
        self.enlargedWindow = enlargedWindow
        self.start = start; self.end = end; previousLength = length
        previousValidator = validator; previousValidatorHeader = validatorHeader
        previousResourceURL = resourceURL
        self.progress = progress
        self.received = received
    }
    func cancel() {
        condition.lock(); failure = .cancelled; done = true; let current = task; condition.broadcast(); condition.unlock()
        current?.cancel()
    }
    func run(_ request: URLRequest, transport: DiscRangeTransport, timeout: TimeInterval) throws -> DiscRangeResponse {
        condition.lock()
        defer {
            condition.unlock()
            if let task { transport.forget(task); task.cancel() }
        }
        if !done { task = try transport.task(request, operation: self); task?.resume() }
        let deadline = Date().addingTimeInterval(timeout + 1)
        while !done {
            if !condition.wait(until: deadline) { failure = .timeout; done = true }
        }
        if let failure { throw failure }
        if cappedRange { throw DiscRangeSizeLimit() }
        if let redirect { return DiscRangeResponse(data: Data(), length: 0, validator: nil, validatorHeader: nil, redirect: redirect) }
        guard receivedBytes == expected, expected > 0, let resourceURL else { throw DiscError.malformedRange }
        return DiscRangeResponse(data: bytes, length: length, validator: validator, validatorHeader: validatorHeader, resourceURL: resourceURL, start: start + Int64(publishedBytes))
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        condition.lock(); defer { condition.unlock() }
        guard !done else { completionHandler(.cancel); return }
        do {
            guard let response = response as? HTTPURLResponse else { throw DiscError.network }
            // A source can serve an extracted title/playlist as a 200 on a URL advertised as ISO.
            // Read only a bounded prefix of that response; no full image enters the Range cache.
            if recognizeStream, response.statusCode == 200 {
                fullResponsePrefix = true
                completionHandler(.allow); return
            }
            guard response.statusCode == 206 else { throw DiscError.http(response.statusCode) }
            guard let finalURL = response.url?.absoluteString else { throw DiscError.malformedRange }
            if let previousResourceURL, previousResourceURL != finalURL { throw DiscError.resourceChanged }
            resourceURL = finalURL
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard encoding == nil || encoding == "identity" else { throw DiscError.malformedRange }
            let range = response.value(forHTTPHeaderField: "Content-Range") ?? ""
            let parts = range.split(whereSeparator: { " -/".contains($0) })
            guard parts.count == 4, parts[0] == "bytes", range == "bytes \(parts[1])-\(parts[2])/\(parts[3])",
                  parts.dropFirst().allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let from = Int64(parts[1]), let to = Int64(parts[2]), let total = Int64(parts[3]), total > 0,
                  from == start, to >= from, to <= min(end, total - 1) else { throw DiscError.malformedRange }
            if let previousLength, previousLength != total { throw DiscError.resourceChanged }
            length = total; expected = Int(to - from + 1)
            let contentLength = response.value(forHTTPHeaderField: "Content-Length")
            if let contentLength, !contentLength.utf8.allSatisfy({ (48...57).contains($0) }) || Int(contentLength) != expected { throw DiscError.malformedRange }
            if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.hasPrefix("W/") { validator = etag; validatorHeader = "ETag" }
            else { validator = response.value(forHTTPHeaderField: "Last-Modified"); validatorHeader = validator == nil ? nil : "Last-Modified" }
            if let previousValidator, previousValidator != validator || previousValidatorHeader != validatorHeader { throw DiscError.resourceChanged }
            if to != min(end, total - 1) {
                // A server may cap an enlarged request at a shorter prefix.
                // Discard its entire body. Restart from the demanded page only
                // when the prefix headers still describe the same resource.
                guard enlargedWindow, contentLength != nil, previousLength == total, previousResourceURL == finalURL,
                      previousValidator == validator, previousValidatorHeader == validatorHeader else { throw DiscError.malformedRange }
                cappedRange = true; done = true; condition.broadcast(); completionHandler(.cancel); return
            }
            completionHandler(.allow)
        } catch {
            failure = error as? DiscError ?? .network; done = true; condition.broadcast(); completionHandler(.cancel)
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock(); defer { condition.unlock() }
        guard !done else { return }
        if fullResponsePrefix {
            bytes.append(data.prefix(DiscInputRecognition.prefixSize - bytes.count))
            let playable = DiscInputRecognition.isPlayable(bytes)
            if playable || bytes.count == DiscInputRecognition.prefixSize {
                failure = playable ? .playableStream(isHLS: DiscInputRecognition.isHLS(bytes)) : .http(200)
                done = true; condition.broadcast(); dataTask.cancel()
            }
            return
        }
        guard expected > 0, data.count <= expected - receivedBytes else {
            failure = .malformedRange; done = true; condition.broadcast(); dataTask.cancel(); return
        }
        bytes.append(data); receivedBytes += data.count
        if let progress {
            let pageSize = HttpRangeDiscSource.pageSize
            // Leave the final page (including a short EOF page) unpublished
            // until the task completes with the exact Content-Range length.
            while bytes.count >= pageSize, publishedBytes + pageSize < expected {
                let split = bytes.startIndex + pageSize
                let page = bytes.subdata(in: bytes.startIndex..<split)
                bytes = bytes.subdata(in: split..<bytes.endIndex)
                let offset = start + Int64(publishedBytes); publishedBytes += pageSize
                progress(DiscRangeResponse(data: page, length: length, validator: validator,
                    validatorHeader: validatorHeader, resourceURL: resourceURL, start: offset))
            }
        }
        // Publish complete blocks before exposing their bytes to observers.
        // A seek can immediately harvest a completed block once the downloaded
        // count advances, instead of racing the gap before job.publish.
        received?(data.count)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock(); defer { condition.unlock() }
        guard !done else { return }
        if fullResponsePrefix, error == nil { failure = DiscInputRecognition.isPlayable(bytes) ? .playableStream(isHLS: DiscInputRecognition.isHLS(bytes)) : .http(200) }
        if let error { failure = (error as NSError).code == NSURLErrorTimedOut ? .timeout : .network }
        done = true; condition.broadcast()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        condition.lock(); defer { condition.unlock() }
        guard !done, let old = response.url, let new = request.url,
              ["http", "https"].contains(new.scheme ?? ""), new.user == nil, new.password == nil,
              !(old.scheme == "https" && new.scheme != "https") else {
            failure = .network; done = true; condition.broadcast(); completionHandler(nil); return
        }
        var next = URLRequest(url: new)
        let sameOrigin = old.scheme?.lowercased() == new.scheme?.lowercased() && old.host?.lowercased() == new.host?.lowercased()
            && (old.port ?? (old.scheme == "https" ? 443 : 80)) == (new.port ?? (new.scheme == "https" ? 443 : 80))
        // New origins receive only byte-range mechanics, never arbitrary source credentials.
        if sameOrigin { next.allHTTPHeaderFields = task.currentRequest?.allHTTPHeaderFields }
        next.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let previousValidator { next.setValue(previousValidator, forHTTPHeaderField: "If-Range") }
        // CFNetwork can restore original headers even after clearing newRequest.
        // Refuse its automatic redirect and issue a fresh task from the outer reader.
        redirect = next; done = true; condition.broadcast(); completionHandler(nil)
    }
}
