import MemoryCore
import SwiftUI

/// One capture in the "Just captured" inbox: what was filed, by which organizer, with one-tap
/// re-file, edit and undo, and the transcript kept as evidence (spec: Speak flow).
struct JustCapturedCard: View {
    let record: CaptureRecord
    @ObservedObject var store: OrganizerStore
    @ObservedObject var workspace: MemoryWorkspaceModel
    let filer: CaptureFiler
    @ObservedObject var settings: CaptureSettings
    let onEdit: (UUID) -> Void

    @State private var showTranscript = false
    @State private var isReorganizing = false
    @State private var reorganizeError: String?

    private var items: [OrganizedItem] { store.items(forCapture: record.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            HStack(spacing: 6) {
                OrganizerBadge(engine: record.organizer)
                EgressBadge(text: record.egressBadge)
                if record.mode == .laterStack {
                    KindChip(kind: .later)
                }
            }
            if !record.organizerReason.isEmpty {
                Text(record.organizerReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("organizerReason")
            }
            if record.organizedWhileLocked {
                Label("Said while locked, organized right away, filed when you unlocked", systemImage: "lock.open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("organizedWhileLocked")
            } else if record.recoveredAfterInterruption {
                Label(
                    "Phone Memory closed before you finished\(record.organizedAfterUnlock ? " (iPhone locked)" : ""). Organized from what it had heard; the last few seconds may be missing.",
                    systemImage: "arrow.clockwise.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("recoveredAfterInterruption")
            } else if record.organizedAfterUnlock {
                Label("Said while locked, organized after you unlocked", systemImage: "lock.open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("organizedAfterUnlock")
            }
            if let unmatchedHearing {
                Label("Heard differently after your correction, so not filed: “\(unmatchedHearing)”. It's kept in Notebook.", systemImage: "text.badge.xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("unmatchedHearing")
            }

            switch record.status {
            case .organized:
                VStack(spacing: 8) {
                    ForEach(items) { item in
                        CapturedItemRow(item: item, store: store, onEdit: onEdit)
                    }
                }
            case .needsAttention:
                needsAttention
            case .undone:
                Label("Undone. Nothing from this capture is filed; the transcript is still in your Notebook.", systemImage: "arrow.uturn.backward.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .forgotten:
                Label("This transcript was forgotten.", systemImage: "trash")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !record.droppedSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not filed: these suggestions didn't match your words")
                        .font(.caption.weight(.semibold))
                    ForEach(record.droppedSuggestions, id: \.self) { text in
                        Text("· \(text)").font(.caption)
                    }
                }
                .foregroundStyle(.secondary)
            }

            evidence

            footer
        }
        .card()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("justCapturedCard")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: record.mode == .laterStack ? "tray.and.arrow.down.fill" : "waveform")
                .foregroundStyle(Theme.primary)
            Text(summary)
                .font(.headline)
            Spacer()
            Text(record.createdAt, format: .dateTime.hour().minute())
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Words heard after the user corrected this capture that didn't match the correction: kept in
    /// Notebook for review, never organized (`Source.authoritativeSegments`).
    private var unmatchedHearing: String? {
        guard let source = workspace.sources.first(where: { $0.id == record.sourceId }) else { return nil }
        let text = source.unmatchedHearing.map(\.text).joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private var summary: String {
        switch record.status {
        case .organized:
            let s = CaptureRecord.summary(of: items)
            return s.isEmpty ? "Captured" : s
        case .needsAttention: return "Saved, needs a look"
        case .undone: return "Undone"
        case .forgotten: return "Forgotten"
        }
    }

    @ViewBuilder
    private var needsAttention: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(record.problem ?? "This capture wasn't organized.", systemImage: "exclamationmark.bubble")
                .font(.callout)
            HStack {
                Button {
                    reorganize(.rulesOnly)
                } label: {
                    Label("Organize with rules", systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("organizeWithRules")
                if CaptureOrganizerRunner.appleIntelligenceAvailability(
                    for: CaptureLanguage(rawValue: record.localeIdentifier) ?? settings.language
                ).isAvailable {
                    Button {
                        reorganize(.appleIntelligenceOnly)
                    } label: {
                        Label("Try Apple Intelligence again", systemImage: "sparkles")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .disabled(isReorganizing)
            if isReorganizing {
                ProgressView().controlSize(.small)
            }
            if let reorganizeError {
                Text(reorganizeError).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var evidence: some View {
        DisclosureGroup(isExpanded: $showTranscript) {
            if let text = EvidenceText.transcript(sourceId: record.sourceId, in: workspace) {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityIdentifier("captureTranscript")
            } else {
                Text("The transcript is in your Notebook (available while your iPhone is unlocked).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("\(record.speechEngine) · \(Self.duration(record.durationMs)) · \(record.trigger)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } label: {
            Text("You said")
                .font(.subheadline.weight(.medium))
        }
        .tint(.secondary)
    }

    private var footer: some View {
        HStack {
            if record.status == .organized {
                Button {
                    store.undoCapture(record.id)
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("undoCapture")
            }
            Spacer()
            Button {
                store.markReviewed(record.id)
            } label: {
                Label("Done", systemImage: "checkmark")
            }
            .buttonStyle(.bordered)
            .tint(Theme.primary)
        }
    }

    private func reorganize(_ preference: OrganizerPreference) {
        isReorganizing = true
        reorganizeError = nil
        Task {
            reorganizeError = await filer.reorganize(captureId: record.id, with: preference)
            isReorganizing = false
        }
    }

    static func duration(_ ms: Int64) -> String {
        let seconds = max(1, Int((Double(ms) / 1000).rounded()))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }
}

/// An item on a card: kind chip (tap to re-file), title (tap to edit), due date or list.
struct CapturedItemRow: View {
    let item: OrganizedItem
    @ObservedObject var store: OrganizerStore
    let onEdit: (UUID) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RefileMenu(item: item, store: store) {
                Image(systemName: item.kind.systemImage)
                    .font(.title3)
                    .foregroundStyle(Theme.color(for: item.kind))
                    .frame(width: 30, height: 30)
                    .background(Theme.color(for: item.kind).opacity(0.16), in: Circle())
            }
            .accessibilityLabel("\(item.kind.label). Change what this is")

            Button {
                onEdit(item.id)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    detailLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("capturedItem")
        }
        .padding(10)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var detailLine: some View {
        HStack(spacing: 6) {
            Text(item.kind.label)
                .foregroundStyle(Theme.color(for: item.kind))
            if item.kind == .task, let list = store.list(item.listId) {
                Text("· \(list.emoji) \(list.title)")
            }
            if let due = item.dueDate {
                Text("· " + DueText.format(due, hasTime: item.dueHasTime))
                    .foregroundStyle(DueText.isOverdue(due, hasTime: item.dueHasTime) ? .orange : .secondary)
            }
            if item.needsReminderTime {
                Text("· Pick a time").foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// Changes what an item is: a task in a list, a reminder, a Later item or a note.
struct RefileMenu<Label: View>: View {
    let item: OrganizedItem
    @ObservedObject var store: OrganizerStore
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu {
            Section("Task in…") {
                ForEach(store.lists) { list in
                    Button {
                        store.refile(item.id, to: .task, listId: list.id)
                    } label: {
                        if item.kind == .task && item.listId == list.id {
                            SwiftUI.Label("\(list.emoji) \(list.title)", systemImage: "checkmark")
                        } else {
                            Text("\(list.emoji) \(list.title)")
                        }
                    }
                }
            }
            ForEach([OrganizedItemKind.reminder, .later, .note]) { kind in
                Button {
                    store.refile(item.id, to: kind)
                } label: {
                    SwiftUI.Label(kind == .later ? "Later stack" : kind.label, systemImage: item.kind == kind ? "checkmark" : kind.systemImage)
                }
            }
            Divider()
            Button(role: .destructive) {
                store.deleteItem(item.id)
            } label: {
                SwiftUI.Label("Delete", systemImage: "trash")
            }
        } label: {
            label()
        }
        .accessibilityIdentifier("refileMenu")
    }
}
