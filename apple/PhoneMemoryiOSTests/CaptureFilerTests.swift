import AVFoundation
import MemoryCore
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
        let reminderId = ReminderScheduler.identifierPrefix + (items.first?.id.uuidString ?? "")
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
        XCTAssertEqual(h.center.added, items.map { ReminderScheduler.identifierPrefix + $0.id.uuidString })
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
}

// MARK: - Test doubles

/// Records what would be scheduled instead of asking iOS. Alerts are allowed.
@MainActor
private final class FakeNotificationCenter: ReminderNotificationCenter {
    private(set) var added: [String] = []
    private(set) var authorizationRequests = 0
    private var pending: [String: UNNotificationRequest] = [:]

    func settings() async -> (authorization: UNAuthorizationStatus, timeSensitive: UNNotificationSetting) {
        (.authorized, .enabled)
    }

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return true
    }

    func add(_ request: UNNotificationRequest) async throws {
        added.append(request.identifier)
        pending[request.identifier] = request
    }

    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        Array(pending.values)
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for id in identifiers { pending[id] = nil }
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
    let keys = InMemoryKeyMaterialStore()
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
        let reminders = ReminderScheduler(center: center)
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

    /// A staged copy of later words that can't be opened, so it is never merged.
    func stageUnreadableCopy(of source: Source, in workspace: MemoryWorkspaceModel) throws {
        let staged = workspace.vault.directory.appendingPathComponent("staged-sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("not a sealed copy".utf8).write(to: staged.appendingPathComponent("\(source.createdAt)-\(source.id.uuidString).stage"))
    }

    /// Past the reminder scheduler's debounced reconcile.
    func waitPastReconcile() async throws {
        try await Task.sleep(for: .milliseconds(700))
    }
}
