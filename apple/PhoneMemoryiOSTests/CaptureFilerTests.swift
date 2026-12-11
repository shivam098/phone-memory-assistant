import AVFoundation
import MemoryCore
import Speech
import UserNotifications
import XCTest
@testable import PhoneMemoryiOS

/// The production capture filer, wired as `AppServices` wires it, with test storage, a stand-in
/// notification center and no microphone.
@MainActor
final class CaptureFilerTests: XCTestCase {
    private var harness: Harness!

    override func setUp() async throws {
        try await super.setUp()
        harness = try Harness()
    }

    override func tearDown() async throws {
        harness?.cleanUp()
        harness = nil
        try await super.tearDown()
    }

    // MARK: - A failed organizer write

    func testFailedOrganizerWriteIsReportedThenFiledOnceAfterRelaunch() async throws {
        let h = harness!
        var app = try h.launch()
        let said = "Remind me to stretch tomorrow at 6 pm"
        let (source, record) = h.capture(said)

        let changesAtLaunch = app.changes
        try h.setWritable(h.organizerDir, false)
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .failed(let why) = result else { return XCTFail("expected a reported failure, got \(result)") }
        XCTAssertTrue(why.hasSuffix(CaptureFiler.queuedMessage), why)

        let shown = QuickCaptureCoordinator.presentation(of: result, heard: said, store: app.store)
        XCTAssertEqual(shown.banner?.tone, .error)
        XCTAssertEqual(shown.banner?.text, why)
        XCTAssertEqual(shown.outcome.phase, .failed)
        XCTAssertEqual(shown.outcome.heard, said)
        XCTAssertEqual(shown.outcome.note, why)

        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [], "nothing scheduled for a capture that isn't filed")
        XCTAssertEqual(app.changes, changesAtLaunch, "reminder observers hear nothing")
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertEqual(app.workspace.sources.first { $0.id == source.id }?.segments.map(\.text), [said], "saved in Notebook")
        XCTAssertEqual(app.queue.all().map(\.sourceId), [source.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.queue.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(app.queue.fallbackFileURL).path), "noted in the vault folder")

        // Relaunch with the folder writable again.
        try h.setWritable(h.organizerDir, true)
        app = try h.launch()
        XCTAssertEqual(app.filer.pendingCount, 1)
        await app.filer.processPending()
        let filed = app.store.captures.filter { $0.sourceId == source.id }
        XCTAssertEqual(filed.count, 1)
        XCTAssertEqual(filed.first?.status, .organized)
        let items = app.store.items(forCapture: try XCTUnwrap(filed.first).id)
        XCTAssertEqual(items.map(\.kind), [.reminder])
        let reminderId = ReminderSync.identifierPrefix + (items.first?.id.uuidString ?? "")
        XCTAssertEqual(h.center.added, [reminderId])
        XCTAssertTrue(app.queue.all().isEmpty)
        XCTAssertEqual(app.filer.pendingCount, 0)

        // Nothing is filed or scheduled twice.
        await app.filer.processPending()
        try await h.waitPastReconcile()
        XCTAssertEqual(app.store.captures.count, 1)
        XCTAssertEqual(h.center.added, [reminderId])
        XCTAssertEqual(h.center.authorizationRequests, 0)

