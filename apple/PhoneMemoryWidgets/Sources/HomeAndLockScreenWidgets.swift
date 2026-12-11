import AppIntents
import SwiftUI
import WidgetKit

struct CaptureEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedCaptureSnapshot
}

struct CaptureTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> CaptureEntry {
        CaptureEntry(date: Date(), snapshot: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (CaptureEntry) -> Void) {
        completion(CaptureEntry(date: Date(), snapshot: context.isPreview ? Self.sample : SharedCaptureState.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CaptureEntry>) -> Void) {
        let now = Date()
        let entry = CaptureEntry(date: now, snapshot: SharedCaptureState.load())
        // The app reloads timelines whenever counts change; refresh after midnight for "due today".
        let midnight = Calendar.current.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 1),
            matchingPolicy: .nextTime
        ) ?? now.addingTimeInterval(3600)
        completion(Timeline(entries: [entry], policy: .after(min(midnight, now.addingTimeInterval(4 * 3600)))))
    }

    static var sample: SharedCaptureSnapshot {
        var s = SharedCaptureSnapshot()
        s.countsAvailable = true
        s.laterOpen = 3
        s.tasksOpen = 5
        s.dueToday = 2
        s.remindersUpcoming = 1
        return s
    }
}

/// Home Screen widget: a capture button and counts (never titles: widgets show on a locked screen).
struct HomeCaptureWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedCaptureState.homeWidgetKind, provider: CaptureTimelineProvider()) { entry in
            HomeCaptureWidgetView(entry: entry)
                // The background is always dark, so text resolves against the dark scheme in light mode too.
                .environment(\.colorScheme, .dark)
                .containerBackground(for: .widget) {
                    LinearGradient(
                        colors: [WidgetTheme.surface, WidgetTheme.background],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        }
        .configurationDisplayName("Capture a thought")
        .description("Tap to start listening; tap again to stop. Shows how much is in your Later stack.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct HomeCaptureWidgetView: View {
    let entry: CaptureEntry
    @Environment(\.widgetFamily) private var family

    private var captureIntent: RenderedCaptureIntent { RenderedCaptureIntent(snapshot: entry.snapshot, at: entry.date) }
    private var capturing: Bool { captureIntent.isStop }

    var body: some View {
        switch family {
        case .systemMedium:
            medium
        default:
            small
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Mera Saathi")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Spacer(minLength: 0)
            Button(intent: captureIntent) {
                captureCircle(size: 64)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
            laterLine
        }
        .widgetURL(SharedCaptureState.laterStackURL)
    }

    private var medium: some View {
        HStack(spacing: 14) {
            VStack(spacing: 8) {
                Button(intent: captureIntent) {
                    captureCircle(size: 72)
                }
                .buttonStyle(.plain)
                Text(capturing ? "Tap to stop" : "Capture")
                    .font(.caption.weight(.semibold))
            }
            VStack(alignment: .leading, spacing: 8) {
                Link(destination: SharedCaptureState.laterStackURL) {
                    countRow("tray.full.fill", WidgetTheme.later, "Later", entry.snapshot.laterOpen)
                }
                countRow("checkmark.circle.fill", WidgetTheme.task, "Tasks", entry.snapshot.tasksOpen)
                countRow("calendar", .orange, "Due today", entry.snapshot.dueToday)
                Button(intent: RenderedCaptureIntent(startInLaterStack: true)) {
                    Label("Add to Later", systemImage: "tray.and.arrow.down.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(WidgetTheme.later.opacity(0.22), in: Capsule())
                        .foregroundStyle(WidgetTheme.later)
                }
                .buttonStyle(.plain)
                .disabled(capturing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func captureCircle(size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: capturing ? [WidgetTheme.recording, WidgetTheme.recording.opacity(0.7)] : [WidgetTheme.primary, WidgetTheme.primaryDeep],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: capturing ? "stop.fill" : "mic.fill")
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityLabel(capturing ? "Stop and organize" : "Capture a thought")
    }

    @ViewBuilder
    private var laterLine: some View {
        if entry.snapshot.countsAvailable {
            Label("\(entry.snapshot.laterOpen) in Later", systemImage: "tray.full.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(WidgetTheme.later)
        } else {
            Label("Unlock for counts", systemImage: "lock.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func countRow(_ icon: String, _ tint: Color, _ title: String, _ value: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(entry.snapshot.countsAvailable ? "\(value)" : "–")
                .font(.callout.weight(.semibold).monospacedDigit())
        }
        .font(.caption)
    }
}

/// Lock Screen widgets. Tapping opens Mera Saathi straight into listening; for capture without
/// opening the app, use the Capture thought control instead.
struct AccessoryCaptureWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedCaptureState.accessoryWidgetKind, provider: CaptureTimelineProvider()) { entry in
            AccessoryCaptureView(entry: entry)
                .containerBackground(for: .widget) { Color.clear }
        }
        .configurationDisplayName("Capture a thought")
        .description("Tap to open Mera Saathi and start listening. Shows your Later count.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct AccessoryCaptureView: View {
    let entry: CaptureEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("Capture thought", systemImage: "mic.fill")
                    .font(.headline)
                    .widgetAccentable()
                Text(entry.snapshot.countsAvailable
                     ? "Later \(entry.snapshot.laterOpen) · Due today \(entry.snapshot.dueToday)"
                     : "Tap to speak")
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .widgetURL(SharedCaptureState.captureURL)
        case .accessoryInline:
            Label(entry.snapshot.countsAvailable ? "Later \(entry.snapshot.laterOpen)" : "Mera Saathi", systemImage: "tray.full")
                .widgetURL(SharedCaptureState.laterStackURL)
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "mic.fill")
                    .font(.title2.weight(.semibold))
                    .widgetAccentable()
            }
            .accessibilityLabel("Capture a thought")
            .widgetURL(SharedCaptureState.captureURL)
        }
    }
}
