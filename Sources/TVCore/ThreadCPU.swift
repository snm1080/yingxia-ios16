import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Build 97: per-window thread CPU deltas for the player.frames
/// diagnostic. Build 97 measured mainCpuMs 2.6-3.0 s per 10 s window
/// (main thread continuously busy) but nodeCpuMs stayed 0: the Node
/// thread is not named exactly "nodejs". Build 98 aggregates CPU by
/// thread name, matches any name containing "node", and reports the
/// busiest non-main thread by name so contention has an owner.
public enum ThreadCPU {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var previous: (main: Double, total: Double, byName: [String: Double])?
    /// Captured from the first consumeWindow() call on the main thread
    /// (the sampler runs on the main actor); pthread_main_thread_np is
    /// not exposed to Swift.
    nonisolated(unsafe) private static var mainPthread: pthread_t?

    /// "mainCpuMs nodeCpuMs totalCpuMs topThread topCpuMs" deltas since
    /// the last call (zeros on the first call, which sets the baseline).
    public static func consumeWindow() -> String {
        if Thread.isMainThread { lock.withLock { if mainPthread == nil { mainPthread = pthread_self() } } }
        let now = snapshot()
        return lock.withLock {
            defer { previous = now }
            guard let previous else { return "mainCpuMs=0 nodeCpuMs=0 totalCpuMs=0 topThread=none topCpuMs=0" }
            let main = max(0, now.main - previous.main)
            let total = max(0, now.total - previous.total)
            var node = 0.0
            var topName = "none", topDelta = 0.0
            for (name, cpu) in now.byName {
                let delta = max(0, cpu - (previous.byName[name] ?? cpu))
                if name.lowercased().contains("node") { node += delta }
                if delta > topDelta { topDelta = delta; topName = name }
            }
            let safeName = topName.isEmpty ? "unnamed" : topName.replacingOccurrences(of: " ", with: "_")
            return String(format: "mainCpuMs=%.0f nodeCpuMs=%.0f totalCpuMs=%.0f topThread=%@ topCpuMs=%.0f",
                          main, node, total, safeName, topDelta)
        }
    }

    private static func snapshot() -> (main: Double, total: Double, byName: [String: Double]) {
        #if canImport(Darwin)
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else {
            return (0, 0, [:])
        }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var main = 0.0, total = 0.0
        var byName: [String: Double] = [:]
        let capturedMain = lock.withLock { mainPthread }
        for index in 0..<Int(count) {
            let thread = threads[index]
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            guard result == KERN_SUCCESS else { continue }
            let cpuMs = (Double(info.user_time.seconds) + Double(info.system_time.seconds)) * 1000
                + (Double(info.user_time.microseconds) + Double(info.system_time.microseconds)) / 1000
            total += cpuMs
            guard let pthread = pthread_from_mach_thread_np(thread) else { continue }
            if let capturedMain, pthread_equal(pthread, capturedMain) != 0 {
                main += cpuMs
            } else {
                var name = [CChar](repeating: 0, count: 64)
                let threadName = pthread_getname_np(pthread, &name, name.count) == 0
                    ? String(cString: name) : ""
                byName[threadName, default: 0] += cpuMs
            }
        }
        return (main, total, byName)
        #else
        return (0, 0, [:])
        #endif
    }
}
