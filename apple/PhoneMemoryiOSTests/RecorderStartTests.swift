import AVFoundation
import MemoryCore
import XCTest
@testable import PhoneMemoryiOS

@MainActor
final class RecorderStartTests: XCTestCase {
    private struct Speech: OnDeviceSpeechTranscriber {
        let isReady: Bool
        let producerId = "synthetic"
        func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment] { [] }
    }

    private let directory = URL.cachesDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func setup(ready: Bool = true) throws -> (MemoryWorkspaceModel, IOSAudioCaptureController) {
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: directory, keyStore: InMemoryKeyMaterialStore(),
            credentialStore: InMemoryCredentialStore(), transcriber: Speech(isReady: ready))
        return (ws, IOSAudioCaptureController(workspace: ws))
    }

    func testMicrophoneGrantNeverStartsRecordingOrReusesParticipantConfirmation() async throws {
        let (ws, recorder) = try setup()
        var starts = 0
        let record: (MemoryWorkspaceModel, RecorderReview) -> Void = { _, _ in starts += 1 }
        let unexpected: @MainActor () async -> Bool = { XCTFail("Permission is already decided"); return true }
        recorder.reviewCapture()
        let review = try XCTUnwrap(recorder.review)
        await recorder.confirmCapture(review.id, participantsAgree: true, permission: .undetermined, requestPermission: {
            recorder.reviewCapture()
            XCTAssertNil(recorder.review)
            await recorder.confirmCapture(review.id, participantsAgree: true, permission: .granted, requestPermission: unexpected, record: record)
            return true
        }, record: record)
        XCTAssertEqual(recorder.phase, .stopped)
        XCTAssertTrue(ws.statusBanner?.contains("press Start or Resume again") == true)
        await recorder.confirmCapture(review.id, participantsAgree: true, permission: .granted, requestPermission: unexpected, record: record)
        XCTAssertEqual(starts, 0)
        recorder.reviewCapture()
        let fresh = try XCTUnwrap(recorder.review)
        await recorder.confirmCapture(fresh.id, participantsAgree: true, permission: .granted, requestPermission: unexpected, record: record)
        await recorder.confirmCapture(fresh.id, participantsAgree: true, permission: .granted, requestPermission: unexpected, record: record)
        XCTAssertEqual(starts, 1)
    }

    func testCancelledMissingChangedAndDeniedConfirmationNeverActivateAudio() async throws {
        let (ws, recorder) = try setup()
        let record: (MemoryWorkspaceModel, RecorderReview) -> Void = { _, _ in XCTFail("Must not activate audio") }
        for scenario in ["cancel", "unchecked", "changed mode", "denied", "busy", "prompt denial"] {
            recorder.reviewCapture()
            let review = try XCTUnwrap(recorder.review)
            if scenario == "cancel" { recorder.cancelReview() }
            if scenario == "changed mode" { ws.captureMode = .companion }
            recorder.isExternallyBusy = { scenario == "busy" }
            await recorder.confirmCapture(review.id, participantsAgree: scenario != "unchecked",
                permission: scenario == "denied" ? .denied : (scenario == "prompt denial" ? .undetermined : .granted),
                requestPermission: { false }, record: record)
            XCTAssertNil(recorder.review)
            XCTAssertEqual(recorder.phase, .stopped)
        }
    }

    func testOneRecordingPermissionAndResumeNeedFreshReviewAndLiveGrant() async throws {
        let (ws, recorder) = try setup(ready: false)
        let endpoint = CloudEndpointConfig(endpointUrl: "https://synthetic.invalid/one", modelId: "test", credentialKeyId: "fake")
        var settings = ws.providerSettings
        settings.cloudConfigs[.speechAsr] = endpoint
        settings.offlineOnly = false
        ws.updateProviderSettings(settings)
        try ws.credentialStore.putApiKey(credentialKeyId: "fake", credentialClass: .vaultCloud, apiKey: "synthetic")
        recorder.reviewCapture()
        let start = try XCTUnwrap(recorder.review)
        var route: AudioProcessingRoute?
        await recorder.confirmCapture(start.id, participantsAgree: true, shareThisRecording: true, permission: .granted,
            requestPermission: { false }) { ws, approved in
                route = approved.route
                do { try recorder.prepareRecording(ws) { _, _ in false } } catch { XCTFail("\(error)") }
            }
        XCTAssertEqual(recorder.phase, .paused)
        XCTAssertEqual(ws.providerSettings.captureRoute(for: .dictaphone), .local)
        guard case .recording(let id, _, _) = route else { return XCTFail("Expected individual scope") }
        XCTAssertEqual(id, start.id)
        var resumes = 0
        let resume: (MemoryWorkspaceModel, RecorderReview) -> Void = { _, approved in
            XCTAssertTrue(approved.resuming)
            XCTAssertEqual(approved.route, route)
            resumes += 1
        }
        await recorder.confirmCapture(start.id, participantsAgree: true, permission: .granted, requestPermission: { false }, record: resume)
        recorder.reviewCapture()
        var review = try XCTUnwrap(recorder.review)
        await recorder.confirmCapture(review.id, participantsAgree: false, permission: .granted, requestPermission: { false }, record: resume)
        XCTAssertEqual(resumes, 0)
        recorder.reviewCapture()
        review = try XCTUnwrap(recorder.review)
        await recorder.confirmCapture(review.id, participantsAgree: true, permission: .granted, requestPermission: { false }, record: resume)
        XCTAssertEqual(resumes, 1)
        recorder.reviewCapture()
        review = try XCTUnwrap(recorder.review)
        settings.offlineOnly = true
        ws.updateProviderSettings(settings)
        await recorder.confirmCapture(review.id, participantsAgree: true, permission: .granted, requestPermission: { false }, record: resume)
        XCTAssertEqual(resumes, 1, "Revoked recording cannot resume on an inferred local fallback")
    }

    func testPreflightRequiresReadyLocalSpeechOrAuthorizedConfiguredModeWithKey() async throws {
        let (ws, recorder) = try setup(ready: false)
        var starts = 0
        func attempt() async throws {
            recorder.reviewCapture()
            let review = try XCTUnwrap(recorder.review)
            await recorder.confirmCapture(review.id, participantsAgree: true, permission: .granted,
                requestPermission: { XCTFail(); return false }, record: { _, _ in starts += 1 })
        }
        try await attempt()
        XCTAssertTrue(ws.statusBanner?.contains("On-device speech") == true)
        var settings = ws.providerSettings
        settings.offlineOnly = false
        let endpoint = CloudEndpointConfig(endpointUrl: "https://synthetic.invalid/speech", modelId: "test", credentialKeyId: "fake")
        settings.cloudConfigs[.speechAsr] = endpoint
        ws.updateProviderSettings(settings)
        XCTAssertThrowsError(try ws.setModeCloud(.dictaphone, destination: endpoint))
        try ws.credentialStore.putApiKey(credentialKeyId: "fake", credentialClass: .vaultCloud, apiKey: "synthetic")
        try ws.setModeCloud(.dictaphone, destination: endpoint)
        ws.captureMode = .companion
        try await attempt()
        ws.captureMode = .dictaphone
        try ws.credentialStore.removeApiKey(credentialKeyId: "fake", credentialClass: .vaultCloud)
        try await attempt()
        XCTAssertEqual(starts, 0)
        XCTAssertTrue(ws.statusBanner?.contains("API key") == true)
        try ws.credentialStore.putApiKey(credentialKeyId: "fake", credentialClass: .vaultCloud, apiKey: "synthetic")
        try await attempt()
        XCTAssertEqual(starts, 1)
    }
}
