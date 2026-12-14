//
//  CircularBuffer.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import Foundation

/// Each native VOD packet queue owns its presentation order until a seek,
/// loop swap or close retires the queue. Output retries keep the original token.
final class NativeVideoPresentationTimeline {
    private let lock = NSLock()
    private var active = true
    private var lastPTS: Int64?
    private var lastInputDTS: Int64?
    private var inputRun: UInt64 = 0
    private var presentedRun: UInt64 = 0
    private var firstPresentationTime: TimeInterval?
    private var lastPresentationTime: TimeInterval = 0

    func inputRun(for dts: Int64?) -> UInt64 {
        lock.withLock {
            // Demux is in decode order. A timestamp discontinuity can already
            // be queued far ahead: keep earlier pictures playable until a
            // picture from the new run has actually been submitted.
            if let previous = lastInputDTS, let dts {
                if dts < previous { inputRun &+= 1 }
            } else if (lastInputDTS == nil) != (dts == nil) {
                inputRun &+= 1
            }
            lastInputDTS = dts
            return inputRun
        }
    }

    func allows(_ pts: Int64?, run: UInt64 = 0) -> Bool {
        lock.withLock {
            guard active else { return false }
            guard let pts else { return true }
            if run != presentedRun { return run > presentedRun }
            guard let lastPTS else { return true }
            return pts >= lastPTS
        }
    }

    /// Native HEVC callbacks may place a reference picture ahead of the B pictures
    /// that precede it on screen. Keep the codec's declared reorder window in the
    /// existing sorted ring while those callbacks arrive.
    func availablePictures(_ count: Int, depth: Int, pts: Int64, duration: Int64, run: UInt64, fps: Float) -> Int {
        lock.withLock {
            guard active, run == presentedRun, let lastPTS else { return count }
            guard pts > lastPTS else { return 1 }
            if count > depth { return count - depth }
            let (distance, overflow) = pts.subtractingReportingOverflow(lastPTS)
            if !overflow, distance <= duration { return 1 }
            // A missing picture or an interrupted input must not hold the only
            // available image indefinitely. Equal/unknown PTS and forced draws
            // retain their existing behavior.
            let wait = min(0.2, 2 * Double(depth + 1) / Double(fps))
            return ProcessInfo.processInfo.systemUptime - lastPresentationTime < wait ? 0 : count
        }
    }

    func didPresent(_ pts: Int64?, run: UInt64 = 0) -> Bool {
        lock.withLock {
            guard active else { return false }
            if run < presentedRun { return pts == nil }
            if run == presentedRun, let pts, let lastPTS, pts < lastPTS { return false }
            if pts != nil {
                lastPresentationTime = ProcessInfo.processInfo.systemUptime
                if run != presentedRun || lastPTS == nil { firstPresentationTime = lastPresentationTime }
            }
            presentedRun = run
            lastPTS = pts
            return true
        }
    }

    func hasPresented(in run: UInt64, by time: TimeInterval) -> Bool {
        lock.withLock {
            guard active, lastPTS != nil, presentedRun == run, let firstPresentationTime else { return false }
            return firstPresentationTime <= time
        }
    }

    func retire() { lock.withLock { active = false } }
}