        // Filing never touches the microphone.
        let category = AVAudioSession.sharedInstance().category
        XCTAssertNotEqual(category, .record)
        XCTAssertNotEqual(category, .playAndRecord)
    }

    func testCaptureThatCouldntBeNotedDoesntPromiseALaterTry() async throws {
        let h = harness!
        let noteDir = try h.directory("NoteFallback")
        var app = try h.launch(noteFallback: noteDir)
        let said = "Remind me to water the plants tomorrow at 8 am"
        let (source, record) = h.capture(said)

        let changesAtLaunch = app.changes
        try h.setWritable(h.organizerDir, false)
        try h.setWritable(noteDir, false)
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .failed(let why) = result else { return XCTFail("expected a reported failure, got \(result)") }
        XCTAssertTrue(why.hasSuffix(CaptureFiler.notQueuedMessage), why)
        XCTAssertFalse(why.contains("organized again"), why)
        let shown = QuickCaptureCoordinator.presentation(of: result, heard: said, store: app.store)
        XCTAssertEqual(shown.banner?.tone, .error)
        XCTAssertEqual(shown.banner?.text, why)
        XCTAssertEqual(shown.outcome.phase, .failed)

        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])
        XCTAssertEqual(app.changes, changesAtLaunch)
        XCTAssertTrue(app.queue.all().isEmpty)
        XCTAssertEqual(app.workspace.sources.first { $0.id == source.id }?.segments.map(\.text), [said], "saved in Notebook")

        // As it said: the next launch doesn't organize it.
        try h.setWritable(h.organizerDir, true)
        try h.setWritable(noteDir, true)
        app = try h.launch(noteFallback: noteDir)
        await app.filer.processPending()
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertEqual(h.center.added, [])
        XCTAssertNotNil(app.workspace.sources.first { $0.id == source.id })
    }

    // MARK: - Words still changing after the retry cap

    func testWordsStillChangingAfterTheRetryCapAreNeverFiled() async throws {
        let h = harness!
        let churn = Churn()
        let app = try h.launch(organize: churn.organizer)
        let said = "Remind me to stretch tomorrow at 6 pm"
        let (source, record) = h.capture(said)

        churn.sourceId = source.id
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .failed(let why) = result else { return XCTFail("expected a deferral, got \(result)") }
        XCTAssertEqual(why, "\(CaptureFiler.supersededMessage) \(CaptureFiler.queuedMessage)")
        XCTAssertEqual(churn.runs, 3, "organized at most 3 times")
        let shown = QuickCaptureCoordinator.presentation(of: result, heard: said, store: app.store)
        XCTAssertEqual(shown.banner?.text, why)
        XCTAssertEqual(shown.outcome.phase, .failed)
        try await h.waitPastReconcile()
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertEqual(h.center.added, [])
        XCTAssertEqual(app.queue.all().map(\.sourceId), [source.id])

        // Still changing at the next launch: it waits again, and a capture behind it is filed.
        let (other, otherRecord) = h.capture("Buy milk")
        XCTAssertEqual(try app.workspace.saveQuickCapture(other), .saved)
        try app.queue.append(h.entry(for: otherRecord))
        await app.filer.processPending()
        XCTAssertNil(app.store.captures.first { $0.sourceId == source.id })
        XCTAssertEqual(app.store.captures.first { $0.sourceId == other.id }?.status, .organized)
        XCTAssertEqual(app.queue.all().map(\.sourceId), [source.id])
        XCTAssertEqual(h.center.added, [])

        // Once it stops changing it is filed from its latest words.
        churn.sourceId = nil
        await app.filer.processPending()
        let latest = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        let latestWord = String(try XCTUnwrap(latest.segments.first?.text).split(separator: " ")[4])
        XCTAssertNotEqual(latest.segments.first?.text, said)
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == source.id })
        let items = app.store.items(forCapture: card.id)
        XCTAssertEqual(items.map(\.kind), [.reminder])
        XCTAssertEqual(items.first?.evidence?.revision, latest.revision, "cites the latest words")
        XCTAssertTrue(items.first?.title.contains(latestWord) == true, items.first?.title ?? "")
        XCTAssertEqual(h.center.added, items.map { ReminderSync.identifierPrefix + $0.id.uuidString })
        XCTAssertTrue(app.queue.all().isEmpty)

        // "Organize with rules" on its card doesn't replace items from words that keep changing.
        churn.sourceId = source.id
        let message = await app.filer.reorganize(captureId: card.id, with: .rulesOnly)
        XCTAssertEqual(message, "It changed in Notebook while it was being organized, so its items weren't changed. Try again.")
        XCTAssertEqual(app.store.capture(card.id)?.itemIds, card.itemIds)
    }

    // MARK: - Later words that never reach Notebook

    func testUnmergedLaterWordsAreNeverOrganizedFromTheOlderCopy() async throws {
        let h = harness!
        let app = try h.launch()
        let week: TimeInterval = 7 * 24 * 3600
        let (old, oldRecord) = h.capture("Remind me to call Dan tomorrow at 5 pm", at: Date().addingTimeInterval(-week - 3600))
        let (recent, recentRecord) = h.capture("Remind me to pay rent tomorrow at 9 am", at: Date().addingTimeInterval(-2 * 24 * 3600))
        let (other, otherRecord) = h.capture("Buy milk")
        for (source, record) in [(old, oldRecord), (recent, recentRecord), (other, otherRecord)] {
            try app.workspace.vault.saveSource(source)
            try app.queue.append(h.entry(for: record))
        }
        // Their later words were sealed while locked, but that copy can't be read.
        try h.stageUnreadableCopy(of: old, in: app.workspace)
        try h.stageUnreadableCopy(of: recent, in: app.workspace)
        app.workspace.refreshAll()

        await app.filer.processPending()
        XCTAssertTrue(app.workspace.vault.hasStagedCopy(of: old.id))
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == old.id })
        XCTAssertEqual(card.status, .needsAttention)
        XCTAssertEqual(card.problem, CaptureFiler.unmergedProblem)
        XCTAssertEqual(app.store.items(forCapture: card.id), [], "nothing from the older words")
        XCTAssertNil(app.store.captures.first { $0.sourceId == recent.id }, "under a week: still waiting")
        XCTAssertEqual(app.store.captures.first { $0.sourceId == other.id }?.status, .organized)
        XCTAssertEqual(app.queue.all().map(\.sourceId), [recent.id])
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])

        // Its transcript is untouched, ready for a look.
        XCTAssertEqual(app.workspace.sources.first { $0.id == old.id }?.segments.map(\.text), ["Remind me to call Dan tomorrow at 5 pm"])
    }

    func testForgottenCaptureWithAnUnmergedCopyIsDropped() async throws {
        let h = harness!
        var app = try h.launch()
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm", at: Date().addingTimeInterval(-8 * 24 * 3600))
        try app.workspace.vault.saveSource(source)
        app.workspace.refreshAll()
        try app.workspace.forgetSource(id: source.id)
        // The app closed before its pending note was removed, and a copy staged meanwhile can't be read.
        try app.queue.append(h.entry(for: record))
        try h.stageUnreadableCopy(of: source, in: app.workspace)

        app = try h.launch()
        await app.filer.processPending()
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertTrue(app.queue.all().isEmpty)
        XCTAssertNil(app.workspace.sources.first { $0.id == source.id })
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])
    }

    // MARK: - Which words are the capture's

    func testTwoRecoveredVersionsAreBothKeptAndNeitherIsFiled() async throws {
        let h = harness!
        var app = try h.launch()
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let jan = "Remind me to call Jan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        try app.workspace.vault.saveSource(source)
        try app.queue.append(h.entry(for: record))
        // An earlier version of the app staged other words for it without saying which are newer, and
        // sealed a result organized from the vault's words while locked.
        var legacy = source
        legacy.segments[0].text = jan
        try h.stageLegacyCopy(legacy, in: app.workspace)
        let sealed = OrganizerStore.prepareLockedCapture(
            record,
            output: RulesOrganizer(now: record.createdAt).organize(dan),
            source: source,
            now: Date()
        )
        try app.filer.lockedStage.write(sealed: app.workspace.vault.sealForUnlock(JSONEncoder().encode(sealed)), sourceId: source.id)
        let lockedAlert = ReminderSync.identifierPrefix + (sealed.items.first?.id.uuidString ?? "")
        let content = UNMutableNotificationContent()
        content.body = sealed.items.first?.title ?? ""
        try await h.center.add(UNNotificationRequest(identifier: lockedAlert, content: content, trigger: nil))

        // The upgraded app launches.
        app = try h.launch()
        XCTAssertEqual(app.filer.pendingCount, 1)
        await app.filer.processPending()
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == source.id })
        XCTAssertEqual(card.status, .needsAttention)
        XCTAssertEqual(card.problem, CaptureFiler.twoVersionsProblem)
        XCTAssertEqual(app.store.items(forCapture: card.id), [], "no version is chosen")
        XCTAssertEqual(app.store.captures.count, 1)
        XCTAssertTrue(app.queue.all().isEmpty)
        XCTAssertEqual(app.filer.pendingCount, 0)
        XCTAssertEqual(
            Set(app.workspace.sources.map { $0.segments.map(\.text) }),
            [[dan], [jan]],
            "both are in Notebook"
        )
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [lockedAlert], "no reminder for either name")
        XCTAssertEqual(h.center.pendingIds, [], "the one set from the words it had while locked is withdrawn")

        // Nothing is filed at the next launch either.
        app = try h.launch()
        await app.filer.processPending()
        XCTAssertEqual(app.store.captures.map(\.id), [card.id])
        XCTAssertEqual(app.store.items(forCapture: card.id), [])

        // Having checked Notebook, the user corrects it and organizes it from its card.
        let segment = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id }?.segments.first)
        try app.workspace.correctSegment(sourceId: source.id, segmentId: segment.id, newText: jan)
        let message = await app.filer.reorganize(captureId: card.id, with: .rulesOnly)
        XCTAssertNil(message)
        let checked = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        let item = try XCTUnwrap(app.store.items(forCapture: card.id).first)
        XCTAssertEqual(app.store.items(forCapture: card.id).count, 1)
        try assertCites(item, "Jan", segment: segment.id, in: checked)
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.pendingIds, [ReminderSync.identifierPrefix + item.id.uuidString])
        XCTAssertEqual(Set(h.center.bodies.dropFirst()), [item.title], "only the checked words are alerted")
    }

    func testFinalWordsThatDontFitACorrectionAreKeptForReviewNotFiled() async throws {
        let h = harness!
        let app = try h.launch()
        let (checkpoint, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        let segment = try h.correctWhileSpeaking(checkpoint, record: record, to: "Remind me to call Jan tomorrow at 5 pm", in: app)
        // The finished hearing rephrased it, so the correction can't be fitted into it.
        var finished = checkpoint
        finished.segments[0].text = "Please remind me tomorrow at 5 pm to ring Dan"
        let result = await app.filer.save(source: finished, record: record, language: .englishIndia)
        app.filer.endCapture(sourceId: checkpoint.id)

        guard case .filed(_, let items, _) = result else { return XCTFail("expected a filing, got \(result)") }
        let saved = try XCTUnwrap(app.workspace.sources.first { $0.id == checkpoint.id })
        XCTAssertEqual(
            saved.segments.map(\.text),
            ["Remind me to call Jan tomorrow at 5 pm", "Please remind me tomorrow at 5 pm to ring Dan"],
            "both versions are in Notebook"
        )
        XCTAssertEqual(saved.unmatchedHearing.map(\.text), ["Please remind me tomorrow at 5 pm to ring Dan"])
        XCTAssertEqual(items.count, 1, "one request, not one per version: \(items.map(\.title))")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.kind, .reminder)
        try assertCites(item, "Jan", segment: segment, in: saved)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts([item])
    }

    func testCaptureCorrectedWhileSpokenWaitsForUnlockBeforeAnyAlert() async throws {
        let h = harness!
        let app = try h.launch()
        let (checkpoint, record) = h.capture("Remind me to call Dan")
        let segment = try h.correctWhileSpeaking(checkpoint, record: record, to: "Remind me to call Jan", in: app)
        h.lock(app)
        var finished = checkpoint
        finished.segments[0].text = "Remind me to call Dan tomorrow at 5 pm"
        let result = await app.filer.save(source: finished, record: record, language: .englishIndia)
        app.filer.endCapture(sourceId: checkpoint.id)

        guard case .savedForLater(let note) = result else { return XCTFail("expected it to wait for unlock, got \(result)") }
        XCTAssertEqual(note, CaptureFiler.correctedWhileLockedNote)
        XCTAssertEqual(QuickCaptureCoordinator.presentation(of: result, heard: finished.segments[0].text, store: app.store).outcome.phase, .savedWhileLocked)
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [], "nothing is alerted from the words it heard")
        XCTAssertEqual(app.filer.pendingCount, 1)

        h.unlock(app)
        await app.filer.processPending()
        let saved = try XCTUnwrap(app.workspace.sources.first { $0.id == checkpoint.id })
        XCTAssertEqual(saved.segments.map(\.text), ["Remind me to call Jan tomorrow at 5 pm"])
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == checkpoint.id })
        XCTAssertEqual(card.status, .organized)
        let items = app.store.items(forCapture: card.id)
        XCTAssertEqual(items.count, 1)
        try assertCites(try XCTUnwrap(items.first), "Jan", segment: segment, in: saved)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
        XCTAssertEqual(app.filer.pendingCount, 0)
    }

    func testSealedCaptureShowsUnlockConfirmationAlongsideReminderPermissionWarning() async throws {
        let h = harness!
        let app = try h.launch()
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        h.lock(app)
        h.center.authorization = .notDetermined
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .filedWhileLocked(_, .needsPermission) = result else { return XCTFail("expected sealed, without alerts") }
        let shown = QuickCaptureCoordinator.presentation(of: result, heard: source.segments[0].text, store: app.store)
        XCTAssertEqual(shown.outcome.note, "Moves into your lists when you unlock. Open Mera Saathi once to allow reminder alerts.")
        XCTAssertTrue(h.center.added.isEmpty)
        XCTAssertEqual(h.center.authorizationRequests, 0)
    }

    func testFiledCaptureConfirmsWhileSettingsWaitAndClearedTimeIsNotAlerted() async throws {
        try await checkUnlockedConfirmation(pauseAdd: false, forget: false)
    }

    func testFailedReminderAddDoesNotClaimConfirmedAlertsForFiledItems() async throws {
        let h = harness!
        let app = try h.launch()
        h.center.rejectAdds = true
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .filed(_, let items, .unconfirmed) = result else { return XCTFail("only the filing is confirmed") }
        XCTAssertEqual(items.map(\.kind), [.reminder])
        XCTAssertTrue(h.center.pendingIds.isEmpty)
    }

    func testFiledCaptureConfirmsWhileSettingsWaitAndForgottenSourceIsNotAlerted() async throws {
        try await checkUnlockedConfirmation(pauseAdd: false, forget: true)
    }

    func testFiledCaptureConfirmsWhileAddWaitsAndClearedTimeWithdrawsLateAlert() async throws {
        try await checkUnlockedConfirmation(pauseAdd: true, forget: false)
    }

    func testFiledCaptureConfirmsWhileAddWaitsAndForgetWithdrawsLateAlert() async throws {
        try await checkUnlockedConfirmation(pauseAdd: true, forget: true)
    }

    private func checkUnlockedConfirmation(pauseAdd: Bool, forget: Bool) async throws {
        let h = harness!
        let app = try h.launch(confirmationWait: .milliseconds(50))
        let pause = NotificationPause()
        if pauseAdd { h.center.addPause = pause } else { h.center.settingsPause = pause }
        defer { pause.release() }
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        var result: CaptureFilingResult?
        let filing = Task {
            result = await app.filer.save(source: source, record: record, language: .englishIndia)
        }
        let paused = await waitUntil { pause.isWaiting }
        XCTAssertTrue(paused)
        let disk = OrganizerStore(directory: h.organizerDir, keyStore: h.keys)
        disk.load()
        let item = try XCTUnwrap(disk.items(forCapture: record.id).first, "already durable while iOS hasn't replied")
        XCTAssertEqual(item.kind, .reminder)
        let returned = await waitUntil { result != nil }
        XCTAssertTrue(returned, "a notification reply is not a prerequisite for confirming a durable filing")
        if let result {
            guard case .filed(_, _, .unconfirmed) = result else { return XCTFail("alert is still unconfirmed") }
            let shown = QuickCaptureCoordinator.presentation(of: result, heard: source.authoritativeText, store: app.store)
            XCTAssertEqual(shown.outcome.phase, .filed)
            XCTAssertEqual(shown.outcome.note, "Reminder alerts aren't confirmed yet.")
            XCTAssertEqual(shown.banner?.tone, .warning)
        }
        if forget {
            try app.workspace.forgetSource(id: source.id)
        } else {
            XCTAssertTrue(app.store.setDue(item.id, date: nil, hasTime: false))
        }
        pause.release()
        await filing.value
        try await h.waitPastReconcile()
        let id = ReminderSync.identifierPrefix + item.id.uuidString
        XCTAssertEqual(Set(h.center.added), pauseAdd ? [id] : [], "no send for a reminder that is no longer wanted")
        XCTAssertTrue(h.center.pendingIds.isEmpty, "an obsolete late add must be withdrawn")
    }

    func testUnlockDuringSealedStopFilesOnReleaseWithoutAnotherUnlock() async throws {
        try await checkUnlockDuringStop(withAnotherCapture: false)
    }

    func testSealedStopReleasedWhileUnlockIsFilingAnotherCaptureIsNotMissed() async throws {
        try await checkUnlockDuringStop(withAnotherCapture: true)
    }

    private func checkUnlockDuringStop(withAnotherCapture: Bool) async throws {
        let h = harness!
        let (other, otherRecord) = h.capture("Buy milk")
        let organizingOther = NotificationPause()
        defer { organizingOther.release() }
        let app = try h.launch { _ in
            let runner = CaptureOrganizerRunner()
            return { text, mode, lists, preference, language, now in
                if text == other.authoritativeText { await organizingOther.wait() }
                return await runner.organize(transcript: text, mode: mode, listNames: lists, preference: preference, language: language, now: now)
            }
        }
        if withAnotherCapture {
            _ = try app.workspace.saveQuickCapture(other)
            try app.queue.append(h.entry(for: otherRecord))
        }
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        h.lock(app)
        app.filer.beginCapture(sourceId: source.id)
        let pause = NotificationPause()
        h.center.settingsPause = pause
        defer { pause.release() }
        let stop = Task {
            let result = await app.filer.save(source: source, record: record, language: .englishIndia)
            app.filer.endCapture(sourceId: source.id)
            return result
        }
        let paused = await waitUntil { pause.isWaiting }
        XCTAssertTrue(paused)
        XCTAssertEqual(app.filer.lockedStage.sourceIds(), [source.id])
        h.unlock(app)
        let unlock = Task { await app.filer.processPending() }
        if withAnotherCapture {
            let organizing = await waitUntil { organizingOther.isWaiting }
            XCTAssertTrue(organizing)
        } else {
            await unlock.value
        }
        XCTAssertEqual(app.filer.inFlightSourceId, source.id)
        XCTAssertTrue(app.store.captures.isEmpty, "unlock doesn't file over the active Stop")
        let changes = app.changes
        pause.release()
        guard case .filedWhileLocked(let sealed, _) = await stop.value else { return XCTFail("expected a sealed filing") }
        organizingOther.release()
        await unlock.value
        let filed = await waitUntil { app.store.capture(record.id) != nil }
        XCTAssertTrue(filed, "releasing the active ID must finish the skipped unlock, without another drain request")
        XCTAssertEqual(app.store.captures.filter { $0.sourceId == source.id }.map(\.id), [sealed.record.id])
        XCTAssertEqual(app.store.items(forCapture: record.id).map(\.id), sealed.items.map(\.id))
        XCTAssertEqual(app.changes, changes + (withAnotherCapture ? 2 : 1), "each capture was filed exactly once")
        XCTAssertTrue(app.queue.all().isEmpty)
        XCTAssertTrue(app.filer.lockedStage.sourceIds().isEmpty)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(sealed.items)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testSealedCaptureConfirmsUnlockEvenWhileReminderSettingsArePending() async throws {
        let h = harness!
        let app = try h.launch(confirmationWait: .milliseconds(10))
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        h.lock(app)
        h.center.settingsDelay = .milliseconds(200)
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .filedWhileLocked(let sealed, let reminders) = result else { return XCTFail("expected a sealed filing") }
        XCTAssertEqual(reminders, .unconfirmed)
        let shown = QuickCaptureCoordinator.presentation(of: result, heard: source.segments[0].text, store: app.store)
        XCTAssertEqual(shown.outcome.phase, .filedWhileLocked)
        XCTAssertEqual(shown.outcome.note, "Moves into your lists when you unlock. Reminder alerts aren't confirmed yet.")
        XCTAssertTrue(h.center.added.isEmpty)
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [ReminderSync.identifierPrefix + (try XCTUnwrap(sealed.items.first)).id.uuidString])
        XCTAssertEqual(h.center.authorizationRequests, 0)
    }

    func testUncorrectedLockedCaptureIsStillAlertedAtOnce() async throws {
        let h = harness!
        let app = try h.launch()
        let (source, record) = h.capture("Remind me to stretch tomorrow at 6 pm")
        h.lock(app)
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .filedWhileLocked(let sealed, let reminders) = result else {
            return XCTFail("expected it organized while locked, got \(result)")
        }
        XCTAssertEqual(reminders, .scheduled(1))
        let reminderId = ReminderSync.identifierPrefix + (sealed.items.first?.id.uuidString ?? "")
        XCTAssertEqual(h.center.added, [reminderId], "scheduled before unlock")

        h.unlock(app)
        await app.filer.processPending()
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == source.id })
        XCTAssertEqual(card.itemIds, sealed.items.map(\.id), "filed with the same items")
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.pendingIds, [reminderId])
    }

    // MARK: - Organizing again from a card

    func testOrganizeWithRulesReportsADeniedWriteAndChangesNothing() async throws {
        let h = harness!
        var app = try h.launch()
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        try app.workspace.vault.saveSource(source)
        app.workspace.refreshAll()
        let card = try XCTUnwrap(app.store.commitDurably {
            app.store.recordCaptureProblem(record, problem: "Apple Intelligence couldn't run.")
        })
        // The user checks the transcript in Notebook, fixes it, then taps "Organize with rules".
        let segment = source.segments[0].id
        try app.workspace.correctSegment(sourceId: source.id, segmentId: segment, newText: "Remind me to call Jan tomorrow at 5 pm")
        try await h.waitPastReconcile()

        let changesBefore = app.changes
        try h.setWritable(h.organizerDir, false)
        let message = await app.filer.reorganize(captureId: card.id, with: .rulesOnly)
        let why = try XCTUnwrap(message, "a write that didn't happen isn't reported as success")
        XCTAssertTrue(why.hasPrefix("Couldn’t save your organized items"), why)
        XCTAssertTrue(why.hasSuffix("Nothing on this card changed; try again."), why)
        XCTAssertEqual(app.store.capture(card.id)?.status, .needsAttention)
        XCTAssertEqual(app.store.items(forCapture: card.id), [])
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])
        XCTAssertEqual(app.changes, changesBefore, "reminder observers hear nothing")

        // Reopened, the card is as it was; once the folder can be written, it is filed from the checked words.
        try h.setWritable(h.organizerDir, true)
        app = try h.launch()
        XCTAssertEqual(app.store.capture(card.id)?.status, .needsAttention)
        let retried = await app.filer.reorganize(captureId: card.id, with: .rulesOnly)
        XCTAssertNil(retried)
        let checked = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        let items = app.store.items(forCapture: card.id)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        try assertCites(item, "Jan", segment: segment, in: checked)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts([item])

        app = try h.launch()
        XCTAssertEqual(app.store.capture(card.id)?.status, .organized, "on disk")
    }

    // MARK: - Changed while it was being organized

    func testCorrectedThenLockedWhileOrganizingWaitsForUnlock() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        var app = try h.launch(organize: paused.organizer)
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        // After the organizer has read "Dan", the user corrects it to Jan in Notebook, then the iPhone locks.
        paused.whileOrganizing = { [app] in
            try app.workspace.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: "Remind me to call Jan tomorrow at 5 pm")
            h.lock(app)
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)

        XCTAssertEqual(paused.transcripts, [dan])
        guard case .savedForLater(let note) = result else { return XCTFail("expected it to wait for unlock, got \(result)") }
        XCTAssertEqual(note, CaptureFiler.changedWhileLockedNote)
        XCTAssertEqual(QuickCaptureCoordinator.presentation(of: result, heard: dan, store: app.store).outcome.phase, .savedWhileLocked)
        XCTAssertEqual(h.center.added, [], "the words it read are never requested")
        XCTAssertEqual(app.filer.lockedStage.sourceIds(), [], "nothing is sealed from them")
        XCTAssertEqual(app.filer.pendingCount, 1)
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])

        // Closed while locked; the next launch after unlock files it from the correction, once.
        h.unlockDevice()
        app = try h.launch()
        await app.filer.processPending()
        let corrected = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == source.id })
        XCTAssertEqual(card.status, .organized)
        let items = app.store.items(forCapture: card.id)
        XCTAssertEqual(items.count, 1)
        try assertCites(try XCTUnwrap(items.first), "Jan", segment: source.segments[0].id, in: corrected)
        XCTAssertEqual(app.filer.pendingCount, 0)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)

        app = try h.launch()
        await app.filer.processPending()
        XCTAssertEqual(app.store.captures.map(\.id), [card.id])
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
    }

    func testCaptureWaitingForUnlockAfterAChangeCanStillBeForgotten() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        var app = try h.launch(organize: paused.organizer)
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        paused.whileOrganizing = { [app] in
            try app.workspace.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: "Remind me to call Jan tomorrow at 5 pm")
            h.lock(app)
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .savedForLater(CaptureFiler.changedWhileLockedNote) = result else { return XCTFail("expected it to wait for unlock, got \(result)") }

        // Unlocked, the user forgets it in Notebook before it is organized.
        h.unlock(app)
        try app.workspace.forgetSource(id: source.id)
        await app.filer.processPending()
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertTrue(app.queue.all().isEmpty)
        app = try h.launch()
        await app.filer.processPending()
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertNil(app.workspace.sources.first { $0.id == source.id })
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])
    }

    func testForgottenThenLockedWhileOrganizingIsDropped() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        var app = try h.launch(organize: paused.organizer)
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        paused.whileOrganizing = { [app] in
            try app.workspace.forgetSource(id: source.id)
            h.lock(app)
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .forgotten = result else { return XCTFail("expected it dropped, got \(result)") }
        XCTAssertEqual(app.filer.lockedStage.sourceIds(), [])
        XCTAssertEqual(app.filer.pendingCount, 0)

        h.unlockDevice()
        app = try h.launch()
        await app.filer.processPending()
        XCTAssertTrue(app.store.captures.isEmpty)
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [])
    }

    func testLockedWhileOrganizingWithoutAChangeIsStillAlertedAtOnce() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        let app = try h.launch(organize: paused.organizer)
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        paused.whileOrganizing = { [app] in h.lock(app) }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        guard case .filedWhileLocked(let sealed, let reminders) = result else {
            return XCTFail("expected it filed while locked, got \(result)")
        }
        XCTAssertEqual(reminders, .scheduled(1))
        let item = try XCTUnwrap(sealed.items.first)
        try assertCites(item, "Dan", segment: source.segments[0].id, in: source)
        let reminderId = ReminderSync.identifierPrefix + item.id.uuidString
        XCTAssertEqual(h.center.added, [reminderId], "scheduled before unlock")

        h.unlock(app)
        await app.filer.processPending()
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == source.id })
        XCTAssertEqual(card.itemIds, sealed.items.map(\.id), "filed with the same items")
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.pendingIds, [reminderId])
    }

    func testCorrectedWhileOrganizingUnlockedIsFiledFromTheCorrection() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        let app = try h.launch(organize: paused.organizer)
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let jan = "Remind me to call Jan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        paused.whileOrganizing = { [app] in
            try app.workspace.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: jan)
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        XCTAssertEqual(paused.transcripts, [dan, jan])
        guard case .filed(_, let items, let reminders) = result else { return XCTFail("expected a filing, got \(result)") }
        XCTAssertEqual(reminders, .scheduled(1))
        XCTAssertEqual(items.count, 1)
        let corrected = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        try assertCites(try XCTUnwrap(items.first), "Jan", segment: source.segments[0].id, in: corrected)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
    }

    // MARK: - A correction saved just before protected data went away

    func testCorrectionSavedJustBeforeTheKeyWentAwayIsOrganizedNotTheOldWords() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        let app = try h.launch(organize: paused.organizer)
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let jan = "Remind me to call Jan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        paused.whileOrganizing = { [app] in
            h.keys.lockAfterNextWrite(of: h.journal(app))
            try app.workspace.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: jan)
            XCTAssertTrue(h.keys.isDeviceLocked, "protected data went away after the correction was written")
            XCTAssertTrue(app.workspace.isVaultLocked, "so Notebook couldn't read it back")
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        XCTAssertEqual(paused.transcripts, [dan, jan])
        guard case .filed(_, let items, let reminders) = result else { return XCTFail("expected a filing, got \(result)") }
        XCTAssertEqual(reminders, .scheduled(1))
        XCTAssertEqual(items.count, 1)
        let corrected = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        XCTAssertEqual(corrected.revision, source.revision + 1)
        try assertCites(try XCTUnwrap(items.first), "Jan", segment: source.segments[0].id, in: corrected)

        h.lock(app)
        h.unlock(app)
        await app.filer.processPending()
        XCTAssertEqual(app.store.captures.map(\.sourceId), [source.id])
        XCTAssertTrue(app.queue.all().isEmpty)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
    }

    func testCorrectionSavedJustBeforeTheLockIsFiledAloneAfterRelaunch() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        let app = try h.launch(organize: paused.organizer)
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let jan = "Remind me to call Jan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        paused.whileOrganizing = { [app] in
            h.keys.lockAfterNextWrite(of: h.journal(app))
            try app.workspace.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: jan)
            XCTAssertTrue(app.workspace.isVaultLocked, "the correction was written but couldn't be read back")
            h.lock(app)
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        XCTAssertEqual(paused.transcripts, [dan])
        guard case .savedForLater(CaptureFiler.changedWhileLockedNote) = result else { return XCTFail("expected it to wait for unlock, got \(result)") }
        XCTAssertTrue(app.store.captures.isEmpty)
        XCTAssertEqual(app.queue.all().map(\.sourceId), [source.id])
        try await h.waitPastReconcile()
        XCTAssertEqual(h.center.added, [], "nothing from the old words, even for a moment")

        h.unlockDevice()
        let relaunched = try h.launch()
        await relaunched.filer.processPending()
        let corrected = try XCTUnwrap(relaunched.workspace.sources.first { $0.id == source.id })
        XCTAssertEqual(corrected.revision, source.revision + 1)
        let card = try XCTUnwrap(relaunched.store.captures.first { $0.sourceId == source.id })
        let items = relaunched.store.items(forCapture: card.id)
        XCTAssertEqual(items.count, 1)
        try assertCites(try XCTUnwrap(items.first), "Jan", segment: source.segments[0].id, in: corrected)
        XCTAssertTrue(relaunched.queue.all().isEmpty)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
    }

    func testCorrectionThatCouldntBeSavedDoesntChangeWhatIsFiled() async throws {
        let h = harness!
        let paused = PausedOrganizer()
        var app = try h.launch(organize: paused.organizer)
        let dan = "Remind me to call Dan tomorrow at 5 pm"
        let (source, record) = h.capture(dan)
        paused.whileOrganizing = { [app] in
            let vault = app.workspace.vault.directory
            try h.setWritable(vault, false)
            XCTAssertThrowsError(try app.workspace.correctSegment(
                sourceId: source.id,
                segmentId: source.segments[0].id,
                newText: "Remind me to call Jan tomorrow at 5 pm"
            ))
            try h.setWritable(vault, true)
            XCTAssertFalse(app.workspace.correctedSourceIds.contains(source.id))
            XCTAssertEqual(app.workspace.lastReadRevisions[source.id], source.revision)
            // Notebook's next save writes the vault again.
            try app.workspace.saveTypedNote("Buy oat milk")
        }
        let result = await app.filer.save(source: source, record: record, language: .englishIndia)
        XCTAssertEqual(paused.transcripts, [dan])
        guard case .filed(_, let items, _) = result else { return XCTFail("expected a filing, got \(result)") }
        XCTAssertEqual(items.count, 1)

        app = try h.launch()
        let kept = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        XCTAssertEqual(kept.revision, source.revision)
        XCTAssertEqual(kept.segments.map(\.text), [dan])
        try assertCites(try XCTUnwrap(items.first), "Dan", segment: source.segments[0].id, in: kept)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(items)
    }

    // MARK: - Kept audio

    func testCapturesKeepTheirAudioAsKeepAudioSays() async throws {
        let h = harness!
        let app = try h.launch()
        // The DEBUG file source stands in for the microphone, feeding a capture's relay as it would.
        let kept = CaptureAudioRelay(keepsAudio: true)
        let notKept = CaptureAudioRelay(keepsAudio: false)
        let tone = DebugFileAudioSource(url: try h.syntheticWav(seconds: 1))
        await withCheckedContinuation { (ended: CheckedContinuation<Void, Never>) in
            do {
                try tone.start(onBuffer: { kept.receive($0); notKept.receive($0) }, onEnd: { ended.resume() }, onInterrupted: { _ in })
            } catch {
                XCTFail("\(error)")
                ended.resume()
            }
        }
        XCTAssertNotNil(kept.playbackSoFar(), "a checkpoint can carry the audio heard so far")
        let audio = try XCTUnwrap(kept.close())
        XCTAssertNil(notKept.close(), "nothing is encoded when audio isn't kept")
        XCTAssertGreaterThan(try AVAudioPlayer(data: audio).duration, 1, "the tone and its lead-in, playable")

        let day: Int64 = 24 * 3_600_000
        let choices: [(QuickCaptureAudioRetention, Int64?)] = [(.days7, 7 * day), (.days30, 30 * day), (.untilDeleted, nil), (.off, nil)]
        for (retention, keptFor) in choices {
            app.filer.settings.audioRetention = retention
            let (spoken, record) = h.capture("Buy milk")
            let result = await app.filer.save(source: spoken, record: record, language: .englishIndia, audio: audio)
            guard case .filed = result else { return XCTFail("\(retention): expected a filing, got \(result)") }
            XCTAssertEqual(app.store.captures.filter { $0.sourceId == spoken.id }.count, 1, "filed once")
            let saved = try XCTUnwrap(app.workspace.sources.first { $0.id == spoken.id })
            XCTAssertEqual(saved.segments.map(\.text), ["Buy milk"])
            if retention.keepsAudio {
                let chunk = try XCTUnwrap(saved.retainedAudio.first, "\(retention)")
                XCTAssertEqual(chunk.state, .available)
                XCTAssertEqual(chunk.expiresAtMs, keptFor.map { chunk.capturedAtMs + $0 }, "\(retention)")
                XCTAssertEqual(try app.workspace.vault.decryptRetainedAudioInMemory(sourceId: spoken.id, sequence: 1), audio)
            } else {
                XCTAssertEqual(saved.retainedAudio, [], "Don't keep keeps only the transcript")
                XCTAssertThrowsError(try app.workspace.vault.decryptRetainedAudioInMemory(sourceId: spoken.id, sequence: 1))
            }
        }
    }

    func testAudioOfACaptureFinishedWhileLockedIsKeptAndDeleteAudioKeepsItsWords() async throws {
        let h = harness!
        let app = try h.launch()
        let audio = try h.encodedTone()
        let (source, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        h.lock(app)
        let result = await app.filer.save(source: source, record: record, language: .englishIndia, audio: audio)
        guard case .filedWhileLocked(let sealed, .scheduled(1)) = result else { return XCTFail("expected it filed while locked, got \(result)") }

        h.unlock(app)
        await app.filer.processPending()
        XCTAssertEqual(app.store.captures.filter { $0.sourceId == source.id }.map(\.itemIds), [sealed.items.map(\.id)], "filed once, as sealed")
        let saved = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        XCTAssertEqual(saved.retainedAudio.first?.state, .available)
        XCTAssertEqual(try app.workspace.vault.decryptRetainedAudioInMemory(sourceId: source.id, sequence: 1), audio)

        try app.workspace.deleteAudioOnly(sourceId: source.id)
        let words = try XCTUnwrap(app.workspace.sources.first { $0.id == source.id })
        XCTAssertEqual(words.retainedAudio.first?.state, .deleted)
        XCTAssertEqual(words.segments, saved.segments)
        let item = try XCTUnwrap(app.store.items(forCapture: record.id).first)
        try assertCites(item, "Dan", segment: source.segments[0].id, in: words)
        try await h.waitPastReconcile()
        h.assertOnlyAlerts(sealed.items)
    }

    func testCaptureRecoveredAfterTheAppClosedKeepsTheAudioHeardSoFar() async throws {
        let h = harness!
        var app = try h.launch()
        let audio = try h.encodedTone()
        let (checkpoint, record) = h.capture("Remind me to call Dan tomorrow at 5 pm")
        app.filer.beginCapture(sourceId: checkpoint.id)
        app.filer.checkpoint(source: checkpoint, record: record, audio: audio)

        // Closed before Stop; the next launch files what was heard.
        app = try h.launch()
        await app.filer.processPending()
        let card = try XCTUnwrap(app.store.captures.first { $0.sourceId == checkpoint.id })
        XCTAssertTrue(card.recoveredAfterInterruption)
        XCTAssertEqual(try app.workspace.vault.decryptRetainedAudioInMemory(sourceId: checkpoint.id, sequence: 1), audio)
    }

    // MARK: - Starting from the background

    func testBackgroundStartThatIOSRefusesOpensTheAppInsteadOfFailing() async throws {
        let h = harness!
        let app = try h.launch()
        app.filer.settings.haptics = false
        let access = RefusingAudioAccess()
        let liveActivity = CaptureLiveActivityController()
        let capture = QuickCaptureCoordinator(
            filer: app.filer,
            settings: app.filer.settings,
            liveActivity: liveActivity,
            isRecorderBusy: { false },
            audio: access
        )

        // The Action button, a control, Siri or Shortcuts, with the app off screen.
        let result = await capture.start(mode: .organize, trigger: CaptureTriggerLabel.shortcut, canPrompt: false)
        XCTAssertEqual(result, .needsForeground(QuickCaptureCoordinator.openToListen), "the intent opens the app and starts there")
        XCTAssertEqual(access.activations, 1)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.activeCaptureID, "no capture a Stop could reach")
        XCTAssertNil(capture.banner)
        XCTAssertFalse(liveActivity.isRunning)
        XCTAssertNil(app.filer.inFlightSourceId)
        XCTAssertTrue(app.queue.all().isEmpty, "nothing to file")

        // On screen, the same refusal is reported rather than sent elsewhere.
        let inApp = await capture.start(mode: .organize, trigger: CaptureTriggerLabel.app, canPrompt: true)
        guard case .failed(let why) = inApp else { return XCTFail("expected a failure, got \(inApp)") }
        XCTAssertTrue(why.hasPrefix("Couldn't start the microphone"), why)
        XCTAssertEqual(access.activations, 2)
        XCTAssertEqual(capture.phase, .idle)
    }

    /// The item is a reminder whose title has `word` and whose citation is those words in `segment` of
    /// the transcript as it is now.
    private func assertCites(_ item: OrganizedItem, _ word: String, segment: UUID, in source: Source, line: UInt = #line) throws {
        XCTAssertEqual(item.kind, .reminder, line: line)
        XCTAssertTrue(item.title.contains(word), item.title, line: line)
        let evidence = try XCTUnwrap(item.evidence, "every filed item cites what was said", line: line)
        XCTAssertEqual(evidence.source, source.id, line: line)
        XCTAssertEqual(evidence.segment, segment, line: line)
        XCTAssertEqual(evidence.revision, source.revision, line: line)
        let quote = try XCTUnwrap(evidence.resolve(in: source), line: line)
        XCTAssertTrue(quote.contains(word), quote, line: line)
    }
}

