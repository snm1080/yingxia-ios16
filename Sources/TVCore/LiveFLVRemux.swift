import Foundation

/// Continuous HTTP FLV has neither byte ranges nor a file length. Keep one connection and cut at video
/// keyframes, then use the same in-memory FFmpeg repackager as HLS. No downloaded file survives playback.
public enum LiveFLVRemux {
    public typealias Refresh = @Sendable (URL) async throws -> (url: URL, headers: [String: String])

    public static func open(_ url: URL, headers: [String: String]) async throws -> URL {
        try await open(url, headers: headers, configuration: HLSRemuxSession.network.configuration)
    }

    public static func open(_ url: URL, headers: [String: String], refresh: @escaping Refresh) async throws -> URL {
        try await open(url, headers: headers, configuration: HLSRemuxSession.network.configuration, refresh: refresh)
    }

    static func open(_ url: URL, headers: [String: String], configuration: URLSessionConfiguration,
                     refresh: Refresh? = nil) async throws -> URL {
        let stream = LiveFLVSession(url: url, headers: headers, configuration: configuration, refresh: refresh)
        do {
            try await stream.open()
            try Task.checkCancellation()
            RemuxStore.shared.add(stream)
            let base = try await RemuxServer.shared.base()
            try Task.checkCancellation()
            return base.appending(path: "\(stream.id)/master.m3u8")
        } catch {
            _ = RemuxStore.shared.remove(stream.id)
            stream.close()
            throw error
        }
    }
}

/// FLV tags, split at keyframes with the sequence headers repeated in every independently demuxed piece.
/// Timestamps remain on the upstream clock, keeping audio and video aligned across pieces.
struct FLVSegments {
    struct Segment {
        var data: Data
        var duration: Double
        /// Actual published video span; audio lead and gaps between connections earn no recovery credit.
        var videoDuration: Double
        /// Video-only reconnect floor; leading audio must not skip an unseen video GOP.
        var endTimestamp: UInt32
    }
    static let limit = 16 << 20
    private var pending = Data()
    private var header: Data?
    private var videoHeader: Data?
    private var audioHeader: Data?
    private var current = Data()
    private var began: UInt32?
    private var lastTimestamp: UInt32?
    private var lastVideoTimestamp: UInt32?
    private let minimumTimestamp: UInt32?
    private(set) var firstTimestamp: UInt32?
    private(set) var newestTimestamp: UInt32?
    private(set) var skippedKeyframes = 0

    init(minimumTimestamp: UInt32? = nil) { self.minimumTimestamp = minimumTimestamp }

