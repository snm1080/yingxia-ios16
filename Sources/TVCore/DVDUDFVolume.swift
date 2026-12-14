import Foundation
// UDF reader adapted from jo32/tvbox-silicon 3c98e694, DiscImage.swift.
// Synchronous reads stay on the existing disc worker; Blu-ray continues through libbluray.
/// A UDF file system (ECMA-167; UDF 1.02 on DVDs, 2.50 with a metadata partition on Blu-ray discs), read through
/// `source` a block at a time.
struct DVDUDFVolume: Sendable {
    /// Bytes of a file in the image; no `offset` for bytes allocated but not recorded (zeros).
    struct Extent: Equatable, Sendable { var offset: Int64?; var length: Int64 }
    struct Address: Hashable, Sendable { var block: UInt32; var partition: UInt16 }
    struct Entry: Sendable { var name: String; var directory: Bool; var icb: Address }
    struct Node: Sendable {
        var directory: Bool
        var length: Int64
        var extents: [Extent]
        /// Contents recorded inside the entry itself.
        var embedded: Data?
    }
    enum Problem: Error { case missing(String), unsupported(String) }

    private enum Map: Sendable { case physical(start: Int64), metadata(extents: [Extent]) }

    static let sector: Int64 = 2048
    let source: DVDImageSource
    let blockSize: Int64
    private let maps: [Map]
    let root: Address

    init(_ source: DVDImageSource) throws {
        self.source = source
        var anchor = try Self.descriptor(source, at: 256 * Self.sector, count: Int(Self.sector))
        if Self.tag(anchor) != 2 {
            anchor = try Self.descriptor(source, at: (source.length / Self.sector - 1) * Self.sector, count: Int(Self.sector))
        }
        guard Self.tag(anchor) == 2 else { throw Problem.missing("UDF anchor") }
        let sequenceLength = min(Int64(Self.u32(anchor, 16)), 64 * Self.sector)
        let sequence = try Self.descriptor(source, at: Int64(Self.u32(anchor, 20)) * Self.sector, count: Int(sequenceLength))
        var partitions: [UInt16: Int64] = [:]
        var volume: [UInt8]?
        var at = 0
        while at + Int(Self.sector) <= sequence.count {
            let descriptor = Array(sequence[at..<at + Int(Self.sector)])
            at += Int(Self.sector)
            switch Self.tag(descriptor) {
            case 5: partitions[Self.u16(descriptor, 22)] = Int64(Self.u32(descriptor, 188))
            case 6: if volume == nil { volume = descriptor }
            case 8: at = sequence.count
            default: break
            }
        }
        guard let volume else { throw Problem.missing("logical volume") }
        blockSize = Int64(Self.u32(volume, 212))
        guard [512, 1024, 2048, 4096].contains(blockSize) else { throw Problem.unsupported("block size \(blockSize)") }
        // The partition maps follow the descriptor; one longer than a block isn't read.
        var maps: [Map] = [], next = 440
        for _ in 0..<min(Int(Self.u32(volume, 268)), 8) {
            guard next + 2 <= volume.count else { throw Problem.unsupported("partition map bounds") }
            let type = volume[next], size = Int(volume[next + 1])
            guard size >= 2, next + size <= volume.count else { throw Problem.unsupported("partition map bounds") }
            if type == 1 {
                guard size >= 6 else { throw Problem.unsupported("physical partition map size") }
                guard let start = partitions[Self.u16(volume, next + 4)] else { throw Problem.missing("partition") }
                maps.append(.physical(start: start * blockSize))
            } else if type == 2 {
                guard size >= 64 else { throw Problem.unsupported("type-2 partition map size") }
                let kind = String(decoding: volume[next + 5..<next + 28], as: UTF8.self)
                guard let start = partitions[Self.u16(volume, next + 38)] else { throw Problem.missing("partition") }
                if kind.hasPrefix("*UDF Metadata Partition") {
                    maps.append(.metadata(extents: []))
                    // The metadata file: where the metadata partition's blocks lie in the physical partition.
                    let location = Self.u32(volume, next + 40)
                    let physical = DVDUDFVolume(source: source, blockSize: blockSize, maps: [.physical(start: start * blockSize)], root: Address(block: 0, partition: 0))
                    let file = try physical.node(Address(block: location, partition: 0))
                    maps[maps.count - 1] = .metadata(extents: file.extents)
                } else if kind.hasPrefix("*UDF Sparable Partition") {
                    // Packet addresses require the sparing table's relocation.
                    // Treating them as physical offsets silently returns stale VOB bytes.
                    throw Problem.unsupported("sparable partition")
                } else { throw Problem.unsupported(kind.trimmingCharacters(in: .controlCharacters)) }
            } else { throw Problem.unsupported("partition map \(type)") }
            next += size
        }
        self.maps = maps
        let fileSet = Address(block: Self.u32(volume, 252), partition: Self.u16(volume, 256))
        let partial = DVDUDFVolume(source: source, blockSize: blockSize, maps: maps, root: fileSet)
        let set = try partial.block(fileSet)
        guard Self.tag(set) == 256 else { throw Problem.missing("file set") }
        root = Address(block: Self.u32(set, 404), partition: Self.u16(set, 408))
    }

