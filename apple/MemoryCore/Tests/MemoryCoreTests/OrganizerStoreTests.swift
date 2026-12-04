import Foundation
import XCTest
@testable import MemoryCore

@MainActor
final class OrganizerStoreTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() async throws {
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        directories = []
        try await super.tearDown()
    }

    private func makeDirectory() -> URL {
        let dir = OrganizerFixture.scratchDirectory("organizer")
        directories.append(dir)
        return dir
    }

    private func makeStore(_ dir: URL, keys: KeyMaterialStore, saveDelay: TimeInterval = 0) -> OrganizerStore {
        OrganizerStore(directory: dir, keyStore: keys, saveDelay: saveDelay, clock: { OrganizerFixture.now })
    }

    private func decryptFile(_ store: OrganizerStore, keys: KeyMaterialStore) throws -> OrganizerDocument {
        let key = try XCTUnwrap(try keys.loadKey(account: OrganizerStore.keyAccount, tier: .vaultUnlockedOnly))
        let raw = try Data(contentsOf: store.fileURL)
        let plain = try AesGcmBox.open(raw, keyData: key, aad: Data("organizer-v1".utf8))
        return try JSONDecoder().decode(OrganizerDocument.self, from: plain)
    }

    private func spokenSource(_ text: String) -> Source {
        Source.quickCapture(createdAt: OrganizerFixture.now, text: text, producer: "test-asr", durationMs: 3000)
    }

    private func record(for source: Source) -> CaptureRecord {
        CaptureRecord(
            sourceId: source.id,
            createdAt: OrganizerFixture.now,
            durationMs: 3000,
            localeIdentifier: "en-IN",
            speechEngine: "Test",
            mode: .organize,
            trigger: "Test",
            organizer: nil,
            organizerReason: "Rules only"
        )
    }

    func testFirstLoadSeedsListsAndWritesAnEncryptedFile() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys)
        store.load()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.lists.map(\.title), ["Inbox", "Personal", "Work", "Groceries"])
        XCTAssertTrue(store.document.items.isEmpty, "no sample tasks")
        XCTAssertEqual(try decryptFile(store, keys: keys), store.document)
    }

    func testUnreadableFileIsNeverOverwritten() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let first = makeStore(dir, keys: keys)
        first.load()
        first.addItem(kind: .task, title: "Keep me")
        first.flush()

        let garbage = Data("not an organizer file".utf8)
        try garbage.write(to: first.fileURL)

        let store = makeStore(dir, keys: keys)
        store.load()
        guard case .unreadable = store.state else { return XCTFail("expected unreadable, got \(store.state)") }
        XCTAssertNil(store.addList(title: "Should not save"))
        XCTAssertNil(store.addItem(kind: .note, title: "Should not save"))
        store.flush()
        XCTAssertEqual(try Data(contentsOf: store.fileURL), garbage, "file left untouched")

        // Keep a copy and start fresh: the bad file is moved aside, not deleted.
        let moved = try XCTUnwrap(store.keepCopyAndStartFresh())
        XCTAssertEqual(try Data(contentsOf: moved), garbage)
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.lists.count, 4)
    }

    func testMissingKeyDoesNotCreateANewOneOverAnExistingFile() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let first = makeStore(dir, keys: keys)
        first.load()
        let before = try Data(contentsOf: first.fileURL)
        try keys.deleteKey(account: OrganizerStore.keyAccount, tier: .vaultUnlockedOnly)

        let store = makeStore(dir, keys: keys)
        store.load()
        guard case .unreadable = store.state else { return XCTFail("expected unreadable, got \(store.state)") }
        XCTAssertNil(try keys.loadKey(account: OrganizerStore.keyAccount, tier: .vaultUnlockedOnly))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
    }

    func testLockedDeviceKeepsStoreClosedUntilUnlock() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys)
        store.load()
        store.addItem(kind: .later, title: "Read later")
        store.lock()
        XCTAssertEqual(store.state, .locked)
        XCTAssertTrue(store.document.items.isEmpty, "nothing decrypted stays in memory")

        keys.setDeviceLocked(true)
        store.load()
        XCTAssertEqual(store.state, .locked)
        XCTAssertNil(store.addItem(kind: .note, title: "blocked"))

        keys.setDeviceLocked(false)
        store.loadIfNeeded()
        XCTAssertEqual(store.state, .loaded)
        XCTAssertEqual(store.items(kind: .later).map(\.title), ["Read later"])
    }

    func testSavesAreDebouncedNotPerKeystroke() async throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys, saveDelay: 30)
        store.load()
        let id = try XCTUnwrap(store.addItem(kind: .note, title: "D"))
        for title in ["Dr", "Dra", "Draf", "Draft"] {
            store.updateItem(id) { $0.title = title }
        }
        XCTAssertTrue(store.hasUnsavedChanges)
        XCTAssertTrue(try decryptFile(store, keys: keys).items.isEmpty, "not written yet")
        store.flush()
        XCTAssertEqual(try decryptFile(store, keys: keys).items.map(\.title), ["Draft"])
    }

    func testListsCanBeRenamedAndDeleted() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let inbox = try XCTUnwrap(store.inboxListId)
        let work = try XCTUnwrap(store.lists.first { $0.title == "Work" }).id
        let groceries = try XCTUnwrap(store.lists.first { $0.title == "Groceries" }).id

        XCTAssertTrue(store.renameList(id: work, title: "Office", emoji: "🏢"))
        XCTAssertEqual(store.list(work)?.title, "Office")
        XCTAssertFalse(store.renameList(id: work, title: "   "))

        let report = try XCTUnwrap(store.addItem(kind: .task, title: "Send report", listId: work))
        let milk = try XCTUnwrap(store.addItem(kind: .task, title: "Milk", listId: groceries))
        let sub = try XCTUnwrap(store.addSubtask(to: milk, title: "Check fridge"))

        XCTAssertFalse(store.deleteList(id: inbox, keepItems: true), "Inbox can't be deleted")
        XCTAssertTrue(store.deleteList(id: work, keepItems: true))
        XCTAssertEqual(store.item(report)?.listId, inbox)
        XCTAssertTrue(store.deleteList(id: groceries, keepItems: false))
        XCTAssertNil(store.item(milk))
        XCTAssertNil(store.item(sub))
        XCTAssertNil(store.list(groceries))
    }

    func testCompletingATaskCompletesItsSubtasks() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let parent = try XCTUnwrap(store.addItem(kind: .task, title: "Plan trip"))
        let child = try XCTUnwrap(store.addSubtask(to: parent, title: "Book hotel"))
        let grandchild = try XCTUnwrap(store.addSubtask(to: child, title: "Compare prices"))
        XCTAssertEqual(store.children(of: parent).map(\.id), [child])

        XCTAssertTrue(store.setDone(parent, true))
        XCTAssertEqual([parent, child, grandchild].map { store.item($0)?.isDone }, [true, true, true])

        XCTAssertTrue(store.setDone(grandchild, false))
        XCTAssertEqual([parent, child, grandchild].map { store.item($0)?.isDone }, [false, false, false])

        XCTAssertTrue(store.deleteItem(parent))
        XCTAssertTrue(store.document.items.isEmpty)
    }

    func testDueDatesRefileAndUndo() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let id = try XCTUnwrap(store.addItem(kind: .task, title: "Call the bank"))
        let five = OrganizerFixture.date(2025, 3, 13, 17)
        XCTAssertTrue(store.setDue(id, date: five, hasTime: true))
        XCTAssertTrue(store.refile(id, to: .reminder))
        XCTAssertEqual(store.item(id)?.remindAt, five)
        XCTAssertNil(store.item(id)?.listId)
        XCTAssertTrue(store.refile(id, to: .note))
        XCTAssertNil(store.item(id)?.dueDate)
        XCTAssertNil(store.item(id)?.remindAt)

        store.undo()
        XCTAssertEqual(store.item(id)?.kind, .reminder)
        store.undo()
        XCTAssertEqual(store.item(id)?.kind, .task)
        XCTAssertEqual(store.item(id)?.listId, store.inboxListId)
    }

    func testRefilingATaskAsSomethingElseKeepsItsSubtasksAsTasks() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let work = try XCTUnwrap(store.lists.first { $0.title == "Work" }?.id)
        let parent = try XCTUnwrap(store.addItem(kind: .task, title: "Plan the offsite", listId: work))
        let child = try XCTUnwrap(store.addSubtask(to: parent, title: "Book a venue"))
        let grandchild = try XCTUnwrap(store.addSubtask(to: child, title: "Compare prices"))

        XCTAssertTrue(store.refile(parent, to: .later))
        XCTAssertTrue(store.children(of: parent).isEmpty)
        XCTAssertEqual(store.tasks(inList: work).map(\.id), [child], "the subtask is a task in the same list")
        XCTAssertEqual(store.children(of: child).map(\.id), [grandchild], "its own subtasks stay under it")
        XCTAssertEqual(store.item(grandchild)?.listId, work)

        store.undo()
        XCTAssertEqual(store.children(of: parent).map(\.id), [child])
        XCTAssertEqual(store.tasks(inList: work).map(\.id), [parent])
    }

    func testASubtaskRefiledAsAReminderLeavesItsParent() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let work = try XCTUnwrap(store.lists.first { $0.title == "Work" }?.id)
        let parent = try XCTUnwrap(store.addItem(kind: .task, title: "Plan the offsite", listId: work))
        let child = try XCTUnwrap(store.addSubtask(to: parent, title: "Book a venue"))
        let grandchild = try XCTUnwrap(store.addSubtask(to: child, title: "Compare prices"))

        XCTAssertTrue(store.refile(child, to: .reminder))
        XCTAssertEqual(store.items(kind: .reminder).map(\.id), [child], "shown in Reminders")
        XCTAssertNil(store.item(child)?.parentId)
        XCTAssertTrue(store.children(of: parent).isEmpty)
        XCTAssertEqual(Set(store.tasks(inList: work).map(\.id)), [parent, grandchild], "its subtask becomes a task")

        store.undo()
        XCTAssertEqual(store.children(of: parent).map(\.id), [child])
        XCTAssertEqual(store.children(of: child).map(\.id), [grandchild])
        XCTAssertTrue(store.items(kind: .reminder).isEmpty)

        var saved = store.document
        let i = try XCTUnwrap(saved.items.firstIndex { $0.id == child })
        saved.items[i].kind = .reminder
        let healed = OrganizerStore.repaired(saved, now: OrganizerFixture.now)
        XCTAssertNil(healed.items.first { $0.id == child }?.parentId, "a file saved by the earlier build shows it again")
    }

    func testCaptureCountsAsFiledOnlyOnceItIsOnDisk() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys, saveDelay: 30)
        store.load()
        let edit = try XCTUnwrap(store.addItem(kind: .task, title: "Water the plants"))
        let text = "Remind me to call mom at 6."
        let source = spokenSource(text)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
            .organize(text, listNames: store.lists.map(\.title))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        XCTAssertNil(store.commitDurably { store.applyCapture(record(for: source), output: output, source: source) })
        XCTAssertTrue(store.captures.isEmpty, "not kept as if it were filed")
        XCTAssertNotNil(store.item(edit), "earlier edits stay")
        XCTAssertTrue(store.hasUnsavedChanges)
        XCTAssertNotNil(store.lastSaveError)
        XCTAssertFalse(store.flush())

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let stored = try XCTUnwrap(store.commitDurably { store.applyCapture(record(for: source), output: output, source: source) })
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertNil(store.lastSaveError)
        let onDisk = try decryptFile(store, keys: keys)
        XCTAssertEqual(onDisk.captures.map(\.id), [stored.id])
        XCTAssertTrue(onDisk.items.contains { $0.id == edit })
    }

    func testObserversHearOnlyAboutFilingsOnDisk() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys)
        store.load()
        var heard: [[String]] = []
        var onDiskWhenHeard: [[String]] = []
        store.onChange = { [unowned store] document in
            heard.append(document.items.map(\.title))
            onDiskWhenHeard.append(((try? self.decryptFile(store, keys: keys))?.items ?? []).map(\.title))
        }
        let text = "Remind me to stretch at 6."
        let source = spokenSource(text)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
            .organize(text, listNames: store.lists.map(\.title))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        XCTAssertNil(store.commitDurably { store.applyCapture(record(for: source), output: output, source: source) })
        XCTAssertEqual(heard, [], "a filing taken back is never reported")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertNotNil(store.commitDurably { store.applyCapture(record(for: source), output: output, source: source) })
        XCTAssertEqual(heard.count, 1)
        XCTAssertEqual(heard.first?.contains { $0.localizedCaseInsensitiveContains("stretch") }, true)
        XCTAssertEqual(onDiskWhenHeard, heard, "reported once it is on disk")
    }

    func testReminderEditsChangeTheirNotificationsAtOnce() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let now = OrganizerFixture.now
        func plan() -> [UUID: String] { ReminderPlan.signatures(store.document.items, now: now) }
        let call = try XCTUnwrap(store.addItem(kind: .reminder, title: "Call mom", dueDate: OrganizerFixture.date(2025, 3, 12, 18), dueHasTime: true))
        let rent = try XCTUnwrap(store.addItem(kind: .reminder, title: "Pay rent", dueDate: OrganizerFixture.date(2025, 3, 13, 9), dueHasTime: true))
        let pills = try XCTUnwrap(store.addItem(kind: .reminder, title: "Take pills", dueDate: OrganizerFixture.date(2025, 3, 14, 9), dueHasTime: true))
        _ = store.addItem(kind: .reminder, title: "Gone by", dueDate: OrganizerFixture.date(2025, 3, 12, 9), dueHasTime: true)
        let before = plan()
        XCTAssertEqual(Set(before.keys), [call, rent, pills])
        XCTAssertEqual(ReminderPlan.wanted(store.document.items, now: now, limit: 1).map(\.id), [call], "soonest first")

        XCTAssertTrue(store.setDone(call, true))
        XCTAssertTrue(store.setDue(rent, date: OrganizerFixture.date(2025, 3, 13, 20), hasTime: true))
        XCTAssertTrue(store.refile(pills, to: .task))
        let after = plan()
        let change = ReminderPlan.changes(from: before, to: after)
        XCTAssertEqual(change.remove, [call, pills])
        XCTAssertEqual(change.schedule, [rent], "rescheduled: replaced, not removed")
        XCTAssertEqual(ReminderPlan.changes(from: before, to: after, keep: [call]).remove, [pills])
        XCTAssertTrue(ReminderPlan.changes(from: after, to: after).remove.isEmpty)
        XCTAssertTrue(ReminderPlan.changes(from: after, to: after).schedule.isEmpty)
    }

    func testApplyAndUndoACapture() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let text = "Remind me to call mom at 6. Add sunscreen and a hat to my packing list. Put batteries on grocery."
        let source = spokenSource(text)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
            .organize(text, listNames: store.lists.map(\.title))
        let stored = try XCTUnwrap(store.applyCapture(record(for: source), output: output, source: source))
        XCTAssertEqual(stored.status, .organized)
        XCTAssertEqual(stored.organizer, .rules)
        XCTAssertEqual(stored.egressBadge, "Offline")

        let items = store.items(forCapture: stored.id)
        XCTAssertEqual(items.map(\.title), ["Call mom", "Sunscreen", "Hat", "Batteries"])
        XCTAssertEqual(items.first?.evidence?.resolve(in: source), "Remind me to call mom at 6")
        let packing = try XCTUnwrap(store.lists.first { $0.title == "Packing" })
        XCTAssertEqual(items[1].listId, packing.id)
        XCTAssertEqual(items[3].listId, store.lists.first { $0.title == "Groceries" }?.id)
        XCTAssertEqual(store.justCaptured.map(\.id), [stored.id])
        XCTAssertEqual(store.counts(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).remindersUpcoming, 1)

        XCTAssertTrue(store.undoCapture(stored.id))
        XCTAssertTrue(store.items(forCapture: stored.id).isEmpty)
        XCTAssertEqual(store.capture(stored.id)?.status, .undone)
        XCTAssertTrue(store.document.items.isEmpty)
    }

    func testCaptureOrganizedWhileLockedIsFiledAtUnlockWithTheSameIds() throws {
        let text = "Remind me to call mom at 6. Add sunscreen and a hat to my packing list. Put batteries on grocery."
        let source = spokenSource(text)
        // While locked the organizer file is closed, so only the default list names are known.
        let defaults = OrganizerDocument.seeded(now: OrganizerFixture.now).lists.map(\.title)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
            .organize(text, listNames: defaults)
        let prepared = OrganizerStore.prepareLockedCapture(record(for: source), output: output, source: source, now: OrganizerFixture.now)
        XCTAssertTrue(prepared.record.organizedWhileLocked)
        XCTAssertEqual(prepared.record.status, .organized)
        XCTAssertEqual(prepared.record.itemIds, prepared.items.map(\.id))
        XCTAssertNotNil(prepared.items.first?.remindAt, "the reminder time is known before unlock")
        XCTAssertEqual(prepared.items.map { prepared.listTitle(for: $0) }, [nil, "Packing", "Packing", "Groceries"])

        // It crosses the unlock as sealed bytes in the Class B stage.
        let dir = makeDirectory()
        let stage = LockedCaptureStage(organizerDirectory: dir)
        try stage.write(sealed: JSONEncoder().encode(prepared), sourceId: source.id)
        XCTAssertEqual(stage.sourceIds(), [source.id])
        let decoded = try JSONDecoder().decode(LockedCaptureResult.self, from: XCTUnwrap(stage.sealed(sourceId: source.id)))
        XCTAssertEqual(decoded, prepared)

        let store = makeStore(dir, keys: InMemoryKeyMaterialStore())
        store.load()
        let stored = try XCTUnwrap(store.applyLockedCapture(decoded))
        let items = store.items(forCapture: stored.id)
        XCTAssertEqual(items.map(\.id), prepared.items.map(\.id), "reminders scheduled while locked keep their ids")
        XCTAssertEqual(items.map(\.title), ["Call mom", "Sunscreen", "Hat", "Batteries"])
        XCTAssertEqual(items[0].remindAt, prepared.items[0].remindAt)
        XCTAssertNil(items[0].listId)
        XCTAssertEqual(items[1].listId, store.lists.first { $0.title == "Packing" }?.id)
        XCTAssertEqual(items[2].listId, items[1].listId)
        XCTAssertEqual(items[3].listId, store.lists.first { $0.title == "Groceries" }?.id)
        XCTAssertEqual(items[0].evidence?.resolve(in: source), "Remind me to call mom at 6")
        XCTAssertTrue(store.capture(stored.id)?.organizedWhileLocked == true)

        // Filing it again (the app was closed before the stage was cleared) changes nothing.
        let before = store.document
        XCTAssertEqual(store.applyLockedCapture(decoded)?.id, stored.id)
        XCTAssertEqual(store.document, before)
        stage.remove(sourceId: source.id)
        XCTAssertTrue(stage.sourceIds().isEmpty)
    }

    func testEmptyResultNeedsAttention() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let source = spokenSource("um okay")
        let stored = try XCTUnwrap(store.applyCapture(
            record(for: source),
            output: OrganizerOutput(engine: .appleIntelligence, candidates: [], dropped: ["Book flights"]),
            source: source
        ))
        XCTAssertEqual(stored.status, .needsAttention)
        XCTAssertNotNil(stored.problem)
        XCTAssertEqual(stored.droppedSuggestions, ["Book flights"])

        let rules = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize("buy milk")
        let redone = try XCTUnwrap(store.replaceCaptureItems(stored.id, output: rules, source: spokenSource("buy milk"), organizerReason: "You chose rules"))
        XCTAssertEqual(redone.organizer, .rules)
        XCTAssertEqual(redone.status, .organized)
    }

    func testForgettingTheTranscriptRemovesUntouchedItems() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let text = "I need to buy milk. Add it to my stack. Also call the plumber."
        let source = spokenSource(text)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize(text)
        let stored = try XCTUnwrap(store.applyCapture(record(for: source), output: output, source: source))
        let items = store.items(forCapture: stored.id)
        XCTAssertEqual(items.count, 2)
        store.updateItem(items[1].id) { $0.title = "Call the plumber about the leak" }
        XCTAssertTrue(store.canUndo)

        store.handleSourceForgotten(source.id)
        XCTAssertNil(store.item(items[0].id), "untouched item goes with the transcript")
        let kept = try XCTUnwrap(store.item(items[1].id))
        XCTAssertNil(kept.evidence)
        XCTAssertTrue(kept.evidenceForgotten)
        XCTAssertEqual(store.capture(stored.id)?.status, .forgotten)
        XCTAssertFalse(store.canUndo, "undo can't bring forgotten content back")
        XCTAssertTrue(store.justCaptured.isEmpty)
    }

    func testCorrectionMovesCitations() throws {
        let store = makeStore(makeDirectory(), keys: InMemoryKeyMaterialStore())
        store.load()
        let text = "Remind me to call mom at 6. I need to buy milk."
        let source = spokenSource(text)
        let output = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize(text)
        let stored = try XCTUnwrap(store.applyCapture(record(for: source), output: output, source: source))

        var corrected = source
        corrected.revision += 1
        corrected.segments[0].text = "Please remind me to call mom at 6. I need to buy oat milk."
        store.handleSourceCorrected(old: source, new: corrected)
        let items = store.items(forCapture: stored.id)
        XCTAssertEqual(items[0].evidence?.resolve(in: corrected), "remind me to call mom at 6")
        XCTAssertEqual(items[1].evidence?.resolve(in: corrected), corrected.segments[0].text, "changed words cite the whole transcript")
    }

    func testRoundTripThroughANewStore() throws {
        let dir = makeDirectory()
        let keys = InMemoryKeyMaterialStore()
        let store = makeStore(dir, keys: keys)
        store.load()
        let listId = try XCTUnwrap(store.addList(title: "Trips", emoji: "✈️"))
        let task = try XCTUnwrap(store.addItem(kind: .task, title: "Book cab", listId: listId, notes: "Airport, 6 am"))
        store.addSubtask(to: task, title: "Check fare")
        store.flush()

        let reopened = makeStore(dir, keys: keys)
        reopened.load()
        XCTAssertEqual(reopened.document, store.document)
        XCTAssertEqual(reopened.tasks(inList: listId).map(\.title), ["Book cab"])
    }

    func testPendingQueueIsContentFree() throws {
        let dir = makeDirectory()
        let queue = PendingQuickCaptureQueue(directory: dir)
        var pending = PendingQuickCapture(
            sourceId: UUID(),
            createdAt: OrganizerFixture.now,
            durationMs: 1200,
            localeIdentifier: "hi-IN",
            speechEngine: "SpeechAnalyzer",
            mode: .laterStack,
            trigger: "Action button"
        )
        try queue.append(pending)
        pending.hasSealedResult = true
        pending.reminderItemIds = [UUID()]
        try queue.append(pending)
        XCTAssertEqual(queue.all(), [pending])
        try queue.remove(sourceId: pending.sourceId)
        XCTAssertTrue(queue.all().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.fileURL.path))
    }

    func testPendingNoteSurvivesARelaunchWhenItsFolderCantBeWritten() throws {
        let organizerDir = makeDirectory()
        let vaultDir = makeDirectory()
        func entry(_ id: UUID) -> PendingQuickCapture {
            PendingQuickCapture(sourceId: id, createdAt: OrganizerFixture.now, durationMs: 900, localeIdentifier: "en-IN",
                                speechEngine: "Test", mode: .organize, trigger: "Test")
        }
        let first = UUID(), second = UUID()
        try PendingQuickCaptureQueue(directory: organizerDir, fallbackDirectory: vaultDir).append(entry(first))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: organizerDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: organizerDir.path) }
        try PendingQuickCaptureQueue(directory: organizerDir, fallbackDirectory: vaultDir).append(entry(second))
        XCTAssertThrowsError(try PendingQuickCaptureQueue(directory: organizerDir).append(entry(second)), "no fallback: a real failure")

        let relaunched = PendingQuickCaptureQueue(directory: organizerDir, fallbackDirectory: vaultDir)
        XCTAssertEqual(Set(relaunched.all().map(\.sourceId)), [first, second])

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDir.path) }
        XCTAssertThrowsError(try relaunched.append(entry(UUID())), "neither folder can be written")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: organizerDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDir.path)
        try relaunched.remove(sourceId: second)
        try relaunched.remove(sourceId: first)
        XCTAssertTrue(relaunched.all().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(relaunched.fallbackFileURL).path))
    }
}

