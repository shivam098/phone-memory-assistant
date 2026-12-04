import MemoryCore
import XCTest
@testable import PhoneMemoryiOS

@MainActor
final class CaptureIntentTests: XCTestCase {
    private let renderTime = Date(timeIntervalSinceReferenceDate: 700_000_000)

    private func listening(_ id: UUID?) -> SharedCaptureSnapshot {
        let started = renderTime.addingTimeInterval(-12)
        return SharedCaptureSnapshot(isCapturing: true, captureStartedAt: started, captureID: id, updatedAt: started)
    }

    func testRenderedStopDeliveredToRelaunchedAppDoesNotStart() async throws {
        let snapshot = try JSONDecoder().decode(SharedCaptureSnapshot.self, from: JSONEncoder().encode(listening(UUID())))
        let button = RenderedCaptureIntent(snapshot: snapshot, at: renderTime)
        XCTAssertTrue(button.isStop, "the 12-second-old entry still shows Tap to stop")

        let fresh = NoAudioCapture()
        try await CaptureIntentRunner.$captureOverride.withValue(fresh) {
            _ = try await button.perform()
            _ = try await RenderedCaptureIntent(snapshot: listening(nil), at: renderTime).perform()
            _ = try await StopCaptureIntent().perform()
        }
        XCTAssertTrue(fresh.calls.isEmpty, "\(fresh.calls)")
        XCTAssertEqual(fresh.phase, .idle)
    }

    func testDelayedOrUnidentifiedStopLeavesReplacementCaptureAlone() async throws {
        let previous = UUID()
        let replacement = UUID()
        let capture = NoAudioCapture(listening: replacement)
        try await CaptureIntentRunner.$captureOverride.withValue(capture) {
            // Both control variants and the Live Activity were rendered for the old capture.
            for later in [false, true] {
                _ = try await RenderedCaptureIntent(snapshot: listening(previous), at: renderTime, laterStack: later).perform()
            }
            _ = try await StopCaptureIntent(captureID: previous).perform()
            // A snapshot or activity from before IDs were introduced can't identify a capture.
            _ = try await RenderedCaptureIntent(snapshot: listening(nil), at: renderTime).perform()
            _ = try await StopCaptureIntent().perform()
        }
        XCTAssertTrue(capture.calls.isEmpty, "\(capture.calls)")
        XCTAssertEqual(capture.activeCaptureID, replacement)
    }

    func testRenderedStartAndMatchingStopInBothModes() async throws {
        for later in [false, true] {
            let capture = NoAudioCapture()
            try await CaptureIntentRunner.$captureOverride.withValue(capture) {
                let start = RenderedCaptureIntent(snapshot: SharedCaptureSnapshot(), at: renderTime, laterStack: later)
                _ = try await start.perform()
                let id = try XCTUnwrap(capture.activeCaptureID)
                // A cached Start is not a request to stop the capture that just began.
                _ = try await start.perform()
                let stop = RenderedCaptureIntent(snapshot: listening(id), at: renderTime, laterStack: later)
                _ = try await stop.perform()
                _ = try await stop.perform()
                XCTAssertEqual(capture.calls, [.start(later ? .laterStack : .organize, CaptureTriggerLabel.control), .stop(id)])
                XCTAssertEqual(capture.phase, .idle)
            }
        }
    }

    func testAddToLaterWidgetAndLiveActivityStop() async throws {
        let capture = NoAudioCapture()
        try await CaptureIntentRunner.$captureOverride.withValue(capture) {
            _ = try await RenderedCaptureIntent(startInLaterStack: true).perform()
            let id = try XCTUnwrap(capture.activeCaptureID)
            _ = try await StopCaptureIntent(captureID: id).perform()
            XCTAssertEqual(capture.calls, [.start(.laterStack, CaptureTriggerLabel.control), .stop(id)])
        }
    }

    func testConsciouslyInvokedCaptureShortcutsStillToggle() async throws {
        let capture = NoAudioCapture()
        try await CaptureIntentRunner.$captureOverride.withValue(capture) {
            _ = try await CaptureThoughtIntent().perform()
            _ = try await CaptureThoughtIntent().perform()
            _ = try await AddToLaterStackIntent().perform()
            _ = try await AddToLaterStackIntent().perform()
            XCTAssertEqual(capture.calls, [
                .start(.organize, CaptureTriggerLabel.shortcut), .stop(nil),
                .start(.laterStack, CaptureTriggerLabel.shortcut), .stop(nil)
            ])
            XCTAssertEqual(capture.phase, .idle)
        }
    }
}

/// Records even invalid calls: it doesn't implement intent routing or reject stale Stops itself.
@MainActor
private final class NoAudioCapture: IntentCapture {
    enum Call: Equatable {
        case start(QuickCaptureMode, String)
        case stop(UUID?)
    }

    var activeCaptureID: UUID?
    var phase: QuickCaptureCoordinator.Phase { activeCaptureID == nil ? .idle : .listening }
    var calls: [Call] = []

    init(listening id: UUID? = nil) { activeCaptureID = id }

    func start(mode: QuickCaptureMode, trigger: String, canPrompt: Bool, requiresLiveActivity: Bool) async -> CaptureStartResult {
        XCTAssertTrue(requiresLiveActivity)
        calls.append(.start(mode, trigger))
        activeCaptureID = UUID()
        return .started
    }

    func stop(ifCurrent expectedID: UUID?) async {
        calls.append(.stop(expectedID))
        activeCaptureID = nil
    }
}
