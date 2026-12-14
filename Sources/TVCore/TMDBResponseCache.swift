import Foundation
import CryptoKit

/// Public metadata only. A small memory LRU fronts the app's bounded, clearable disk cache.
/// Consumers share actual HTTP work, while refresh and cache deletion fence older writes.
actor TMDBResponseCache {
    static let shared = TMDBResponseCache()

    private struct Entry: Codable {
        let data: Data
        let expires: Date
        var used: Date
    }
    private struct Flight {
        let key: String
        let refresh: Bool
        let persistent: Bool
        let revision: UInt64
        let ticket: MediaCache.Ticket
        let request: URLRequest
        let config: TMDBServiceSettings
        let session: URLSession
        let lifetime: TimeInterval
        var waiters: [UUID: CheckedContinuation<Data, any Error>]
        var task: Task<Void, Never>?
    }
    private final class SessionIdentity {
        weak var session: URLSession?
        let id = UUID().uuidString
        init(_ session: URLSession) { self.session = session }
    }
    private let disk: MediaCache
    private var revision: UInt64
    private var entries: [String: Entry] = [:]
    private var bytes = 0
    private var sessions: [ObjectIdentifier: SessionIdentity] = [:]
    private var current: [String: UUID] = [:]
    private var flights: [UUID: Flight] = [:]
    private var pending: [UUID] = []
    private var active = 0

    init(disk: MediaCache = .shared) {
        self.disk = disk
        revision = disk.revision
    }

    func data(for request: URLRequest, config: TMDBServiceSettings, session: URLSession,
              refresh: Bool, lifetime: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        if revision != disk.revision {
            revision = disk.revision
            entries.removeAll(); bytes = 0
            // Existing callers can finish, but new readers must not join work from before deletion.
            current.removeAll()
        }
        let persistent = session === URLSession.shared
        let key = try key(request, config: config, session: session, persistent: persistent)
        if !refresh, let kept = read(key, persistent: persistent) { return kept }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if let id = current[key], var flight = flights[id], !refresh || flight.refresh {
                    flight.waiters[waiter] = continuation; flights[id] = flight
                } else {
                    // A manual refresh gets its own generation, including when an ordinary read is pending.
                    guard flights.count < 96 else { continuation.resume(throwing: URLError(.resourceUnavailable)); return }
                    let id = UUID()
                    flights[id] = Flight(key: key, refresh: refresh, persistent: persistent, revision: revision,
                        ticket: disk.ticket(), request: request, config: config, session: session, lifetime: lifetime,
                        waiters: [waiter: continuation])
                    current[key] = id; pending.append(id)
                    drain()
                }
            }
        } onCancel: {
            Task { await self.cancel(waiter) }
        }
    }

    private func key(_ request: URLRequest, config: TMDBServiceSettings, session: URLSession, persistent: Bool) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let configuration = try encoder.encode(config)
        var namespace = "shared"
        if !persistent {
            // Custom sessions can have distinct cookies, protocol handlers and routing policies.
            sessions = sessions.filter { $0.value.session != nil }
            let id = ObjectIdentifier(session)
            if sessions[id]?.session !== session { sessions[id] = SessionIdentity(session) }
            namespace = sessions[id]!.id
        }
        let identity = try encoder.encode(["tmdb-response-v1", namespace, config.serviceIdentity,
            configuration.base64EncodedString(), request.httpMethod ?? "GET", request.url?.absoluteString ?? "",
            request.value(forHTTPHeaderField: "Authorization") ?? ""])
        return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
    }

    private func read(_ key: String, persistent: Bool) -> Data? {
        let now = Date()
        if var entry = entries[key] {
            if entry.expires > now {
                entry.used = now; entries[key] = entry
                return entry.data
            }
            bytes -= entry.data.count; entries[key] = nil
        }
        guard persistent, let data = disk.data(for: key, kind: .metadata),
              var entry = try? JSONDecoder().decode(Entry.self, from: data), entry.expires > now else { return nil }
        entry.used = now; remember(entry, key: key)
        return entry.data
    }

    private func remember(_ entry: Entry, key: String) {
        if let old = entries.removeValue(forKey: key) { bytes -= old.data.count }
        guard entry.data.count <= 6 * 1024 * 1024 else { return }
        entries[key] = entry; bytes += entry.data.count
        while entries.count > 64 || bytes > 6 * 1024 * 1024 {
            guard let oldest = entries.min(by: { $0.value.used < $1.value.used }) else { break }
            bytes -= oldest.value.data.count; entries[oldest.key] = nil
        }
    }

    private func drain() {
        // Includes the embedded proxy route; aliases cannot multiply this metadata budget.
        while active < 6, !pending.isEmpty {
            let id = pending.removeFirst()
            guard let flight = flights[id] else { continue }
            active += 1
            flights[id]?.task = Task {
                let result: Result<Data, any Error>
                do {
                    try Task.checkCancellation()
                    let data = try await flight.config.data(for: flight.request, session: flight.session)
                    guard data.count <= 12 * 1024 * 1024,
                          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          object["success"] as? Bool != false else { throw URLError(.badServerResponse) }
                    result = .success(data)
                } catch { result = .failure(error) }
                finish(id, result: result)
            }
        }
    }

    private func finish(_ id: UUID, result: Result<Data, any Error>) {
        active -= 1
        guard let flight = flights.removeValue(forKey: id) else { drain(); return }
        if current[flight.key] == id {
            current[flight.key] = nil
            if case .success(let data) = result, flight.revision == disk.revision {
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let empty = (object?["results"] as? [Any])?.isEmpty == true
                let lifetime = empty ? min(600, flight.lifetime) : flight.lifetime
                let now = Date()
                let entry = Entry(data: data, expires: now.addingTimeInterval(lifetime), used: now)
                remember(entry, key: flight.key)
                if flight.persistent, let encoded = try? JSONEncoder().encode(entry) {
                    disk.store(encoded, for: flight.key, kind: .metadata, ttl: lifetime, ticket: flight.ticket)
                }
            }
        }
        for continuation in flight.waiters.values { continuation.resume(with: result) }
        drain()
    }

    private func cancel(_ waiter: UUID) {
        guard let id = flights.first(where: { $0.value.waiters[waiter] != nil })?.key,
              var flight = flights[id], let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if flight.waiters.isEmpty {
            if current[flight.key] == id { current[flight.key] = nil }
            if let task = flight.task {
                // Keep the active slot until the transport actually completes its cancellation.
                flights[id] = flight; task.cancel()
            } else {
                flights[id] = nil; pending.removeAll { $0 == id }
            }
        } else { flights[id] = flight }
    }
}
