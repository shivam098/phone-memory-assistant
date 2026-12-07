import AVFoundation
import XCTest
@testable import MemoryCore

@MainActor
final class RecordingConsentTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let keys = InMemoryKeyMaterialStore()
    private let credentials = InMemoryCredentialStore()
    private let wire = Wire()
    private let destination = CloudEndpointConfig(endpointUrl: "https://synthetic.invalid/audio", modelId: "test", credentialKeyId: "default-byok")
    private let power = PowerThermalEligibility(isOnExternalPower: true, isLowPowerModeEnabled: false, thermalState: .nominal)

    private struct Local: OnDeviceSpeechTranscriber {
        let isReady = true
        let producerId = "synthetic local"
        func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment] {
            [Segment(order: 0, text: "Synthetic local result", provenance: .localAsr, producer: producerId)]
        }
    }

    @MainActor private final class Wire: CloudTransport {
        var audio: [Data] = []
        var metadata: String?
        var mime: String?
        var urls: [URL] = []
        var questions: [String] = []
        var reject = false
        var started: XCTestExpectation?
        var suspended: CheckedContinuation<Void, Never>?
        func postAudio(url: URL, apiKey: String, metadataJson: String, audioBytes: Data, mimeType: String) async throws -> String {
            urls.append(url); audio.append(audioBytes)
            metadata = metadataJson; mime = mimeType
            if reject { throw URLError(.cannotConnectToHost) }
            if let started {
                await withCheckedContinuation { suspended = $0; started.fulfill() }
            }
            return #"{"segments":[{"text":"Synthetic cloud result"}]}"#
        }
        func postJson(url: URL, apiKey: String, jsonBody: String) throws -> String {
            questions.append(jsonBody)
            throw URLError(.cancelled)
        }
        func cancelInFlight() {
            // Simulate a late, otherwise valid success racing cancellation.
            suspended?.resume(); suspended = nil
        }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func open() throws -> MemoryWorkspaceModel {
        try MemoryWorkspaceModel(baseDirectoryURL: directory, keyStore: keys, credentialStore: credentials, transcriber: Local(), transport: wire)
    }

    private func configure(_ ws: MemoryWorkspaceModel) throws {
        var settings = ws.providerSettings
        settings.offlineOnly = false
        settings.cloudConfigs[.speechAsr] = destination
        try ws.persistSettings(settings)
        try credentials.putApiKey(credentialKeyId: destination.credentialKeyId, credentialClass: .vaultCloud, apiKey: "synthetic")
    }

    @discardableResult
    private func enqueue(_ ws: MemoryWorkspaceModel, _ byte: UInt8, _ mode: CaptureMode, route: AudioProcessingRoute? = nil) throws -> UUID {
        try ws.enqueueCompletedCapture(aacData: Data([byte]), createdAtMs: 1000, mode: mode, processPolicy: .onCharge, bufferPolicy: .off,
            coverage: Coverage(phase: .stopped, sample: 16_000, lastAt: 2000, mode: mode), shouldProcessImmediately: false,
            route: route ?? ws.providerSettings.captureRoute(for: mode))
        return try XCTUnwrap(ws.pendingRecords.last?.id)
    }

    func testModeGrantAppliesOnlyToNewStartsAndSurvivesAuthorizedRetry() async throws {
        let ws = try open()
        try configure(ws)
        let preStart = ws.providerSettings.captureRoute(for: .companion)
        try ws.setModeCloud(.companion, destination: destination)
        // A session which already started local can finish/split after the settings change.
        let prior = try enqueue(ws, 1, .companion, route: preStart)
        let other = try enqueue(ws, 2, .dictaphone)
        let current = try enqueue(ws, 3, .companion)
        await ws.runAutomaticChargingPass(allowCloud: false) { power }
        XCTAssertTrue(wire.audio.isEmpty)
        XCTAssertEqual(Set(ws.sources.map(\.id)), [prior, other])
        XCTAssertTrue(ws.sources.allSatisfy { $0.transcriptionBadge == "Offline" })
        wire.reject = true
        await ws.runAutomaticChargingPass { power }
        XCTAssertEqual(ws.pendingRecords.map(\.id), [current])
        XCTAssertEqual(wire.audio, [Data([3])])
        wire.reject = false
        let retry = try open()
        await retry.runAutomaticChargingPass { power }
        XCTAssertEqual(wire.audio, [Data([3]), Data([3])])
        XCTAssertEqual(wire.urls.map(\.absoluteString), [destination.endpointUrl, destination.endpointUrl])
        XCTAssertTrue(retry.sources.first(where: { $0.id == current })?.transcriptionBadge?.contains(destination.destinationLabel) == true)
        XCTAssertTrue(retry.pendingRecords.isEmpty)
    }

    func testImportsRequireIndividualApprovalAndDoNotInheritDictaphoneOrSiblingGrant() async throws {
        let ws = try open()
        try configure(ws)
        try ws.setModeCloud(.dictaphone, destination: destination)
        let url = directory.appendingPathComponent("synthetic.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        buffer.floatChannelData![0].update(repeating: 0, count: 16000)
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        try ws.importFile(from: url); try ws.importFile(from: url)
        let first = try XCTUnwrap(ws.pendingRecords.first)
        let second = try XCTUnwrap(ws.pendingRecords.last)
        XCTAssertTrue(first.importedAudio == true && first.id != second.id)
        await ws.runAutomaticChargingPass { power }
        XCTAssertTrue(wire.audio.isEmpty)
        XCTAssertTrue(ws.sources.isEmpty)
        try ws.setPendingCloud(id: first.id, destination: destination)
        let retry = try open()
        await retry.runAutomaticChargingPass { power }
        XCTAssertEqual(wire.audio, [try Data(contentsOf: url)])
        XCTAssertEqual(wire.mime, "audio/wav")
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((wire.metadata ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(meta["sampleRate"] as? Int, 8000)
        XCTAssertEqual(meta["durationSeconds"] as? Int, 2)
        XCTAssertEqual(retry.pendingRecords.map(\.id), [second.id])
        let imported = try XCTUnwrap(retry.sources.first { $0.id == first.id })
        XCTAssertEqual(imported.notebookSection, .other)
        XCTAssertFalse(imported.isRecorderTranscript)
    }

    func testLeftoverQueueEntryCannotResendOrRecreateACorrectedOrForgottenRecording() async throws {
        let ws = try open()
        try configure(ws)
        try ws.setModeCloud(.dictaphone, destination: destination)
        let id = try enqueue(ws, 7, .dictaphone)
        let queue = directory.appendingPathComponent("pending")
        let manifest = queue.appendingPathComponent("pending.manifest.enc")
        let audio = queue.appendingPathComponent(try XCTUnwrap(ws.pendingRecords.first).encryptedAudioFilename)
        let entry = try Data(contentsOf: manifest), sealedAudio = try Data(contentsOf: audio)
        func restoreLeftover() throws {
            try sealedAudio.write(to: audio)
            try entry.write(to: manifest)
        }
        await ws.runAutomaticChargingPass { power }
        let segment = try XCTUnwrap(ws.sources.first?.segments.first)
        try ws.correctSegment(sourceId: id, segmentId: segment.id, newText: "Corrected lantern.")
        try restoreLeftover()
        await ws.runAutomaticChargingPass { power }
        XCTAssertEqual(ws.sources.first?.text, "Corrected lantern.")
        XCTAssertTrue(ws.pendingRecords.isEmpty)
        try ws.forgetSource(id: id)
        try restoreLeftover()
        let reopened = try open()
        await reopened.runAutomaticChargingPass { power }
        XCTAssertTrue(reopened.sources.isEmpty)
        XCTAssertTrue(reopened.pendingRecords.isEmpty)
        XCTAssertTrue(reopened.vault.wasForgotten(id))
        XCTAssertEqual(wire.audio.count, 1)
    }

    func testModeRevocationEndpointChangesAndOfflineOnlyDoNotRevivePendingGrants() async throws {
        let ws = try open()
        try configure(ws)
        try ws.setModeCloud(.dictaphone, destination: destination)
        let pending = try enqueue(ws, 7, .dictaphone)
        try ws.setModeCloud(.dictaphone, destination: nil)
        try ws.setModeCloud(.dictaphone, destination: destination)
        await ws.runAutomaticChargingPass { power }
        XCTAssertFalse(ws.mayUpload(try XCTUnwrap(ws.pendingRecords.first)))
        try ws.setPendingCloud(id: pending, destination: destination)
        var settings = ws.providerSettings
        settings.cloudConfigs[.speechAsr]?.endpointUrl += "/new"
        try ws.persistSettings(settings)
        XCTAssertThrowsError(try ws.setPendingCloud(id: pending, destination: destination))
        try configure(ws) // even changing back to the same URL is not consent
        await ws.runAutomaticChargingPass { power }
        try ws.setPendingCloud(id: pending, destination: destination)
        settings = ws.providerSettings
        settings.offlineOnly = true
        try ws.persistSettings(settings)
        try configure(ws)
        let retry = try open()
        await retry.runAutomaticChargingPass { power }
        XCTAssertEqual(retry.pendingRecords.map(\.id), [pending])
        XCTAssertTrue(retry.sources.isEmpty)
        XCTAssertTrue(wire.audio.isEmpty)
    }

    func testRevokingSingleItemWhileSendingRejectsLateSuccessAndStopsRetry() async throws {
        let ws = try open()
        try configure(ws)
        let first = try enqueue(ws, 8, .dictaphone)
        try ws.setPendingCloud(id: first, destination: destination)
        let started = expectation(description: "synthetic transport suspended on upload")
        wire.started = started
        let run = Task { await ws.runAutomaticChargingPass { power } }
        await fulfillment(of: [started], timeout: 3)
        try ws.setPendingCloud(id: first, destination: nil)
        if wire.suspended != nil { XCTFail("Upload was not cancelled"); wire.cancelInFlight() }
        await run.value
        let retry = try open()
        await retry.runAutomaticChargingPass { power }
        XCTAssertEqual(wire.audio, [Data([8])])
        XCTAssertTrue(retry.sources.isEmpty)
        XCTAssertEqual(retry.pendingRecords.map(\.id), [first])
    }

    func testOfflineOnlyCancelsActiveUploadAndBlocksRestOfBatchAfterReenable() async throws {
        let ws = try open()
        try configure(ws)
        let approvalID = UUID()
        let grant = try ws.approveOneRecording(id: approvalID, destination: destination)
        let first = try enqueue(ws, 1, .dictaphone, route: grant)
        XCTAssertEqual(first, approvalID)
        try ws.setModeCloud(.companion, destination: destination)
        try enqueue(ws, 2, .companion)
        let started = expectation(description: "only first item reached wire")
        wire.started = started
        let run = Task { await ws.runAutomaticChargingPass { power } }
        await fulfillment(of: [started], timeout: 3)
        var settings = ws.providerSettings
        settings.offlineOnly = true
        ws.updateProviderSettings(settings)
        if wire.suspended != nil { XCTFail("Offline Only did not cancel"); wire.cancelInFlight() }
        try configure(ws)
        await run.value
        await ws.runAutomaticChargingPass { power }
        XCTAssertEqual(wire.audio, [Data([1])])
        XCTAssertTrue(ws.sources.isEmpty)
        XCTAssertEqual(ws.pendingRecords.count, 2)
        try ws.discardPending(id: first)
        XCTAssertEqual(try open().pendingRecords.count, 1)
    }

    func testAudioApprovalNeverAuthorizesQuestionsAndTextOptInOnlySendsSelectedPayload() async throws {
        let ws = try open()
        try configure(ws)
        try ws.setModeCloud(.dictaphone, destination: destination)
        try ws.saveTypedNote("The synthetic cable is in the blue drawer.")
        let question = "Where is the synthetic cable?"
        var settings = ws.providerSettings
        settings.cloudConfigs[.questionAnswering] = destination
        try ws.persistSettings(settings)
        await ws.askQuestion(question, windowKind: .last7Days)
        XCTAssertTrue(wire.questions.isEmpty)
        settings = ws.providerSettings
        settings.selections[.questionAnswering] = .cloud
        try ws.persistSettings(settings)
        await ws.askQuestion(question, windowKind: .last7Days)
        XCTAssertNil(ws.lastAnswer, "Network failure must not silently answer locally")
        XCTAssertEqual(wire.questions.count, 1)
        let payload = try XCTUnwrap(wire.questions.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["requestKind", "question", "snippets"])
        XCTAssertEqual(body["question"] as? String, question)
        let snippet = try XCTUnwrap((body["snippets"] as? [[String: String]])?.first)
        XCTAssertEqual(Set(snippet.keys), ["opaqueId", "relativeTime", "text"])
        XCTAssertTrue(wire.audio.isEmpty)
        try ws.clearProviderKey()
        await ws.askQuestion(question, windowKind: .last7Days)
        XCTAssertEqual(wire.questions.count, 1)
    }

    func testLockedASRNeedsBothAudioGrantAndSeparateLockedCredential() async throws {
        let ws = try open()
        try configure(ws)
        try ws.setModeCloud(.dictaphone, destination: destination)
        let id = try enqueue(ws, 4, .dictaphone)
        try credentials.putApiKey(credentialKeyId: destination.credentialKeyId, credentialClass: .pendingCloudAsr, apiKey: "synthetic")
        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        await ws.runAutomaticChargingPass { power }
        XCTAssertTrue(wire.audio.isEmpty)
        keys.setDeviceLocked(false); ws.handleVaultLockTransition(locked: false)
        var settings = ws.providerSettings
        settings.allowLockedCloudAsr = true
        try ws.persistSettings(settings)
        keys.setDeviceLocked(true); ws.handleVaultLockTransition(locked: true)
        await ws.runAutomaticChargingPass { power }
        XCTAssertEqual(wire.audio, [Data([4])])
        keys.setDeviceLocked(false); ws.handleVaultLockTransition(locked: false)
        XCTAssertEqual(ws.sources.first?.segments.first?.provenance, .cloudAsr)
        XCTAssertEqual(try ws.vault.decryptRetainedAudioInMemory(sourceId: id, sequence: 1), Data([4]))
    }

    func testLegacyGlobalSelectionAndUnscopedManifestNeverAuthorizeEgress() async throws {
        let ws = try open()
        let id = try enqueue(ws, 5, .dictaphone)
        var legacy = ProviderSettings(offlineOnly: false, selections: [.speechAsr: .cloud, .questionAnswering: .cloud],
                                      cloudConfigs: [.speechAsr: destination])
        legacy.consentVersion = nil
        try JSONEncoder().encode(legacy).write(to: directory.appendingPathComponent("provider.settings.json"))
        var entries = try ws.pendingStore.listRecords()
        entries[0].processingRoute = nil
        let bytes = try AesGcmBox.seal(JSONEncoder().encode(entries), keyData: ws.pendingStore.loadOrCreatePendingKeyData())
        try bytes.write(to: directory.appendingPathComponent("pending/pending.manifest.enc"))
        let retry = try open()
        XCTAssertTrue(retry.providerSettings.offlineOnly)
        XCTAssertEqual(retry.providerSettings.provider(for: .questionAnswering), .local)
        try configure(retry)
        try retry.setModeCloud(.dictaphone, destination: destination)
        await retry.runAutomaticChargingPass { power }
        XCTAssertEqual(retry.pendingRecords.map(\.id), [id])
        XCTAssertTrue(retry.sources.isEmpty)
        XCTAssertTrue(wire.audio.isEmpty)
    }
}
