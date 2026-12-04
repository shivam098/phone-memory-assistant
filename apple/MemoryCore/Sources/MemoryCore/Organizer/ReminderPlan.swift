import Foundation

/// Which reminder notifications should be pending (spec: Items and reminders): one per open reminder
/// with a time still ahead, soonest first. Each carries a signature (time and title), so a changed
/// reminder replaces its notification.
public enum ReminderPlan {
    /// iOS keeps at most 64 pending notifications per app.
    public static let maxPending = 60

    public static func wanted(_ items: [OrganizedItem], now: Date, limit: Int = maxPending) -> [OrganizedItem] {
        Array(items
            .filter { $0.kind == .reminder && !$0.isDone && ($0.remindAt ?? .distantPast) > now }
            .sorted { ($0.remindAt ?? .distantFuture) < ($1.remindAt ?? .distantFuture) }
            .prefix(limit))
    }

    public static func signature(of item: OrganizedItem) -> String? {
        item.remindAt.map { "\(Int($0.timeIntervalSince1970))|\(item.title)" }
    }

    /// Item id → signature for the notifications that should be pending.
    public static func signatures(_ items: [OrganizedItem], now: Date, limit: Int = maxPending) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for item in wanted(items, now: now, limit: limit) {
            result[item.id] = signature(of: item)
        }
        return result
    }

    /// What to change at once when the plan goes from `old` to `new`: notifications that are no longer
    /// wanted (completed, deleted, refiled or moved to the past; never one in `keep`), and reminders
    /// that are new or changed. A changed one is replaced, not removed, so it is never left without one.
    public static func changes(
        from old: [UUID: String],
        to new: [UUID: String],
        keep: Set<UUID> = []
    ) -> (remove: Set<UUID>, schedule: Set<UUID>) {
        let remove = Set(old.keys).subtracting(new.keys).subtracting(keep)
        let schedule = Set(new.compactMap { id, signature in old[id] == signature ? nil : id })
        return (remove, schedule)
    }
}
