import ActivityKit
import Foundation

/// What a finished capture shows on its Live Activity.
struct CaptureActivityOutcome {
    var phase: CaptureActivityAttributes.Phase
    var summary: String?
    var heard: String?
    var lines: [CaptureActivityAttributes.FiledLine] = []
    var moreCount = 0
    var organizer: String?
    var note: String?
}

/// Starts, updates and ends the capture Live Activity (Lock Screen + Dynamic Island). An
/// `AudioRecordingIntent` must show one for the whole recording, so it starts with the capture. It
/// shows what is heard and, at the end, where each item was filed (spec: Access points).
@MainActor
final class CaptureLiveActivityController {
    private var activity: Activity<CaptureActivityAttributes>?
    private var startedAt = Date()
    private var lastHeardUpdate = Date.distantPast
    private var lastHeard: String?
    private(set) var lastError: String?
    /// The last state sent, for DEBUG checks.
    private(set) var lastState: CaptureActivityAttributes.ContentState?

    var isRunning: Bool { activity != nil }

    func start(mode: String, startedAt: Date, captureID: UUID) {
        endAllImmediately()
        self.startedAt = startedAt
        lastHeard = nil
        lastHeardUpdate = .distantPast
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastError = "Live Activities are off for Phone Memory in Settings."
            return
        }
        let state = CaptureActivityAttributes.ContentState(phase: .listening, startedAt: startedAt)
        do {
            activity = try Activity.request(
                attributes: CaptureActivityAttributes(modeLabel: mode, captureID: captureID),
                content: ActivityContent(
                    state: state,
                    staleDate: startedAt.addingTimeInterval(SharedCaptureState.maxCaptureSeconds + 60)
                ),
                pushType: nil
            )
            lastState = state
            lastError = nil
        } catch {
            activity = nil
            lastError = "Phone Memory couldn't show its Live Activity (\(error.localizedDescription))."
        }
    }

    /// The latest words heard while listening, at most every 2 seconds.
    func updateHeard(_ transcript: String) {
        guard activity != nil, Date().timeIntervalSince(lastHeardUpdate) >= 2 else { return }
        let heard = CaptureActivityAttributes.ContentState.excerpt(transcript, limit: 90, keepEnd: true)
        guard heard != lastHeard else { return }
        lastHeard = heard
        lastHeardUpdate = Date()
        send(CaptureActivityAttributes.ContentState(phase: .listening, startedAt: startedAt, heard: heard))
    }

    func update(_ phase: CaptureActivityAttributes.Phase, endedAt: Date?, heard: String? = nil) {
        send(CaptureActivityAttributes.ContentState(
            phase: phase,
            startedAt: startedAt,
            endedAt: endedAt,
            heard: heard.flatMap { CaptureActivityAttributes.ContentState.excerpt($0) }
        ))
    }

    /// Shows the outcome for a minute (`SharedCaptureState.outcomeVisibleSeconds`), then removes it.
    func finish(_ outcome: CaptureActivityOutcome, endedAt: Date) {
        let state = CaptureActivityAttributes.ContentState(
            phase: outcome.phase,
            startedAt: startedAt,
            endedAt: endedAt,
            summary: outcome.summary,
            heard: outcome.heard.flatMap { CaptureActivityAttributes.ContentState.excerpt($0) },
            lines: outcome.lines,
            moreCount: outcome.moreCount,
            organizer: outcome.organizer,
            note: outcome.note
        )
        lastState = state
        guard let activity else { return }
        self.activity = nil
        let box = ActivityBox(activity: activity)
        let visible: TimeInterval = outcome.phase == .nothingHeard ? 6 : SharedCaptureState.outcomeVisibleSeconds
        Task {
            await Self.end(box, content: ActivityContent(state: state, staleDate: nil), after: visible)
        }
    }

    /// Removes every capture activity, including a previous capture's outcome.
    func endAllImmediately() {
        activity = nil
        for leftover in Activity<CaptureActivityAttributes>.activities {
            let box = ActivityBox(activity: leftover)
            Task {
                await Self.end(box, content: nil, after: nil)
            }
        }
    }

    /// At launch: ends activities of a capture that never finished (the app was closed while
    /// listening or organizing), leaving a finished capture's outcome on screen.
    func endUnfinished() {
        activity = nil
        for leftover in Activity<CaptureActivityAttributes>.activities {
            let phase = leftover.content.state.phase
            guard leftover.activityState == .active || leftover.activityState == .stale,
                  phase == .listening || phase == .organizing else { continue }
            let box = ActivityBox(activity: leftover)
            Task {
                await Self.end(box, content: nil, after: nil)
            }
        }
    }

    private func send(_ state: CaptureActivityAttributes.ContentState) {
        lastState = state
        guard let activity else { return }
        let box = ActivityBox(activity: activity)
        Task {
            await Self.update(box, content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(SharedCaptureState.maxCaptureSeconds)))
        }
    }

    // `Activity` isn't Sendable; its async update/end are called from nonisolated helpers.
    private struct ActivityBox: @unchecked Sendable {
        let activity: Activity<CaptureActivityAttributes>
    }

    private nonisolated static func update(
        _ box: ActivityBox,
        content: ActivityContent<CaptureActivityAttributes.ContentState>
    ) async {
        await box.activity.update(content)
    }

    private nonisolated static func end(
        _ box: ActivityBox,
        content: ActivityContent<CaptureActivityAttributes.ContentState>?,
        after seconds: TimeInterval?
    ) async {
        let policy: ActivityUIDismissalPolicy = seconds.map { .after(Date().addingTimeInterval($0)) } ?? .immediate
        await box.activity.end(content, dismissalPolicy: policy)
    }
}
