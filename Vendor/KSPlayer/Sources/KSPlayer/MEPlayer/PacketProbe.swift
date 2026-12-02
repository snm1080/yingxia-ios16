//
//  PacketProbe.swift
//  KSPlayer
//
//  Build 79: diagnostic-only packet probe for live/replay sessions.
//
//  The probe watches video packets as the demuxer (MEPlayerItem) hands
//  them to the video track and keeps the last few hundred packets'
//  metadata in a ring buffer. When a decoder failure reaches the track,
//  the probe dumps the trigger packet plus that recent history, so an
//  exported log shows what the pipeline actually fed the decoders
//  around a death. The probe is observation-only: it never touches a
//  packet's contents beyond header fields, never changes a return
//  value, and exists only for sessions the app marks with
//  KSOptions.packetProbeEnabled (the live/replay family); VOD sessions
//  never create one. KSOptions.isLiveStreaming stays off, exactly as
//  in build 77 — the probe changes no decode behaviour. Records leave
//  through KSOptions.packetProbeSink, which the app forwards into its
//  diagnostics store under the "packetprobe" category.
//

import AVFoundation
import FFmpegKit
import Foundation

/// Severity of a probe record, mapped by the app onto its own log levels.
public enum PacketProbeLevel {
    case info
    case warning
    case error
}

/// One video packet's demuxer-level metadata, snapshotted at read time.
struct PacketProbeMeta {
    var seq: Int64 = 0
    var pts: Int64
    var dts: Int64
    var duration: Int64
    var size: Int32
    var flags: Int32
    var streamIndex: Int32
    var pos: Int64
    /// DTS on the stream timeline in seconds; meaningful only when
    /// `hasDTS` is set (the packet did not carry AV_NOPTS_VALUE).
    var dtsSeconds: Double
    var hasDTS: Bool

    var isKeyFrame: Bool { flags & AV_PKT_FLAG_KEY != 0 }
    var isCorrupt: Bool { flags & AV_PKT_FLAG_CORRUPT != 0 }

    /// Compact form for the history dump: seq:pts/dts/duration/size/flags.
    var compact: String { "\(seq):\(pts)/\(dts)/\(duration)/\(size)/\(flags)" }
}

final class PacketProbe {
    private let sink: (@Sendable (PacketProbeLevel, String) -> Void)?
    private let startTimeSeconds: Double
    private let lock = NSLock()
    private var ring: [PacketProbeMeta] = []
    private var totalVideoPackets: Int64 = 0
    private var lastDTS: Int64?
    private var lastDTSSec: Double = 0
    private var lastPTS: Int64 = 0
    private var lastDiscontinuityUptime: TimeInterval = -1_000_000
    private var lastDiscontinuityMediaSec: Double = 0
    private var lastDumpUptime: TimeInterval = -1_000_000

    init(startTimeSeconds: Double, sink: (@Sendable (PacketProbeLevel, String) -> Void)?) {
        self.startTimeSeconds = startTimeSeconds
        self.sink = sink
    }

    func emit(_ message: String, level: PacketProbeLevel = .info) {
        sink?(level, message)
    }

    /// Reader-thread entry: store one video packet's metadata and emit a
    /// discontinuity record when its DTS steps backwards or jumps forward
    /// by more than 2 s against the previous video packet.
    func record(_ meta: PacketProbeMeta) {
        var event: String?
        lock.lock()
        totalVideoPackets += 1
        var meta = meta
        meta.seq = totalVideoPackets
        ring.append(meta)
        if ring.count > 300 {
            ring.removeFirst(ring.count - 300)
        }
        if meta.hasDTS {
            if let prevDTS = lastDTS {
                let delta = meta.dtsSeconds - lastDTSSec
                if delta < 0 || delta > 2 {
                    lastDiscontinuityUptime = CACurrentMediaTime()
                    lastDiscontinuityMediaSec = meta.dtsSeconds - startTimeSeconds
                    event = "event=discontinuity seq=\(meta.seq) prevPts=\(lastPTS) prevDts=\(prevDTS) pts=\(meta.pts) dts=\(meta.dts) delta=\(String(format: "%.3f", delta)) media=\(String(format: "%.3f", lastDiscontinuityMediaSec))"
                }
            }
            lastDTS = meta.dts
            lastDTSSec = meta.dtsSeconds
            lastPTS = meta.pts
        }
        lock.unlock()
        if let event {
            emit(event, level: .warning)
        }
    }

    /// A seek restarts the demux timeline; the next packet's DTS must not
    /// be judged against the pre-seek position.
    func noteSeek() {
        lock.lock()
        lastDTS = nil
        lock.unlock()
    }

    /// Track failure path: emit the trigger packet and the recent ring
    /// history. Throttled to one dump per 10 s per session; returns true
    /// when a dump was emitted.
    @discardableResult
    func dumpFailure(trigger: PacketProbeMeta, hex: String, decoder: String, error: String) -> Bool {
        lock.lock()
        let now = CACurrentMediaTime()
        guard now - lastDumpUptime >= 10 else {
            lock.unlock()
            return false
        }
        lastDumpUptime = now
        let total = totalVideoPackets
        let history = ring.suffix(30)
        let discAgo = now - lastDiscontinuityUptime
        let discRecent = discAgo <= 2
        let discMedia = lastDiscontinuityMediaSec
        lock.unlock()
        let agoText = discAgo >= 9999 ? "never" : String(format: "%.2f", discAgo)
        emit("event=failure decoder=\(decoder) error=\(error) trigger pts=\(trigger.pts) dts=\(trigger.dts) dur=\(trigger.duration) size=\(trigger.size) flags=\(trigger.flags) key=\(trigger.isKeyFrame ? 1 : 0) corrupt=\(trigger.isCorrupt ? 1 : 0) stream=\(trigger.streamIndex) pos=\(trigger.pos) hex=\(hex) packets=\(total) discWithin2s=\(discRecent ? 1 : 0) lastDiscAgo=\(agoText) lastDiscMedia=\(String(format: "%.3f", discMedia))", level: .error)
        if !history.isEmpty {
            emit("event=history " + history.map(\.compact).joined(separator: " "), level: .error)
        }
        return true
    }
}
