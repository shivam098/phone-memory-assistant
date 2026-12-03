import Foundation
import MemoryCore
import UserNotifications

/// What happened to the reminders of a capture that was just filed.
enum ReminderScheduleOutcome: Equatable {
    /// No reminder with a time still ahead.
    case none
    case scheduled(Int)
    /// Notifications are off for Phone Memory.
    case notAllowed
    /// iOS hasn't asked yet, and it can only ask while the app is on screen.
    case needsPermission

    /// For the Live Activity and the banner; nil when there is nothing to say.
    var note: String? {
        switch self {
        case .none, .scheduled: return nil
        case .notAllowed: return "Notifications are off for Phone Memory, so the reminder won't alert you."
        case .needsPermission: return "Open Phone Memory once to allow reminder alerts."
        }
    }
}

/// Keeps local notifications in step with reminder items (spec: Items and reminders): one notification per open
/// reminder with a time in the future. Nothing leaves the iPhone; the notification text is the
/// reminder's title, and iOS's "Show Previews" setting decides whether it appears on the Lock Screen.
@MainActor
final class ReminderScheduler: ObservableObject {
    static let identifierPrefix = "pm.reminder."
    nonisolated static let itemIdKey = "pmItemId"
    private static let signatureKey = "pmSignature"
    /// iOS keeps at most 64 pending notifications per app.
    private static let maxPending = 60

    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined {
        didSet {
            if authorization != oldValue { onAuthorizationChange(authorization) }
        }
    }
    var onAuthorizationChange: @MainActor (UNAuthorizationStatus) -> Void = { _ in }
    private var reconcileTask: Task<Void, Never>?
    /// Items whose notification must stay even though the organizer doesn't list them yet: reminders
    /// scheduled while the iPhone was locked, before their capture is filed at unlock (spec: Locked capture).
    var protectedItemIds: @MainActor () -> Set<UUID> = { [] }

    /// Schedules the reminders of a capture that was just filed, right away (also while the iPhone is
    /// locked), rather than waiting for the debounced reconcile, which may not run before iOS suspends
    /// the app. Uses the same identifiers and signatures as `reconcile`, so nothing is scheduled twice.
    func scheduleNow(_ items: [OrganizedItem], canAskPermission: Bool) async -> ReminderScheduleOutcome {
        let now = Date()
        let due = items.filter { $0.kind == .reminder && !$0.isDone && ($0.remindAt ?? .distantPast) > now }
        guard !due.isEmpty else { return .none }
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined, canAskPermission {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            status = await center.notificationSettings().authorizationStatus
        }
        authorization = status
        switch status {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined:
            return .needsPermission
        default:
            return .notAllowed
        }
        var scheduled = 0
        for item in due {
            guard let request = Self.request(for: item) else { continue }
            do {
                try await center.add(request)
                scheduled += 1
            } catch {
                continue
            }
        }
        return .scheduled(scheduled)
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Asks for permission (only from a visible screen, after the user has a reminder).
    func requestAuthorization() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refreshAuthorization()
        return granted
    }

    /// Debounced: called after every organizer change.
    func scheduleReconcile(items: [OrganizedItem], canAskPermission: Bool) {
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.reconcile(items: items, canAskPermission: canAskPermission)
        }
    }

    func reconcile(items: [OrganizedItem], canAskPermission: Bool) async {
        let center = UNUserNotificationCenter.current()
        let now = Date()
        let wanted = items
            .filter { $0.kind == .reminder && !$0.isDone && ($0.remindAt ?? .distantPast) > now }
            .sorted { ($0.remindAt ?? .distantFuture) < ($1.remindAt ?? .distantFuture) }
            .prefix(Self.maxPending)

        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined, !wanted.isEmpty, canAskPermission {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            status = await center.notificationSettings().authorizationStatus
        }
        authorization = status
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }

        let pending = await center.pendingNotificationRequests()
        var existing: [String: String] = [:]
        for request in pending where request.identifier.hasPrefix(Self.identifierPrefix) {
            existing[request.identifier] = request.content.userInfo[Self.signatureKey] as? String ?? ""
        }
        var keep = Set(protectedItemIds().map { Self.identifierPrefix + $0.uuidString })
        for item in wanted {
            guard let request = Self.request(for: item) else { continue }
            keep.insert(request.identifier)
            if existing[request.identifier] == Self.signature(of: request) { continue }
            try? await center.add(request)
        }
        let stale = existing.keys.filter { !keep.contains($0) }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale)
        }
    }

    private static func request(for item: OrganizedItem) -> UNNotificationRequest? {
        guard let at = item.remindAt else { return nil }
        let signature = "\(Int(at.timeIntervalSince1970))|\(item.title)"
        let content = UNMutableNotificationContent()
        content.title = "Reminder"
        content.body = item.title
        content.sound = .default
        content.threadIdentifier = "pm.reminders"
        content.userInfo = [itemIdKey: item.id.uuidString, signatureKey: signature]
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
        return UNNotificationRequest(
            identifier: identifierPrefix + item.id.uuidString,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    private static func signature(of request: UNNotificationRequest) -> String {
        request.content.userInfo[signatureKey] as? String ?? ""
    }
}

/// Shows reminders while the app is open and opens the item when one is tapped.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let raw = response.notification.request.content.userInfo[ReminderScheduler.itemIdKey] as? String,
              let id = UUID(uuidString: raw) else { return }
        await MainActor.run {
            AppServices.shared.router.openItem(id)
        }
    }
}
