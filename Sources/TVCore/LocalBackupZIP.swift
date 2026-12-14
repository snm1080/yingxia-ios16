import Foundation
import Compression
import CoreFoundation
import Darwin

/// A file-backed, single-volume ZIP/ZIP64 container for portable local backups.
/// Payloads are copied in bounded chunks. The returned extraction map contains
/// regular files; directory entries are validated and created but omitted.
public enum LocalBackupZIP {
    public struct Input: Sendable {
        public let path: String
        public let file: URL

        public init(path: String, file: URL) {
            self.path = path
            self.file = file
        }
    }

    /// Writes stored entries and atomically replaces `destination` on success.
    /// Existing output survives errors and cancellation. Inputs must be regular
    /// files, with unique, portable relative archive paths.
    public static func write(_ inputs: [Input], to destination: URL) throws {
        try Task.checkCancellation()
        try requireFileURL(destination)
        var paths = PathTree()
        for input in inputs {
            try Task.checkCancellation()
            try paths.insert(input.path, directory: false)
        }
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".backup-\(UUID().uuidString).zip")
        let directoryFile = parent.appendingPathComponent(".backup-\(UUID().uuidString).central")
        defer {
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(at: directoryFile)
        }
        let output = try Writer(temporary)
        let central = try Writer(directoryFile)
        var needsZIP64 = false

        for input in inputs {
            try Task.checkCancellation()
            let source = try Reader(input.file)
            let name = Data(input.path.utf8)
            let offset = output.offset
            let largeSize = source.size >= UInt64(UInt32.max)
            let largeOffset = offset >= UInt64(UInt32.max)
            let version: UInt16 = largeSize || largeOffset ? 45 : 20
            needsZIP64 = needsZIP64 || largeSize || largeOffset
            var extra = Data()
            if largeSize {
                extra.put16(1); extra.put16(16)
                extra.put64(source.size); extra.put64(source.size)
            }
            var header = Data()
            header.put32(0x04034b50); header.put16(version); header.put16(0x0800)
            header.put16(0); header.put16(0); header.put16(0x0021)
            header.put32(0)
            header.put32(largeSize ? UInt32.max : UInt32(source.size))
            header.put32(largeSize ? UInt32.max : UInt32(source.size))
            header.put16(UInt16(name.count)); header.put16(UInt16(extra.count))
            header.append(name); header.append(extra)
            try output.append(header)
            var crc = CRC32()
            var readOffset: UInt64 = 0
            while readOffset < source.size {
                try Task.checkCancellation()
                let count = Int(min(UInt64(chunkSize), source.size - readOffset))
                let chunk = try source.read(at: readOffset, count: count)
                crc.update(chunk)
                try output.append(chunk)
                readOffset += UInt64(count)
            }
            try source.checkUnchanged()
            var checksum = Data()
            checksum.put32(crc.value)
            try output.patch(checksum, at: try add(offset, 14))

            extra.removeAll(keepingCapacity: true)
            if largeSize || largeOffset {
                extra.put16(1); extra.put16(UInt16((largeSize ? 16 : 0) + (largeOffset ? 8 : 0)))
                if largeSize { extra.put64(source.size); extra.put64(source.size) }
                if largeOffset { extra.put64(offset) }
            }
            var record = Data()
            record.put32(0x02014b50); record.put16(0x032d); record.put16(version)
            record.put16(0x0800); record.put16(0); record.put16(0); record.put16(0x0021)
            record.put32(crc.value)
            record.put32(largeSize ? UInt32.max : UInt32(source.size))
            record.put32(largeSize ? UInt32.max : UInt32(source.size))
            record.put16(UInt16(name.count)); record.put16(UInt16(extra.count))
            record.put16(0); record.put16(0); record.put16(0)
            record.put32(0x81a40000)
            record.put32(largeOffset ? UInt32.max : UInt32(offset))
            record.append(name); record.append(extra)
            try central.append(record)
        }

