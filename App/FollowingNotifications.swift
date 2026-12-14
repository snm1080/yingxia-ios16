#if os(iOS)
import Foundation
import UserNotifications
import Perception
import TVCore

/// iOS delivers the future requests already submitted to the system. Schedule refresh is
/// foreground driven; no periodic background execution or source availability is promised.
@MainActor @Perceptible final class FollowingNotifications {
    static let shared = FollowingNotifications()
    private static let prefix = FollowingReminder.prefix
    private let center = UNUserNotificationCenter.current()
    private var latest: [FollowedShow] = []
    private var revision = UUID()
    private var runner: Task<Void, Never>?
    private var knownIdentifiers = Set<String>()
    private(set) var lastError: String?

    /// Called exclusively by the user's explicit switch action.
    func requestPermission() async -> Bool {
        let status = UNAuthorizationStatus(rawValue: await Self.authorizationRawValue()) ?? .denied
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined:
            let result = await Self.requestAuthorization()
            if result.failed { lastError = "无法申请通知权限，请稍后重试。" }
            return result.allowed
        default: return false
        }
    }

    /// Coalesces application-wide changes. A stale refresh cannot reinstall removed reminders.
    func reconcile(shows: [FollowedShow]) async {
        latest = shows; revision = UUID()
        let obsolete = knownIdentifiers.filter { !eligible($0, shows: shows) }
        if !obsolete.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: Array(obsolete))
            center.removeDeliveredNotifications(withIdentifiers: Array(obsolete))
            knownIdentifiers.subtract(obsolete)
        }
        if let runner { await runner.value; return }
        let task = Task { @MainActor in
            while true {
                let generation = self.revision
                await self.apply(shows: self.latest, generation: generation)
                if generation == self.revision { self.runner = nil; return }
            }
        }
        runner = task
        await task.value
    }

    private func eligible(_ identifier: String, shows: [FollowedShow]) -> Bool {
        guard identifier.hasPrefix(Self.prefix) else { return false }
        let values = identifier.dropFirst(Self.prefix.count).split(separator: ".").compactMap { Int($0) }
        guard values.count == 3, let show = shows.first(where: { $0.tmdbID == values[0] }), show.reminderEnabled else { return false }
        return (show.seasonNumber == nil || show.seasonNumber == values[1]) && !show.hasWatched(season: values[1], episode: values[2])
    }

    private func apply(shows: [FollowedShow], generation: UUID) async {
        let pending = await Self.pendingRequests()
        let delivered = await Self.deliveredIdentifiers()
        guard revision == generation else { return }
        let ours = pending.filter { $0.identifier.hasPrefix(Self.prefix) }
        knownIdentifiers.formUnion(ours.map(\.identifier))
        knownIdentifiers.formUnion(delivered.filter { $0.hasPrefix(Self.prefix) })
        let removed = knownIdentifiers.filter { !eligible($0, shows: shows) }
        center.removePendingNotificationRequests(withIdentifiers: Array(removed))
        center.removeDeliveredNotifications(withIdentifiers: Array(removed))
        knownIdentifiers.subtract(removed)

        let status = UNAuthorizationStatus(rawValue: await Self.authorizationRawValue()) ?? .denied
        guard revision == generation else { return }
        guard [.authorized, .provisional, .ephemeral].contains(status) else {
            center.removePendingNotificationRequests(withIdentifiers: Array(knownIdentifiers))
            lastError = shows.contains(where: \.reminderEnabled) ? "系统通知权限尚未开启，播出提醒暂时无法送达。" : nil
            knownIdentifiers = []; return
        }
        let enabled = shows.filter(\.reminderEnabled)
        let schedules = await AirSchedules.shared.schedules(enabled)
        guard revision == generation else { return }
        // iOS permits 64 pending requests per application. Leave room for other features.
        let capacity = max(0, min(48, 64 - (pending.count - ours.count)))
        let plans = FollowingReminder.planned(shows: enabled, schedules: schedules, limit: capacity)
        let desired = Set(plans.map(\.id))
        let obsolete = knownIdentifiers.subtracting(desired)
        center.removePendingNotificationRequests(withIdentifiers: Array(obsolete))
        center.removeDeliveredNotifications(withIdentifiers: Array(obsolete))
        knownIdentifiers.subtract(obsolete)
        lastError = nil
        for plan in plans {
            guard revision == generation else { return }
            let content = UNMutableNotificationContent()
            content.title = "追剧提醒 · " + plan.showName
            content.body = "第 \(plan.season) 季 · 第 \(plan.episode) 集计划今天播出"
            content.sound = .default
            content.userInfo = ["followingTMDBID": plan.showID, "season": plan.season, "episode": plan.episode]
            var components = AirDate.calendar().dateComponents([.year, .month, .day, .hour, .minute], from: plan.date)
            components.calendar = AirDate.calendar(); components.timeZone = .current
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            if let existing = ours.first(where: { $0.identifier == plan.id }),
               existing.dateComponents == trigger.dateComponents, existing.title == content.title,
               existing.body == content.body { knownIdentifiers.insert(plan.id); continue }
            center.removeDeliveredNotifications(withIdentifiers: [plan.id])
            let request = UNNotificationRequest(identifier: plan.id, content: content, trigger: trigger)
            let added = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // UserNotifications calls back on its own queue. The SDK does not mark
                // this closure Sendable, so make that explicit to avoid inheriting
                // MainActor and trapping before the continuation can resume.
                center.add(request, withCompletionHandler: { @Sendable error in
                    continuation.resume(returning: error == nil)
                })
            }
            if added {
                knownIdentifiers.insert(plan.id)
                // A disable/unfollow can arrive while UNUserNotificationCenter awaits its reply.
                if revision != generation, !eligible(plan.id, shows: latest) {
                    center.removePendingNotificationRequests(withIdentifiers: [plan.id])
                    knownIdentifiers.remove(plan.id)
                }
            } else { lastError = "部分播出提醒暂未安排成功，下次打开应用会重试。" }
        }
    }

    // The iOS 18.1 SDK's notification objects are not Sendable. Copy just their immutable
    // values inside the callback; no system object crosses the MainActor boundary.
    private struct PendingRequest: Sendable {
        let identifier: String
        let title: String
        let body: String
        let dateComponents: DateComponents?
    }
    private struct AuthorizationResult: Sendable {
        let allowed: Bool
        let failed: Bool
    }
    private nonisolated static func requestAuthorization() async -> AuthorizationResult {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound], completionHandler: { allowed, error in
                continuation.resume(returning: AuthorizationResult(allowed: allowed, failed: error != nil))
            })
        }
    }
    private nonisolated static func authorizationRawValue() async -> Int {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { value in
                continuation.resume(returning: value.authorizationStatus.rawValue)
            }
        }
    }
    private nonisolated static func pendingRequests() async -> [PendingRequest] {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getPendingNotificationRequests { values in
                continuation.resume(returning: values.map {
                    PendingRequest(identifier: $0.identifier, title: $0.content.title, body: $0.content.body,
                                   dateComponents: ($0.trigger as? UNCalendarNotificationTrigger)?.dateComponents)
                })
            }
        }
    }
    private nonisolated static func deliveredIdentifiers() async -> [String] {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getDeliveredNotifications { values in
                continuation.resume(returning: values.map { $0.request.identifier })
            }
        }
    }
}
#endif
