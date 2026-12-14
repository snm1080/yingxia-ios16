import Foundation
import TVCore

/// Disk work for the initial catalog is shared by startup and early user actions.
/// The main actor only supplies metadata and adopts a still-current result.
struct SubscriptionStartupSnapshot: Sendable {
    struct Input: Sendable {
        let entries: [SubscriptionEntry]
        let groups: [String: LocalSourceGroup]
        let directory: URL
        let legacyAddress: String?
        let legacyData: Data?
        let migratesLegacy: Bool

        func file(for entry: SubscriptionEntry) -> URL {
            directory.appending(path: "subscriptions").appending(path: entry.cacheName)
        }
    }

    struct PreparedCatalog: Sendable {
        let entries: [SubscriptionEntry]
        let groups: [String: LocalSourceGroup]
        let enabledDocuments: [Subscription]
        let merged: Subscription?
    }

    var documents: [String: Subscription] = [:]
    var inferredGroups: [String: LocalSourceGroup] = [:]
    var cloudDocument: Subscription?
    var stagedLegacyFile: URL?
    var legacyNeedsMigration = false
    private var preparedCatalog: PreparedCatalog?

    static func load(_ input: Input) -> Self {
        var snapshot = Self()
        let decoder = JSONDecoder()
        for entry in input.entries {
            guard !Task.isCancelled else { return snapshot }
            var data = try? Data(contentsOf: input.file(for: entry))
            var document = data.flatMap { try? decoder.decode(Subscription.self, from: $0) }
            if document == nil, entry.address == input.legacyAddress {
                let candidates = [(try? Data(contentsOf: input.directory.appending(path: "subscription.json"))), input.legacyData]
                for candidate in candidates {
                    if let candidate, let legacy = try? decoder.decode(Subscription.self, from: candidate) {
                        data = candidate; document = legacy
                        snapshot.legacyNeedsMigration = true
                        break
                    }
                }
            }
            snapshot.documents[entry.address] = document
            let sites = document?.sites ?? []
            snapshot.inferredGroups[entry.address] = (!sites.isEmpty && sites.allSatisfy { $0.runtime == .python })
                || URL(string: entry.address)?.pathExtension.lowercased() == "py" ? .python : .subscription
            if input.migratesLegacy, snapshot.legacyNeedsMigration, entry.address == input.legacyAddress, let data, !Task.isCancelled {
                // Write beside the destination off the main actor, then rename only
                // after Store checks that no user edit or backup replaced this entry.
                let staged = input.file(for: entry).appendingPathExtension(UUID().uuidString + ".pending")
                do {
                    try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: staged, options: .atomic)
                    snapshot.stagedLegacyFile = staged
                } catch { try? FileManager.default.removeItem(at: staged) }
            }
        }
        guard !Task.isCancelled else { return snapshot }
        snapshot.cloudDocument = (try? Data(contentsOf: input.directory.appending(path: "cloud-sources.json")))
            .flatMap { try? decoder.decode(Subscription.self, from: $0) }
            .flatMap { CloudSources.accepts($0) ? $0 : nil }
        var groups = input.groups
        for (address, group) in snapshot.inferredGroups where groups[address] == nil { groups[address] = group }
        let entries = LocalSourcePolicy.normalized(input.entries, groups: groups)
        let ordered = entries.filter { (groups[$0.address] ?? .subscription) == .subscription }
            + entries.filter { groups[$0.address] == .python }
        var enabled = ordered.filter(\.enabled).compactMap { snapshot.documents[$0.address] }
        #if os(iOS)
        enabled = enabled.map(LocalEditionPolicy.importedCatalog)
        #endif
        guard !Task.isCancelled else { return snapshot }
        snapshot.preparedCatalog = PreparedCatalog(entries: entries, groups: groups, enabledDocuments: enabled,
                                                   merged: Subscription.merge(enabled))
        return snapshot
    }

    /// The prepared merge belongs to the exact decoded documents and metadata.
    /// Any live edit or newer document forces rebuilding from the current store.
    func catalogForAdoption(entries: [SubscriptionEntry], groups: [String: LocalSourceGroup],
                            adopted: Set<String>, documentCount: Int) -> PreparedCatalog? {
        guard let preparedCatalog, preparedCatalog.entries == entries, preparedCatalog.groups == groups,
              adopted.count == documentCount, adopted == Set(documents.keys) else { return nil }
        return preparedCatalog
    }

    func discardStagedLegacyFile() {
        if let stagedLegacyFile { try? FileManager.default.removeItem(at: stagedLegacyFile) }
    }
}
