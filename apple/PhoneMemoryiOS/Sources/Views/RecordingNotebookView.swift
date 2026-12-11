import MemoryCore
import SwiftUI

struct RecordingNotebookView: View {
    @ObservedObject var workspace: MemoryWorkspaceModel
    @ObservedObject var store: OrganizerStore
    @ObservedObject var filer: RecordingNotebookFiler
    @State private var section = NotebookSection.intentional

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Notebook section", selection: $section) {
                ForEach(NotebookSection.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            Text(description)
                .font(.footnote).foregroundStyle(.secondary)
                .padding([.horizontal, .top])
            NotebookRecallView(workspace: workspace, section: section) { source in
                if source.isRecorderTranscript {
                    recordingDetails(source)
                } else if source.origin == .quickCapture {
                    speakDetails(source)
                }
            }
            .id(section)
        }
        .navigationTitle("Notebook")
        .onChange(of: section) { workspace.runSearch(query: "", section: section) }
    }

    private var description: String {
        switch section {
        case .intentional: "Your Speak captures and Dictaphone recordings. Recorder classifications stay with the transcript."
        case .companion: "Episodes from Companion sessions you started. These are mentions, not assignments; no reminders are scheduled."
        case .other: "Your typed notes, imports and reviewed transcripts."
        }
    }

    @ViewBuilder private func recordingDetails(_ source: Source) -> some View {
        if let filing = source.recordingFiling {
            Text(filing.engine.map { "\($0.label) · Offline" } ?? "Organizer needs attention · Offline")
                .font(.caption.bold())
            Text(filing.reason).font(.footnote).foregroundStyle(.secondary)
            ForEach(filing.items) { item in
                DisclosureGroup {
                    let words = item.evidence.compactMap { $0.resolve(in: source) }.joined(separator: " ")
                    Text("“\(words)”").font(.callout)
                } label: {
                    filingLabel(item.kind, item.title, mentioned: true)
                }
            }
            if filing.items.isEmpty, filing.engine != nil {
                Text("No supported items found. The transcript is saved.").font(.footnote)
            }
            if filing.engine == nil {
                Group {
                    Button("Try Apple Intelligence again") { filer.retry(source.id, with: .appleIntelligenceOnly) }
                    Button("Organize with rules") { filer.retry(source.id, with: .rulesOnly) }
                }
                .disabled(!filer.power.canRunOnBattery || filer.activeId == source.id)
            }
        }
        if filer.activeId == source.id {
            ProgressView("Organizing on this iPhone…")
        } else if filer.failedWrites.contains(source.id) {
            Text("Classification wasn’t saved. Your recording is still in Notebook.").font(.footnote)
            Button("Retry filing") { filer.retry(source.id) }
                .disabled(!filer.power.canRunOnBattery)
        } else if source.recordingFiling == nil {
            let reason = !filer.power.canRunOnBattery ? "Waiting for safe battery and temperature conditions."
                : filer.automaticAllowed(for: source, power: filer.power) ? "Waiting for on-device organization."
                : "Waiting for charge. You can organize just this transcript on battery."
            Text(reason).font(.footnote)
            Button("Organize now") { filer.retry(source.id) }
                .disabled(!filer.power.canRunOnBattery)
        }
    }

    @ViewBuilder private func speakDetails(_ source: Source) -> some View {
        CaptureAudioRow(sourceId: source.id, workspace: workspace, showsDelete: false)
        // Project the existing Speak result, even if its reviewed history card was trimmed.
        // Never feed a Speak checkpoint, an undone capture or its items back into the Recorder filer.
        if let capture = store.captures.first(where: { $0.sourceId == source.id }) {
            if let engine = capture.organizer { Text("\(engine.label) · Offline").font(.caption.bold()) }
            Text(capture.problem ?? capture.organizerReason).font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(store.document.items.filter { $0.evidence?.source == source.id && $0.evidence?.resolve(in: source) != nil }) { item in
            filingLabel(item.kind, item.title, mentioned: false)
        }
    }

    private func filingLabel(_ kind: OrganizedItemKind, _ title: String, mentioned: Bool) -> some View {
        let label = switch kind {
        case .task: "To-do"
        case .note: "Note / idea"
        case .later: "For later"
        case .reminder: mentioned ? "Reminder mentioned" : "Reminder"
        }
        return Label("\(label): \(title)", systemImage: kind.systemImage).font(.subheadline)
    }
}
