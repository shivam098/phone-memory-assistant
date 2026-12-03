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

/// The parts of the notification center reminders use, so a test can see what would be scheduled.
@MainActor
protocol ReminderNotificationCenter: AnyObject {
    func settings() async -> (authorization: UNAuthorizationStatus, timeSensitive: UNNotificationSetting)
    func requestAuthorization() async -> Bool
    func add(_ request: UNNotificationRequest) async throws
    func pendingNotificationRequests() async -> [UNNotificationRequest]
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

/// iOS's notification center.
@MainActor
final class SystemReminderNotificationCenter: ReminderNotificationCenter {
    nonisolated init() {}

    private var center: UNUserNotificationCenter { .current() }

    func settings() async -> (authorization: UNAuthorizationStatus, timeSensitive: UNNotificationSetting) {
        let settings = await center.notificationSettings()
        return (settings.authorizationStatus, settings.timeSensitiveSetting)
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        await center.pendingNotificationRequests()
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

/// Keeps local notifications in step with reminder items (spec: Items and reminders): one notification per open
/// reminder with a time in the future. Nothing leaves the iPhone; the notification text is the
/// reminder's title, and iOS's "Show Previews" setting decides whether it appears on the Lock Screen.
/// The user asked for each reminder, so they are Time Sensitive; no other notification should be.
@MainActor
final class ReminderScheduler: ObservableObject {
    static let identifierPrefix = "pm.reminder."
    nonisolated static let itemIdKey = "pmItemId"
    private static let signatureKey = "pmSignature"
    /// Leads the stored signature. A new version when the notification's content changes makes `reconcile`
    /// replace reminders still pending from an earlier build; v2 made them Time Sensitive.
    private static let contentVersion = "v2|"

    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined {
        didSet {
            if authorization != oldValue { onAuthorizationChange(authorization) }
        }
    }
    var onAuthorizationChange: @MainActor (UNAuthorizationStatus) -> Void = { _ in }
    /// Phone Memory's "Time Sensitive Notifications" switch in Settings, as of the last refresh. Shown in
    /// Capture settings only; reminders are scheduled the same way whatever it says.
    @Published private(set) var timeSensitive: UNNotificationSetting = .notSupported
    private var reconcileTask: Task<Void, Never>?
    /// The notifications the last change asked for (item id → signature); the next change is applied
    /// against it at once. Nil until the first change after launch.
    private var lastPlan: [UUID: String]?
    /// Items whose notification must stay even though the organizer doesn't list them yet: reminders
    /// scheduled while the iPhone was locked, before their capture is filed at unlock (spec: Locked capture).
    var protectedItemIds: @MainActor () -> Set<UUID> = { [] }
    private let center: any ReminderNotificationCenter

    init(center: any ReminderNotificationCenter = SystemReminderNotificationCenter()) {
        self.center = center
    }

    /// Schedules the reminders of a capture that was just filed, right away (also while the iPhone is
    /// locked), rather than waiting for the debounced reconcile, which may not run before iOS suspends
    /// the app. Uses the same identifiers and signatures as `reconcile`, so nothing is scheduled twice.
    /// `stillWanted` is asked just before each notification is added, so one whose item was deleted
    /// or forgotten while this waited for iOS isn't scheduled.
    func scheduleNow(
        _ items: [OrganizedItem],
        canAskPermission: Bool,
        stillWanted: (UUID) -> Bool = { _ in true }
    ) async -> ReminderScheduleOutcome {
        let now = Date()
        let due = items.filter { $0.kind == .reminder && !$0.isDone && ($0.remindAt ?? .distantPast) > now }
        guard !due.isEmpty else { return .none }
        var status = await center.settings().authorization
        if status == .notDetermined, canAskPermission {
            _ = await center.requestAuthorization()
            status = await center.settings().authorization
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
            guard stillWanted(item.id), let request = Self.request(for: item) else { continue }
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
        let settings = await center.settings()
        authorization = settings.authorization
        timeSensitive = settings.timeSensitive
    }

    /// Asks for permission (only from a visible screen, after the user has a reminder).
    func requestAuthorization() async -> Bool {
        let granted = await center.requestAuthorization()
        await refreshAuthorization()
        return granted
    }

    /// Called after every organizer change. What changed is sent to iOS at once: the notification of a
    /// reminder completed, deleted or refiled is removed, and a new or rescheduled one is added (when
    /// alerts are allowed), so leaving the app right after an edit leaves no stale alert. A debounced
    /// full reconcile follows; `reconcileNow` runs it before the app is suspended.
    func scheduleReconcile(items: [OrganizedItem], canAskPermission: Bool) {
        applyChangesNow(items)
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.reconcile(items: items, canAskPermission: canAskPermission)
        }
    }

    /// Runs the reconcile now instead of after the debounce (the app is going to the background).
    func reconcileNow(items: [OrganizedItem]) async {
        reconcileTask?.cancel()
        reconcileTask = nil
        await reconcile(items: items, canAskPermission: false)
    }

    private func applyChangesNow(_ items: [OrganizedItem]) {
        let plan = ReminderPlan.signatures(items, now: Date())
        defer { lastPlan = plan }
        guard let previous = lastPlan else { return }
        let change = ReminderPlan.changes(from: previous, to: plan, keep: protectedItemIds())
        if !change.remove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: change.remove.map { Self.identifierPrefix + $0.uuidString })
        }
        guard !change.schedule.isEmpty, [.authorized, .provisional, .ephemeral].contains(authorization) else { return }
        let requests = items.filter { change.schedule.contains($0.id) }.compactMap(Self.request(for:))
        let center = center
        Task {
            for request in requests {
                try? await center.add(request)
            }
        }
    }

    func reconcile(items: [OrganizedItem], canAskPermission: Bool) async {
        let wanted = ReminderPlan.wanted(items, now: Date())

        var status = await center.settings().authorization
        if status == .notDetermined, !wanted.isEmpty, canAskPermission {
            _ = await center.requestAuthorization()
            status = await center.settings().authorization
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
        guard let at = item.remindAt, let signature = ReminderPlan.signature(of: item) else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "Reminder"
        content.body = item.title
        content.sound = .default
        content.threadIdentifier = "pm.reminders"
        // Breaks through a Focus and the scheduled summary. When Time Sensitive is off for Phone Memory in
        // Settings, or the build lacks the entitlement, iOS delivers it as an ordinary notification, so
        // nothing here depends on that setting.
        content.interruptionLevel = .timeSensitive
        content.userInfo = [itemIdKey: item.id.uuidString, signatureKey: contentVersion + signature]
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
