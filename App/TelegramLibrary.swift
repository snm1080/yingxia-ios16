import Foundation
import Perception
import TVCore

@MainActor @Perceptible final class TelegramLibrary {
    static let shared = TelegramLibrary()
    private let defaults: UserDefaults
    private var settings = TelegramChannelSettings()
    private(set) var loadError: String?
    private(set) var migrating = false
    private(set) var migrationGeneration = UUID()
    private(set) var accountRevision = UUID()
    var records: [TelegramChannelRecord] { settings.records }
    var revision: String { records.map { $0.id + "|" + $0.title }.joined(separator: "\n") }
    init(defaults: UserDefaults = .standard) { self.defaults = defaults; reload() }

    /// Close persistence synchronously, before backup restoration can suspend or replace defaults.
    func prepareForBackupMigration() {
        migrating = true
        migrationGeneration = UUID()
    }
    func accepts(_ generation: UUID) -> Bool { !migrating && migrationGeneration == generation }
    func accountChanged() { accountRevision = UUID(); TelegramAccount.invalidateRevision() }
    func reload() {
        accountChanged()
        migrating = true
        migrationGeneration = UUID()
        do {
            settings = try .load(defaults: defaults)
            loadError = nil
            migrating = false
        } catch { loadError = "TG 频道数据无法读取，请从备份恢复。" }
    }
    func channels(selected: String?) -> [TelegramChannelRecord] { settings.channels(selected: selected) }
    func save(username: String, actualTitle: String, customName: String, generation: UUID) throws {
        try update(generation: generation) { try $0.upsert(username: username, actualTitle: actualTitle, customName: customName) }
    }
    func rename(_ record: TelegramChannelRecord, name: String, generation: UUID) throws {
        guard records.contains(where: { $0.id == record.id }) else { throw CancellationError() }
        try update(generation: generation) { $0.rename(record.id, name: name) }
    }
    func updateActualTitle(_ id: String, title: String, generation: UUID) {
        guard accepts(generation), let record = records.first(where: { $0.id == id }), record.actualTitle != title else { return }
        try? update(generation: generation) { $0.updateTitle(id, title: title) }
    }
    func saveAccount(peerID: String, username: String, title: String, generation: UUID) throws {
        try update(generation: generation) { try $0.upsertAccount(peerID: peerID, username: username, actualTitle: title) }
    }
    func remove(_ id: String) throws { try update { $0.remove(id) } }
    func move(_ id: String, onto target: String) throws { try update { $0.move(id, onto: target) } }
    private func update(generation: UUID? = nil, _ change: (inout TelegramChannelSettings) throws -> Void) throws {
        guard !migrating, generation.map(accepts) ?? true else { throw CancellationError() }
        guard loadError == nil else { throw CocoaError(.coderReadCorrupt) }
        var next = settings
        try change(&next)
        try next.save(defaults: defaults)
        settings = next
    }
}
