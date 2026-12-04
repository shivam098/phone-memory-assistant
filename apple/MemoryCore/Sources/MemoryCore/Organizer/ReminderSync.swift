import Foundation

/// A reminder's notification as the notification center holds it.
public struct ReminderNotification: Equatable, Sendable {
    public let itemId: UUID
    public let identifier: String
    /// The content version, time and title; a different signature replaces the pending notification.
    public let signature: String
    public let title: String
    public let fireDate: Date
}

public enum ReminderAlertPermission: Equatable, Sendable {
    case notDetermined, allowed, denied
}

/// What happened to the reminders of a capture that was just filed.
public enum ReminderScheduleResult: Equatable, Sendable {
    case nothingDue
    case scheduled(Int)
    case notAllowed
    case needsPermission
    /// At least one still-wanted request wasn't accepted.
    case unconfirmed
}

/// The parts of the notification center reminders use: `UNUserNotificationCenter` in the app, a double in tests.
@MainActor
public protocol ReminderNotificationCenter: AnyObject {
    func permission() async -> ReminderAlertPermission
    func requestPermission() async
    /// Identifier → signature of the pending reminder notifications.
    func pendingReminders() async -> [String: String]
    func add(_ reminder: ReminderNotification) async throws
    func removePending(_ identifiers: [String])
}

/// Keeps pending reminder notifications in step with the organizer (spec: Items and reminders). The
/// latest plan always wins: every add is checked against it just before it is sent and again once iOS has
/// it, so a reconcile or add that was waiting for iOS can't bring back a deleted reminder or an old time,
/// and `drain` returns only once nothing is still on its way.
@MainActor
public final class ReminderSync {
    public static let identifierPrefix = "pm.reminder."

    /// Items whose notification must stay although the organizer doesn't list them yet: reminders
    /// scheduled while the iPhone was locked and still owned by their pending capture, until it is filed at
    /// unlock (spec: Locked capture). The only reminders added without the latest plan listing them.
    public var protectedItemIds: @MainActor () -> Set<UUID> = { [] }
    /// Whether iOS allowed alerts the last time it was asked; the app also sets it when it refreshes the permission.
    public var alertsAllowed = false

    private let center: any ReminderNotificationCenter
    private let contentVersion: String
    private let debounce: Duration
    private let clock: @MainActor () -> Date
    /// Item id → the notification the latest change asked for. Nil until the first change after launch.
    private var plan: [UUID: ReminderNotification]?
    /// Bumped by every change of plan, and `latestRun` by every reconcile, so a reconcile that was
    /// waiting for iOS stops once either moves on.
    private var planVersion = 0
    private var latestRun = 0
    private var reconcileTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var addsInFlight = 0
    private var addsSettled: [CheckedContinuation<Void, Never>] = []

    public init(
        center: any ReminderNotificationCenter,
        contentVersion: String,
        debounce: Duration = .milliseconds(400),
        clock: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.center = center
        self.contentVersion = contentVersion
        self.debounce = debounce
        self.clock = clock
    }

