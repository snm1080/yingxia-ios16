import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Build 100: main-thread stack sampler, the last mile of the frame-drop
/// hunt. Builds 91-99 excluded danmaku, prefetch, saveHistory, iCloud
/// CloudSync, WebHTVSync and SwiftUI body churn (surfaceBody ~1.3 and
/// danmakuBody ~2.3 re-evaluations per 10 s window), yet mainCpuMs stays
/// ~1.7 s per window and tickMax spikes correlate with it (0.745). The
/// remaining question is simply where the main thread spends that time.
///
/// A utility-queue timer samples the main thread at 25 Hz: it suspends
/// the main thread only long enough to copy the pc and the frame-pointer
/// chain's return addresses (validated against the main stack bounds),
/// resumes it, then symbolicates off the suspended thread with dladdr
/// (Swift symbols demangled) and aggregates leaf and inclusive counts
/// for the player.frames window. Suspend+copy is microseconds; the
/// sampler's own worst tick is reported as samplerMaxMs so its overhead
/// is visible in the same line. Default on; the diagnostics settings
/// toggle (enabledKey) turns it off.
public enum MainThreadSampler {
    public static let enabledKey = "diagnostics.mainThreadSampler"
    /// Build 101 crash fix: Sam's build 100 crashed on launch/playback
    /// even after iPad restart and reinstall. The sampler is now
    /// opt-in per app session only: default OFF, never auto-started,
    /// and the toggle state is deliberately NOT persisted, so a
    /// relaunch always starts with the sampler off. Suspending the
    /// main thread at 25 Hz while the sampler thread itself allocates
    /// (arrays, dladdr, demangle, UserDefaults) can deadlock against
    /// locks the suspended main thread was holding (malloc arena,
    /// ObjC runtime), freezing the app until the watchdog kills it.
    nonisolated(unsafe) private static var sessionEnabled = false
    public static var isSessionEnabled: Bool { lock.withLock { sessionEnabled } }
    public static func setSessionEnabled(_ enabled: Bool) {
        lock.withLock { sessionEnabled = enabled }
        if enabled { ensureStarted() }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?
    nonisolated(unsafe) private static var mainThread: thread_act_t = 0
    nonisolated(unsafe) private static var stackLow: UInt64 = 0
    nonisolated(unsafe) private static var stackHigh: UInt64 = 0
    nonisolated(unsafe) private static var samples = 0
    nonisolated(unsafe) private static var failed = 0
    nonisolated(unsafe) private static var leafCounts: [String: Int] = [:]
    nonisolated(unsafe) private static var inclusiveCounts: [String: Int] = [:]
    nonisolated(unsafe) private static var symbolCache: [UInt64: String] = [:]
    nonisolated(unsafe) private static var tickMaxMs = 0.0
    nonisolated(unsafe) private static var lastFailure = "none"
    nonisolated(unsafe) private static var everSampled = false

    /// Call from the main thread (the frames summary does); captures the
    /// main mach thread and stack bounds, starts the timer once.
    public static func ensureStarted() {
        #if canImport(Darwin) && arch(arm64)
        guard Thread.isMainThread, isSessionEnabled else { return }
        lock.withLock {
            if mainThread == 0 {
                mainThread = pthread_mach_thread_np(pthread_self())
                let top = UInt64(UInt(bitPattern: pthread_get_stackaddr_np(pthread_self())))
                let size = UInt64(pthread_get_stacksize_np(pthread_self()))
                stackHigh = top
                stackLow = top > size ? top - size : 0
            }
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            source.schedule(deadline: .now() + 0.04, repeating: 0.04, leeway: .milliseconds(5))
            source.setEventHandler { sample() }
            source.resume()
            timer = source
        }
        #endif
    }

    /// "mainSamples=N mainLeaf1=sym:pct ... mainIncl1=sym:pct ...
    /// samplerMaxMs=X" for the window since the last consume. Leaf is
    /// where the main thread actually was; inclusive counts every frame
    /// on the stack once per sample, so a hot caller above many leaves
    /// still shows up. Idle run-loop waits appear as leaves too, which
    /// bounds how much of mainCpuMs is real work.
    public static func consumeWindow() -> String {
        if isSessionEnabled { ensureStarted() }
        return lock.withLock {
            defer {
                samples = 0; failed = 0
                leafCounts = [:]; inclusiveCounts = [:]
                tickMaxMs = 0
            }
            let state = samplerStateLocked()
            guard samples > 0 else {
                return "mainSamples=0 mainSampleFail=\(failed) samplerState=\(state) samplerMaxMs=\(String(format: "%.2f", tickMaxMs))"
            }
            func top(_ counts: [String: Int], _ label: String) -> String {
                counts.sorted { $0.value > $1.value }.prefix(3).enumerated().map { index, pair in
                    "\(label)\(index + 1)=\(pair.key):\(String(format: "%.1f", Double(pair.value) * 100 / Double(samples)))%"
                }.joined(separator: " ")
            }
            return "mainSamples=\(samples) mainSampleFail=\(failed) samplerState=\(state) \(top(leafCounts, "mainLeaf")) \(top(inclusiveCounts, "mainIncl")) samplerMaxMs=\(String(format: "%.2f", tickMaxMs))"
        }
    }

    /// Build 101 self-proof: frames always carries samplerState so a
    /// silent sampler is distinguishable from a missing build. Build
    /// 100's frames carried no sampler fields at all because CI linked
    /// a stale IOSPlaybackSession object from the cached DerivedData.
    private static func samplerStateLocked() -> String {
        if !sessionEnabled { return "off" }
        #if canImport(Darwin) && arch(arm64)
        if timer == nil { return "failed:notStarted" }
        if !everSampled { return "failed:\(lastFailure)" }
        return "running"
        #else
        return "failed:unsupportedArch"
        #endif
    }

    #if canImport(Darwin) && arch(arm64)
    private static func sample() {
        guard isSessionEnabled else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let (thread, low, high) = lock.withLock { (mainThread, stackLow, stackHigh) }
        guard thread != 0 else { lock.withLock { lastFailure = "noMainThread" }; return }
        var addresses: [UInt64] = []
        addresses.reserveCapacity(24)
        guard thread_suspend(thread) == KERN_SUCCESS else {
            lock.withLock { failed += 1; lastFailure = "suspendFail" }
            return
        }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            addresses.append(strip(state.__pc))
            if state.__lr != 0 { addresses.append(strip(state.__lr)) }
            var fp = strip(state.__fp)
            var previous: UInt64 = 0
            // Never dereference below the suspended thread's sp: pages
            // there may be unmapped even inside the stack bounds.
            let sp = strip(state.__sp)
            while addresses.count < 24, fp >= max(low, sp), fp + 16 <= high, fp % 16 == 0, fp > previous {
                let frame = UnsafePointer<UInt64>(bitPattern: UInt(fp))
                guard let frame else { break }
                let next = strip(frame[0])
                let ret = strip(frame[1])
                if ret != 0 { addresses.append(ret) }
                previous = fp
                fp = next
            }
        }
        thread_resume(thread)
        guard !addresses.isEmpty else {
            lock.withLock { failed += 1; lastFailure = "emptyStack" }
            return
        }
        let symbols = addresses.map { symbolicate($0) }
        lock.withLock {
            samples += 1; everSampled = true
            if let leaf = symbols.first { leafCounts[leaf, default: 0] += 1 }
            for symbol in Set(symbols) { inclusiveCounts[symbol, default: 0] += 1 }
            tickMaxMs = max(tickMaxMs, (ProcessInfo.processInfo.systemUptime - started) * 1000)
        }
    }

