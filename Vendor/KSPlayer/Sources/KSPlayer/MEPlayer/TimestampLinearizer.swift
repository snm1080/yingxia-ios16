//
//  TimestampLinearizer.swift
//  KSPlayer
//
//  Build 81 experiment: packet-layer timestamp linearisation for
//  replay-window sessions (KSOptions.timestampLinearizeEnabled; the
//  app sets it only for build 68's replay-window predicate — not
//  live, not VOD, not the live-edge form).
//
//  A replay window's playlist is stitched from archive segments whose
//  nominal EXTINF grid (5.000 s) overstates the frames many segments
//  actually carry (1.1–1.8 s in the window's tail). libavformat
//  re-bases each segment onto the grid, so the packet stream the
//  demuxer hands over jumps forward by the deficit at every such
//  splice (+2.16…+8.56 s in build 79's probe data). KSPlayer passes
//  timestamps through, so the presentation layer fast-forwards
//  through the phantom gap: play ~1.5 s, skip ~3.5 s — Sam's
//  "跳着快进" on build 80, identical on both decoders. mpv survives
//  the same window because it linearises timestamps away.
//
//  The linearizer sits in MEPlayerItem's reading loop, downstream of
//  the packet probe (which keeps recording RAW timestamps, so
//  discontinuity records stay raw evidence) and upstream of the
//  track queues. It watches video DTS: when a packet's DTS lands
//  more than `jumpThresholdSeconds` past the previous video packet's
//  DTS + duration, the excess is phantom time and joins a cumulative
//  session offset. The offset is subtracted from the PTS/DTS of
//  every packet read from that moment on — all tracks, each in its
//  own timebase — so post-splice timestamps continue seamlessly
//  from pre-splice ones. Durations are never touched. A seek zeroes
//  the offset and re-bases detection (see noteSeek), exactly where
//  the probe re-bases too.
//
//  Read-order caveat: the offset takes effect at the read-order
//  moment a VIDEO packet exposes the jump. Audio/subtitle packets
//  of the new segment that were read before that video packet keep
//  the old offset; in interleaved transport streams that window is
//  a few packets at most.
//
//  Threshold rationale (0.5 s): legitimate DTS steps in this content
//  are one frame (0.04 s at 25 fps); DTS is monotonic in decode
//  order, so B-frame reordering never moves it, and transport jitter
//  is sub-frame. The smallest phantom deficit build 79 could see
//  (its probe threshold was 2 s) was 2.16 s. 0.5 s sits an order of
//  magnitude above any genuine step and well below the observed
//  phantom gaps, so every grid-rebase gap is caught and no real
//  timing is rewritten.
//

import FFmpegKit
import Foundation

final class TimestampLinearizer {
    /// Forward video-DTS gaps beyond this many seconds are phantom
    /// playlist-grid time, not content.
    static let jumpThresholdSeconds = 0.5

    private let sink: (@Sendable (PacketProbeLevel, String) -> Void)?
    private let lock = NSLock()
    /// Phantom seconds removed so far; subtracted from every later
    /// packet's timestamps (converted per track timebase).
    private var offsetSeconds: Double = 0
    /// Raw-timeline detection baseline: the previous video packet's
    /// DTS and duration, in seconds.
    private var lastVideoDTS: Int64?
    private var lastVideoDTSSec: Double = 0
    private var lastVideoDurationSec: Double = 0
    private var jumpCount: Int64 = 0

    init(sink: (@Sendable (PacketProbeLevel, String) -> Void)?) {
        self.sink = sink
    }

    /// Reader thread, video packet: the probe has already recorded
    /// the packet's raw timestamps. Detect a forward jump against
    /// the previous video packet, fold any excess into the offset,
    /// then apply the offset to this packet — the first packet of a
    /// new segment lands exactly on prevDTS + prevDuration.
    func processVideo(packet: Packet, track: FFmpegAssetTrack) {
        guard let core = packet.corePacket else { return }
        var event: String?
        lock.lock()
        let p = core.pointee
        if p.dts != Int64.min { // AV_NOPTS_VALUE
            let tb = track.timebase
            let dtsSec = Double(p.dts) * Double(tb.num) / Double(tb.den)
            let durationSec = p.duration > 0 ? Double(p.duration) * Double(tb.num) / Double(tb.den) : 0
            if lastVideoDTS != nil {
                let gap = dtsSec - (lastVideoDTSSec + lastVideoDurationSec)
                if gap > Self.jumpThresholdSeconds {
                    offsetSeconds += gap
                    jumpCount += 1
                    event = "event=linearize jump=\(String(format: "%.3f", gap)) offset=\(String(format: "%.3f", offsetSeconds)) jumps=\(jumpCount) dts=\(p.dts)"
                }
            }
            lastVideoDTS = p.dts
            lastVideoDTSSec = dtsSec
            lastVideoDurationSec = durationSec
        }
        applyLocked(packet: packet, track: track)
        lock.unlock()
        if let event {
            sink?(.warning, event)
        }
    }

    /// Reader thread, non-video packet: apply the offset in force at
    /// this read-order moment. Detection is video-only by design —
    /// the video DTS chain is the timeline the grid rebase moves.
    func apply(packet: Packet, track: FFmpegAssetTrack) {
        lock.lock()
        applyLocked(packet: packet, track: track)
        lock.unlock()
    }

    private func applyLocked(packet: Packet, track: FFmpegAssetTrack) {
        guard offsetSeconds > 0, let core = packet.corePacket else { return }
        let tb = track.timebase
        guard tb.num > 0, tb.den > 0 else { return }
        let units = Int64((offsetSeconds * Double(tb.den) / Double(tb.num)).rounded())
        guard units != 0 else { return }
        if core.pointee.pts != Int64.min { core.pointee.pts -= units }
        if core.pointee.dts != Int64.min { core.pointee.dts -= units }
    }

    /// A seek restarts the demux timeline at the seek target: the
    /// offset built up on the old timeline must not leak into the
    /// new one, and the next packet re-bases detection. Called at
    /// the same seek-completion point as the probe's noteSeek.
    func noteSeek() {
        lock.lock()
        offsetSeconds = 0
        lastVideoDTS = nil
        jumpCount = 0
        lock.unlock()
    }
}
