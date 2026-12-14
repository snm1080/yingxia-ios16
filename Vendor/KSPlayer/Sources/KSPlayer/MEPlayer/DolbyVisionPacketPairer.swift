import FFmpegKit
import Foundation

/// Joins converted P8.1 metadata to its original UHD base access unit.
/// Retain base decode order even when EL presentation times are reordered.
final class DolbyVisionPacketPairer {
    enum Failure: Error { case allocation, invalidTimestamp, missingRPU, queueLimit, malformedRPU }

    final class Output {
        let packet: UnsafeMutablePointer<AVPacket>
        private var owned: UnsafeMutablePointer<AVPacket>?
        init?(copying input: UnsafeMutablePointer<AVPacket>) {
            guard let copy = av_packet_clone(input) else { return nil }
            packet = copy; owned = copy
        }
        deinit { av_packet_free(&owned) }
    }

    private struct Metadata {
        let pts: Int64
        let dts: Int64
        let duration: Int64
        let nal: Data
        let sourcePosition: Int64
        let originalNAL: Data
    }

    let baseTrackID: Int32
    let enhancementTrackID: Int32
    let retimesMetadata: Bool
    private let baseTimebase: AVRational
    private let enhancementTimebase: AVRational
    private let maximumFrames: Int
    private let maximumBytes: Int
    private let convert: (Data) throws -> Data
    private let flush: () -> Void
    private var base: [Output] = []
    private var metadata: [Metadata] = []
    private var bufferedBytes = 0
    private var seededRPU: Metadata?
    private var enhancementDTS: Int64 = .min
    private var replayThroughPosition: Int64?

    // UHD discs can interleave over half a second of base samples before
    // the matching EL burst. The byte limit also applies to high bitrates.
    init(baseTrackID: Int32, enhancementTrackID: Int32, baseTimebase: AVRational, enhancementTimebase: AVRational,
         maximumFrames: Int = 128, maximumBytes: Int = 32 * 1024 * 1024, retimesMetadata: Bool = false,
         convert: @escaping (Data) throws -> Data, flush: @escaping () -> Void) {
        self.baseTrackID = baseTrackID
        self.enhancementTrackID = enhancementTrackID
        self.baseTimebase = baseTimebase
        self.enhancementTimebase = enhancementTimebase
        self.retimesMetadata = retimesMetadata
        self.maximumFrames = maximumFrames
        self.maximumBytes = maximumBytes
        self.convert = convert
        self.flush = flush
    }

    func append(packet: UnsafeMutablePointer<AVPacket>) throws {
        let value = packet.pointee
        if value.stream_index == baseTrackID {
            guard let saved = Output(copying: packet) else { throw Failure.allocation }
            base.append(saved)
            bufferedBytes += max(0, Int(value.size))
        } else if value.stream_index == enhancementTrackID {
            if let position = replayThroughPosition {
                guard value.pos >= 0 else { throw Failure.invalidTimestamp }
                if value.pos <= position { return }
                replayThroughPosition = nil
            }
            guard value.size > 0, let bytes = value.data else { throw Failure.missingRPU }
            let units = VideoNALFormat.annexBUnits(Data(bytes: bytes, count: Int(value.size)))
            let rpus = units.filter { $0.count >= 3 && (($0[0] >> 1) & 63) == 62 }
            guard rpus.count == 1 else { throw Failure.missingRPU }
            guard value.pts != .min || value.dts != .min else { throw Failure.invalidTimestamp }
            if let seeded = seededRPU {
                let samePTS = seeded.pts != .min && value.pts != .min && seeded.pts == value.pts
                let sameDTS = (seeded.pts == .min || value.pts == .min)
                    && seeded.dts != .min && value.dts != .min && seeded.dts == value.dts
                let samePosition = seeded.sourcePosition < 0 || value.pos < 0 || seeded.sourcePosition == value.pos
                if (samePTS || sameDTS), samePosition, seeded.originalNAL == rpus[0] {
                    // The primer already converted this exact first RPU.
                    // Native reads may include it again after its base AU.
                    seededRPU = nil
                    return
                }
                // A different original AU must advance the converter once;
                // only the single seeded source RPU is eligible for skipping.
                seededRPU = nil
            }
            let nal = try convert(rpus[0])
            guard nal.count >= 3, ((nal[0] >> 1) & 63) == 62 else { throw Failure.malformedRPU }
            metadata.append(Metadata(pts: value.pts, dts: value.dts, duration: value.duration, nal: nal,
                                     sourcePosition: value.pos, originalNAL: rpus[0]))
            bufferedBytes += nal.count
            if value.dts != .min { enhancementDTS = value.dts }
        }
        guard base.count <= maximumFrames, metadata.count <= maximumFrames, bufferedBytes <= maximumBytes else {
            throw Failure.queueLimit
        }
    }

