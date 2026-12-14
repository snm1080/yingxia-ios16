#if os(iOS)
import Foundation
import KSPlayer
import TVCore

struct KSPlaybackSelections: Sendable {
    var video: String?
    var audio: String?
    var subtitle: String?
    var secondarySubtitle: String?
}

/// Reopening the same input keeps its selected streams from the first decoded
/// packet, without a second track-switch seek racing the resume seek.
final class KSPlaybackOptions: KSOptions {
    var selections: KSPlaybackSelections?
    var disc: DiscPlaybackResource?

    override func process(url: URL) -> AbstractAVIOContext? {
        guard let disc, url == disc.playbackURL else { return nil }
        return KSDiscTitleInput(disc)
    }

    override init() {
        super.init()
        // Some HLS hosts serve valid MPEG-TS under image suffixes. Probe the
        // segment bytes while retaining FFmpeg's file/protocol access gates.
        formatContextOptions["extension_picky"] = 0
    }

    override func wantedVideo(tracks: [MediaPlayerTrack]) -> Int? {
        guard let selection = selections?.video else { return nil }
        return tracks.firstIndex { String($0.trackID) == selection }
    }

    override func wantedAudio(tracks: [MediaPlayerTrack]) -> Int? {
        guard let selection = selections?.audio else { return nil }
        return tracks.firstIndex { String($0.trackID) == selection }
    }
}

/// Each FFmpeg root open owns its position and cancellation. The selected title
/// is shared with other readers only through the source's serialized read-at API.
private final class KSDiscTitleInput: AbstractAVIOContext {
    private let disc: DiscPlaybackResource
    private let state = NSLock()
    private var cancellation = DiscCancellation()
    private var closed = false
    private var position: Int64 = 0

    init(_ disc: DiscPlaybackResource) {
        self.disc = disc
        super.init(bufferSize: 256 << 10)
    }

    override func read(buffer: UnsafePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer else { return -EINVAL }
        let token = state.withLock { cancellation }
        let count = disc.read(at: position, into: UnsafeMutablePointer(mutating: buffer), count: size, cancellation: token)
        if count > 0 { position += Int64(count) }
        return count
    }

    override func seek(offset: Int64, whence: Int32) -> Int64 {
        let base: Int64
        switch whence {
        case SEEK_SET: base = 0
        case SEEK_CUR: base = position
        case SEEK_END: base = disc.size
        default: return -Int64(EINVAL)
        }
        let (target, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, target >= 0, target <= disc.size else { return -Int64(EINVAL) }
        position = target
        return target
    }

    override func fileSize() -> Int64 { disc.size }
    override func interruptPendingRead() {
        let previous = state.withLock {
            let previous = cancellation
            if !closed { cancellation = DiscCancellation() }
            return previous
        }
        previous.cancel()
    }
    override func interrupt() {
        let token = state.withLock { closed = true; return cancellation }
        token.cancel()
    }
    override func close() { interrupt() }
}
#endif
