import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Shown for the whole time Phone Memory is listening (required for audio-recording intents), on the
/// Lock Screen and in the Dynamic Island, with a Stop button. Then, for a minute, it shows what was
/// heard and where each item was filed, so a capture from a locked iPhone is confirmed without
/// unlocking (spec: Access points).
struct CaptureLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CaptureActivityAttributes.self) { context in
            CaptureLockScreenView(context: context)
                .environment(\.colorScheme, .dark)
                .activityBackgroundTint(WidgetTheme.background.opacity(0.92))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.modeLabel, systemImage: context.state.isListening ? "mic.fill" : "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(context.state.isListening ? WidgetTheme.recording : WidgetTheme.primary)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CaptureElapsedText(state: context.state)
                        .font(.caption.monospacedDigit())
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(context.state.headline)
                                .font(.headline)
                            CaptureOutcomeBody(state: context.state, heardLines: 1, maxItems: 2)
                        }
                        Spacer(minLength: 0)
                        if context.state.isListening {
                            StopCaptureButton(captureID: context.attributes.captureID)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.isListening ? "mic.fill" : CaptureLockScreenView.icon(for: context.state.phase))
                    .foregroundStyle(context.state.isListening ? WidgetTheme.recording : WidgetTheme.task)
            } compactTrailing: {
                if context.state.isListening || context.state.lines.isEmpty {
                    CaptureElapsedText(state: context.state)
                        .font(.caption2.monospacedDigit())
                        .frame(maxWidth: 44)
                } else {
                    Text("\(context.state.lines.count + context.state.moreCount)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(WidgetTheme.task)
                }
            } minimal: {
                Image(systemName: context.state.isListening ? "mic.fill" : "checkmark")
                    .foregroundStyle(context.state.isListening ? WidgetTheme.recording : WidgetTheme.task)
            }
            .keylineTint(WidgetTheme.recording)
        }
    }
}

struct CaptureLockScreenView: View {
    let context: ActivityViewContext<CaptureActivityAttributes>

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.25))
                Image(systemName: Self.icon(for: context.state.phase))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(context.state.headline)
                        .font(.headline)
                    CaptureElapsedText(state: context.state)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                CaptureOutcomeBody(state: context.state, heardLines: 2, maxItems: CaptureActivityAttributes.ContentState.maxLines)
                Text(footer)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if context.state.isListening {
                StopCaptureButton(captureID: context.attributes.captureID)
            }
        }
        .padding(14)
        .foregroundStyle(.white)
    }

    private var accent: Color {
        context.state.isListening ? WidgetTheme.recording : WidgetTheme.primary
    }

    private var footer: String {
        var parts: [String] = []
        if context.state.moreCount > 0 {
            parts.append("+\(context.state.moreCount) more")
        }
        parts.append(context.state.organizer ?? context.attributes.modeLabel)
        parts.append("Offline")
        return parts.joined(separator: " · ")
    }

    static func icon(for phase: CaptureActivityAttributes.Phase) -> String {
        switch phase {
        case .listening: return "mic.fill"
        case .organizing: return "sparkles"
        case .filed: return "checkmark"
        case .filedWhileLocked: return "lock.fill"
        case .savedWhileLocked: return "lock.fill"
        case .nothingHeard: return "ear.trianglebadge.exclamationmark"
        case .failed: return "exclamationmark"
        }
    }

    static func detail(for state: CaptureActivityAttributes.ContentState) -> String {
        switch state.phase {
        case .listening: return "Speak now. Tap Stop, or press the same button again."
        case .organizing: return "Organizing on this iPhone…"
        case .filed: return state.summary ?? "Filed in Phone Memory."
        case .filedWhileLocked: return state.summary ?? "Filed. Moves into your lists when you unlock."
        case .savedWhileLocked: return "Saved. It will be organized when you unlock."
        case .nothingHeard: return "Nothing was heard, so nothing was saved."
        case .failed: return state.summary ?? "Open Phone Memory to take a look."
        }
    }
}

/// What was heard, then each filed item with where it went, then a note.
struct CaptureOutcomeBody: View {
    let state: CaptureActivityAttributes.ContentState
    let heardLines: Int
    let maxItems: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let heard = state.heard {
                Text("“\(heard)”")
                    .font(.caption)
                    .italic()
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(state.lines.isEmpty ? heardLines + 1 : heardLines)
            }
            if state.lines.isEmpty {
                // While listening, the words themselves are the feedback; the hint only fills the silence.
                if !(state.isListening && state.heard?.isEmpty == false) || state.note != nil {
                    Text(state.note ?? CaptureLockScreenView.detail(for: state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            } else {
                ForEach(Array(state.lines.prefix(maxItems).enumerated()), id: \.offset) { _, line in
                    FiledLineView(line: line)
                }
                if let note = state.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(state.phase == .filedWhileLocked ? 3 : 1)
                }
            }
        }
    }
}

struct FiledLineView: View {
    let line: CaptureActivityAttributes.FiledLine

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 14)
            Text(line.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Text("→ \(line.detail)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(-1)
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch line.kind {
        case "TASK": return "checkmark.circle"
        case "REMINDER": return "bell.fill"
        case "LATER": return "tray.and.arrow.down.fill"
        default: return "lightbulb.fill"
        }
    }

    private var color: Color {
        switch line.kind {
        case "TASK": return WidgetTheme.task
        case "REMINDER": return WidgetTheme.recording
        case "LATER": return WidgetTheme.later
        default: return WidgetTheme.primary
        }
    }
}

struct CaptureElapsedText: View {
    let state: CaptureActivityAttributes.ContentState

    var body: some View {
        if state.isListening {
            Text(timerInterval: state.startedAt...state.startedAt.addingTimeInterval(SharedCaptureState.maxCaptureSeconds), countsDown: false)
                .multilineTextAlignment(.trailing)
        } else if let ended = state.endedAt {
            Text(Duration.seconds(max(0, ended.timeIntervalSince(state.startedAt))).formatted(.time(pattern: .minuteSecond)))
                .multilineTextAlignment(.trailing)
        } else {
            Text("")
        }
    }
}

struct StopCaptureButton: View {
    let captureID: UUID?

    var body: some View {
        Button(intent: StopCaptureIntent(captureID: captureID)) {
            Label("Stop", systemImage: "stop.fill")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent)
        .tint(WidgetTheme.recording)
        .accessibilityLabel("Stop and organize")
    }
}
