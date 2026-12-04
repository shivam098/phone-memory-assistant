import Foundation
import XCTest
@testable import MemoryCore

/// Holds `permission()` and `add` until the test lets them finish, like iOS answering late. A remove
/// takes effect at once; an add lands only when it finishes.
@MainActor
private final class SuspendedNotificationCenter: ReminderNotificationCenter {
    var pending: [String: ReminderNotification] = [:]
    var answer: ReminderAlertPermission = .allowed
    var holdNextPermission = false
    var holdAdds = false
    private(set) var heldPermissions: [CheckedContinuation<Void, Never>] = []
    private(set) var heldAdds: [(ReminderNotification, CheckedContinuation<Void, Never>)] = []
    private(set) var adds = 0

    func permission() async -> ReminderAlertPermission {
        if holdNextPermission {
            holdNextPermission = false
            await withCheckedContinuation { heldPermissions.append($0) }
        }
        return answer
    }

    func requestPermission() async {}

    func pendingReminders() async -> [String: String] {
        pending.mapValues(\.signature)
    }

    func add(_ reminder: ReminderNotification) async throws {
        adds += 1
        if holdAdds {
            await withCheckedContinuation { heldAdds.append((reminder, $0)) }
        }
        pending[reminder.identifier] = reminder
    }

    func removePending(_ identifiers: [String]) {
        for id in identifiers { pending[id] = nil }
    }

    func finishPermission() {
        heldPermissions.removeFirst().resume()
    }

    func finishAdd(at index: Int = 0) {
        heldAdds.remove(at: index).1.resume()
    }
}

@MainActor
final class ReminderSyncTests: XCTestCase {
    private let version = "v2|"

    private func makeSync(_ center: SuspendedNotificationCenter, debounce: Duration = .seconds(60)) -> ReminderSync {
        ReminderSync(center: center, contentVersion: version, debounce: debounce, clock: { OrganizerFixture.now })
    }

    private func reminder(_ title: String, at hour: Int, _ minute: Int = 0, id: UUID = UUID()) -> OrganizedItem {
        OrganizedItem(
            id: id, kind: .reminder, title: title,
            remindAt: OrganizerFixture.date(2025, 3, 12, hour, minute), createdAt: OrganizerFixture.now
        )
    }

    private func key(_ item: OrganizedItem) -> String {
        ReminderSync.identifierPrefix + item.id.uuidString
    }

    private var drained = false

    private func waitUntil(_ condition: () -> Bool) async throws {
        var waited = 0
        while !condition(), waited < 2000 {
            try await Task.sleep(for: .milliseconds(1))
            waited += 1
        }
        XCTAssertTrue(condition(), "timed out")
    }

