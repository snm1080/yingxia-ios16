#if os(iOS)
import Foundation
import TVCore

/// Build 37 probe for the mini-player stall diagnosis (see
/// ~/tools/staging/miniplayer-tap/DIAGNOSIS.md §6): a background timer
/// asks the main queue for a round trip and logs the delay. A main thread
/// wedged after a song starts — the leading suspect when the strip
/// ignores taps — appears here as a long round trip bracketed by missing
/// heartbeats; clean heartbeats during dead taps would clear the main
/// thread and point at hit testing instead.
/// Logging only; it never touches playback or the strip.
/// `@unchecked Sendable`: `start()` runs once from the app's init, the
/// timer handler runs on its own serial queue, and the window maximum is
/// lock-guarded for the summary reader.
///
/// Build 91: the stall threshold drops to 100 ms and each stall line
/// carries the playback session's phase (playing/loading/buffering,
/// danmaku, speed), so frame-drop reports can be aligned with
/// main-thread stalls by phase instead of by guesswork.
///
/// Build 93: ping every 100 ms instead of 1 s — build 92 showed a
/// 129–309 ms display-tick delay in every 10 s window while the 1 s
/// watchdog almost never caught one (sampling too sparse). The window
/// round-trip maximum is consumed by the player.frames summary so it can
/// be compared with tickMaxMs in the same window; the >100 ms warning
/// line stays, throttled to once a second.
final class MainThreadWatchdog: @unchecked Sendable {
    static let shared = MainThreadWatchdog()
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var lastWarningTick = -10
    private let lock = NSLock()
    private var windowMaxMs = 0

    func start() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in self?.ping() }
        timer.resume()
        self.timer = timer
        Diagnostics.shared.record(.info, "ui.watchdog", "watchdog started")
    }

    /// Build 93: worst main-queue round trip since the last consume,
    /// read by the 10 s player.frames summary.
    func consumeWindowMaxMs() -> Int {
        lock.withLock {
            let value = windowMaxMs
            windowMaxMs = 0
            return value
        }
    }

    private func ping() {
        guard DiagToggles.diagnostics else { return }
        ticks += 1
        let tick = ticks
        let heartbeat = tick % 100 == 0
        let sent = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ms = Int((DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000)
            lock.withLock { windowMaxMs = max(windowMaxMs, ms) }
            if ms > 50 { SpikeMarks.noteSpike() }
            if ms > 100 {
                // One warning a second at most; the window maximum in
                // player.frames carries the full magnitude.
                guard tick - lastWarningTick >= 10 else { return }
                lastWarningTick = tick
                let context = MainActor.assumeIsolated {
                    PlaybackSession.current?.diagnosticContext ?? "state=none"
                }
                Diagnostics.shared.record(.warning, "ui.watchdog", "main-thread round trip \(ms)ms \(context)")
            } else if heartbeat {
                Diagnostics.shared.record(.info, "ui.watchdog", "heartbeat round trip \(ms)ms")
            }
        }
    }
}
#endif
