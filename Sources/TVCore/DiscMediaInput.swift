import Foundation
import TVMedia

/// A thumbnail or speech decoder borrows a selected title while retaining its own byte position,
/// deadline, and cancellation. A superseded request cannot close the playing title.
public enum DiscMediaInput {
    private final class Read: Sendable {
        let disc: DiscPlaybackResource
        let cancellation = DiscCancellation()
        init(_ disc: DiscPlaybackResource) { self.disc = disc }
    }

    public static func withSource<T>(_ disc: DiscPlaybackResource?, cancellation: DiscCancellation,
                                     timeout: TimeInterval, _ operation: (UnsafePointer<TVMByteSource>?) -> T) -> T {
        guard let disc else { return operation(nil) }
        let read = Read(disc)
        let observer = cancellation.observe { read.cancellation.cancel() }
        let timeoutWork = DispatchWorkItem { [weak read] in read?.cancellation.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
        defer { timeoutWork.cancel(); cancellation.remove(observer); withExtendedLifetime(read) {} }
        return (disc.format == .dvd ? "mpeg" : "mpegts").withCString { format in
            var input = TVMByteSource(context: Unmanaged.passUnretained(read).toOpaque(), read: { context, offset, bytes, count in
                guard let context, let bytes else { return -EINVAL }
                let read = Unmanaged<Read>.fromOpaque(context).takeUnretainedValue()
                return read.disc.read(at: offset, into: bytes, count: count, cancellation: read.cancellation)
            }, size: disc.size, demuxer: format)
            return operation(&input)
        }
    }
}