    /// Called after every organizer change. What changed is sent to iOS at once: the notification of a
    /// reminder completed, deleted or refiled is removed, and a new or rescheduled one is added (when
    /// alerts are allowed). A debounced full reconcile follows.
    /// A capture commit sends its own immediate adds; removals and the full reconcile still apply.
    public func update(items: [OrganizedItem], canAskPermission: Bool, addChangesImmediately: Bool = true) {
        replacePlan(with: items, addChangesImmediately: addChangesImmediately)
        reconcileTask?.cancel()
        let delay = debounce
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            _ = await reconcile(canAskPermission: canAskPermission)
        }
    }

    /// Brings iOS in line with `items` before the app is suspended: waits for adds still on their way,
    /// then reconciles, again if the plan changed meanwhile.
    public func drain(items: [OrganizedItem]) async {
        replacePlan(with: items)
        reconcileTask?.cancel()
        reconcileTask = nil
        if let running = drainTask {
            await running.value
            return
        }
        let task = Task {
            await settle()
            drainTask = nil
        }
        drainTask = task
        await task.value
    }

    /// Schedules the reminders of a capture that was just filed, right away (also while the iPhone is
    /// locked), rather than waiting for the debounced reconcile, which may not run before iOS suspends
    /// the app. Uses the same identifiers and signatures as the reconcile, so nothing is scheduled twice.
    /// A reminder is only added while `stillWanted` says so and the latest plan lists it at the same time
    /// and title (an edit made meanwhile wins; one whose time was cleared or that was deleted gets none),
    /// or while a capture still waiting for unlock owns it.
    public func scheduleNow(
        _ items: [OrganizedItem],
        canAskPermission: Bool,
        stillWanted: (UUID) -> Bool = { _ in true }
    ) async -> ReminderScheduleResult {
        let now = clock()
        let due = items.filter { $0.kind == .reminder && !$0.isDone && ($0.remindAt ?? .distantPast) > now }
        guard !due.isEmpty else { return .nothingDue }
        var permission = await center.permission()
        if permission == .notDetermined, canAskPermission {
            await center.requestPermission()
            permission = await center.permission()
        }
        alertsAllowed = permission == .allowed
        switch permission {
        case .allowed: break
        case .notDetermined: return .needsPermission
        case .denied: return .notAllowed
        }
        var scheduled = 0
        var unconfirmed = false
        for item in due {
            guard let reminder = notification(for: item) else { continue }
            switch await add(reminder, stillWanted: stillWanted) {
            case .added: scheduled += 1
            case .failed: unconfirmed = true
            case .obsolete: break
            }
        }
        return unconfirmed ? .unconfirmed : .scheduled(scheduled)
    }

    private func replacePlan(with items: [OrganizedItem], addChangesImmediately: Bool = true) {
        var next: [UUID: ReminderNotification] = [:]
        for item in ReminderPlan.wanted(items, now: clock()) {
            next[item.id] = notification(for: item)
        }
        let previous = plan
        plan = next
        planVersion += 1
        guard let previous else { return }
        let change = ReminderPlan.changes(
            from: previous.mapValues(\.signature),
            to: next.mapValues(\.signature),
            keep: protectedItemIds()
        )
        if !change.remove.isEmpty {
            center.removePending(change.remove.map(identifier))
        }
        guard alertsAllowed, addChangesImmediately else { return }
        for id in change.schedule {
            guard let reminder = next[id] else { continue }
            addsInFlight += 1
            Task {
                _ = await sendAdd(reminder, stillWanted: { _ in true })
                addFinished()
            }
        }
    }

    /// Waits for adds on their way, then reconciles until the plan stops changing.
    private func settle() async {
        for _ in 0..<5 {
            await waitForAdds()
            let version = planVersion
            let finished = await reconcile(canAskPermission: false)
            await waitForAdds()
            if finished, version == planVersion { return }
        }
    }

    /// Adds what the latest plan wants and iOS lacks, and removes what it no longer wants. Returns false
    /// when the plan changed or another reconcile started while this waited for iOS.
    private func reconcile(canAskPermission: Bool) async -> Bool {
        latestRun += 1
        let run = latestRun
        let version = planVersion
        let current = { run == self.latestRun && version == self.planVersion }
        var permission = await center.permission()
        guard current() else { return false }
        if permission == .notDetermined, !(plan?.isEmpty ?? true), canAskPermission {
            await center.requestPermission()
            permission = await center.permission()
            guard current() else { return false }
        }
        alertsAllowed = permission == .allowed
        guard permission == .allowed, let wanted = plan else { return true }
        let existing = await center.pendingReminders()
        guard current() else { return false }
        let now = clock()
        for reminder in wanted.values.sorted(by: { $0.fireDate < $1.fireDate }) where reminder.fireDate > now {
            if existing[reminder.identifier] == reminder.signature { continue }
            _ = await add(reminder, stillWanted: { _ in true })
            guard current() else { return false }
        }
        removeUnwanted(existing.keys)
        return true
    }

    private enum AddResult { case added, obsolete, failed }

    private func add(_ reminder: ReminderNotification, stillWanted: (UUID) -> Bool) async -> AddResult {
        addsInFlight += 1
        defer { addFinished() }
        return await sendAdd(reminder, stillWanted: stillWanted)
    }

    /// Sends one add if it is still wanted, then checks again once iOS has it: a reminder deleted or
    /// cleared meanwhile is removed, and one changed meanwhile gets its latest notification back.
    private func sendAdd(_ reminder: ReminderNotification, stillWanted: (UUID) -> Bool) async -> AddResult {
        guard wants(reminder, stillWanted: stillWanted) else { return .obsolete }
        do {
            try await center.add(reminder)
        } catch {
            return wants(reminder, stillWanted: stillWanted) ? .failed : .obsolete
        }
        if wants(reminder, stillWanted: stillWanted) { return .added }
        if let latest = plan?[reminder.itemId], stillWanted(reminder.itemId) {
            return await sendAdd(latest, stillWanted: stillWanted)
        }
        removeUnwanted([reminder.identifier])
        return .obsolete
    }

    /// Whether `reminder` should be pending now: its time is still ahead and the latest plan lists it
    /// with the same time and title. One the plan doesn't list was deleted, completed, refiled or had its
    /// time cleared, unless a capture waiting for unlock owns it (it isn't in the organizer yet).
    private func wants(_ reminder: ReminderNotification, stillWanted: (UUID) -> Bool) -> Bool {
        guard stillWanted(reminder.itemId), reminder.fireDate > clock() else { return false }
        if let latest = plan?[reminder.itemId] {
            return latest.signature == reminder.signature
        }
        return protectedItemIds().contains(reminder.itemId)
    }

    /// Removes the given pending identifiers that neither the latest plan nor the unlock queue wants.
    private func removeUnwanted(_ identifiers: some Sequence<String>) {
        var keep = Set(protectedItemIds().map(identifier))
        if let plan { keep.formUnion(plan.keys.map(identifier)) }
        let stale = identifiers.filter { !keep.contains($0) }
        if !stale.isEmpty { center.removePending(stale) }
    }

    private func waitForAdds() async {
        while addsInFlight > 0 {
            await withCheckedContinuation { addsSettled.append($0) }
        }
    }

    private func addFinished() {
        addsInFlight -= 1
        guard addsInFlight == 0 else { return }
        let waiting = addsSettled
        addsSettled = []
        for continuation in waiting { continuation.resume() }
    }

    private func identifier(_ id: UUID) -> String {
        Self.identifierPrefix + id.uuidString
    }

    private func notification(for item: OrganizedItem) -> ReminderNotification? {
        guard let at = item.remindAt, let signature = ReminderPlan.signature(of: item) else { return nil }
        return ReminderNotification(
            itemId: item.id,
            identifier: identifier(item.id),
            signature: contentVersion + signature,
            title: item.title,
            fireDate: at
        )
    }
}