    /// Long enough for anything still running to reach the notification center.
    private func letStaleWorkRun() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    func testAReconcileThatWasWaitingForIOSCannotBringBackADeletedReminder() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center, debounce: .milliseconds(1))
        let stretch = reminder("Stretch", at: 18)
        let water = reminder("Drink water", at: 19)
        await sync.drain(items: [stretch, water])
        XCTAssertEqual(Set(center.pending.keys), [key(stretch), key(water)])

        center.holdNextPermission = true
        sync.update(items: [stretch, water], canAskPermission: false)
        try await waitUntil { center.heldPermissions.count == 1 }
        sync.update(items: [water], canAskPermission: false)
        await sync.drain(items: [water])
        XCTAssertEqual(Set(center.pending.keys), [key(water)])

        center.finishPermission()
        try await letStaleWorkRun()
        XCTAssertEqual(Set(center.pending.keys), [key(water)], "Stretch stays deleted")
    }

    func testLeavingTheAppWaitsForAnAddThatRacedADelete() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let stretch = reminder("Stretch", at: 18)
        await sync.drain(items: [])
        sync.update(items: [], canAskPermission: false)

        center.holdAdds = true
        sync.update(items: [stretch], canAskPermission: false)
        try await waitUntil { center.heldAdds.count == 1 }
        sync.update(items: [], canAskPermission: false)
        drained = false
        let drain = Task {
            await sync.drain(items: [])
            self.drained = true
        }
        try await letStaleWorkRun()
        XCTAssertFalse(drained, "the app isn't suspended while an add is still on its way")

        center.finishAdd()
        await drain.value
        XCTAssertTrue(center.pending.isEmpty)
        try await letStaleWorkRun()
        XCTAssertTrue(center.pending.isEmpty)
    }

    func testTheLatestTimeWinsWhenAnOlderAddLandsLast() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let id = UUID()
        await sync.drain(items: [])
        sync.update(items: [], canAskPermission: false)

        center.holdAdds = true
        sync.update(items: [reminder("Stretch", at: 18, id: id)], canAskPermission: false)
        try await waitUntil { center.heldAdds.count == 1 }
        sync.update(items: [reminder("Stretch", at: 18, 30, id: id)], canAskPermission: false)
        try await waitUntil { center.heldAdds.count == 2 }
        center.holdAdds = false
        let latest = OrganizerFixture.date(2025, 3, 12, 18, 30)
        center.finishAdd(at: 1)
        try await waitUntil { center.pending.values.first?.fireDate == latest }
        center.finishAdd(at: 0)
        try await waitUntil { center.adds == 3 }
        try await letStaleWorkRun()
        XCTAssertEqual(center.pending.values.map(\.fireDate), [latest])
    }

    func testClearingTheTimeWhileAFiledCaptureWaitsForSettingsLeavesNoAlert() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let stretch = reminder("Stretch", at: 18)
        var cleared = stretch
        cleared.remindAt = nil
        await sync.drain(items: [])
        sync.update(items: [stretch], canAskPermission: false)

        center.holdNextPermission = true
        let filing = Task { await sync.scheduleNow([stretch], canAskPermission: false) }
        try await waitUntil { center.heldPermissions.count == 1 }
        sync.update(items: [cleared], canAskPermission: false)
        await sync.drain(items: [cleared])
        XCTAssertTrue(center.pending.isEmpty)

        center.finishPermission()
        let outcome = await filing.value
        XCTAssertEqual(outcome, .scheduled(0), "the item is still a reminder, but it has no time")
        try await letStaleWorkRun()
        XCTAssertTrue(center.pending.isEmpty)
    }

    func testClearingTheTimeWhileAFiledCaptureAddIsOnItsWayRemovesIt() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let stretch = reminder("Stretch", at: 18)
        var cleared = stretch
        cleared.remindAt = nil
        await sync.drain(items: [])
        sync.update(items: [stretch], canAskPermission: false)
        try await waitUntil { center.pending[key(stretch)] != nil }

        center.holdAdds = true
        let filing = Task { await sync.scheduleNow([stretch], canAskPermission: false) }
        try await waitUntil { center.heldAdds.count == 1 }
        sync.update(items: [cleared], canAskPermission: false)
        center.holdAdds = false
        let drain = Task { await sync.drain(items: [cleared]) }
        try await letStaleWorkRun()
        XCTAssertTrue(center.pending.isEmpty)

        center.finishAdd()
        await drain.value
        let outcome = await filing.value
        XCTAssertEqual(outcome, .scheduled(0))
        try await letStaleWorkRun()
        XCTAssertTrue(center.pending.isEmpty)
    }

    func testOnlyAReminderOwnedByACaptureWaitingForUnlockIsScheduledWithoutBeingListed() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let owned = reminder("Call mom", at: 18)
        let unowned = reminder("Stretch", at: 19)
        sync.protectedItemIds = { [owned.id] }
        await sync.drain(items: [])

        center.holdNextPermission = true
        let filing = Task { await sync.scheduleNow([owned, unowned], canAskPermission: false) }
        try await waitUntil { center.heldPermissions.count == 1 }
        await sync.drain(items: [])
        center.finishPermission()
        let outcome = await filing.value
        XCTAssertEqual(outcome, .scheduled(1))
        await sync.drain(items: [])
        XCTAssertEqual(Set(center.pending.keys), [key(owned)], "the locked capture's reminder keeps its alert")
    }

    func testRescheduledWhileAFiledCaptureWaitsForSettingsKeepsTheNewTime() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let filed = reminder("Stretch", at: 19)
        var edited = filed
        edited.remindAt = OrganizerFixture.date(2025, 3, 12, 19, 30)
        await sync.drain(items: [])
        sync.update(items: [filed], canAskPermission: false)

        center.holdNextPermission = true
        let filing = Task { await sync.scheduleNow([filed], canAskPermission: false) }
        try await waitUntil { center.heldPermissions.count == 1 }
        sync.update(items: [edited], canAskPermission: false)
        await sync.drain(items: [edited])
        center.finishPermission()
        let outcome = await filing.value
        XCTAssertEqual(outcome, .scheduled(0), "the capture's older time isn't sent")
        try await letStaleWorkRun()
        XCTAssertEqual(center.pending.values.map(\.fireDate), [edited.remindAt])
    }

    func testRemindersFromAnEarlierBuildAreReplacedOnceSoTheyBecomeTimeSensitive() async throws {
        let center = SuspendedNotificationCenter()
        let sync = makeSync(center)
        let stretch = reminder("Stretch", at: 18)
        let legacy = try XCTUnwrap(ReminderPlan.signature(of: stretch))
        center.pending[key(stretch)] = ReminderNotification(
            itemId: stretch.id, identifier: key(stretch), signature: legacy,
            title: stretch.title, fireDate: try XCTUnwrap(stretch.remindAt)
        )

        await sync.drain(items: [stretch])
        XCTAssertEqual(center.pending[key(stretch)]?.signature, version + legacy)
        XCTAssertEqual(center.adds, 1)
        await sync.drain(items: [stretch])
        XCTAssertEqual(center.adds, 1, "nothing is replaced twice")
    }
}
