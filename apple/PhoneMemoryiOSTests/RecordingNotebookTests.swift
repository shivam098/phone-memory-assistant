import MemoryCore
import XCTest
@testable import PhoneMemoryiOS

@MainActor
final class RecordingNotebookTests: XCTestCase {
    @MainActor private final class PowerState {
        var value: PowerThermalEligibility
        init(_ value: PowerThermalEligibility) { self.value = value }
    }

    private let directory = URL.cachesDirectory.appendingPathComponent("notebook-tests-\(UUID())")
    private let suite = "notebook-tests-\(UUID())"
    private let keys = InMemoryKeyMaterialStore()
    private let power = PowerThermalEligibility(isOnExternalPower: true, isLowPowerModeEnabled: false, thermalState: .nominal)

    private struct Speech: OnDeviceSpeechTranscriber {
        let isReady = true
        let producerId = "synthetic"
        func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment] {
            let words = aacData.first == 1 ? ["I need to pack", "the नीला compass."] :
                ["Idea: violet lanterns.", "Remind me to inspect the lamps tomorrow at 9 am."]
            return words.enumerated().map { Segment(order: Int64($0.offset), text: $0.element, provenance: .localAsr) }
        }
    }

    private final class NoTransport: CloudTransport {
        func postAudio(url: URL, apiKey: String, metadataJson: String, audioBytes: Data, mimeType: String) throws -> String {
            XCTFail("Filing must not send audio"); throw URLError(.cancelled)
        }
        func postJson(url: URL, apiKey: String, jsonBody: String) throws -> String {
            XCTFail("Filing must not send transcripts"); throw URLError(.cancelled)
        }
        func cancelInFlight() {}
    }

    override func tearDown() async throws {
        keys.setDeviceLocked(false)
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func open() throws -> MemoryWorkspaceModel {
        try MemoryWorkspaceModel(baseDirectoryURL: directory, keyStore: keys, credentialStore: InMemoryCredentialStore(),
                                 transcriber: Speech(), transport: NoTransport())
    }

    private func settings(_ preference: OrganizerPreference) -> CaptureSettings {
        let value = CaptureSettings(defaults: UserDefaults(suiteName: suite)!)
        value.organizer = preference
        return value
    }

    private func enqueue(_ ws: MemoryWorkspaceModel, mode: CaptureMode, immediate: Bool) throws -> UUID {
        try ws.enqueueCompletedCapture(aacData: Data([mode == .dictaphone ? 1 : 2]), createdAtMs: 1_800_000_000_000,
            mode: mode, processPolicy: immediate ? .onStop : .onCharge, bufferPolicy: .off,
            coverage: Coverage(sample: 32_000, speechSamples: 32_000, mode: mode), shouldProcessImmediately: immediate)
        return try XCTUnwrap(ws.pendingRecords.first { $0.mode == mode }?.id)
    }

    func testOnStopAndSealedChargingRecordingsFileOnceAgainstTheirOwnSegments() async throws {
        let ws = try open()
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.rulesOnly), eligibility: { self.power })
        let speak = Source(createdAt: 8, origin: .quickCapture, text: "Idea: private mint postcards.")
        try ws.saveQuickCapture(speak)
        let dictaphone = try enqueue(ws, mode: .dictaphone, immediate: true)
        for _ in 0..<200 where ws.isProcessingNow { try await Task.sleep(for: .milliseconds(10)) }
        await filer.worker?.value
        let first = try XCTUnwrap(ws.sources.first { $0.id == dictaphone })
        let task = try XCTUnwrap(first.recordingFiling?.items.first)
        XCTAssertEqual(first.notebookSection, .intentional)
        XCTAssertEqual(first.recordingFiling?.items.count, 1)
        XCTAssertEqual(task.kind, .task)
        XCTAssertEqual(task.evidence.map(\.segment), first.segments.map(\.id))
        XCTAssertTrue(task.evidence.compactMap { $0.resolve(in: first) }.joined(separator: " ").contains("नीला compass"))
        let episode = try enqueue(ws, mode: .companion, immediate: false)
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        await ws.runAutomaticChargingPass(allowCloud: false) { power }
        XCTAssertTrue(ws.sources.isEmpty)
        XCTAssertTrue(ws.pendingRecords.isEmpty)
        XCTAssertTrue(ws.vault.hasStagedCopy(of: episode))
        XCTAssertNil(filer.worker)

        keys.setDeviceLocked(false)
        ws.handleVaultLockTransition(locked: false)
        await filer.worker?.value
        let companion = try XCTUnwrap(ws.sources.first { $0.id == episode })
        XCTAssertEqual(companion.notebookSection, .companion)
        let filing = try XCTUnwrap(companion.recordingFiling)
        XCTAssertEqual(filing.items.map(\.kind), [.note, .reminder])
        XCTAssertEqual(filing.engine, .rules)
        XCTAssertTrue(filing.reason.contains("rules"))
        XCTAssertTrue(filing.items.flatMap(\.evidence).allSatisfy { $0.resolve(in: companion) != nil })
        XCTAssertNil(ws.sources.first { $0.id == speak.id }?.recordingFiling)
        ws.runSearch(query: "violet", section: .intentional)
        XCTAssertFalse(ws.searchHits.contains { $0.sourceId == episode })
        ws.runSearch(query: "violet", section: .companion)
        XCTAssertTrue(ws.searchHits.contains { $0.sourceId == episode })

        let reopened = try open()
        let next = RecordingNotebookFiler(workspace: reopened, settings: settings(.rulesOnly))
        XCTAssertNil(next.worker)
        XCTAssertEqual(Set(reopened.sources.map(\.id)), [speak.id, dictaphone, episode])
        XCTAssertEqual(reopened.sources.first { $0.id == episode }?.recordingFiling, filing)
        XCTAssertEqual(reopened.sources.first { $0.id == dictaphone }?.recordingFiling, first.recordingFiling)
    }

    func testCorrectionAndForgetDuringOrganizationInvalidateLateResults() async throws {
        let ws = try open()
        let source = Source(createdAt: 100, origin: .listening, text: "Remind me to order the old lantern.")
        try ws.vault.saveSource(source)
        ws.refreshAll()
        var readings: [String] = []
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.rulesOnly), eligibility: { self.power }) { text, _, lists, _, _, date in
            XCTAssertTrue(lists.isEmpty)
            readings.append(text)
            do {
                if readings.count == 1 {
                    try ws.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: "Idea: corrected lantern.")
                } else if readings.count == 3 {
                    try ws.forgetSource(id: source.id)
                }
            } catch { XCTFail("Could not change the in-flight source: \(error)") }
            return .organized(RulesOrganizer(now: date).organize(text), reason: "Test")
        }
        await filer.worker?.value
        let corrected = try XCTUnwrap(ws.sources.first)
        XCTAssertEqual(readings, [source.text, corrected.text])
        XCTAssertEqual(corrected.recordingFiling?.items.map(\.kind), [.note])
        XCTAssertEqual(corrected.recordingFiling?.items.first?.evidence.first?.resolve(in: corrected), "Idea: corrected lantern")
        try ws.correctSegment(sourceId: source.id, segmentId: source.segments[0].id, newText: "Idea: forgotten lantern.")
        XCTAssertNil(ws.sources.first?.recordingFiling)
        await filer.worker?.value
        let reopened = try open()
        XCTAssertTrue(reopened.sources.isEmpty)
        XCTAssertTrue(reopened.vault.wasForgotten(source.id))
    }

    func testAIOnlyWaitsAcrossRelaunchAndRulesRequiresExplicitRetry() async throws {
        let ws = try open()
        let source = Source(createdAt: 100, origin: .dictaphone, text: "Idea: blue lanterns.")
        try ws.vault.saveSource(source)
        ws.refreshAll()
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.appleIntelligenceOnly), eligibility: { self.power }) { _, _, _, preference, _, _ in
            XCTAssertEqual(preference, .appleIntelligenceOnly)
            return .needsAttention(problem: "Test: model unavailable.")
        }
        await filer.worker?.value
        let reopened = try open()
        let next = RecordingNotebookFiler(workspace: reopened, settings: settings(.automatic), eligibility: { self.power })
        XCTAssertNil(next.worker, "A waiting source must not silently switch to rules on launch.")
        let waiting = try XCTUnwrap(reopened.sources.first?.recordingFiling)
        XCTAssertNil(waiting.engine)
        XCTAssertEqual(waiting.reason, "Test: model unavailable.")
        next.retry(source.id, with: .rulesOnly)
        await next.worker?.value
        let result = try XCTUnwrap(reopened.sources.first?.recordingFiling)
        XCTAssertEqual(result.engine, .rules)
        XCTAssertEqual(result.items.map(\.kind), [.note])
    }

    func testAutomaticUsesLocalRunnerAndReportsTheActualEngine() async throws {
        let ws = try open()
        try ws.vault.saveSource(Source(createdAt: 100, origin: .dictaphone, text: "Idea: violet lanterns."))
        ws.refreshAll()
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.automatic), eligibility: { self.power })
        await filer.worker?.value
        let filing = try XCTUnwrap(ws.sources.first?.recordingFiling)
        XCTAssertTrue([.appleIntelligence, .rules].contains(filing.engine))
        XCTAssertEqual(filing.items.first?.kind, .note)
        XCTAssertFalse(filing.reason.isEmpty)
        print("Recorder Automatic: \(filing.engine?.label ?? "None") — \(filing.reason)")
    }

    func testCompanionWaitsForPowerButAnExplicitRetryOnlyOrganizesOneSource() async throws {
        let ws = try open()
        let first = Source(createdAt: 100, origin: .listening, text: "Idea: violet lanterns.")
        let second = Source(createdAt: 200, origin: .listening, text: "Idea: rose lanterns.")
        for source in [first, second] { try ws.vault.saveSource(source) }
        ws.refreshAll()
        let current = PowerState(power)
        current.value.isOnExternalPower = false
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.rulesOnly), eligibility: { current.value })
        XCTAssertNil(filer.worker)
        current.value.thermalState = .serious
        filer.retry(first.id)
        await filer.worker?.value
        XCTAssertTrue(ws.sources.allSatisfy { $0.recordingFiling == nil })
        current.value.thermalState = .nominal
        filer.retry(first.id)
        await filer.worker?.value
        XCTAssertEqual(ws.sources.filter { $0.recordingFiling != nil }.map(\.id), [first.id])
        current.value.isOnExternalPower = true
        filer.enqueueMissing()
        await filer.worker?.value
        XCTAssertTrue(ws.sources.allSatisfy { $0.recordingFiling?.items.count == 1 })
    }

    func testFailedClassificationWriteLeavesOnlyTheTranscriptForRetry() async throws {
        let ws = try open()
        let source = Source(createdAt: 100, origin: .dictaphone, text: "Idea: blue lanterns.")
        try ws.vault.saveSource(source)
        ws.refreshAll()
        let dir = ws.vault.directory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir) }
        let filer = RecordingNotebookFiler(workspace: ws, settings: settings(.rulesOnly), eligibility: { self.power })
        await filer.worker?.value
        XCTAssertTrue(filer.failedWrites.contains(source.id))
        XCTAssertNil(ws.sources.first?.recordingFiling)
        XCTAssertNil(try ws.vault.sources().first?.recordingFiling)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
        let reopened = try open()
        let next = RecordingNotebookFiler(workspace: reopened, settings: settings(.rulesOnly), eligibility: { self.power })
        await next.worker?.value
        XCTAssertEqual(reopened.sources.first?.recordingFiling?.items.map(\.kind), [.note])
    }
}