// MARK: - Test doubles

/// Microphone and speech already allowed, but iOS refuses to start the session, as it did from the
/// background while Speak's session couldn't mix with other audio. Nothing is ever prompted or opened.
@MainActor
private final class RefusingAudioAccess: CaptureAudioAccess {
    private(set) var activations = 0
    var recordPermission: AVAudioApplication.recordPermission { .granted }
    var speechAuthorization: SFSpeechRecognizerAuthorizationStatus { .authorized }

    func requestRecordPermission() async -> Bool {
        XCTFail("No microphone prompt")
        return false
    }

    func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        XCTFail("No speech prompt")
        return .denied
    }

    func activateSession() throws {
        activations += 1
        throw NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Session activation failed"]
        )
    }

    func deactivateSession() {}
}

@MainActor
private final class NotificationPause {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    var isWaiting: Bool { !waiting.isEmpty }

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        released = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

/// Records what would be scheduled instead of asking iOS. Alerts are allowed.
@MainActor
private final class FakeNotificationCenter: ReminderRequestCenter {
    private(set) var added: [String] = []
    /// What each added notification says, in the same order.
    private(set) var bodies: [String] = []
    private(set) var authorizationRequests = 0
    private var pending: [String: UNNotificationRequest] = [:]
    var pendingIds: Set<String> { Set(pending.keys) }
    var settingsDelay: Duration?
    var settingsPause: NotificationPause?
    var addPause: NotificationPause?
    var rejectAdds = false
    var authorization: UNAuthorizationStatus = .authorized

