import Foundation
import TVDisc

public struct DiscPlaybackChapter: Equatable, Sendable {
    public let title: String
    public let time: Double
}
public struct DiscPlaybackTitle: Equatable, Sendable {
    public let playlist: UInt32
    public let duration: Double
    public var chapterCount: Int? = nil
}

public enum DiscPlaybackFormat: Sendable { case bluray, dvd }

protocol DiscStreamSource: AnyObject, Sendable {
    var format: DiscPlaybackFormat { get }
    var size: Int64 { get }
    var networkBytesRead: Int64 { get }
    var playlist: UInt32 { get }
    var duration: Double { get }
    var chapters: [DiscPlaybackChapter] { get }
    var titles: [DiscPlaybackTitle] { get }
    func read(offset: Int64, count: Int, cancellation: DiscCancellation) throws -> Data
    func seekPosition(at time: Double, isCurrent: @escaping @Sendable () -> Bool) -> Int64?
    func close()
}

extension DiscStreamSource {
    var networkBytesRead: Int64 { 0 }
    func seekPosition(at time: Double, isCurrent: @escaping @Sendable () -> Bool) -> Int64? { nil }
}

/// Main-title playback only. Disc recognition routes to a real UDF/MPLS reader;
/// open fails when the source lacks random reads or contains no usable title.
public enum DiscPlayback {
    private static let hlsTypes: Set<String> = ["m3u8", "hls", "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"]
    private static let mediaTypes: Set<String> = [
        "mpd", "dash", "application/dash+xml", "ts", "m2ts", "mts", "mpegts", "video/mp2t", "vob", "mpg", "mpeg", "mpegps",
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "video/mp4", "video/x-matroska", "video/mpeg", "video/webm", "video/quicktime"
    ]
    private static func typeHint(_ format: String?) -> String {
        format?.lowercased().components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static let imageTypes: Set<String> = ["iso", "udf", "bdmv", "mpls", "bluray", "dvd", "application/x-iso9660-image", "application/x-iso-image", "application/x-udf", "video/iso"]

    private static func inputType(url: URL, format: String?, formatDeclared: Bool?) -> String {
        let hint = typeHint(format), path = url.pathExtension.lowercased()
        func recognized(_ type: String) -> Bool {
            imageTypes.contains(type) || mediaTypes.contains(type) || hlsTypes.contains(type) || type.hasPrefix("audio/")
        }
        // Fresh normalized results distinguish an explicit format from a filename guess.
        // A concrete format on older/programmatic descriptors still takes precedence;
        // an image claim is checked against the first media bytes during preparation.
        if formatDeclared != false, recognized(hint) { return hint }
        if recognized(path) { return path }
        return hint
    }

    public static func canHandle(url: URL, format: String? = nil, formatDeclared: Bool? = nil) -> Bool {
        let type = inputType(url: url, format: format, formatDeclared: formatDeclared)
        if imageTypes.contains(type) { return true }
        if mediaTypes.contains(type) || hlsTypes.contains(type) || type.hasPrefix("audio/") { return false }
        guard url.isFileURL else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("BDMV").path, isDirectory: &directory) && directory.boolValue
            || url.lastPathComponent.uppercased() == "BDMV" && FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    /// An opaque subscription address can carry an already extracted title or playlist.
    /// Probe only links advertised as discs. Valid Range responses reuse the DVD reader's first page.
    public enum Input: Sendable {
        case media(isHLS: Bool)
        case title(DiscPlaybackResource)
    }
    public static func resolveInput(url: URL, headers: [String: String], format: String?, formatDeclared: Bool? = nil, playlist: UInt32?) async throws -> Input {
        guard canHandle(url: url, format: format, formatDeclared: formatDeclared) else {
            return .media(isHLS: hlsTypes.contains(inputType(url: url, format: format, formatDeclared: formatDeclared)))
        }
        do {
            return .title(try await prepare(url: url, headers: headers, playlist: playlist))
        } catch DiscError.playableStream(let isHLS) { return .media(isHLS: isHLS) }
    }

    public static func prepare(url: URL, headers: [String: String] = [:], playlist: UInt32? = nil) async throws -> DiscPlaybackResource {
        let cancellation = DiscCancellation()
        return try await withTaskCancellationHandler {
            let source: any DiscStreamSource = try await Task.detached(priority: .userInitiated) { () throws -> any DiscStreamSource in
                var fallbackRemote: HttpRangeDiscSource?
                do {
                    if let dvd = try DVDDiscSource.openIfDVD(url: url, headers: headers, playlist: playlist, cancellation: cancellation, fallbackRemote: &fallbackRemote) { return dvd }
                    return try NativeDiscSource.open(url: url, headers: headers, playlist: playlist, cancellation: cancellation, preparedRemote: fallbackRemote)
                } catch { fallbackRemote?.cancel(); throw error }
            }.value
            do {
                try cancellation.check()
                return DiscPlaybackResource(playbackURL: url, source: source, cancellation: cancellation)
            } catch { source.close(); throw error }
        } onCancel: { cancellation.cancel() }
    }
}

/// Each decoder reads the selected title at its own offset on the original source.
/// close interrupts outstanding upstream reads before destroying native state.
public final class DiscPlaybackResource: @unchecked Sendable {
    public let playbackURL: URL
    public let format: DiscPlaybackFormat
    public let duration: Double
    public let playlist: UInt32
    public let chapters: [DiscPlaybackChapter]
    public let titles: [DiscPlaybackTitle]
    public var isAvailable: Bool { !cancellation.isCancelled }
    public var size: Int64 { source.size }
    /// Bytes delivered by the source URL, including prefetch. Replaying a cached
    /// sector or reading a local image contributes no network traffic.
    public var networkBytesRead: Int64 { source.networkBytesRead }
    private let source: any DiscStreamSource
    private let cancellation: DiscCancellation
    init(playbackURL: URL, source: any DiscStreamSource, cancellation: DiscCancellation) {
        self.playbackURL = playbackURL; self.source = source; self.cancellation = cancellation
        format = source.format; duration = source.duration; playlist = source.playlist; chapters = source.chapters; titles = source.titles
    }
    /// FFmpeg callback convention: zero is the end of the selected title, a negative errno is failure.
    /// An empty read before the title end is a broken source, never ordinary EOF.
    public func read(at offset: Int64, into buffer: UnsafeMutablePointer<UInt8>, count: Int32, cancellation request: DiscCancellation) -> Int32 {
        guard offset >= 0, offset <= size, count > 0 else { return -EINVAL }
        guard !cancellation.isCancelled, !request.isCancelled else { return -ECANCELED }
        guard offset < size else { return 0 }
        let wanted = Int(min(Int64(count), 256 << 10, size - offset))
        do {
            let data = try source.read(offset: offset, count: wanted, cancellation: request)
            try cancellation.check(); try request.check()
            guard !data.isEmpty, data.count <= wanted else { return -EIO }
            data.copyBytes(to: buffer, count: data.count)
            return Int32(data.count)
        } catch DiscError.cancelled { return -ECANCELED }
        catch DiscError.timeout { return -ETIMEDOUT }
        catch { return -EIO }
    }

