import Foundation
import TVCore

/// A migration has reloaded its local stores. Observers only replace local
/// view state; ordinary settings notifications may start remote refreshes.
enum LocalBackupReload {
    static let changed = Notification.Name("LocalBackupReloaded")
    private static let categoriesKey = "categories"

    /// A partially prepared migration may hold several independent runtime
    /// gates. Release every owner even when one reload fails, then report it.
    @MainActor static func complete(_ actions: [@MainActor () async throws -> Void]) async throws {
        var firstFailure: (any Error)?
        for action in actions {
            do { try await action() }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    @MainActor static func post(_ categories: Set<LocalBackupCategory>) {
        NotificationCenter.default.post(name: changed, object: nil,
                                        userInfo: [categoriesKey: categories.map(\.rawValue)])
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
    }

    static func includes(_ notification: Notification, _ categories: Set<LocalBackupCategory>) -> Bool {
        let restored = Set((notification.userInfo?[categoriesKey] as? [String] ?? []).compactMap(LocalBackupCategory.init(rawValue:)))
        return !restored.isDisjoint(with: categories)
    }
}