    func settings() async -> (authorization: UNAuthorizationStatus, timeSensitive: UNNotificationSetting) {
        await settingsPause?.wait()
        if let settingsDelay { try? await Task.sleep(for: settingsDelay) }
        return (authorization, .enabled)
    }

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return true
    }

    func add(_ request: UNNotificationRequest) async throws {
        await addPause?.wait()
        if rejectAdds { throw CocoaError(.userCancelled) }
        added.append(request.identifier)
        bodies.append(request.content.body)
        pending[request.identifier] = request
    }

    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        Array(pending.values)
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for id in identifiers { pending[id] = nil }
    }
}

/// Organizes with the real rules, then runs `whileOrganizing` once before the result comes back, as if
/// the user did something while the organizer was still running.
@MainActor
private final class PausedOrganizer {
    var whileOrganizing: (() throws -> Void)?
    /// What the organizer read, each time it ran.
    private(set) var transcripts: [String] = []
    private let runner = CaptureOrganizerRunner()

    func organizer(_ workspace: MemoryWorkspaceModel) -> CaptureFiler.Organize {
        { [self] transcript, mode, listNames, preference, language, now in
            transcripts.append(transcript)
            let outcome = await runner.organize(
                transcript: transcript,
                mode: mode,
                listNames: listNames,
                preference: preference,
                language: language,
                now: now
            )
            if let act = whileOrganizing {
                whileOrganizing = nil
                do { try act() } catch { XCTFail("\(error)") }
            }
            return outcome
        }
    }
}