    private init(source: DVDImageSource, blockSize: Int64, maps: [Map], root: Address) {
        self.source = source; self.blockSize = blockSize; self.maps = maps; self.root = root
    }

    /// The image bytes of `length` bytes from `address`; a metadata partition's may lie in several places.
    func extents(_ address: Address, length: Int64) throws -> [Extent] {
        guard maps.indices.contains(Int(address.partition)) else { throw Problem.missing("partition \(address.partition)") }
        switch maps[Int(address.partition)] {
        case .physical(let start):
            let offset = start + Int64(address.block) * blockSize
            guard length >= 0, offset >= 0, offset <= source.length, length <= source.length - offset else { throw Problem.missing("recorded extent") }
            return [Extent(offset: offset, length: length)]
        case .metadata(let file):
            var result: [Extent] = [], position = Int64(address.block) * blockSize, remaining = length, start: Int64 = 0
            for extent in file where remaining > 0 {
                defer { start += extent.length }
                guard position < start + extent.length else { continue }
                let within = position - start, size = min(remaining, extent.length - within)
                result.append(Extent(offset: extent.offset.map { $0 + within }, length: size))
                position += size; remaining -= size
            }
            guard remaining == 0 else { throw Problem.missing("metadata block \(address.block)") }
            return result
        }
    }

    func block(_ address: Address) throws -> [UInt8] {
        var bytes: [UInt8] = []
        for extent in try extents(address, length: blockSize) {
            guard let offset = extent.offset else { bytes += [UInt8](repeating: 0, count: Int(extent.length)); continue }
            bytes += try Self.descriptor(source, at: offset, count: Int(extent.length))
        }
        return bytes
    }

    /// The file or directory whose (extended) file entry is at `icb`.
    func node(_ icb: Address) throws -> Node {
        let entry = try block(icb)
        let header: Int
        switch Self.tag(entry) {
        case 261: header = 176
        case 266: header = 216
        default: throw Problem.missing("file entry at \(icb.block)")
        }
        guard let length = Int64(exactly: Self.u64(entry, 56)) else { throw Problem.unsupported("file length") }
        let attributes = Int(Self.u32(entry, header - 8)), descriptors = Int(Self.u32(entry, header - 4))
        let start = header + attributes
        guard start + descriptors <= entry.count else { throw Problem.unsupported("file entry size") }
        let directory = entry[27] == 4
        let kind = Self.u16(entry, 34) & 0x07
        if kind == 3 {
            guard length <= Int64(descriptors) else { throw Problem.missing("embedded file bytes") }
            return Node(directory: directory, length: length, extents: [], embedded: Data(entry[start..<start + descriptors]))
        }
        guard kind <= 1 else { throw Problem.unsupported("extended allocation descriptors") }
        var extents: [Extent] = []
        var area = Array(entry[start..<start + descriptors]), hops = 0
        scan: while true {
            let size = kind == 0 ? 8 : kind == 1 ? 16 : 20
            var at = 0
            while at + size <= area.count {
                defer { at += size }
                let raw = Self.u32(area, at), type = raw >> 30, bytes = Int64(raw & 0x3FFF_FFFF)
                if bytes == 0 { break scan }
                let address: Address
                switch kind {
                case 0: address = Address(block: Self.u32(area, at + 4), partition: icb.partition)
                case 1: address = Address(block: Self.u32(area, at + 4), partition: Self.u16(area, at + 8))
                default: address = Address(block: Self.u32(area, at + 12), partition: Self.u16(area, at + 16))
                }
                if type == 3 {
                    // The descriptors go on in an allocation extent descriptor.
                    hops += 1
                    guard hops < 64 else { throw Problem.unsupported("allocation chain") }
                    let next = try block(address)
                    guard Self.tag(next) == 258 else { throw Problem.missing("allocation extent") }
                    area = Array(next[24..<min(next.count, 24 + Int(Self.u32(next, 20)))])
                    continue scan
                }
                if type == 0 { extents += try self.extents(address, length: bytes) }
                else { extents.append(Extent(offset: nil, length: bytes)) }
            }
            break
        }
        // The last extent may run past the end of the file.
        var total: Int64 = 0
        extents = extents.compactMap { extent in
            defer { total += extent.length }
            guard total < length else { return nil }
            return Extent(offset: extent.offset, length: min(extent.length, length - total))
        }
        guard total >= length else { throw Problem.missing("file extents") }
        return Node(directory: directory, length: length, extents: extents, embedded: nil)
    }