@MainActor
final class QuickCaptureWorkspaceTests: XCTestCase {
    func testSavesWhileUnlockedAndStagesWhileLocked() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(
            baseDirectoryURL: dir,
            keyStore: keys,
            credentialStore: InMemoryCredentialStore()
        )
        var forgotten: [UUID] = []
        ws.onSourceForgotten = { forgotten.append($0) }

        let first = Source.quickCapture(createdAt: Date(), text: "buy milk", producer: "test", durationMs: 900)
        XCTAssertEqual(try ws.saveQuickCapture(first), .saved)
        XCTAssertEqual(ws.sources.first { $0.id == first.id }?.origin, .quickCapture)

        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        let second = Source.quickCapture(createdAt: Date(), text: "call the bank", producer: "test", durationMs: 900)
        XCTAssertEqual(try ws.saveQuickCapture(second), .stagedWhileLocked)

        keys.setDeviceLocked(false)
        ws.handleVaultLockTransition(locked: false)
        XCTAssertNotNil(ws.sources.first { $0.id == second.id }, "merged after unlock")

        try ws.forgetSource(id: first.id)
        XCTAssertEqual(forgotten, [first.id])
    }

    func testSealedWhileLockedOpensOnlyAfterUnlock() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        let plain = Data("remind me to call mom at 6".utf8)
        let sealed = try ws.vault.sealForUnlock(plain)
        XCTAssertNil(sealed.range(of: plain))
        XCTAssertThrowsError(try ws.vault.openSealedAfterUnlock(sealed))
        keys.setDeviceLocked(false)
        XCTAssertEqual(try ws.vault.openSealedAfterUnlock(sealed), plain)
    }

    func testSealingStillWorksAfterReinstallKeepsTheKeychain() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        _ = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        // Deleting the app removes its files; its Keychain items stay.
        try FileManager.default.removeItem(at: dir)
        let reinstalled = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        keys.setDeviceLocked(true)
        reinstalled.handleVaultLockTransition(locked: true)
        let plain = Data("remind me to call mom at 6".utf8)
        let sealed = try reinstalled.vault.sealForUnlock(plain)
        keys.setDeviceLocked(false)
        XCTAssertEqual(try reinstalled.vault.openSealedAfterUnlock(sealed), plain)
    }

    func testCheckpointSurvivesARelaunchAndTheFinishedCaptureReplacesIt() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        let started = Date()

        // Finished normally: the final transcript wins over the checkpoint, even after a reload.
        let id = UUID()
        try ws.checkpointQuickCapture(Source.quickCapture(id: id, createdAt: started, text: "remind me to", producer: "t", durationMs: 900))
        let final = Source.quickCapture(id: id, createdAt: started, text: "remind me to call mom at 6", producer: "t", durationMs: 2000)
        XCTAssertEqual(try ws.saveQuickCapture(final), .saved)
        ws.refreshAll()
        XCTAssertEqual(ws.sources.first { $0.id == id }?.segments.first?.text, "remind me to call mom at 6")

        // The app was closed while still listening on a locked iPhone: the checkpoint is merged at the next load.
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        let other = UUID()
        try ws.checkpointQuickCapture(Source.quickCapture(id: other, createdAt: started, text: "buy milk", producer: "t", durationMs: 900))
        keys.setDeviceLocked(false)
        let relaunched = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        XCTAssertEqual(relaunched.sources.first { $0.id == other }?.segments.first?.text, "buy milk")
        XCTAssertEqual(relaunched.sources.filter { $0.id == id }.count, 1)
    }

    func testNotebookCorrectionDraftSurvivesFailedSaveForExplicitRetry() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        try ws.saveTypedNote("Call Dan")
        let source = try XCTUnwrap(ws.sources.first { $0.segments.first?.text == "Call Dan" })
        var draft = NotebookCorrectionDraft(sourceId: source.id, id: try XCTUnwrap(source.segments.first).id, text: "Call Jan")
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        XCTAssertFalse(draft.save(in: ws))
        XCTAssertTrue(try XCTUnwrap(draft.saveError).contains("locked"))
        XCTAssertEqual(draft.text, "Call Jan")
        keys.setDeviceLocked(false)
        ws.handleVaultLockTransition(locked: false)
        XCTAssertEqual(ws.sources.first { $0.id == source.id }?.segments.first?.text, "Call Dan")
        XCTAssertTrue(draft.save(in: ws))
        XCTAssertNil(draft.saveError)
        let reopened = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        XCTAssertEqual(reopened.sources.first { $0.id == source.id }?.segments.first?.text, "Call Jan")
    }

    func testOnlyANewerStagedCopyReplacesTheVaultCopy() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        let started = Date()
        func spoken(_ id: UUID, _ text: String) -> Source {
            Source.quickCapture(id: id, createdAt: started, text: text, producer: "t", durationMs: 900)
        }
        func relaunchedText(_ id: UUID) throws -> String? {
            let relaunched = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
            return relaunched.sources.first { $0.id == id }?.segments.first?.text
        }

        // Killed after the finished transcript was saved but before its checkpoint was discarded.
        let finished = UUID()
        try ws.checkpointQuickCapture(spoken(finished, "remind me to"))
        try ws.vault.saveSource(spoken(finished, "remind me to call mom at 6"))
        XCTAssertEqual(try relaunchedText(finished), "remind me to call mom at 6")

        // A checkpoint merged at unlock is replaced by a later one, and then by the finished transcript.
        let spokenWhileUnlocking = UUID()
        try ws.checkpointQuickCapture(spoken(spokenWhileUnlocking, "buy"))
        XCTAssertEqual(try relaunchedText(spokenWhileUnlocking), "buy")
        try ws.checkpointQuickCapture(spoken(spokenWhileUnlocking, "buy milk"))
        XCTAssertEqual(try relaunchedText(spokenWhileUnlocking), "buy milk")
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        XCTAssertEqual(try ws.saveQuickCapture(spoken(spokenWhileUnlocking, "buy milk and eggs")), .stagedWhileLocked)
        keys.setDeviceLocked(false)
        XCTAssertEqual(try relaunchedText(spokenWhileUnlocking), "buy milk and eggs")

        // A corrected transcript isn't replaced by a copy staged before the correction.
        ws.refreshAll()
        let segment = try XCTUnwrap(ws.sources.first { $0.id == spokenWhileUnlocking }?.segments.first)
        try ws.vault.stageSourceWhileLocked(spoken(spokenWhileUnlocking, "buy milk and eggs"))
        try ws.correctSegment(sourceId: spokenWhileUnlocking, segmentId: segment.id, newText: "buy oat milk and eggs")
        XCTAssertEqual(try relaunchedText(spokenWhileUnlocking), "buy oat milk and eggs")
    }

    func testStagedCopyIsKeptUntilTheJournalIsWritten() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        let id = UUID()
        try ws.checkpointQuickCapture(Source.quickCapture(id: id, createdAt: Date(), text: "call the bank", producer: "t", durationMs: 900))
        keys.setDeviceLocked(false)

        // The journal can't be written: the merge fails and the staged copy stays.
        let vaultDir = ws.vault.directory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: vaultDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDir.path) }
        XCTAssertThrowsError(try ws.vault.unlockAndLoad())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDir.path)

        let relaunched = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        XCTAssertEqual(relaunched.sources.first { $0.id == id }?.segments.first?.text, "call the bank")
    }

    func testForgottenTranscriptIsNotBroughtBackByAStagedCopy() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        let id = UUID()
        let source = Source.quickCapture(id: id, createdAt: Date(), text: "private thought", producer: "t", durationMs: 900)
        try ws.checkpointQuickCapture(source)
        try ws.vault.saveSource(source)
        try ws.forgetSource(id: id)
        let stagedDir = ws.vault.directory.appendingPathComponent("staged-sealed")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagedDir.path), [], "leftover checkpoint deleted")

        // A copy staged after the forget (a capture still finishing) is ignored and removed at the merge.
        try ws.vault.stageSourceWhileLocked(source, isCheckpoint: true)
        let relaunched = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        XCTAssertNil(relaunched.sources.first { $0.id == id })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagedDir.path), [])

        // Nor does the finished capture once it is saved.
        XCTAssertEqual(try relaunched.saveQuickCapture(source), .forgotten)
        XCTAssertNil(relaunched.sources.first { $0.id == id })
    }

    func testLegacyStagedCopyIsKeptBesideADifferentVaultCopy() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        let started = Date()
        let stagedDir = ws.vault.directory.appendingPathComponent("staged-sealed")
        // Written by a build that staged the bare transcript, without saying if it was a checkpoint.
        func stageLegacy(_ source: Source) throws {
            let sealed = try ws.vault.sealForUnlock(JSONEncoder().encode(source))
            try sealed.write(to: stagedDir.appendingPathComponent("\(source.createdAt)-\(source.id.uuidString).stage"))
        }
        func relaunched() throws -> MemoryWorkspaceModel {
            try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        }

        let id = UUID()
        try ws.vault.saveSource(Source.quickCapture(id: id, createdAt: started, text: "buy", producer: "t", durationMs: 900))
        let legacy = Source.quickCapture(id: id, createdAt: started, text: "buy milk and eggs", producer: "t", durationMs: 2000)
        try stageLegacy(legacy)
        var upgraded = try relaunched()
        XCTAssertEqual(upgraded.sources.first { $0.id == id }?.segments.map(\.text), ["buy"], "neither copy is guessed newer")
        let kept = try XCTUnwrap(upgraded.sources.first { $0.id != id })
        XCTAssertEqual(kept.id, EncryptedVault.legacyStagedCopyId(of: id), "the capture can tell it has two versions")
        XCTAssertEqual(kept.segments.map(\.text), ["buy milk and eggs"])
        XCTAssertEqual(kept.createdAt, legacy.createdAt)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagedDir.path), [])

        // Merging the same copy again adds nothing, and a forgotten copy stays forgotten.
        try stageLegacy(legacy)
        upgraded = try relaunched()
        XCTAssertEqual(upgraded.sources.count, 2)
        try upgraded.forgetSource(id: kept.id)
        try stageLegacy(legacy)
        upgraded = try relaunched()
        XCTAssertEqual(upgraded.sources.map(\.id), [id])

        // Words already at the start of the vault's copy, or a copy the vault doesn't have, add no duplicate.
        let other = UUID()
        try upgraded.vault.saveSource(Source.quickCapture(id: other, createdAt: started, text: "call the bank today", producer: "t", durationMs: 900))
        try stageLegacy(Source.quickCapture(id: other, createdAt: started, text: "call the bank", producer: "t", durationMs: 900))
        let onlyStaged = UUID()
        try stageLegacy(Source.quickCapture(id: onlyStaged, createdAt: started, text: "water the plants", producer: "t", durationMs: 900))
        upgraded = try relaunched()
        XCTAssertEqual(upgraded.sources.count, 3)
        XCTAssertEqual(upgraded.sources.first { $0.id == other }?.segments.first?.text, "call the bank today")
        XCTAssertEqual(upgraded.sources.first { $0.id == onlyStaged }?.segments.first?.text, "water the plants")
    }

    func testCorrectedCheckpointKeepsTheCorrectionWhenTheCaptureFinishes() throws {
        let dir = OrganizerFixture.scratchDirectory("workspace")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
        let started = Date()
        func spoken(_ id: UUID, _ text: String) -> Source {
            Source.quickCapture(id: id, createdAt: started, text: text, producer: "t", durationMs: 900)
        }
        /// The checkpoint shows in Notebook and is corrected there while the thought is still spoken.
        func correctedCheckpoint(_ id: UUID, heard: String, corrected: String) throws -> Source {
            try ws.checkpointQuickCapture(spoken(id, heard))
            ws.refreshAll()
            let segment = try XCTUnwrap(ws.sources.first { $0.id == id }?.segments.first)
            try ws.correctSegment(sourceId: id, segmentId: segment.id, newText: corrected)
            return try XCTUnwrap(ws.sources.first { $0.id == id })
        }
        func relaunchedSource(_ id: UUID) throws -> Source? {
            try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: InMemoryCredentialStore())
                .sources.first { $0.id == id }
        }

        // Stop while unlocked.
        let call = UUID()
        let corrected = try correctedCheckpoint(call, heard: "call Dan", corrected: "call Jan")
        XCTAssertEqual(try ws.saveQuickCapture(spoken(call, "call Dan at six")), .saved)
        let saved = try XCTUnwrap(ws.sources.first { $0.id == call })
        XCTAssertEqual(saved.segments.map(\.text), ["call Jan at six"])
        XCTAssertEqual(saved.segments.first?.provenance, .userCorrected)
        XCTAssertGreaterThan(saved.revision, corrected.revision, "a new revision, so organizing reads the saved words")
        XCTAssertEqual(try relaunchedSource(call), saved)

        // A later checkpoint, then Stop on a locked iPhone.
        let buy = UUID()
        _ = try correctedCheckpoint(buy, heard: "buy milk", corrected: "buy oat milk")
        try ws.checkpointQuickCapture(spoken(buy, "buy milk and"))
        ws.refreshAll()
        XCTAssertEqual(ws.sources.first { $0.id == buy }?.segments.map(\.text), ["buy oat milk and"])
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        XCTAssertEqual(try ws.saveQuickCapture(spoken(buy, "buy milk and eggs")), .stagedWhileLocked)
        keys.setDeviceLocked(false)
        ws.handleVaultLockTransition(locked: false)
        XCTAssertEqual(ws.sources.first { $0.id == buy }?.segments.map(\.text), ["buy oat milk and eggs"])
        XCTAssertEqual(try relaunchedSource(buy)?.segments.map(\.text), ["buy oat milk and eggs"])

        // The recognizer changed the corrected words: both are kept rather than guessing.
        let note = UUID()
        _ = try correctedCheckpoint(note, heard: "call Dan", corrected: "call Jan")
        XCTAssertEqual(try ws.saveQuickCapture(spoken(note, "cool Dan at six")), .saved)
        let both = try XCTUnwrap(ws.sources.first { $0.id == note })
        XCTAssertEqual(both.segments.map(\.text), ["call Jan", "cool Dan at six"])
        XCTAssertEqual(both.authoritativeText, "call Jan", "only the user's words are organized")
        XCTAssertEqual(both.unmatchedHearing.map(\.text), ["cool Dan at six"], "the other hearing is kept for review")
        XCTAssertEqual(ws.correctedSourceIds, [call, buy, note])
    }

    func testCitationsPointIntoTheSegmentTheWordsCameFrom() throws {
        var source = Source.quickCapture(createdAt: Date(), text: "call Jan", producer: "t", durationMs: 900)
        source.segments.append(Segment(order: 1, text: "buy milk", provenance: .userCorrected, producer: "t"))
        source.revision = 3
        // The organizer read "call Jan\nbuy milk".
        let second = try XCTUnwrap(OrganizerStore.citation(of: 9..<17, in: source))
        XCTAssertEqual(second.segment, source.segments[1].id)
        XCTAssertEqual(second.revision, 3)
        XCTAssertEqual(second.resolve(in: source), "buy milk")
        XCTAssertEqual(OrganizerStore.citation(of: 0..<8, in: source)?.resolve(in: source), "call Jan")
        XCTAssertEqual(OrganizerStore.citation(of: 5..<12, in: source)?.resolve(in: source), "Jan", "cut at its segment's end")
        XCTAssertNil(OrganizerStore.citation(of: 8..<9, in: source), "the line break is nobody's words")
        XCTAssertNil(OrganizerStore.citation(of: 17..<20, in: source))
    }

    func testReapplyingACorrectionToALaterHearing() {
        func apply(_ heardBefore: String, _ corrected: String, _ heard: String) -> String? {
            EncryptedVault.applyCorrection(heardBefore: heardBefore, corrected: corrected, to: heard)
        }
        XCTAssertEqual(apply("call Dan", "call Jan", "call Dan at six"), "call Jan at six")
        XCTAssertEqual(apply("buy milk", "buy oat milk", "buy milk and eggs"), "buy oat milk and eggs")
        XCTAssertEqual(apply("call Dan now", "call Dan", "call Dan now please"), "call Dan please")
        XCTAssertEqual(apply("call Dan", "call Jan", "call Dan"), "call Jan")
        XCTAssertNil(apply("call Dan", "call Jan", "call Danny"), "a word that grew isn't the corrected word")
        XCTAssertNil(apply("call Dan", "call Jan", "cool Dan at six"))
    }
}