/// The install's keys (an `InMemoryKeyMaterialStore`), which can also go away at an exact moment: right
/// after the vault's journal is next written, before any key is read again.
private final class LabKeys: KeyMaterialStore, @unchecked Sendable {
    private let keys = InMemoryKeyMaterialStore()
    private var lockAfterWriting: (journal: URL, before: Data?)?

    var isDeviceLocked: Bool { keys.isDeviceLocked }

    func setDeviceLocked(_ locked: Bool) {
        lockAfterWriting = nil
        keys.setDeviceLocked(locked)
    }

    func lockAfterNextWrite(of journal: URL) {
        lockAfterWriting = (journal, try? Data(contentsOf: journal))
    }

    func saveKey(_ data: Data, account: String, tier: KeyProtectionTier) throws {
        lockIfWritten()
        try keys.saveKey(data, account: account, tier: tier)
    }

    func loadKey(account: String, tier: KeyProtectionTier) throws -> Data? {
        lockIfWritten()
        return try keys.loadKey(account: account, tier: tier)
    }

    func deleteKey(account: String, tier: KeyProtectionTier) throws {
        try keys.deleteKey(account: account, tier: tier)
    }

    private func lockIfWritten() {
        guard let armed = lockAfterWriting, (try? Data(contentsOf: armed.journal)) != armed.before else { return }
        lockAfterWriting = nil
        keys.setDeviceLocked(true)
    }
}

