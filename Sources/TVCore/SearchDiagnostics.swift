import Foundation

/// Search can end the process before a source returns. Keep its last admission/progress
/// and process footprint in the existing bounded, asynchronously persisted diagnostics.
/// No keyword, source name, URL, request header or response payload enters these records.
final class SearchRunDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private let run = String(UUID().uuidString.prefix(8))
    private let total: Int
    private let identities: [String: String]
    private var active: [String: String] = [:]
    private var completedCount = 0
    private var failureCount = 0
    private var lastSample = ContinuousClock.now
    private var pendingSample: UUID?
    private var lastStage = "begin"
    private var lastSource = "-"

    init(sites: [Site]) {
        total = sites.count
        identities = Dictionary(sites.enumerated().map { index, site in
            (site.id, "\(index + 1)/\(PluginChecksum.sha256(Data(site.id.utf8)).prefix(12))")
        }, uniquingKeysWith: { first, _ in first })
        sample(stage: "begin", source: "-", force: true)
    }

    func started(_ site: Site, lane: String) {
        lock.withLock {
            let identity = identities[site.id] ?? "-"
            active[site.id] = identity + ":" + lane
            sample(stage: "source-start", source: identity)
        }
    }

    func completed(_ site: Site, failed: Bool) {
        lock.withLock {
            active.removeValue(forKey: site.id)
            completedCount += 1
            if failed { failureCount += 1 }
            sample(stage: failed ? "source-failed" : "source-complete", source: identities[site.id] ?? "-")
        }
    }

    func finish(cancelled: Bool) {
        lock.withLock { sample(stage: cancelled ? "cancelled" : "finished", source: "-", force: true) }
    }

    /// Source bursts only update counters. Memory sampling and diagnostic production
    /// happen at most once per second, plus one start and one final snapshot per run.
    private func sample(stage: String, source: String, force: Bool = false) {
        let now = ContinuousClock.now
        lastStage = stage; lastSource = source
        guard force || lastSample.duration(to: now) >= .seconds(1) else {
            // Persist the latest active-source set even when every admitted source
            // stalls and produces no more callbacks. Coalesce the entire burst.
            if pendingSample == nil {
                let ticket = UUID()
                pendingSample = ticket
                let remaining = now.duration(to: lastSample + .seconds(1)).components
                let delay = max(0, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        guard self.pendingSample == ticket else { return }
                        self.sample(stage: self.lastStage, source: self.lastSource, force: true)
                    }
                }
            }
            return
        }
        pendingSample = nil
        lastSample = now
        let memory = ErrorReports.memory()
        let footprint = memory.footprint.map(String.init) ?? "-"
        let available = memory.available.map(String.init) ?? "-"
        let pending = active.values.sorted().prefix(30).joined(separator: ",")
        Diagnostics.shared.record(.info, "search.context",
            "run=\(run) stage=\(stage) total=\(total) completed=\(completedCount) failed=\(failureCount) "
            + "active=\(active.count) source=\(source) footprintMiB=\(footprint) availableMiB=\(available) pending=[\(pending)]")
    }
}
