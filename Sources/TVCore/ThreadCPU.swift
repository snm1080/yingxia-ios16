import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Build 97: per-window thread CPU deltas for the player.frames
/// diagnostic. The tick spikes survived CloudSync being switched off
/// entirely (compute 0, spikes unchanged), so the remaining question is
/// whether the main thread is blocked by its own work or starved by
/// CPU contention from another thread (the Node bundle's proxy
/// decryption, history persistence/record bursts). Main-thread CPU
/// near the window length means main-thread work; low main CPU with
/// high node/total CPU means contention.
public enum ThreadCPU {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var previous: (main: Double, node: Double, total: Double)?
    /// Captured from the first consumeWindow() call on the main thread
    /// (the sampler runs on the main actor); pthread_main_thread_np is
    /// not exposed to Swift.
    nonisolated(unsafe) private static var mainPthread: pthread_t?

    /// "mainCpuMs nodeCpuMs totalCpuMs" deltas since the last call
    /// (zeros on the first call, which only sets the baseline).
    public static func consumeWindow() -> String {
        if Thread.isMainThread { lock.withLock { if mainPthread == nil { mainPthread = pthread_self() } } }
        let now = snapshot()
        return lock.withLock {
            defer { previous = now }
            guard let previous else { return "mainCpuMs=0 nodeCpuMs=0 totalCpuMs=0" }
            let main = max(0, now.main - previous.main)
            let node = max(0, now.node - previous.node)
            let total = max(0, now.total - previous.total)
            return String(format: "mainCpuMs=%.0f nodeCpuMs=%.0f totalCpuMs=%.0f", main, node, total)
        }
    }

    private static func snapshot() -> (main: Double, node: Double, total: Double) {
        #if canImport(Darwin)
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else {
            return (0, 0, 0)
        }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads),
                          vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var main = 0.0, node = 0.0, total = 0.0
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
            if let mainPthread = lock.withLock({ mainPthread }), pthread_equal(pthread, mainPthread) != 0 {
                main += cpuMs
            } else {
                var name = [CChar](repeating: 0, count: 64)
                if pthread_getname_np(pthread, &name, name.count) == 0,
                   String(cString: name) == "nodejs" {
                    node += cpuMs
                }
            }
        }
        return (main, node, total)
        #else
        return (0, 0, 0)
        #endif
    }
}