    mutating func append(_ data: Data, emit: (Segment) throws -> Void) throws {
        guard pending.count + data.count <= Self.limit else { throw TVError.unsupported("FLV tag exceeds the live buffer limit") }
        pending.append(data)
        if header == nil {
            guard pending.count >= 9 else { return }
            guard pending.prefix(4) == Data([0x46, 0x4c, 0x56, 1]) else { throw TVError.unsupported("The live link did not return FLV") }
            let offset = number(pending, 5, 4)
            guard (9...1024).contains(offset) else { throw TVError.unsupported("Invalid FLV header") }
            guard pending.count >= offset + 4 else { return }
            header = Data(pending.prefix(offset + 4))
            pending = Data(pending.dropFirst(offset + 4))
        }
        var offset = 0
        while pending.count - offset >= 11 {
            let size = number(pending, offset + 1, 3)
            guard size + 15 <= Self.limit else { throw TVError.unsupported("FLV tag exceeds the live buffer limit") }
            guard pending.count - offset >= size + 15 else { break }
            guard number(pending, offset + 11 + size, 4) == size + 11 else { throw TVError.unsupported("Invalid FLV tag length") }
            let tag = try Self.normalizeVideoTag(Data(pending[offset..<offset + size + 15]))
            let type = tag[0], payload = Data(tag[11..<tag.count - 4])
            let timestamp = UInt32(number(tag, 4, 3)) | UInt32(tag[7]) << 24
            offset += size + 15
            // Only audio/video tags belong to a media segment. File duration and keyframe metadata are stale
            // once a live fragment is cut and would make FFmpeg seek outside it.
            guard type == 8 || type == 9, !payload.isEmpty else { continue }
            if firstTimestamp == nil { firstTimestamp = timestamp }
            newestTimestamp = timestamp
            let enhanced = type == 9 && payload[0] & 0x80 != 0
            let sequence = type == 9
                ? (enhanced ? payload[0] & 0x0f == 0 : payload.count > 1 && payload[0] & 0x0f == 7 && payload[1] == 0)
                : payload.count > 1 && payload[0] >> 4 == 10 && payload[1] == 0
            if sequence {
                if type == 9 { videoHeader = tag } else { audioHeader = tag }
                continue
            }
            let key = type == 9 && (payload[0] >> 4) & 7 == 1
                && (enhanced ? [1, 3].contains(payload[0] & 0x0f) : payload.count > 1 && payload[1] == 1)
            if key, let began, timestamp >= began, timestamp - began >= 2_000 {
                let duration = Double(timestamp - began) / 1_000
                let videoDuration = Double((lastVideoTimestamp ?? began) - began + 1) / 1_000
                try emit(Segment(data: current, duration: duration, videoDuration: videoDuration, endTimestamp: timestamp))
                self.began = nil
                current = Data()
            }
            if began == nil {
                guard key, let header, let videoHeader else { continue }
                // A new CDN response starts with a cached GOP. Do not replay
                // pictures already published by the previous connection. A
                // distant reset/wrap is a new clock, described by HLS below.
                if let minimumTimestamp, timestamp < minimumTimestamp,
                   minimumTimestamp - timestamp <= 120_000 { skippedKeyframes += 1; continue }
                current = header + videoHeader + (audioHeader ?? Data())
                began = timestamp
                lastTimestamp = timestamp
                lastVideoTimestamp = timestamp
            }
            // FLV interleaves independently clocked tracks. An audio packet
            // following a video keyframe can precede that keyframe's DTS;
            // keep it on its original clock without failing the live owner.
            guard let began, (type == 8 || timestamp >= began),
                  abs(Int64(timestamp) - Int64(began)) <= 20_000,
                  current.count + tag.count <= Self.limit else {
                throw TVError.unsupported("The FLV live stream has no usable keyframe within the buffer limit")
            }
            current.append(tag)
            lastTimestamp = max(lastTimestamp ?? timestamp, timestamp)
            if type == 9 { lastVideoTimestamp = max(lastVideoTimestamp ?? timestamp, timestamp) }
        }
        if offset > 0 { pending = Data(pending.dropFirst(offset)) }
    }

    mutating func finish(emit: (Segment) throws -> Void) throws {
        guard let began, let lastTimestamp, let lastVideoTimestamp, lastTimestamp > began, !current.isEmpty else { return }
        try emit(Segment(data: current, duration: Double(lastTimestamp - began + 1) / 1_000,
                         videoDuration: Double(lastVideoTimestamp - began + 1) / 1_000,
                         endTimestamp: lastVideoTimestamp &+ 1))
        self.began = nil; current = Data()
    }

    /// Some live providers signal HEVC as legacy codec 12. FFmpeg expects the
    /// enhanced RTMP hvc1 form. Rewrite before sequence/keyframe classification
    /// so reconnect's cached-GOP floor still uses the original decoding clock.
    private static func normalizeVideoTag(_ tag: Data) throws -> Data {
        guard tag[0] == 9, tag.count > 15, tag[11] & 0x80 == 0, tag[11] & 15 == 12 else { return tag }
        let body = Data(tag[11..<tag.count - 4])
        guard body.count >= 5, body[1] <= 2 else { throw TVError.unsupported("Invalid legacy HEVC FLV packet") }
        let packet = body[1]
        // Composition offsets are signed 24-bit values for coded frames only.
        guard packet == 1 || body[2..<5].allSatisfy({ $0 == 0 }) else {
            throw TVError.unsupported("Invalid legacy HEVC FLV composition time")
        }
        var payload = Data([0x80 | (body[0] & 0x70) | packet, 0x68, 0x76, 0x63, 0x31])
        if packet == 0 { payload.append(body.dropFirst(5)) }
        else if packet == 1 { payload.append(body.dropFirst(2)) }
        guard payload.count + 15 <= limit else { throw TVError.unsupported("FLV tag exceeds the live buffer limit") }
        var result = Data(tag.prefix(11))
        let size = payload.count
        result[1] = UInt8(size >> 16 & 255); result[2] = UInt8(size >> 8 & 255); result[3] = UInt8(size & 255)
        result.append(payload)
        let previous = size + 11
        result.append(contentsOf: [UInt8(previous >> 24), UInt8(previous >> 16 & 255), UInt8(previous >> 8 & 255), UInt8(previous & 255)])
        return result
    }