        let centralOffset = output.offset
        let centralSize = central.offset
        try central.close()
        let centralInput = try Reader(directoryFile)
        var readOffset: UInt64 = 0
        while readOffset < centralSize {
            try Task.checkCancellation()
            let count = Int(min(UInt64(chunkSize), centralSize - readOffset))
            try output.append(centralInput.read(at: readOffset, count: count))
            readOffset += UInt64(count)
        }
        let count = UInt64(inputs.count)
        needsZIP64 = needsZIP64 || count >= UInt64(UInt16.max)
            || centralSize >= UInt64(UInt32.max) || centralOffset >= UInt64(UInt32.max)
        if needsZIP64 {
            let zip64Offset = output.offset
            var end = Data()
            end.put32(0x06064b50); end.put64(44); end.put16(45); end.put16(45)
            end.put32(0); end.put32(0); end.put64(count); end.put64(count)
            end.put64(centralSize); end.put64(centralOffset)
            end.put32(0x07064b50); end.put32(0); end.put64(zip64Offset); end.put32(1)
            try output.append(end)
        }
        var end = Data()
        end.put32(0x06054b50); end.put16(0); end.put16(0)
        end.put16(UInt16(min(count, UInt64(UInt16.max))))
        end.put16(UInt16(min(count, UInt64(UInt16.max))))
        end.put32(UInt32(min(centralSize, UInt64(UInt32.max))))
        end.put32(UInt32(min(centralOffset, UInt64(UInt32.max))))
        end.put16(0)
        try output.append(end)
        try output.synchronize()
        try output.close()
        try Task.checkCancellation()
        try publish(temporary, to: destination)
    }

    /// Imports stored or raw-deflate ZIP entries, including ZIP64 and streaming
    /// data descriptors. The destination must be absent or an empty directory.
    /// Validation and extraction finish in a private sibling directory before
    /// an atomic rename publishes any files. Failure leaves the destination as-is.
    public static func extract(_ archive: URL, to directory: URL) throws -> [String: URL] {
        try Task.checkCancellation()
        try requireFileURL(directory)
        try requireEmptyDestination(directory)
        let source = try Reader(archive)
        let entries = try readEntries(source)
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        guard staging.path.withCString({ Darwin.mkdir($0, 0o700) }) == 0 else { throw posixError(staging) }
        defer { try? FileManager.default.removeItem(at: staging) }
        var result: [String: URL] = [:]
        for entry in entries {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(entry.path, isDirectory: entry.directory)
            if entry.directory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try extractEntry(entry, source: source, output: nil)
            } else {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let output = try Writer(target)
                try extractEntry(entry, source: source, output: output)
                try output.close()
                result[entry.path] = directory.appendingPathComponent(entry.path)
            }
        }
        try source.checkUnchanged()
        try Task.checkCancellation()
        try requireEmptyDestination(directory)
        try publish(staging, to: directory)
        return result
    }

    private static let chunkSize = 1_048_576

    private enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): "Invalid backup ZIP: \(reason)" }
        }
    }

    private struct Entry {
        let path: String
        let name: Data
        let directory: Bool
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressed: UInt64
        let uncompressed: UInt64
        let localOffset: UInt64
        var dataOffset: UInt64 = 0
        var rangeEnd: UInt64 = 0
    }

    private struct Directory {
        let offset: UInt64
        let size: UInt64
        let count: UInt64
    }

    private static func readDirectory(_ source: Reader) throws -> Directory {
        guard source.size >= 22 else { throw Failure.invalid("missing end record") }
        let tailSize = Int(min(source.size, 65_535 + 22))
        let tailOffset = source.size - UInt64(tailSize)
        let tail = try source.read(at: tailOffset, count: tailSize)
        var endIndex: Int?
        for index in stride(from: tailSize - 22, through: 0, by: -1) {
            if try tail.u32(index) == 0x06054b50,
               try index + 22 + Int(tail.u16(index + 20)) == tailSize {
                endIndex = index
                break
            }
        }
        guard let index = endIndex else { throw Failure.invalid("missing or truncated end record") }
        let endOffset = tailOffset + UInt64(index)
        guard try tail.u16(index + 4) == 0, try tail.u16(index + 6) == 0,
              try tail.u16(index + 8) == tail.u16(index + 10) else { throw Failure.invalid("multipart archive") }
        let count16 = try tail.u16(index + 10)
        let size32 = try tail.u32(index + 12)
        let offset32 = try tail.u32(index + 16)
        let required64 = count16 == UInt16.max || size32 == UInt32.max || offset32 == UInt32.max
        let locator = endOffset >= 20 ? try source.read(at: endOffset - 20, count: 20) : Data()
        if locator.count == 20, try locator.u32(0) == 0x07064b50 {
            guard try locator.u32(4) == 0, try locator.u32(16) == 1 else { throw Failure.invalid("multipart ZIP64 archive") }
            let zip64Offset = try locator.u64(8)
            let record = try source.read(at: zip64Offset, count: 56, before: endOffset - 20)
            let recordSize = try record.u64(4)
            guard try record.u32(0) == 0x06064b50, recordSize >= 44,
                  try add(zip64Offset, add(12, recordSize)) == endOffset - 20,
                  try record.u16(14) <= 45, try record.u32(16) == 0, try record.u32(20) == 0,
                  try record.u64(24) == record.u64(32) else { throw Failure.invalid("invalid ZIP64 end record") }
            let count = try record.u64(32)
            let size = try record.u64(40)
            let offset = try record.u64(48)
            guard (count16 == UInt16.max || UInt64(count16) == count),
                  (size32 == UInt32.max || UInt64(size32) == size),
                  (offset32 == UInt32.max || UInt64(offset32) == offset),
                  try add(offset, size) == zip64Offset else { throw Failure.invalid("inconsistent ZIP64 directory") }
            return Directory(offset: offset, size: size, count: count)
        }
        guard !required64, try add(UInt64(offset32), UInt64(size32)) == endOffset else {
            throw Failure.invalid("invalid central directory bounds")
        }
        return Directory(offset: UInt64(offset32), size: UInt64(size32), count: UInt64(count16))
    }

    private static func readEntries(_ source: Reader) throws -> [Entry] {
        let directory = try readDirectory(source)
        guard directory.count <= directory.size / 46, directory.count <= UInt64(Int.max) else {
            throw Failure.invalid("invalid entry count")
        }
        let centralEnd = try add(directory.offset, directory.size)
        var cursor = directory.offset
        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(directory.count, 4096)))
        var paths = PathTree()
        for _ in 0..<directory.count {
            try Task.checkCancellation()
            let fixed = try source.read(at: cursor, count: 46, before: centralEnd)
            guard try fixed.u32(0) == 0x02014b50 else { throw Failure.invalid("invalid central entry") }
            let version = try fixed.u16(6)
            let flags = try fixed.u16(8)
            let method = try fixed.u16(10)
            guard version <= 45, flags & ~UInt16(0x080e) == 0, method == 0 || method == 8 else {
                throw Failure.invalid("unsupported compression, encryption or ZIP version")
            }
            let nameLength = Int(try fixed.u16(28))
            let extraLength = Int(try fixed.u16(30))
            let commentLength = Int(try fixed.u16(32))
            let variable = try source.read(at: add(cursor, 46), count: nameLength + extraLength + commentLength, before: centralEnd)
            let name = variable.subdata(in: 0..<nameLength)
            let path = try decodePath(name, flags: flags)
            let isDirectory = path.hasSuffix("/")
            try paths.insert(path, directory: isDirectory)
            let attributes = try fixed.u32(38)
            let kind = (attributes >> 16) & 0xf000
            guard kind == 0 || kind == (isDirectory ? 0x4000 : 0x8000),
                  attributes & 0x08 == 0, (attributes & 0x10 == 0 || isDirectory) else {
                throw Failure.invalid("symbolic link, special file or conflicting directory attributes")
            }
            let extra = try zip64Extra(variable.subdata(in: nameLength..<(nameLength + extraLength)))
            var extraCursor = 0
            let uncompressed = try expand(fixed.u32(24), extra: extra, cursor: &extraCursor)
            let compressed = try expand(fixed.u32(20), extra: extra, cursor: &extraCursor)
            let localOffset = try expand(fixed.u32(42), extra: extra, cursor: &extraCursor)
            let disk16 = try fixed.u16(34)
            let disk = disk16 == UInt16.max ? try extra?.u32(extraCursor) : UInt32(disk16)
            guard disk == 0 else { throw Failure.invalid("missing ZIP64 disk or multipart entry") }
            guard !isDirectory || uncompressed == 0 else { throw Failure.invalid("directory has file contents") }
            guard method != 0 || compressed == uncompressed else { throw Failure.invalid("stored entry size mismatch") }
            entries.append(Entry(path: path, name: name, directory: isDirectory,
                                 flags: flags, method: method, crc: try fixed.u32(16), compressed: compressed,
                                 uncompressed: uncompressed, localOffset: localOffset))
            cursor = try add(cursor, UInt64(46 + variable.count))
        }
        guard cursor == centralEnd else { throw Failure.invalid("central directory length mismatch") }
        for index in entries.indices {
            try Task.checkCancellation()
            var entry = entries[index]
            let local = try source.read(at: entry.localOffset, count: 30, before: directory.offset)
            // A ZIP64 central offset can raise the central version to 45 while
            // the already-written local header still legitimately says 20.
            guard try local.u32(0) == 0x04034b50, try local.u16(4) <= 45,
                  try local.u16(6) == entry.flags, try local.u16(8) == entry.method else {
                throw Failure.invalid("local and central headers disagree")
            }
            let nameLength = Int(try local.u16(26))
            let extraLength = Int(try local.u16(28))
            let variableOffset = try add(entry.localOffset, 30)
            let variable = try source.read(at: variableOffset, count: nameLength + extraLength, before: directory.offset)
            guard variable.subdata(in: 0..<nameLength) == entry.name else { throw Failure.invalid("local filename mismatch") }
            let extra = try zip64Extra(variable.subdata(in: nameLength..<(nameLength + extraLength)))
            var extraCursor = 0
            let localSize32 = try local.u32(22)
            let localCompressed32 = try local.u32(18)
            let localSize = try expand(localSize32, extra: extra, cursor: &extraCursor)
            let localCompressed = try expand(localCompressed32, extra: extra, cursor: &extraCursor)
            let localCRC = try local.u32(14)
            let descriptor = entry.flags & 8 != 0
            guard (localCRC == entry.crc || (descriptor && localCRC == 0)),
                  (localSize == entry.uncompressed || (descriptor && localSize == 0)),
                  (localCompressed == entry.compressed || (descriptor && localCompressed == 0)) else {
                throw Failure.invalid("local CRC or sizes disagree with central entry")
            }
            entry.dataOffset = try add(variableOffset, UInt64(variable.count))
            entry.rangeEnd = try add(entry.dataOffset, entry.compressed)
            guard entry.rangeEnd <= directory.offset else { throw Failure.invalid("entry overlaps central directory") }
            if descriptor {
                let wide = localSize32 == UInt32.max || localCompressed32 == UInt32.max
                    // Python 3.9 writes zero local sizes with a ZIP64 extra for
                    // forced streaming ZIP64, without setting size sentinels.
                    || (extra?.count ?? 0) >= 16
                    || entry.compressed >= UInt64(UInt32.max) || entry.uncompressed >= UInt64(UInt32.max)
                let available = Int(min(24, directory.offset - entry.rangeEnd))
                let data = try source.read(at: entry.rangeEnd, count: available)
                let length = try descriptorLength(data, entry: entry, wide: wide)
                entry.rangeEnd = try add(entry.rangeEnd, UInt64(length))
            }
            entries[index] = entry
        }
        var previousEnd: UInt64 = 0
        for entry in entries.sorted(by: { $0.localOffset < $1.localOffset }) {
            try Task.checkCancellation()
            guard entry.localOffset >= previousEnd else { throw Failure.invalid("overlapping local entries") }
            previousEnd = entry.rangeEnd
        }
        return entries
    }

    private static func descriptorLength(_ data: Data, entry: Entry, wide: Bool) throws -> Int {
        let bytes = wide ? 20 : 12
        // CRC can itself equal the optional signature. Try both legal encodings.
        for offset in [4, 0] {
            guard data.count >= bytes + offset else { continue }
            if offset == 4, try data.u32(0) != 0x08074b50 { continue }
            let crc = try data.u32(offset)
            let compressed = wide ? try data.u64(offset + 4) : UInt64(try data.u32(offset + 4))
            let uncompressed = wide ? try data.u64(offset + 12) : UInt64(try data.u32(offset + 8))
            if crc == entry.crc, compressed == entry.compressed, uncompressed == entry.uncompressed { return bytes + offset }
        }
        throw Failure.invalid("invalid or missing data descriptor")
    }

    private static func extractEntry(_ entry: Entry, source: Reader, output: Writer?) throws {
        var crc = CRC32()
        var produced: UInt64 = 0
        func emit(_ data: Data) throws {
            try Task.checkCancellation()
            produced = try add(produced, UInt64(data.count))
            guard produced <= entry.uncompressed else { throw Failure.invalid("expanded entry exceeds declared size") }
            crc.update(data)
            try output?.append(data)
        }
        var offset = entry.dataOffset
        var remaining = entry.compressed
        if entry.method == 0 {
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(UInt64(chunkSize), remaining))
                try emit(source.read(at: offset, count: count))
                offset += UInt64(count); remaining -= UInt64(count)
            }
        } else {
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            try buffer.withUnsafeMutableBufferPointer { destination in
                var stream = compression_stream(dst_ptr: destination.baseAddress!, dst_size: chunkSize,
                                                src_ptr: UnsafePointer(destination.baseAddress!), src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
                    throw Failure.invalid("deflate decoder unavailable")
                }
                defer { compression_stream_destroy(&stream) }
                var ended = false
                while remaining > 0 {
                    try Task.checkCancellation()
                    let count = Int(min(UInt64(chunkSize), remaining))
                    let chunk = try source.read(at: offset, count: count)
                    offset += UInt64(count); remaining -= UInt64(count)
                    try chunk.withUnsafeBytes { raw in
                        stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress!
                        stream.src_size = count
                        repeat {
                            try Task.checkCancellation()
                            let before = stream.src_size
                            stream.dst_ptr = destination.baseAddress!
                            stream.dst_size = chunkSize
                            let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                            let status = compression_stream_process(&stream, flags)
                            let written = chunkSize - stream.dst_size
                            if written > 0 { try emit(Data(bytes: destination.baseAddress!, count: written)) }
                            if status == COMPRESSION_STATUS_END {
                                guard stream.src_size == 0, remaining == 0 else { throw Failure.invalid("trailing compressed data") }
                                ended = true
                                break
                            }
                            guard status == COMPRESSION_STATUS_OK, written > 0 || stream.src_size < before else {
                                throw Failure.invalid("corrupt or truncated deflate stream")
                            }
                        } while stream.src_size > 0 || remaining == 0
                    }
                }
                guard ended else { throw Failure.invalid("incomplete deflate stream") }
            }
        }
        guard produced == entry.uncompressed, crc.value == entry.crc else { throw Failure.invalid("entry CRC or size mismatch") }
    }

    private static func zip64Extra(_ data: Data) throws -> Data? {
        var cursor = 0
        var result: Data?
        while cursor < data.count {
            guard data.count - cursor >= 4 else { throw Failure.invalid("truncated extra field") }
            let kind = try data.u16(cursor)
            let count = Int(try data.u16(cursor + 2))
            cursor += 4
            guard count <= data.count - cursor else { throw Failure.invalid("truncated extra field body") }
            if kind == 1 {
                guard result == nil else { throw Failure.invalid("duplicate ZIP64 field") }
                result = data.subdata(in: cursor..<(cursor + count))
            }
            cursor += count
        }
        return result
    }

    private static func expand(_ value: UInt32, extra: Data?, cursor: inout Int) throws -> UInt64 {
        if value != UInt32.max { return UInt64(value) }
        guard let extra else { throw Failure.invalid("missing ZIP64 extra field") }
        let result = try extra.u64(cursor)
        cursor += 8
        return result
    }

    private static func decodePath(_ data: Data, flags: UInt16) throws -> String {
        if flags & 0x0800 != 0 {
            guard let value = String(data: data, encoding: .utf8) else { throw Failure.invalid("invalid UTF-8 filename") }
            return value
        }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
        guard let value = String(data: data, encoding: encoding) else { throw Failure.invalid("invalid filename encoding") }
        return value
    }

    private struct PathTree {
        struct Node { let spelling: String; let directory: Bool }
        var nodes: [String: Node] = [:]
        var explicit: Set<String> = []

        mutating func insert(_ path: String, directory: Bool) throws {
            let bytes = path.utf8
            guard !bytes.isEmpty, bytes.count <= Int(UInt16.max), !path.hasPrefix("/"),
                  !path.contains("\\"), !path.contains("\0"), !path.contains(":"),
                  directory == path.hasSuffix("/") else { throw Failure.invalid("unsafe archive path") }
            let clean = directory ? String(path.dropLast()) : path
            let components = clean.components(separatedBy: "/")
            guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw Failure.invalid("unsafe archive path component")
            }
            var prefix = ""
            for (index, component) in components.enumerated() {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                let key = prefix.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive,
                                                                              locale: Locale(identifier: "en_US_POSIX"))
                let last = index == components.count - 1
                let isDirectory = !last || directory
                if last, !explicit.insert(key).inserted { throw Failure.invalid("duplicate archive path") }
                if let previous = nodes[key] {
                    guard previous.directory == isDirectory, previous.spelling.utf8.elementsEqual(prefix.utf8) else {
                        throw Failure.invalid("aliased or conflicting archive path")
                    }
                } else {
                    nodes[key] = Node(spelling: prefix, directory: isDirectory)
                }
            }
        }
    }

    private final class Reader {
        let handle: FileHandle
        let size: UInt64
        let url: URL
        let original: stat

        init(_ url: URL) throws {
            try requireFileURL(url)
            // O_NONBLOCK permits fstat to reject FIFOs/devices before a read
            // could block. It does not alter regular-file reads.
            let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
            guard descriptor >= 0 else { throw posixError(url) }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else {
                let error = posixError(url); Darwin.close(descriptor); throw error
            }
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size >= 0 else {
                Darwin.close(descriptor); throw Failure.invalid("input is not a regular file")
            }
            self.handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            self.size = UInt64(metadata.st_size)
            self.original = metadata
            self.url = url
        }

        deinit { try? handle.close() }

        func read(at offset: UInt64, count: Int, before boundary: UInt64? = nil) throws -> Data {
            try Task.checkCancellation()
            let end = min(size, boundary ?? size)
            guard count >= 0, offset <= end, UInt64(count) <= end - offset else { throw Failure.invalid("truncated record or payload") }
            // FileHandle bridges through autoreleased NSData on Apple systems.
            // A detached task has no run-loop pool to drain between chunks.
            return try autoreleasepool {
                try handle.seek(toOffset: offset)
                var result = Data()
                result.reserveCapacity(count)
                while result.count < count {
                    try Task.checkCancellation()
                    guard let part = try handle.read(upToCount: count - result.count), !part.isEmpty else {
                        throw Failure.invalid("unexpected end of file")
                    }
                    result.append(part)
                }
                return result
            }
        }

        func checkUnchanged() throws {
            var current = stat()
            guard fstat(handle.fileDescriptor, &current) == 0 else { throw posixError(url) }
            guard current.st_size == original.st_size,
                  current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else {
                throw Failure.invalid("input changed while reading")
            }
        }
    }

    private final class Writer {
        let handle: FileHandle
        var offset: UInt64 = 0
        var closed = false

        init(_ url: URL) throws {
            try requireFileURL(url)
            let descriptor = url.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
            guard descriptor >= 0 else { throw posixError(url) }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }

        deinit { if !closed { try? handle.close() } }

        func append(_ data: Data) throws {
            try Task.checkCancellation()
            let next = try add(offset, UInt64(data.count))
            try autoreleasepool { try handle.write(contentsOf: data) }
            offset = next
        }

        func patch(_ data: Data, at position: UInt64) throws {
            try Task.checkCancellation()
            try autoreleasepool {
                try handle.seek(toOffset: position)
                try handle.write(contentsOf: data)
                try handle.seek(toOffset: offset)
            }
        }

        func synchronize() throws { try handle.synchronize() }

        func close() throws {
            if !closed { try handle.close(); closed = true }
        }
    }

    private struct CRC32 {
        private var state: UInt32 = .max
        var value: UInt32 { state ^ UInt32.max }
        private static let table: [UInt32] = (0..<256).map { value in
            var crc = UInt32(value)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
            return crc
        }

        mutating func update(_ data: Data) {
            data.withUnsafeBytes { raw in
                for byte in raw.bindMemory(to: UInt8.self) { state = (state >> 8) ^ Self.table[Int((state ^ UInt32(byte)) & 0xff)] }
            }
        }
    }

    private static func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { throw Failure.invalid("offset overflow") }
        return result
    }

    private static func requireFileURL(_ url: URL) throws {
        guard url.isFileURL else { throw Failure.invalid("expected local file URL") }
    }

    private static func requireEmptyDestination(_ url: URL) throws {
        var metadata = stat()
        if url.path.withCString({ lstat($0, &metadata) }) != 0 {
            guard errno == ENOENT else { throw posixError(url) }
            return
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR,
              try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
            throw Failure.invalid("extraction destination must be an empty real directory")
        }
    }

    private static func publish(_ source: URL, to destination: URL) throws {
        let result = source.path.withCString { from in destination.path.withCString { to in Darwin.rename(from, to) } }
        guard result == 0 else { throw posixError(destination) }
    }

    private static func posixError(_ url: URL) -> NSError {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }
}

private extension Data {
    mutating func put16(_ value: UInt16) { appendInteger(value) }
    mutating func put32(_ value: UInt32) { appendInteger(value) }
    mutating func put64(_ value: UInt64) { appendInteger(value) }

    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func u16(_ offset: Int) throws -> UInt16 { try integer(offset, as: UInt16.self) }
    func u32(_ offset: Int) throws -> UInt32 { try integer(offset, as: UInt32.self) }
    func u64(_ offset: Int) throws -> UInt64 { try integer(offset, as: UInt64.self) }

    func integer<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) throws -> T {
        guard offset >= 0, count >= MemoryLayout<T>.size, offset <= count - MemoryLayout<T>.size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return withUnsafeBytes { raw in T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
