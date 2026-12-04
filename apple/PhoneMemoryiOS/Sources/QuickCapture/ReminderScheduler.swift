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
    /// The capture is durable but at least one reminder request hasn't been confirmed.
    case unconfirmed

    /// For the Live Activity and the banner; nil when there is nothing to say.
    var note: String? {
        switch self {
        case .none, .scheduled: return nil
        case .notAllowed: return "Notifications are off for Phone Memory, so the reminder won't alert you."
        case .needsPermission: return "Open Phone Memory once to allow reminder alerts."
        case .unconfirmed: return "Reminder alerts aren't confirmed yet."
        }
    }
}

/// The parts of the notification center reminders use, so a test can see what would be scheduled.
@MainActor
protocol ReminderRequestCenter: AnyObject {
    func settings() async -> (authorization: UNAuthorizationStatus, timeSensitive: UNNotificationSetting)
    func requestAuthorization() async -> Bool
    func add(_ request: UNNotificationRequest) async throws
    func pendingNotificationRequests() async -> [UNNotificationRequest]
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

/// iOS's notification center.
@MainActor
final class SystemReminderNotificationCenter: ReminderRequestCenter {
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
/// `ReminderSync` decides what is pending, so the latest edit wins over anything still waiting for iOS.
@MainActor
final class ReminderScheduler: ObservableObject {
    nonisolated static let itemIdKey = "pmItemId"
    fileprivate static let signatureKey = "pmSignature"
    /// Leads the stored signature. A new version when the notification's content changes makes the reconcile
    /// replace reminders still pending from an earlier build; v2 made them Time Sensitive.
    private static let contentVersion = "v2|"

    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined {
        didSet {
            sync.alertsAllowed = [.authorized, .provisional, .ephemeral].contains(authorization)
            if authorization != oldValue { onAuthorizationChange(authorization) }
        }
    }
    var onAuthorizationChange: @MainActor (UNAuthorizationStatus) -> Void = { _ in }
    /// Phone Memory's "Time Sensitive Notifications" switch in Settings, as of the last refresh. Shown in
    /// Capture settings only; reminders are scheduled the same way whatever it says.
    @Published private(set) var timeSensitive: UNNotificationSetting = .notSupported
    /// Items whose notification must stay even though the organizer doesn't list them yet: reminders
    /// scheduled while the iPhone was locked, before their capture is filed at unlock (spec: Locked capture).
    var protectedItemIds: @MainActor () -> Set<UUID> {
        get { sync.protectedItemIds }
        set { sync.protectedItemIds = newValue }
    }
    private let center: any ReminderRequestCenter
    private let sync: ReminderSync
    private let confirmationWait: Duration
    private var isCommittingCapture = false

    init(center: any ReminderRequestCenter = SystemReminderNotificationCenter(), confirmationWait: Duration = .seconds(3)) {
        self.center = center
        self.confirmationWait = confirmationWait
        let adapter = ReminderCenterAdapter(center: center)
        sync = ReminderSync(center: adapter, contentVersion: Self.contentVersion)
        adapter.onStatus = { [weak self] status in
            self?.authorization = status
        }
    }

    /// The commit notifies the organizer's observers synchronously. Publish its plan, but leave
    /// its immediate adds to the filing below instead of starting two requests for the same items.
    func committingCapture<T>(_ commit: () -> T) -> T {
        isCommittingCapture = true
        defer { isCommittingCapture = false }
        return commit()
    }

    /// Schedules the reminders of a capture that was just filed, right away (also while the iPhone is
    /// locked), rather than waiting for the debounced reconcile, which may not run before iOS suspends
    /// the app. Uses the same identifiers and signatures as the reconcile, so nothing is scheduled twice.
    /// `stillWanted` and the latest organized list are checked just before each notification is added
    /// and again once iOS has it, so one whose item was deleted, forgotten or had its time cleared while
    /// this waited for iOS isn't left scheduled. Only `protectedItemIds` may be scheduled unlisted.
    /// Once the items are on disk (filed or sealed), bound only the wait for confirmation. The
    /// scheduling task continues with those same checks if iOS answers after the deadline.
    func scheduleForDurableCapture(
        _ items: [OrganizedItem],
        canAskPermission: Bool,
        stillWanted: @escaping @MainActor (UUID) -> Bool = { _ in true }
    ) async -> ReminderScheduleOutcome {
        let (replies, reply) = AsyncStream<ReminderScheduleOutcome>.makeStream()
        let timeout = Task {
            try await Task.sleep(for: confirmationWait)
            reply.finish()
        }
        defer { timeout.cancel() }
        Task {
            let result = await sync.scheduleNow(items, canAskPermission: canAskPermission, stillWanted: stillWanted)
            switch result {
            case .nothingDue: reply.yield(.none)
            case .scheduled(let count): reply.yield(.scheduled(count))
            case .notAllowed: reply.yield(.notAllowed)
            case .needsPermission: reply.yield(.needsPermission)
            case .unconfirmed: reply.yield(.unconfirmed)
            }
            reply.finish()
        }
        for await outcome in replies { return outcome }
        return .unconfirmed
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
        sync.update(items: items, canAskPermission: canAskPermission, addChangesImmediately: !isCommittingCapture)
    }

    /// Runs the reconcile now instead of after the debounce (the app is going to the background), once
    /// any notification still on its way to iOS has arrived.
    func reconcileNow(items: [OrganizedItem]) async {
        await sync.drain(items: items)
    }

    fileprivate static func request(for reminder: ReminderNotification) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Reminder"
        content.body = reminder.title
        content.sound = .default
        content.threadIdentifier = "pm.reminders"
        // Breaks through a Focus and the scheduled summary. When Time Sensitive is off for Phone Memory in
        // Settings, or the build lacks the entitlement, iOS delivers it as an ordinary notification, so
        // nothing here depends on that setting.
        content.interruptionLevel = .timeSensitive
        content.userInfo = [itemIdKey: reminder.itemId.uuidString, signatureKey: reminder.signature]
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: reminder.fireDate)
        return UNNotificationRequest(
            identifier: reminder.identifier,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }
}

/// The notification center `ReminderSync` works against.
@MainActor
private final class ReminderCenterAdapter: MemoryCore.ReminderNotificationCenter {
    var onStatus: @MainActor (UNAuthorizationStatus) -> Void = { _ in }
    private let center: any ReminderRequestCenter

    init(center: any ReminderRequestCenter) {
        self.center = center
    }

    func permission() async -> ReminderAlertPermission {
        let status = await center.settings().authorization
        onStatus(status)
        switch status {
        case .authorized, .provisional, .ephemeral: return .allowed
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    func requestPermission() async {
        _ = await center.requestAuthorization()
    }

    func pendingReminders() async -> [String: String] {
        var existing: [String: String] = [:]
        for request in await center.pendingNotificationRequests() where request.identifier.hasPrefix(ReminderSync.identifierPrefix) {
            existing[request.identifier] = request.content.userInfo[ReminderScheduler.signatureKey] as? String ?? ""
        }
        return existing
    }

    func add(_ reminder: ReminderNotification) async throws {
        try await center.add(ReminderScheduler.request(for: reminder))
    }

    func removePending(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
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