    private func number(_ data: Data, _ offset: Int, _ count: Int) -> Int {
        data[offset..<offset + count].reduce(0) { ($0 << 8) | Int($1) }
    }
}

/// Bound a recovery by real time and the published video clock, not by how a
/// CDN divides its responses. Ahead-of-wall-clock media earns no stored credit.
struct FLVRecoveryProgress {
    static let limit: TimeInterval = 10
    private var observedAt: TimeInterval
    private var lastProgressAt: TimeInterval
    private var videoEnd: UInt32?
    private var lag: TimeInterval = 0

    init(now: TimeInterval, videoEnd: UInt32?) {
        observedAt = now; lastProgressAt = now; self.videoEnd = videoEnd
    }

    @discardableResult mutating func published(end: UInt32, videoDuration: Double, now: TimeInterval) -> Bool {
        let elapsed = max(0, now - observedAt)
        let advance: Double
        if let videoEnd {
            let delta = Int64(end) - Int64(videoEnd)
            // A distant reset/wrap starts another media clock. Only its actual
            // video span is progress; the timestamp jump cannot erase lag.
            advance = delta >= -120_000 && delta <= 0 ? 0
                : delta > 0 && delta <= 120_000 ? Double(delta) / 1_000 : videoDuration
        } else { advance = videoDuration }
        lag = max(0, lag + elapsed - max(0, advance))
        observedAt = now
        if advance > 0 { lastProgressAt = now; videoEnd = end }
        return advance > 0
    }

    func status(now: TimeInterval) -> (idle: TimeInterval, lag: TimeInterval, remaining: TimeInterval) {
        let idle = max(0, now - lastProgressAt), currentLag = lag + max(0, now - observedAt)
        return (idle, currentLag, Self.limit - max(idle, currentLag))
    }
}

final class LiveFLVSession: NSObject, RemuxSegmented, URLSessionDataDelegate, @unchecked Sendable {
    static let kept = 8
    static let budget = 64 << 20
    let id = UUID().uuidString.lowercased()
    private var url: URL
    private var headers: [String: String]
    private let configuration: URLSessionConfiguration
    private let startupTimeout: Duration
    private let refresh: LiveFLVRemux.Refresh?
    private let device = RemuxSession.device()
    private let lock = NSLock()
    private let delegateQueue = OperationQueue()
    private var network: URLSession?
    private var connectionID: Int?
    private var refreshing: Task<Void, Never>?
    private var refreshID = UUID()
    private var refreshAttempts = 0
    private var connectionPieces = 0
    private var recoveryProgress: FLVRecoveryProgress?
    private var run = 0
    private var lastMediaEnd: UInt32?
    private var ready: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    private var closed = false
    private var failed = false
    private var received: Int64 = 0
    private var pieces: [Piece] = []
    private var next = 0
    private var target = 1
    private var masterText = ""
    private var hdr = false
    // Accessed only by URLSession's serial delegate queue.
    private var parser = FLVSegments()
    private struct Piece {
        var index: Int
        var duration: Double
        var output: HLSRemux.Output
        var run: Int
        var bytes: Int { output.media.values.reduce(0) { $0 + $1.count } + output.initializations.values.reduce(0) { $0 + $1.count } }
    }

