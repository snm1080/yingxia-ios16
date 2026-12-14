import Foundation

/// Read-only DVD title-set mapping. VTS_nn_0.VOB and VIDEO_TS.VOB are menus;
/// the largest remaining VTS group is the default. No IFO/PGC navigation or CSS.
final class DVDDiscSource: DiscStreamSource, @unchecked Sendable {
    let format = DiscPlaybackFormat.dvd
    var networkBytesRead: Int64 { image.networkBytesRead }
    let size: Int64
    let playlist: UInt32
    let duration: Double = 0 // The MPEG-PS demuxer discovers duration from the mapped bytes.
    let chapters: [DiscPlaybackChapter] = []
    let titles: [DiscPlaybackTitle]
    private let image: DVDImageSource
    private let extents: [DVDUDFVolume.Extent]
    private let cancellation: DiscCancellation

    private init(image: DVDImageSource, playlist: UInt32, extents: [DVDUDFVolume.Extent], titles: [DiscPlaybackTitle], cancellation: DiscCancellation) {
        self.image = image; self.playlist = playlist; self.extents = extents; self.titles = titles; self.cancellation = cancellation
        size = extents.reduce(0) { $0 + $1.length }
    }

    static func openIfDVD(url: URL, headers: [String: String], playlist: UInt32?, cancellation: DiscCancellation, fallbackRemote: inout HttpRangeDiscSource?) throws -> DVDDiscSource? {
        // BDMV directories and playlist files remain owned by libbluray.
        if url.isFileURL {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else { return nil }
        }
        guard !["bdmv", "mpls"].contains(url.pathExtension.lowercased()) else { return nil }
        let image = try DVDImageSource(url: url, headers: headers, cancellation: cancellation)
        var retained = false
        defer { if !retained { image.close() } }
        let prefix = try image.readFully(offset: 0, count: Int(min(Int64(DiscInputRecognition.prefixSize), image.length)), cancellation: cancellation)
        if DiscInputRecognition.isPlayable(prefix) { throw DiscError.playableStream(isHLS: DiscInputRecognition.isHLS(prefix)) }
        let volume: DVDUDFVolume
        do { volume = try DVDUDFVolume(image) }
        catch is DVDUDFVolume.Problem {
            // Native Blu-ray parsing can support a UDF layout this reader cannot.
            fallbackRemote = image.takeRemoteForNativeOpen()
            return nil
        }
        guard let folder = try volume.child(of: volume.root, named: "VIDEO_TS", directory: true) else {
            fallbackRemote = image.takeRemoteForNativeOpen()
            return nil
        }
        do {
            var sets: [UInt32: [(part: Int, node: DVDUDFVolume.Node)]] = [:]
            for entry in try volume.list(folder.icb) where !entry.directory {
                let name = Array(entry.name.uppercased().utf8)
                guard name.count == 12, Array(name[0..<4]) == Array("VTS_".utf8), name[6] == 95,
                      Array(name[8..<12]) == Array(".VOB".utf8),
                      (48...57).contains(name[4]), (48...57).contains(name[5]), (49...57).contains(name[7]) else { continue }
                let set = UInt32(name[4] - 48) * 10 + UInt32(name[5] - 48)
                guard set > 0 else { continue }
                let node = try volume.node(entry.icb)
                guard !node.directory, node.length > 0, node.embedded == nil else { continue }
                sets[set, default: []].append((Int(name[7] - 48), node))
            }
            var ordered: [(set: UInt32, files: [(part: Int, node: DVDUDFVolume.Node)], size: Int64)] = []
            for (set, files) in sets {
                let files = files.sorted { $0.part < $1.part }
                // Missing/duplicate numbered VOBs would silently splice unrelated offsets.
                guard files.map(\.part) == Array(1...files.count) else { continue }
                var size: Int64 = 0
                for file in files {
                    let next = size.addingReportingOverflow(file.node.length)
                    guard !next.overflow else { throw DiscError.invalidDVD }
                    size = next.partialValue
                }
                ordered.append((set, files, size))
            }
            ordered.sort { $0.size == $1.size ? $0.set < $1.set : $0.size > $1.size }
            guard let first = ordered.first else { throw DiscError.noTitles }
            let selected = playlist ?? first.set
            guard let title = ordered.first(where: { $0.set == selected }) else { throw DiscError.playlistNotFound(Int(selected)) }
            let titles = ordered.map { DiscPlaybackTitle(playlist: $0.set, duration: 0, chapterCount: 0) }
            let source = DVDDiscSource(image: image, playlist: selected, extents: title.files.flatMap { $0.node.extents }, titles: titles, cancellation: cancellation)
            try cancellation.check()
            retained = true
            return source
        } catch is DVDUDFVolume.Problem { throw DiscError.invalidDVD }
    }