    /// arm64e pointer authentication signs pc/lr/fp in the bits above
    /// the user virtual-address size; mask them off before use.
    private static func strip(_ address: UInt64) -> UInt64 {
        address & 0x0000_007f_ffff_ffff
    }

    @_silgen_name("swift_demangle")
    private static func swiftDemangle(_ mangled: UnsafePointer<CChar>,
                                      _ output: UnsafeMutablePointer<CChar>?,
                                      _ outputSize: UnsafeMutablePointer<Int>?,
                                      _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

    private static func symbolicate(_ address: UInt64) -> String {
        if let cached = lock.withLock({ symbolCache[address] }) { return cached }
        var info = Dl_info()
        var name = "unknown"
        if dladdr(UnsafeRawPointer(bitPattern: UInt(address)), &info) != 0, let sname = info.dli_sname {
            name = String(cString: sname)
            let mangled = name.hasPrefix("_$") ? String(name.dropFirst()) : name
            if mangled.hasPrefix("$s") || mangled.hasPrefix("$S") {
                if let demangled = mangled.withCString({ swiftDemangle($0, nil, nil, 0) }) {
                    name = String(cString: demangled)
                    free(demangled)
                }
            }
            if let fname = info.dli_fname {
                let image = (String(cString: fname) as NSString).lastPathComponent
                name = "\(image):\(name)"
            }
        }
        let sanitized = String(name.map { character in
            character.isLetter || character.isNumber || "._:<>(),-+[]".contains(character) ? character : "_"
        }.prefix(96))
        lock.withLock {
            if symbolCache.count > 4096 { symbolCache.removeAll(keepingCapacity: true) }
            symbolCache[address] = sanitized
        }
        return sanitized
    }
    #endif
}