    init(url: URL, headers: [String: String], configuration: URLSessionConfiguration, startupTimeout: Duration = .seconds(30),
         refresh: LiveFLVRemux.Refresh? = nil) {
        self.url = url; self.headers = headers; self.configuration = configuration
        self.startupTimeout = startupTimeout; self.refresh = refresh
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInitiated
    }
    var master: String { lock.withLock { masterText } }
    var copiesHDR: Bool { lock.withLock { hdr } }
    var transfer: (received: Int64, host: String?) { lock.withLock { (received, url.host()) } }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
                var request = URLRequest(url: url, timeoutInterval: 20)
                headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                request.setValue(nil, forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let task = session.dataTask(with: request)
                let cancelled = lock.withLock {
                    guard !closed else { return true }
                    ready = continuation; network = session; connectionID = task.taskIdentifier
                    deadline = Task { [weak self, startupTimeout] in
                        do { try await Task.sleep(for: startupTimeout) } catch { return }
                        self?.expireStartup()
                    }
                    return false
                }
                if cancelled { session.invalidateAndCancel(); continuation.resume(throwing: CancellationError()) }
                else { task.resume() }
            }
        } onCancel: { self.close() }
    }

    func close() {
        let (session, waiting) = lock.withLock {
            closed = true
            deadline?.cancel(); deadline = nil
            refreshing?.cancel(); refreshing = nil; refreshID = UUID(); connectionID = nil
            defer { network = nil; ready = nil; pieces = []; masterText = "" }
            return (network, ready)
        }
        session?.invalidateAndCancel()
        waiting?.resume(throwing: CancellationError())
    }

    @discardableResult private func fail(_ error: Error, requiringRecoveryExpiry: Bool = false) -> Bool {
        let (retired, session, waiting) = lock.withLock {
            guard !closed, !failed,
                  !requiringRecoveryExpiry || (recoveryProgress?.status(now: ProcessInfo.processInfo.systemUptime).remaining ?? 1) <= 0
            else { return (false, nil as URLSession?, nil as CheckedContinuation<Void, Error>?) }
            failed = true
            deadline?.cancel(); deadline = nil
            refreshing?.cancel(); refreshing = nil; refreshID = UUID(); connectionID = nil
            defer { network = nil; ready = nil }
            return (true, network, ready)
        }
        guard retired else { return false }
        session?.invalidateAndCancel()
        waiting?.resume(throwing: error)
        if !lock.withLock({ closed }) { Diagnostics.shared.failure("remux", "live FLV host=\(lock.withLock { url.host() } ?? "-")", error) }
        return true
    }

    private func expireStartup() {
        let (session, waiting) = lock.withLock { () -> (URLSession?, CheckedContinuation<Void, Error>?) in
            guard ready != nil, !closed, !failed else { return (nil, nil) }
            failed = true
            defer { network = nil; ready = nil; deadline = nil }
            return (network, ready)
        }
        session?.invalidateAndCancel()
        waiting?.resume(throwing: URLError(.timedOut))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard active(session, dataTask) else { completionHandler(.cancel); return }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let retry = lock.withLock {
                refresh != nil && !pieces.isEmpty && refreshAttempts > 0
                    && (status == 403 || status == 429 || (500...599).contains(status))
            }
            // Invalidate this request's callback ownership before cancelling
            // it: didComplete must not start a second recovery for the status.
            if retry { reconnect() }
            completionHandler(.cancel)
            if !retry { fail(TVError.http(status)) }
            return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard active(session, dataTask) else { return }
        lock.withLock { received += Int64(data.count) }
        do {
            try parser.append(data) { try self.publish($0) }
        } catch { fail(error) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard active(session, task) else { return }
        do { try parser.finish { try self.publish($0) } } catch { fail(error); return }
        let progress = lock.withLock { recoveryProgress?.status(now: ProcessInfo.processInfo.systemUptime) }
        Diagnostics.shared.record(.info, "remux", "live FLV upstream ended pieces=\(lock.withLock { connectionPieces }) end=\(lock.withLock { lastMediaEnd ?? 0 }) first=\(parser.firstTimestamp ?? 0) newest=\(parser.newestTimestamp ?? 0) skippedKeys=\(parser.skippedKeyframes) attempts=\(lock.withLock { refreshAttempts }) idleMs=\(Int((progress?.idle ?? 0) * 1000)) lagMs=\(Int((progress?.lag ?? 0) * 1000))")
        guard refresh != nil, lock.withLock({ ready != nil || !pieces.isEmpty }) else {
            fail(error ?? TVError.unsupported("The FLV live stream ended")); return
        }
        reconnect()
    }

    private func active(_ session: URLSession, _ task: URLSessionTask) -> Bool {
        lock.withLock { !closed && !failed && network === session && connectionID == task.taskIdentifier }
    }

    private func publish(_ segment: FLVSegments.Segment) throws {
        let output = try HLSRemux.repackage(segment.data, device: device,
            cancelled: { self.lock.withLock { self.closed || self.failed } })
        guard output.format == "flv" else { throw TVError.unsupported("The live link did not return FLV") }
        let waiting = try lock.withLock { () throws -> CheckedContinuation<Void, Error>? in
            guard !closed, !failed else { throw CancellationError() }
            if let first = pieces.first, first.output.initializations != output.initializations {
                throw TVError.unsupported("The live stream changed its audio or video format; reopen the room")
            }
            // Some FLV tails label a non-IDR picture as a keyframe. FFmpeg can
            // identify its codecs yet produce no independent video fragment.
            // Keep the owner, floor and deadline until actual video arrives.
            guard !(output.media[0]?.isEmpty ?? true) else {
                Diagnostics.shared.record(.warning, "remux", "live FLV skipped empty video end=\(segment.endTimestamp) videoMs=\(Int(segment.videoDuration * 1000))")
                return nil
            }
            // HLS discontinuity ordinals count published media boundaries.
            // An empty HTTP retry must not create an invisible discontinuity.
            if connectionPieces == 0, next > 0 { run += 1 }
            pieces.append(Piece(index: next, duration: segment.duration, output: output, run: run)); next += 1
            lastMediaEnd = segment.endTimestamp; connectionPieces += 1
            if recoveryProgress?.published(end: segment.endTimestamp, videoDuration: segment.videoDuration,
                                           now: ProcessInfo.processInfo.systemUptime) == true {
                refreshAttempts = 0
            }
            target = max(target, Int(segment.duration.rounded(.up)))
            while pieces.count > Self.kept || pieces.reduce(0, { $0 + $1.bytes }) > Self.budget { pieces.removeFirst() }
            if masterText.isEmpty { describe(output, seconds: segment.duration) }
            if ready == nil { armRecoveryDeadline() }
            guard pieces.count >= 3 else { return nil }
            defer { ready = nil; deadline?.cancel(); deadline = nil; armRecoveryDeadline() }
            return ready
        }
        waiting?.resume()
    }

    /// The first retry starts immediately while already published HLS pieces
    /// remain playable. Only the upstream request/parser changes; codecs and
    /// the native input remain attached to this stable local HLS session.
    private func reconnect() {
        let state = lock.withLock { () -> (LiveFLVRemux.Refresh, URL, UUID)? in
            guard !closed, !failed, connectionID != nil, let refresh else { return nil }
            connectionID = nil; refreshID = UUID()
            if recoveryProgress == nil {
                recoveryProgress = FLVRecoveryProgress(now: ProcessInfo.processInfo.systemUptime, videoEnd: lastMediaEnd)
            }
            if ready == nil { armRecoveryDeadline() }
            return (refresh, url, refreshID)
        }
        guard let (refresh, previous, active) = state else { return }
        let began = ProcessInfo.processInfo.systemUptime
        let work = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let attempt = self.lock.withLock { () -> Int? in
                    guard !self.closed, !self.failed, self.refreshID == active,
                          (self.recoveryProgress?.status(now: ProcessInfo.processInfo.systemUptime).remaining ?? 0) > 0 else { return nil }
                    self.refreshAttempts += 1; return self.refreshAttempts
                }
                guard let attempt else { self.expireRecovery(); return }
                do {
                    if attempt > 1 { try await Task.sleep(for: attempt == 2 ? .seconds(1) : .seconds(3)) }
                    let fresh = try await refresh(previous)
                    try Task.checkCancellation()
                    guard fresh.url != previous else { throw TVError.unsupported("The live stream returned an expired address") }
                    Diagnostics.shared.record(.info, "remux", "live FLV source resolved ms=\(Int((ProcessInfo.processInfo.systemUptime - began) * 1000))")
                    self.delegateQueue.addOperation { [weak self] in
                        guard let self else { return }
                        self.startConnection(fresh.url, headers: fresh.headers, refreshID: active)
                    }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if self.lock.withLock({ (self.recoveryProgress?.status(now: ProcessInfo.processInfo.systemUptime).remaining ?? 0) <= 0 }) {
                        self.expireRecovery(); return
                    }
                }
            }
        }
        lock.withLock {
            if !closed, !failed, refreshID == active { refreshing = work }
            else { work.cancel() }
        }
    }

    /// Called with the lock held. Startup keeps its original deadline until ready.
    private func armRecoveryDeadline() {
        guard ready == nil, let progress = recoveryProgress else { return }
        deadline?.cancel()
        let remaining = max(0, progress.status(now: ProcessInfo.processInfo.systemUptime).remaining)
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            self?.expireRecovery()
        }
    }

    private func expireRecovery() {
        let expired = lock.withLock { () -> (idle: TimeInterval, lag: TimeInterval)? in
            guard !closed, !failed, let status = recoveryProgress?.status(now: ProcessInfo.processInfo.systemUptime),
                  status.remaining <= 0 else { return nil }
            return (status.idle, status.lag)
        }
        guard let expired else { return }
        if fail(URLError(.timedOut), requiringRecoveryExpiry: true) {
            Diagnostics.shared.record(.warning, "remux", "live FLV recovery stalled idleMs=\(Int(expired.idle * 1000)) lagMs=\(Int(expired.lag * 1000)) attempts=\(lock.withLock { refreshAttempts })")
        }
    }

    // Runs on URLSession's serial delegate queue, alongside parser callbacks.
    private func startConnection(_ address: URL, headers: [String: String], refreshID active: UUID) {
        let task = lock.withLock { () -> URLSessionDataTask? in
            guard !closed, !failed, refreshID == active, let network else { return nil }
            var request = URLRequest(url: address, timeoutInterval: 8)
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            request.setValue(nil, forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = network.dataTask(with: request)
            url = address; self.headers = headers; connectionID = task.taskIdentifier
            parser = FLVSegments(minimumTimestamp: lastMediaEnd)
            connectionPieces = 0; refreshing = nil
            return task
        }
        task?.resume()
        if task != nil { Diagnostics.shared.record(.info, "remux", "live FLV upstream refreshed; native input retained") }
    }

    /// Called while holding the lock, once. The decoder configurations are checked on every subsequent piece.
    private func describe(_ output: HLSRemux.Output, seconds: Double) {
        hdr = output.transfer == 16 || output.transfer == 18
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
        if output.audio != nil { lines.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"1.m3u8\"") }
        var attributes = ["BANDWIDTH=\(max(128_000, Int(Double(output.bytes) * 8 / seconds * 1.5)))", "RESOLUTION=\(output.width)x\(output.height)"]
        if hdr { attributes.append("VIDEO-RANGE=\(output.transfer == 16 ? "PQ" : "HLG")") }
        if output.audio != nil { attributes.append("AUDIO=\"audio\"") }
        lines += ["#EXT-X-STREAM-INF:" + attributes.joined(separator: ","), "0.m3u8"]
        masterText = lines.joined(separator: "\n") + "\n"
        Diagnostics.shared.record(.info, "remux", "live FLV host=\(url.host() ?? "-") picture=\(output.picture) audio=\(output.audio ?? "-") size=\(output.width)x\(output.height)")
    }

    func playlist(_ track: Int) async -> String? {
        lock.withLock {
            guard !closed, !failed, let first = pieces.first, first.output.media[track] != nil else { return nil }
            var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(target)", "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
                         "#EXT-X-DISCONTINUITY-SEQUENCE:\(first.run)", "#EXT-X-MAP:URI=\"\(track)-0.mp4\""]
            var previousRun = first.run
            for piece in pieces {
                if piece.run != previousRun { lines.append("#EXT-X-DISCONTINUITY"); previousRun = piece.run }
                lines += [String(format: "#EXTINF:%.6f,", piece.duration), "\(track)-\(piece.index).m4s"]
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }
    func initialization(track: Int, index: Int) async throws -> Data {
        try lock.withLock {
            guard !closed, let data = pieces.first?.output.initializations[track] else { throw CancellationError() }
            return data
        }
    }
    func segment(track: Int, index: Int) async throws -> Data {
        try lock.withLock {
            guard !closed, let data = pieces.first(where: { $0.index == index })?.output.media[track] else {
                throw TVError.unsupported("The live segment is no longer buffered")
            }
            return data
        }
    }
}