/// Organizes with the real rules, then corrects the transcript in Notebook while `sourceId` is set,
/// as if it were edited every time it was being organized.
@MainActor
private final class Churn {
    var sourceId: UUID?
    private(set) var runs = 0
    private let runner = CaptureOrganizerRunner()
    private let words = ["gently", "slowly", "calmly", "carefully", "properly"]

    func organizer(_ workspace: MemoryWorkspaceModel) -> CaptureFiler.Organize {
        { [self] transcript, mode, listNames, preference, language, now in
            let outcome = await runner.organize(
                transcript: transcript,
                mode: mode,
                listNames: listNames,
                preference: preference,
                language: language,
                now: now
            )
            if let id = sourceId,
               let source = workspace.sources.first(where: { $0.id == id }),
               source.segments.map(\.text).joined(separator: "\n") == transcript,
               let segment = source.segments.first {
                runs += 1
                try? workspace.correctSegment(
                    sourceId: id,
                    segmentId: segment.id,
                    newText: "Remind me to stretch \(words[runs % words.count]) tomorrow at 6 pm"
                )
            }
            return outcome
        }
    }
}

@MainActor
private struct LaunchedApp {
    let workspace: MemoryWorkspaceModel
    let store: OrganizerStore
    let queue: PendingQuickCaptureQueue
    let filer: CaptureFiler
    private let observer: ChangeCounter