    public func close() { cancellation.cancel(); source.close() }
    /// Called on the demux worker, never on the UI thread. A hint only: the
    /// decoder must still verify a preceding random-access picture.
    public func seekPosition(at time: Double, isCurrent: @escaping @Sendable () -> Bool) -> Int64? {
        source.seekPosition(at: time, isCurrent: isCurrent)
    }
    deinit { close() }
}

private let readDiscBlocks: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Int32) -> Int32 = { context, buffer, lba, blocks in
    guard let context, let buffer else { return -1 }
    return Unmanaged<NativeDiscSource>.fromOpaque(context).takeUnretainedValue().readBlocks(buffer: buffer, lba: lba, count: blocks)
}

private final class NativeDiscSource: DiscStreamSource, @unchecked Sendable {
    let format = DiscPlaybackFormat.bluray
    var networkBytesRead: Int64 { remote?.downloadedBytes ?? 0 }
    private let io = NSLock(), errors = NSLock(), indexLifetime = NSLock()
    private var handle: OpaquePointer?
    private var remote: HttpRangeDiscSource?
    private let cancellation: DiscCancellation
    private var readCancellation: DiscCancellation
    private var observation: UUID?
    private var failure: DiscError?
    private(set) var size: Int64 = 0
    private(set) var playlist: UInt32 = 0
    private(set) var duration: Double = 0
    private(set) var chapters: [DiscPlaybackChapter] = []
    private(set) var titles: [DiscPlaybackTitle] = []
    private init(cancellation: DiscCancellation) { self.cancellation = cancellation; readCancellation = cancellation }