    func takeReady(endOfStream: Bool = false) throws -> Output? {
        guard let first = base.first else { return nil }
        let packet = first.packet.pointee
        let index: Int?
        if retimesMetadata {
            guard packet.pts != .min else { throw Failure.invalidTimestamp }
            index = retimedMetadataIndex(for: packet.pts, endOfStream: endOfStream)
        } else if packet.pts != .min {
            index = metadata.firstIndex { $0.pts != .min && av_compare_ts(packet.pts, baseTimebase, $0.pts, enhancementTimebase) == 0 }
                ?? metadata.firstIndex { $0.pts == .min && packet.dts != .min && $0.dts != .min
                    && av_compare_ts(packet.dts, baseTimebase, $0.dts, enhancementTimebase) == 0 }
        } else if packet.dts != .min {
            index = metadata.firstIndex { $0.dts != .min && av_compare_ts(packet.dts, baseTimebase, $0.dts, enhancementTimebase) == 0 }
        } else {
            // Some original Blu-rays omit the base AU's PES timestamp. Both
            // authored streams still have one AU per frame in decode order.
            index = metadata.isEmpty ? nil : 0
        }
        guard let index else { return nil }
        // Complete, uncompressed output RPUs can be repeated at the base
        // cadence. Never rescale the movie clock or pair by decode ordinal.
        let rpu = retimesMetadata ? metadata[index] : metadata.remove(at: index)
        base.removeFirst()
        bufferedBytes -= Int(packet.size) + (retimesMetadata ? 0 : rpu.nal.count)
        if retimesMetadata, packet.dts != .min { discardRetimedMetadata(before: packet.dts) }
        let suffix = Data([0, 0, 0, 1]) + rpu.nal
        guard suffix.count <= Int(Int32.max), av_grow_packet(first.packet, Int32(suffix.count)) >= 0,
              let bytes = first.packet.pointee.data else { throw Failure.allocation }
        suffix.copyBytes(to: bytes.advanced(by: Int(packet.size)), count: suffix.count)
        if packet.pts == .min, rpu.pts != .min {
            first.packet.pointee.pts = av_rescale_q(rpu.pts, enhancementTimebase, baseTimebase)
        }
        if packet.dts == .min, rpu.dts != .min {
            first.packet.pointee.dts = av_rescale_q(rpu.dts, enhancementTimebase, baseTimebase)
        }
        if packet.duration <= 0, rpu.duration > 0 {
            first.packet.pointee.duration = av_rescale_q(rpu.duration, enhancementTimebase, baseTimebase)
        }
        return first
    }

    var hasUnmatchedBase: Bool { !base.isEmpty }

    func reset() {
        discardQueuedPackets()
        seededRPU = nil
        enhancementDTS = .min
        replayThroughPosition = nil
        flush()
    }

    /// The positively identified 60/59.94 HDMV variant has a common movie
    /// clock but different sample grids. Select the closest presentation
    /// sample within half an EL frame (1001/120000 s). An EL decode watermark
    /// makes the selection independent of its B-picture arrival order.
    private func retimedMetadataIndex(for basePTS: Int64, endOfStream: Bool = false) -> Int? {
        let clock = AVRational(num: 1, den: 90_000)
        let target = av_rescale_q(basePTS, baseTimebase, clock)
        if !endOfStream {
            // At the inclusive upper boundary a future presentation sample
            // cannot be closer. Requiring one more tick needlessly strands
            // the second base frame when two 60 Hz frames share an EL RPU.
            guard enhancementDTS != .min,
                  av_rescale_q(enhancementDTS, enhancementTimebase, clock) >= target + 751 else { return nil }
        }
        var closest: Int?, distance = Int64.max
        for (index, item) in metadata.enumerated() where item.pts != .min {
            let pts = av_rescale_q(item.pts, enhancementTimebase, clock)
            let delta = abs(pts - target)
            if delta <= 751, delta < distance || (delta == distance && pts < target) {
                closest = index; distance = delta
            }
        }
        return closest
    }

    private func discardRetimedMetadata(before baseDTS: Int64) {
        let clock = AVRational(num: 1, den: 90_000)
        let cutoff = av_rescale_q(baseDTS, baseTimebase, clock) - 751
        metadata.removeAll { item in
            guard item.pts != .min, av_rescale_q(item.pts, enhancementTimebase, clock) < cutoff else { return false }
            bufferedBytes -= item.nal.count
            return true
        }
    }

    /// Warm in original EL decode order, retaining the presentation window
    /// needed by the base random-access point. Restoring its physical offset
    /// may replay several EL AUs; skip precisely that already parsed prefix.
    func primeRetimedMetadata(packet: UnsafeMutablePointer<AVPacket>, firstPTS: Int64, firstDTS: Int64) throws -> Bool {
        guard retimesMetadata, firstPTS != .min, firstDTS != .min,
              packet.pointee.pos >= 0 else { throw Failure.invalidTimestamp }
        discardRetimedMetadata(before: firstDTS)
        try append(packet: packet)
        guard retimedMetadataIndex(for: firstPTS) != nil else { return false }
        replayThroughPosition = packet.pointee.pos
        return true
    }

    /// Metadata pre-roll warms the converter, then the ordinary seek restores
    /// its demux position. Keep converter references while dropping probe AUs.
    func discardQueuedPackets() {
        base.removeAll(); metadata.removeAll(); bufferedBytes = 0
    }

    func warmMetadata(packet: UnsafeMutablePointer<AVPacket>) throws -> Bool {
        guard packet.pointee.stream_index == enhancementTrackID else { return false }
        try append(packet: packet)
        discardQueuedPackets()
        return true
    }

    /// Keep this exact original RPU for the first base AU after demux restore.
    /// Its reference state is advanced once; duplicate original reads skip it.
    func seedFirstMetadata(packet: UnsafeMutablePointer<AVPacket>) throws {
        guard packet.pointee.stream_index == enhancementTrackID else { throw Failure.missingRPU }
        try append(packet: packet)
        guard base.isEmpty, metadata.count == 1 else { throw Failure.missingRPU }
        seededRPU = metadata[0]
    }

}