/// 这个是单生产者，多消费者的阻塞队列和单生产者，多消费者的阻塞环形队列。并且环形队列还要有排序的能力。
/// 因为seek需要清空队列，所以导致他是多消费者。后续可以看下能不能改成单消费者的。
public class CircularBuffer<Item: ObjectQueueItem> {
    private var _buffer = ContiguousArray<Item?>()
//    private let semaphore = DispatchSemaphore(value: 0)
    private let condition = NSCondition()
    private var headIndex = UInt(0)
    private var tailIndex = UInt(0)
    private let expanding: Bool
    private let sorted: Bool
    private var destroyed = false
    private var wakePending = false
    private let sizeOf: (Item) -> Int64
    private let durationOf: (Item) -> TimeInterval
    private var queuedBytes: Int64 = 0
    private var queuedDuration: TimeInterval = 0
    public var byteCount: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return queuedBytes
    }
    public var bufferedDuration: TimeInterval {
        condition.lock()
        defer { condition.unlock() }
        return max(0, queuedDuration)
    }
    private var _generation: UInt64 = 0
    private var nativeVideoTimeline: NativeVideoPresentationTimeline?
    var videoPresentationTimeline: NativeVideoPresentationTimeline? {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed else { return nil }
        if let nativeVideoTimeline { return nativeVideoTimeline }
        let timeline = NativeVideoPresentationTimeline()
        nativeVideoTimeline = timeline
        return timeline
    }
    var generation: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return _generation
    }

    @discardableResult func perform(ifGeneration generation: UInt64, _ body: () -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, generation == _generation else { return false }
        body()
        return true
    }
    @inline(__always)
    private var _count: Int { Int(tailIndex &- headIndex) }
    @inline(__always)
    public var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return _count
    }

    public internal(set) var fps: Float = 24
    public private(set) var maxCount: Int
    private var mask: UInt
    public init(initialCapacity: Int = 256, sorted: Bool = false, expanding: Bool = true,
                sizeOf: @escaping (Item) -> Int64 = { _ in 0 },
                durationOf: @escaping (Item) -> TimeInterval = { _ in 0 }) {
        self.expanding = expanding
        self.sorted = sorted
        self.sizeOf = sizeOf
        self.durationOf = durationOf
        let capacity = initialCapacity.nextPowerOf2()
        _buffer = ContiguousArray<Item?>(repeating: nil, count: Int(capacity))
        maxCount = Int(capacity)
        mask = UInt(maxCount - 1)
        assert(_buffer.count == capacity)
    }

    public func push(_ value: Item, generation: UInt64? = nil, accepting: (() -> Bool)? = nil) {
        condition.lock()
        defer { condition.unlock() }
        let entryGeneration = generation ?? _generation
        // Native decoder completions can overlap. A writer woken by a seek or
        // another callback must acquire an actual free slot before touching it.
        while !expanding, !destroyed, entryGeneration == _generation, _count >= maxCount {
            condition.wait()
        }
        guard !destroyed, entryGeneration == _generation,
              accepting?() != false else { return }
        if _buffer[Int(tailIndex & mask)] != nil {
            assertionFailure("value is not nil of headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
        }
        _buffer[Int(tailIndex & mask)] = value
        queuedBytes += max(0, sizeOf(value))
        queuedDuration += measuredDuration(value)
        if sorted {
            // 不用sort进行排序，这个比较高效
            var index = tailIndex
            while index > headIndex {
                guard let item = _buffer[Int((index - 1) & mask)] else {
                    assertionFailure("value is nil of index: \((index - 1) & mask) headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count),  mask: \(mask)")
                    break
                }
                if item.timestamp <= _buffer[Int(index & mask)]!.timestamp {
                    break
                }
                _buffer.swapAt(Int((index - 1) & mask), Int(index & mask))
                index -= 1
            }
        }
        tailIndex &+= 1
        if _count >= maxCount {
            if expanding {
                // No more room left for another append so grow the buffer now.
                _doubleCapacity()
            } else {
                // Keep the existing producer backpressure after filling the
                // ring, but recheck the predicate after every control wake.
                while !destroyed, entryGeneration == _generation, _count >= maxCount {
                    condition.wait()
                }
            }
        } else {
            // 只有数据了。就signal。因为有可能这是最后的数据了。
            if _count == 1 {
                condition.signal()
            }
        }
    }

    public func pop(wait: Bool = false, where predicate: ((Item, Int) -> Bool)? = nil) -> Item? {
        condition.lock()
        defer { condition.unlock() }
        if destroyed {
            return nil
        }
        if headIndex == tailIndex {
            if wait {
                if wakePending { wakePending = false; return nil }
                condition.wait()
                wakePending = false
                if destroyed || headIndex == tailIndex {
                    return nil
                }
            } else {
                return nil
            }
        }
        let index = Int(headIndex & mask)
        guard let item = _buffer[index] else {
            assertionFailure("value is nil of index: \(index) headIndex: \(headIndex),tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
            return nil
        }
        if let predicate, !predicate(item, _count) {
            return nil
        } else {
            headIndex &+= 1
            _buffer[index] = nil
            queuedBytes -= max(0, sizeOf(item))
            queuedDuration -= measuredDuration(item)
            condition.broadcast()
            return item
        }
    }

    /// Free a blocked producer only when the next queued item already
    /// supersedes the head. Both items and the epoch share pop's queue lock.
    func discardSupersededHead(generation: UInt64, when supersedes: @escaping (Item, Item) -> Bool) -> Bool {
        pop { head, count in
            guard self._generation == generation, count >= 2, count == self.maxCount,
                  let next = self._buffer[Int((self.headIndex &+ 1) & self.mask)] else { return false }
            return supersedes(head, next)
        } != nil
    }

    /// Atomically discard stale head items up to the latest queued item matching
    /// `predicate`, freeing every skipped slot and returning the match plus the
    /// number of skipped items. Leaves the queue unchanged if nothing matches.
    func skipToLatest(where predicate: (Item) -> Bool) -> (item: Item, skipped: Int)? {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, headIndex != tailIndex else { return nil }
        var match: UInt?
        var index = headIndex
        while index != tailIndex {
            if let item = _buffer[Int(index & mask)], predicate(item) {
                match = index
            }
            index &+= 1
        }
        guard let target = match, let matched = _buffer[Int(target & mask)] else { return nil }
        var skipped = 0
        while headIndex != target {
            let slot = Int(headIndex & mask)
            if let removed = _buffer[slot] {
                queuedBytes -= max(0, sizeOf(removed))
                queuedDuration -= measuredDuration(removed)
                skipped += 1
            }
            _buffer[slot] = nil
            headIndex &+= 1
        }
        let targetSlot = Int(target & mask)
        queuedBytes -= max(0, sizeOf(matched))
        queuedDuration -= measuredDuration(matched)
        _buffer[targetSlot] = nil
        headIndex &+= 1
        condition.broadcast()
        return (matched, skipped)
    }

    /// Non-consuming, bounded lookahead with the seek generation captured under
    /// the same lock. Video enhancement must never pop a future decoder frame.
    func prefixSnapshot(limit: Int) -> (generation: UInt64, items: [Item]) {
        condition.lock()
        defer { condition.unlock() }
        guard !destroyed, limit > 0 else { return (_generation, []) }
        let end = headIndex + UInt(min(limit, _count))
        return (_generation, (headIndex..<end).compactMap { _buffer[Int($0 & mask)] })
    }

    /// A decoder-control callback can arrive before the worker begins waiting.
    /// Preserve that wake until pop observes it, even with no media packet.
    func wake() {
        condition.lock()
        wakePending = true
        condition.signal()
        condition.unlock()
    }

    public func search(where predicate: (Item) -> Bool) -> [Item] {
        condition.lock()
        defer { condition.broadcast(); condition.unlock() }
        var i = headIndex
        var result = [Item]()
        while i < tailIndex {
            if let item = _buffer[Int(i & mask)] {
                if predicate(item) {
                    result.append(item)
                    // Free every slot the head advances over, not only the match.
                    //
                    // Skipped items end up *behind* `headIndex`, so nothing reads
                    // them again — but leaving them non-nil permanently occupies
                    // their ring slot. After `initialCapacity` such leaks
                    // `tailIndex` wraps onto a still-occupied slot and `push`
                    // trips its "value is not nil" assertion.
                    //
                    // Reachable from ordinary playback: `FFmpegAssetTrack.search(for:)`
                    // matches only the subtitle cues due at the polled instant, so
                    // every cue stepped over leaks a slot. On a film with embedded
                    // subtitles the 255-slot queue fills within 10-15 minutes and
                    // the app traps on KSPlayer_MEPlayerItem_read.
                    while headIndex <= i {
                        if let removed = _buffer[Int(headIndex & mask)] {
                            queuedBytes -= max(0, sizeOf(removed))
                            queuedDuration -= measuredDuration(removed)
                        }
                        _buffer[Int(headIndex & mask)] = nil
                        headIndex &+= 1
                    }
                }
            } else {
                assertionFailure("value is nil of index: \(i) headIndex: \(headIndex), tailIndex: \(tailIndex), bufferCount: \(_buffer.count), mask: \(mask)")
                return result
            }
            i += 1
        }
        return result
    }

    /// Samples timed cues without consuming cues that are still on screen. Expired cues are
    /// compacted out even when they overlap a longer active cue, releasing their ring slots.
    /// Ordinary `search(where:)` keeps its consuming behavior for its existing callers.
    public func search(inspecting inspect: ((Item) -> Void)? = nil,
                       removing expired: (Item) -> Bool, where predicate: (Item) -> Bool) -> [Item] {
        condition.lock()
        defer { condition.unlock() }
        // Observe the complete locked snapshot before discarding anything. A timed display
        // update can replace an indefinite predecessor even when that update already ended
        // before the first poll; dropping it first would lose the replacement boundary.
        if let inspect {
            for index in headIndex ..< tailIndex {
                if let item = _buffer[Int(index & mask)] { inspect(item) }
            }
        }
        var result = [Item]()
        var writeIndex = headIndex
        let previousTail = tailIndex
        for readIndex in headIndex ..< previousTail {
            let readSlot = Int(readIndex & mask)
            guard let item = _buffer[readSlot] else { continue }
            if expired(item) {
                queuedBytes -= max(0, sizeOf(item))
                queuedDuration -= measuredDuration(item)
                _buffer[readSlot] = nil
                continue
            }
            if predicate(item) { result.append(item) }
            if writeIndex != readIndex {
                _buffer[Int(writeIndex & mask)] = item
                _buffer[readSlot] = nil
            }
            writeIndex &+= 1
        }
        tailIndex = writeIndex
        if writeIndex != previousTail { condition.broadcast() }
        return result
    }

    public func flush(advanceGeneration: Bool = false, updating update: (() -> Void)? = nil) {
        condition.lock()
        defer { condition.unlock() }
        if advanceGeneration { _generation &+= 1 }
        update?()
        clearLocked()
    }

    private func clearLocked() {
        nativeVideoTimeline?.retire()
        nativeVideoTimeline = nil
        headIndex = 0
        tailIndex = 0
        queuedBytes = 0
        queuedDuration = 0
        _buffer.removeAll(keepingCapacity: !destroyed)
        _buffer.append(contentsOf: ContiguousArray<Item?>(repeating: nil, count: destroyed ? 1 : maxCount))
        condition.broadcast()
    }

    public func shutdown() {
        condition.lock()
        defer { condition.unlock() }
        destroyed = true
        clearLocked()
    }

    private func measuredDuration(_ item: Item) -> TimeInterval {
        let value = durationOf(item)
        return value.isFinite && value > 0 ? value : 0
    }

    private func _doubleCapacity() {
        var newBacking: ContiguousArray<Item?> = []
        let newCapacity = maxCount << 1 // Double the storage.
        precondition(newCapacity > 0, "Can't double capacity of \(_buffer.count)")
        assert(newCapacity % 2 == 0)
        newBacking.reserveCapacity(newCapacity)
        let head = Int(headIndex & mask)
        newBacking.append(contentsOf: _buffer[head ..< maxCount])
        if head > 0 {
            newBacking.append(contentsOf: _buffer[0 ..< head])
        }
        let repeatitionCount = newCapacity &- newBacking.count
        newBacking.append(contentsOf: repeatElement(nil, count: repeatitionCount))
        headIndex = 0
        tailIndex = UInt(newBacking.count &- repeatitionCount)
        _buffer = newBacking
        maxCount = newCapacity
        mask = UInt(maxCount - 1)
    }
}

extension FixedWidthInteger {
    /// Returns the next power of two.
    @inline(__always)
    func nextPowerOf2() -> Self {
        guard self != 0 else {
            return 1
        }
        return 1 << (Self.bitWidth - (self - 1).leadingZeroBitCount)
    }
}