    static func open(url: URL, headers: [String: String], playlist: UInt32?, cancellation: DiscCancellation, preparedRemote: HttpRangeDiscSource?) throws -> NativeDiscSource {
        try cancellation.check()
        if let playlist, playlist > 99999 { throw DiscError.playlistNotFound(Int(playlist)) }
        let disc = NativeDiscSource(cancellation: cancellation)
        guard let handle = tvd_create() else { throw DiscError.libraryUnavailable }
        disc.handle = handle
        var requested = playlist
        let opened: Int32
        if url.isFileURL {
            var local = url.standardizedFileURL
            let ext = local.pathExtension.lowercased()
            if ext == "mpls" {
                requested = requested ?? UInt32(local.deletingPathExtension().lastPathComponent)
                local.deleteLastPathComponent(); local.deleteLastPathComponent()
            } else if ext == "bdmv" { local.deleteLastPathComponent() }
            if local.lastPathComponent.uppercased() == "BDMV" { local.deleteLastPathComponent() }
            opened = local.path.withCString { tvd_open_path(handle, $0) }
        } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            guard !["bdmv", "mpls"].contains(url.pathExtension.lowercased()) else { throw DiscError.remoteDirectory }
            // The DVD probe already validated and cached UDF metadata. Keep its
            // transport and resource identity for this preparation only.
            let source = try preparedRemote ?? HttpRangeDiscSource(url: url, headers: headers)
            disc.remote = source
            disc.observation = cancellation.observe { [weak source] in source?.cancel() }
            opened = tvd_open_stream(handle, Unmanaged.passUnretained(disc).toOpaque(), readDiscBlocks)
        } else { throw DiscError.invalidURL }
        try cancellation.check()
        if tvd_is_encrypted(handle) != 0 { throw DiscError.encryptedDisc }
        guard opened != 0 else { throw disc.readError ?? .invalidDisc }
        let count = tvd_title_count(handle)
        guard count <= 10000 else { throw DiscError.invalidDisc }
        var choices: [(title: DiscPlaybackTitle, looped: Bool)] = []
        var seen = Set<UInt32>()
        for index in 0..<count {
            try cancellation.check()
            var info = tvd_title_info()
            if tvd_title(handle, index, &info) != 0, info.valid != 0, seen.insert(info.playlist).inserted {
                choices.append((DiscPlaybackTitle(playlist: info.playlist, duration: Double(info.duration) / 90000,
                                                  chapterCount: Int(info.chapters)), info.looped != 0))
            }
        }
        if let failure = disc.readError { throw failure }
        // Match MacCat: non-looping films first, duration descending, stable MPLS tie break.
        choices.sort {
            if $0.looped != $1.looped { return !$0.looped }
            return $0.title.duration == $1.title.duration ? $0.title.playlist < $1.title.playlist : $0.title.duration > $1.title.duration
        }
        disc.titles = choices.map(\.title)
        guard let longest = disc.titles.first else { throw DiscError.noTitles }
        let selected = requested ?? longest.playlist
        guard let title = disc.titles.first(where: { $0.playlist == selected }), tvd_select(handle, selected) != 0 else { throw DiscError.playlistNotFound(Int(selected)) }
        let length = tvd_size(handle)
        guard length > 0, length <= UInt64(Int64.max) else { throw DiscError.invalidDisc }
        disc.playlist = selected; disc.duration = title.duration; disc.size = Int64(length)
        var index: UInt32 = 0, start: UInt64 = 0
        while index < 100000, tvd_chapter(handle, index, &start) != 0 {
            let time = Double(start) / 90000
            if time < title.duration { disc.chapters.append(DiscPlaybackChapter(title: "章节 \(index + 1)", time: time)) }
            index += 1
        }
        try cancellation.check()
        disc.remote?.selectedTitle(size: disc.size, duration: title.duration)
        return disc
    }

    private var readError: DiscError? { errors.lock(); defer { errors.unlock() }; return failure }
    func readBlocks(buffer: UnsafeMutableRawPointer, lba: Int32, count: Int32) -> Int32 {
        guard readError == nil, lba >= 0, count >= 0, let remote else { return -1 }
        do {
            try cancellation.check(); try readCancellation.check()
            let total = Int(count) * 2048
            var copied = 0
            while copied < total {
                let bytes = try remote.read(offset: Int64(lba) * 2048 + Int64(copied), count: min(total - copied, HttpRangeDiscSource.pageSize), cancellation: readCancellation)
                guard !bytes.isEmpty else { break }
                bytes.copyBytes(to: buffer.advanced(by: copied).assumingMemoryBound(to: UInt8.self), count: bytes.count)
                copied += bytes.count
            }
            return Int32(copied / 2048)
        } catch {
            if error as? DiscError != .cancelled { errors.lock(); failure = error as? DiscError ?? .network; errors.unlock() }
            return -1
        }
    }
    func read(offset: Int64, count: Int, cancellation request: DiscCancellation) throws -> Data {
        io.lock(); defer { readCancellation = cancellation; io.unlock() }
        try cancellation.check(); try request.check()
        guard let handle, offset >= 0, count > 0, count <= 256 * 1024 else { throw DiscError.closed }
        if let failure = readError { throw failure }
        readCancellation = request
        var bytes = Data(count: count)
        let n = bytes.withUnsafeMutableBytes { tvd_read_at(handle, UInt64(offset), $0.bindMemory(to: UInt8.self).baseAddress, Int32(count)) }
        try cancellation.check(); try request.check()
        if let failure = readError { throw failure }
        guard n >= 0 else { throw DiscError.invalidDisc }
        bytes.count = Int(n)
        return bytes
    }
    func seekPosition(at time: Double, isCurrent: @escaping @Sendable () -> Bool) -> Int64? {
        guard time.isFinite, time >= 0, time < Double(UInt64.max) / 90_000 else { return nil }
        guard isCurrent() else { return nil }
        // The CLPI/navigation snapshot is immutable after title selection.
        // This lock protects only its lifetime, never native/network reads.
        indexLifetime.lock(); defer { indexLifetime.unlock() }
        guard !cancellation.isCancelled, isCurrent(), readError == nil, let handle else { return nil }
        let position = tvd_seek_timestamp(handle, UInt64(time * 90_000))
        guard !cancellation.isCancelled, isCurrent(), readError == nil, position >= 0, position < size else { return nil }
        return position
    }
    func close() {
        cancellation.cancel(); remote?.cancel()
        io.lock(); defer { io.unlock() }
        indexLifetime.lock(); defer { indexLifetime.unlock() }
        if let handle { tvd_close(handle); self.handle = nil }
        if let observation { cancellation.remove(observation); self.observation = nil }
    }
    deinit { close() }
}