    init(workspace: MemoryWorkspaceModel, store: OrganizerStore, queue: PendingQuickCaptureQueue, filer: CaptureFiler, observer: ChangeCounter) {
        self.workspace = workspace
        self.store = store
        self.queue = queue
        self.filer = filer
        self.observer = observer
    }

    /// How often the organizer told its observers (reminders, widgets) about a change.
    var changes: Int { observer.count }
}

@MainActor
private final class ChangeCounter {
    var count = 0
}

/// One app install: the vault and organizer folders and the keys survive a relaunch.
@MainActor
private final class Harness {
    let base: URL
    let keys = LabKeys()
    let center = FakeNotificationCenter()
    private let defaultsSuite = "dev.phonememory.ios.tests.\(UUID().uuidString)"
    private var writableAgain: [URL] = []

    var vaultBase: URL { base.appendingPathComponent("PhoneMemoryVault", isDirectory: true) }
    var organizerDir: URL { base.appendingPathComponent("PhoneMemoryOrganizer", isDirectory: true) }

    init() throws {
        // Inside the simulator app's own container.
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        base = caches.appendingPathComponent("CaptureFilerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: organizerDir, withIntermediateDirectories: true)
    }

    func cleanUp() {
        DebugHooks.simulatedLock = false
        keys.setDeviceLocked(false)
        for dir in writableAgain { try? setWritable(dir, true) }
        try? FileManager.default.removeItem(at: base)
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
    }

    func directory(_ name: String) throws -> URL {
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func setWritable(_ dir: URL, _ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: dir.path)
        if !writable { writableAgain.append(dir) }
    }

    /// Builds the filer as `AppServices` does, with the pending note's fallback in the vault folder
    /// unless another is given.
    func launch(
        noteFallback: URL? = nil,
        confirmationWait: Duration = .seconds(3),
        organize: ((MemoryWorkspaceModel) -> CaptureFiler.Organize)? = nil
    ) throws -> LaunchedApp {
        let workspace = try MemoryWorkspaceModel(
            baseDirectoryURL: vaultBase,
            keyStore: keys,
            credentialStore: InMemoryCredentialStore()
        )
        let store = OrganizerStore(directory: organizerDir, keyStore: keys, saveDelay: 0)
        let queue = PendingQuickCaptureQueue(directory: organizerDir, fallbackDirectory: noteFallback ?? workspace.vault.directory)
        let settings = CaptureSettings(defaults: UserDefaults(suiteName: defaultsSuite)!)
        settings.organizer = .rulesOnly
        let reminders = ReminderScheduler(center: center, confirmationWait: confirmationWait)
        let filer = CaptureFiler(
            workspace: workspace,
            store: store,
            settings: settings,
            pending: queue,
            lockedStage: LockedCaptureStage(organizerDirectory: organizerDir),
            reminders: reminders,
            organize: organize?(workspace)
        )
        let observer = ChangeCounter()
        workspace.onSourceForgotten = { id in
            filer.sourceForgotten(id)
            store.handleSourceForgotten(id)
            try? queue.remove(sourceId: id)
            filer.lockedStage.remove(sourceId: id)
        }
        workspace.onSourceCorrected = { old, new in
            store.handleSourceCorrected(old: old, new: new)
        }
        store.onChange = { document in
            observer.count += 1
            reminders.scheduleReconcile(items: document.items, canAskPermission: false)
        }
        reminders.protectedItemIds = { filer.protectedReminderIds }
        store.load()
        return LaunchedApp(workspace: workspace, store: store, queue: queue, filer: filer, observer: observer)
    }

    func capture(_ text: String, at date: Date = Date()) -> (Source, CaptureRecord) {
        let source = Source.quickCapture(createdAt: date, text: text, producer: "test-asr", durationMs: 2500)
        let record = CaptureRecord(
            sourceId: source.id,
            createdAt: date,
            durationMs: 2500,
            localeIdentifier: CaptureLanguage.englishIndia.rawValue,
            speechEngine: "Test",
            mode: .organize,
            trigger: "Test",
            organizer: nil,
            organizerReason: ""
        )
        return (source, record)
    }

    func entry(for record: CaptureRecord) -> PendingQuickCapture {
        PendingQuickCapture(
            sourceId: record.sourceId,
            createdAt: record.createdAt,
            durationMs: record.durationMs,
            localeIdentifier: record.localeIdentifier,
            speechEngine: record.speechEngine,
            mode: record.mode,
            trigger: record.trigger
        )
    }

    /// A synthetic tone as a WAV file, for the DEBUG file source that stands in for the microphone.
    func syntheticWav(seconds: Double) throws -> URL {
        let url = base.appendingPathComponent("tone-\(UUID().uuidString).wav")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            samples[i] = Float(sin(2 * .pi * 440 * Double(i) / 16_000) * 0.25)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
        return url
    }

    /// Half a second of synthetic tone, compressed as Speak keeps a capture's audio.
    func encodedTone() throws -> Data {
        let writer = try InMemoryAacCaptureWriter()
        writer.appendMono16kSamples((0..<8_000).map { Float(sin(2 * .pi * 330 * Double($0) / 16_000) * 0.25) })
        return writer.flushAndReset()
    }

    /// A staged copy of later words that can't be opened, so it is never merged.
    func stageUnreadableCopy(of source: Source, in workspace: MemoryWorkspaceModel) throws {
        let staged = workspace.vault.directory.appendingPathComponent("staged-sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("not a sealed copy".utf8).write(to: staged.appendingPathComponent("\(source.createdAt)-\(source.id.uuidString).stage"))
    }

    /// A copy staged by an earlier version of the app: the bare transcript, not saying whether it was a
    /// checkpoint.
    func stageLegacyCopy(_ source: Source, in workspace: MemoryWorkspaceModel) throws {
        let staged = workspace.vault.directory.appendingPathComponent("staged-sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        let sealed = try workspace.vault.sealForUnlock(JSONEncoder().encode(source))
        try sealed.write(to: staged.appendingPathComponent("\(source.createdAt)-\(source.id.uuidString).stage"))
    }

    /// Starts a capture whose checkpoint shows in Notebook and is corrected there while it is still
    /// spoken. Returns the corrected segment.
    func correctWhileSpeaking(_ checkpoint: Source, record: CaptureRecord, to corrected: String, in app: LaunchedApp) throws -> UUID {
        app.filer.beginCapture(sourceId: checkpoint.id)
        app.filer.checkpoint(source: checkpoint, record: record)
        app.workspace.refreshAll()
        let segment = try XCTUnwrap(app.workspace.sources.first { $0.id == checkpoint.id }?.segments.first)
        try app.workspace.correctSegment(sourceId: checkpoint.id, segmentId: segment.id, newText: corrected)
        return segment.id
    }

    /// The vault's journal, rewritten whenever a transcript or correction is saved.
    func journal(_ app: LaunchedApp) -> URL {
        app.workspace.vault.directory.appendingPathComponent("journal.enc")
    }

    /// Protected data goes away, as when the iPhone locks.
    func lock(_ app: LaunchedApp) {
        DebugHooks.simulatedLock = true
        keys.setDeviceLocked(true)
        app.store.lock()
        app.workspace.handleVaultLockTransition(locked: true)
    }

    /// Protected data is back, before the app hears of it (or before it is launched again).
    func unlockDevice() {
        DebugHooks.simulatedLock = false
        keys.setDeviceLocked(false)
    }

    func unlock(_ app: LaunchedApp) {
        unlockDevice()
        app.workspace.handleVaultLockTransition(locked: false)
        app.store.loadIfNeeded()
    }

    /// Every notification requested, and every one still pending, is one of `items`' (an identical
    /// request sent twice replaces itself in iOS).
    func assertOnlyAlerts(_ items: [OrganizedItem], line: UInt = #line) {
        let ids = Set(items.map { ReminderSync.identifierPrefix + $0.id.uuidString })
        XCTAssertEqual(Set(center.added), ids, line: line)
        XCTAssertEqual(center.pendingIds, ids, line: line)
        XCTAssertEqual(Set(center.bodies), Set(items.map(\.title)), line: line)
    }

    /// Past the reminder scheduler's debounced reconcile.
    func waitPastReconcile() async throws {
        try await Task.sleep(for: .milliseconds(700))
    }
}