    func read(offset: Int64, count: Int, cancellation request: DiscCancellation) throws -> Data {
        try cancellation.check(); try request.check()
        guard offset >= 0, count > 0, count <= 256 * 1024 else { throw DiscError.invalidRange }
        guard offset < size else { return Data() }
        let wanted = min(Int64(count), size - offset)
        var result = Data(), position: Int64 = 0
        for extent in extents {
            defer { position += extent.length }
            let current = offset + Int64(result.count)
            guard current < position + extent.length else { continue }
            let within = current - position, amount = min(wanted - Int64(result.count), extent.length - within)
            guard amount > 0 else { break }
            if let diskOffset = extent.offset {
                result.append(try image.readFully(offset: diskOffset + within, count: Int(amount), cancellation: request))
            } else { result.append(Data(count: Int(amount))) }
            if Int64(result.count) == wanted { break }
        }
        try cancellation.check(); try request.check()
        guard Int64(result.count) == wanted else { throw DiscError.invalidDVD }
        return result
    }
    func close() {
        cancellation.cancel(); image.close()
    }
    deinit { close() }
}

/// Keeps local and HTTP resource identity, cancellation and bounds at the same boundary.
final class DVDImageSource: @unchecked Sendable {
    let length: Int64
    var networkBytesRead: Int64 { remote?.downloadedBytes ?? 0 }
    private let cancellation: DiscCancellation
    private let io = NSLock()
    private var file: FileHandle?
    private var remote: HttpRangeDiscSource?
    private var observation: UUID?
    init(url: URL, headers: [String: String], cancellation: DiscCancellation) throws {
        self.cancellation = cancellation
        if url.isFileURL {
            let file = try FileHandle(forReadingFrom: url)
            do {
                let size = try file.seekToEnd()
                guard size <= UInt64(Int64.max) else { throw DiscError.invalidDVD }
                length = Int64(size); self.file = file
            } catch { try? file.close(); throw error }
        } else {
            let remote = try HttpRangeDiscSource(url: url, headers: headers, recognizeStream: true)
            let observation = cancellation.observe { [weak remote] in remote?.cancel() }
            do {
                _ = try remote.read(offset: 0, count: 2048, cancellation: cancellation)
                guard let length = remote.length else { throw DiscError.malformedRange }
                self.length = length; self.remote = remote; self.observation = observation
            } catch { cancellation.remove(observation); remote.cancel(); throw error }
        }
    }
    func readFully(offset: Int64, count: Int, cancellation request: DiscCancellation? = nil) throws -> Data {
        try cancellation.check(); try request?.check()
        guard offset >= 0, count >= 0, count <= 16 << 20, offset <= length, Int64(count) <= length - offset else { throw DiscError.invalidDVD }
        if let remote {
            var data = Data()
            while data.count < count {
                try cancellation.check(); try request?.check()
                let chunk = try remote.read(offset: offset + Int64(data.count), count: min(count - data.count, HttpRangeDiscSource.pageSize), cancellation: request ?? cancellation)
                guard !chunk.isEmpty else { throw DiscError.invalidDVD }
                data.append(chunk)
            }
            return data
        }
        io.lock(); defer { io.unlock() }
        guard let file else { throw DiscError.closed }
        try file.seek(toOffset: UInt64(offset))
        let data = try file.read(upToCount: count) ?? Data()
        try cancellation.check(); try request?.check()
        guard data.count == count else { throw DiscError.invalidDVD }
        return data
    }
    /// Called only by the serialized preparation worker before publishing a source.
    /// The native reader installs its own cancellation observer when it takes over.
    func takeRemoteForNativeOpen() -> HttpRangeDiscSource? {
        if let observation { cancellation.remove(observation); self.observation = nil }
        let source = remote
        remote = nil
        return source
    }
    func close() {
        remote?.cancel()
        io.lock(); defer { io.unlock() }
        try? file?.close(); file = nil
        if let observation { cancellation.remove(observation); self.observation = nil }
    }
    deinit { close() }
}