    /// A small file's or directory's bytes.
    func contents(_ node: Node) throws -> Data {
        guard node.length <= 16 << 20 else { throw Problem.unsupported("metadata size") }
        if let embedded = node.embedded { return embedded.prefix(Int(node.length)) }
        var data = Data()
        for extent in node.extents {
            guard let offset = extent.offset else { data.append(Data(count: Int(extent.length))); continue }
            data.append(try source.readFully(offset: offset, count: Int(extent.length)))
        }
        return data
    }

    /// The files and folders of the directory at `icb`.
    func list(_ icb: Address) throws -> [Entry] {
        let node = try node(icb)
        guard node.directory, node.length < 16 << 20 else { throw Problem.unsupported("directory size") }
        let bytes = [UInt8](try contents(node))
        var entries: [Entry] = [], at = 0
        while at + 38 <= bytes.count, Self.u16(bytes, at) == 257 {
            let characteristics = bytes[at + 18], nameLength = Int(bytes[at + 19]), use = Int(Self.u16(bytes, at + 36))
            let name = at + 38 + use
            guard name + nameLength <= bytes.count else { break }
            // Not deleted, not the parent.
            if characteristics & 0x0C == 0, nameLength > 0 {
                entries.append(Entry(name: Self.name(Array(bytes[name..<name + nameLength])), directory: characteristics & 0x02 != 0,
                                     icb: Address(block: Self.u32(bytes, at + 24), partition: Self.u16(bytes, at + 28))))
            }
            at += (38 + use + nameLength + 3) & ~3
        }
        return entries
    }

    func child(of directory: Address, named name: String, directory wanted: Bool) throws -> Entry? {
        try list(directory).first { $0.directory == wanted && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// A file identifier: OSTA compressed Unicode, 8 or 16 bits a character.
    static func name(_ bytes: [UInt8]) -> String {
        guard let kind = bytes.first else { return "" }
        let rest = bytes.dropFirst()
        if kind == 16 || kind == 255 {
            let units = stride(from: rest.startIndex, to: rest.endIndex - 1, by: 2).map { UInt16(rest[$0]) << 8 | UInt16(rest[$0 + 1]) }
            return String(decoding: units, as: UTF16.self)
        }
        return String(rest.map { Character(Unicode.Scalar($0)) })
    }

    private static func descriptor(_ source: DVDImageSource, at offset: Int64, count: Int) throws -> [UInt8] {
        guard offset >= 0, count >= 0, offset <= source.length, Int64(count) <= source.length - offset else { throw Problem.missing("bytes at \(offset)") }
        return [UInt8](try source.readFully(offset: offset, count: count))
    }

    static func tag(_ bytes: [UInt8]) -> UInt16 { bytes.count >= 16 ? u16(bytes, 0) : 0 }
    static func u16(_ bytes: [UInt8], _ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
    static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << (8 * $1) } }
    static func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(bytes[at + $1]) << (8 * $1) } }
}
