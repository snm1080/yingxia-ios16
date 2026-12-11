import Foundation

/// Lossless ASS input, independent of KS's attributed-string fallback. The decoder writes
/// this on its queue; rendering takes immutable snapshots on the main actor.
public final class ASSSubtitleData: @unchecked Sendable {
    public struct Font: Sendable {
        public let name: String
        public let data: Data
        public init(name: String, data: Data) { self.name = name; self.data = data }
    }
    public struct Event: Sendable {
        public let sequence: UInt64
        public let data: Data
        public let start: Int64
        public let duration: Int64
    }
    public struct Snapshot: Sendable {
        public let generation: UInt64
        public let revision: UInt64
        public let header: Data
        public let fonts: [Font]
        public let events: [Event]
    }
    private let lock = NSLock()
    private var header = Data()
    private var fonts: [Font] = []
    private var events: [Event] = []
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var sequence: UInt64 = 0
    private var eventBytes = 0

    public init() {}

    func configure(header: Data) {
        guard header.count <= 1024 * 1024 else { return }
        lock.lock(); defer { lock.unlock() }
        guard self.header != header else { return }
        self.header = header
        events.removeAll(); eventBytes = 0
        generation &+= 1; revision &+= 1
    }

    func setFonts(_ fonts: [Font]) {
        lock.lock(); defer { lock.unlock() }
        self.fonts = fonts
        generation &+= 1; revision &+= 1
    }

    func append(_ data: Data, start: Double, duration: Double) {
        guard !data.isEmpty, data.count <= 1024 * 1024, start.isFinite,
              duration.isFinite, start > -1e12, start < 1e12 else { return }
        let startMS = Int64((start * 1000).rounded())
        let durationMS = Int64((min(24 * 60 * 60, max(0.001, duration)) * 1000).rounded())
        lock.lock(); defer { lock.unlock() }
        sequence &+= 1; revision &+= 1
        events.append(Event(sequence: sequence, data: data, start: startMS, duration: durationMS))
        eventBytes += data.count
        // Rebuild libass after pruning so its parsed-event allocation is bounded too.
        if events.count > 4096 || eventBytes > 4 * 1024 * 1024 {
            events.removeAll { event in
                if event.start + event.duration < startMS - 120_000 {
                    eventBytes -= event.data.count; return true
                }
                return false
            }
            while events.count > 4096 || eventBytes > 4 * 1024 * 1024 {
                eventBytes -= events.removeFirst().data.count
            }
            generation &+= 1
        }
    }

    func resetEvents() {
        lock.lock(); defer { lock.unlock() }
        events.removeAll(); eventBytes = 0
        generation &+= 1; revision &+= 1
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(generation: generation, revision: revision, header: header, fonts: fonts, events: events)
    }
}
