import MemoryCore
import XCTest
@testable import PhoneMemoryiOS

@MainActor
final class RecorderStartTests: XCTestCase {
    func testMicrophonePromptRequiresAnotherStartEvenWhenGranted() async throws {
        let directory = URL.cachesDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = try MemoryWorkspaceModel(baseDirectoryURL: directory, keyStore: InMemoryKeyMaterialStore(),
                                                credentialStore: InMemoryCredentialStore())
        let recorder = IOSAudioCaptureController(workspace: workspace, bgCoordinator: IOSBackgroundProcessingCoordinator())
        var starts = 0
        let record: (MemoryWorkspaceModel) -> Void = { _ in starts += 1 }
        let unexpectedPrompt: @MainActor () async -> Bool = { XCTFail("Permission is already decided"); return true }

        await recorder.startCapture(permission: .undetermined, requestPermission: {
            // A second queued press must not activate audio while the prompt is finishing.
            await recorder.startCapture(permission: .granted, requestPermission: unexpectedPrompt, record: record)
            return true
        }, record: record)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(recorder.phase, .stopped)
        XCTAssertTrue(workspace.statusBanner?.contains("Start Recording again") == true)

        await recorder.startCapture(permission: .granted, requestPermission: unexpectedPrompt, record: record)
        XCTAssertEqual(starts, 1)

        await recorder.startCapture(permission: .undetermined, requestPermission: { false }, record: record)
        await recorder.startCapture(permission: .denied, requestPermission: unexpectedPrompt, record: record)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(recorder.lastInterruptionReason, .permission)
    }
}
