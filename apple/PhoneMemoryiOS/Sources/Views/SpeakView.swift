import MemoryCore
import SwiftUI

/// The primary tab: one big button, the live transcript, and the "Just captured" inbox (spec: Speak flow).
struct SpeakView: View {
    @ObservedObject var services: AppServices
    @ObservedObject var capture: QuickCaptureCoordinator
    @ObservedObject var store: OrganizerStore
    @ObservedObject var settings: CaptureSettings
    @ObservedObject var workspace: MemoryWorkspaceModel

    @State private var selectedMode: QuickCaptureMode = .organize
    @State private var editingItem: EditTarget?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                StoreStateBanner(store: store)
                if let banner = capture.banner {
                    BannerView(banner: banner, onAction: handle) { capture.banner = nil }
                }
                SpeechModelSetupCard(setup: services.speechModel, language: settings.language)
                if let status = workspace.statusBanner {
                    BannerView(banner: CaptureBanner(tone: .warning, text: status)) { workspace.statusBanner = nil }
                }
                if services.pendingCount > 0 {
                    PendingBanner(count: services.pendingCount, isWorking: services.isOrganizingPending, canWork: store.isLoaded) {
                        Task { await services.processPendingCaptures() }
                    }
                }

                captureHero

                justCapturedSection
            }
            .padding(.horizontal)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Speak")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if store.canUndo {
                    Button {
                        store.undo()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }
                    .accessibilityIdentifier("undoLastChange")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    CaptureSettingsView(settings: settings, reminders: services.reminders, speechModel: services.speechModel, workspace: workspace)
                } label: {
                    Label("Capture settings", systemImage: "slider.horizontal.3")
                }
            }
        }
        .sheet(item: $editingItem) { target in
            NavigationStack {
                ItemEditorView(itemId: target.id, store: store, workspace: workspace)
            }
        }
        .task(id: settings.language) {
            await services.speechModel.refresh(for: settings.language)
        }
    }

    private func handle(_ action: CaptureBanner.Action) {
        switch action {
        case .downloadSpeechModel(let language):
            capture.banner = nil
            Task { await services.speechModel.download(language) }
        }
    }

    // MARK: - Capture

    private var captureHero: some View {
        VStack(spacing: 16) {
            // A capture started elsewhere (Action button, widget, Siri) shows its own mode while it runs;
            // the picker then returns to the user's own choice.
            Picker("File as", selection: Binding(
                get: { capture.isBusy ? capture.mode : selectedMode },
                set: { selectedMode = $0 }
            )) {
                Text("Organize").tag(QuickCaptureMode.organize)
                Text("Later stack").tag(QuickCaptureMode.laterStack)
            }
            .pickerStyle(.segmented)
            .disabled(capture.isBusy)
            .accessibilityIdentifier("captureModePicker")

            CaptureButton(phase: capture.phase, level: capture.level) {
                capture.toggleFromApp(mode: selectedMode)
            }
            .padding(.vertical, 6)

            statusLine

            if capture.phase != .idle || !capture.liveTranscript.isEmpty {
                LiveTranscriptView(text: capture.liveTranscript, phase: capture.phase, engine: capture.engineLabel, audioNote: settings.audioRetention.listeningNote)
            }
        }
        .card()
    }

    @ViewBuilder
    private var statusLine: some View {
        switch capture.phase {
        case .idle:
            VStack(spacing: 4) {
                Text(selectedMode == .laterStack ? "Tap, say what to look at later, tap again." : "Tap and speak. Tap again when you're done.")
                    .font(.subheadline.weight(.medium))
                Text(idleHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        case .starting:
            Text("Getting ready…").font(.subheadline.weight(.medium))
        case .listening:
            HStack(spacing: 6) {
                Circle().fill(Theme.recording).frame(width: 8, height: 8)
                Text("Listening").font(.subheadline.weight(.semibold))
                if let started = capture.startedAt {
                    Text(started, style: .timer)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("captureStatusListening")
        case .finishing:
            Label("Finishing the transcript…", systemImage: "waveform")
                .font(.subheadline.weight(.medium))
        case .organizing:
            Label("Organizing…", systemImage: "sparkles")
                .font(.subheadline.weight(.medium))
        }
    }

    private var idleHint: String {
        var parts = ["\(settings.language.label)"]
        if let seconds = settings.silenceAutoStop.seconds {
            parts.append("stops after \(Int(seconds)) s of silence")
        }
        parts.append(settings.organizer == .rulesOnly ? "organized by rules" : "organized on this iPhone")
        return parts.joined(separator: " · ")
    }

    // MARK: - Just captured

    @ViewBuilder
    private var justCapturedSection: some View {
        let records = store.isLoaded ? store.justCaptured : []
        HStack {
            Text("Just captured")
                .font(.title3.weight(.semibold))
            Spacer()
            if records.count > 1 {
                Button("Mark all reviewed") { store.markAllReviewed() }
                    .font(.caption)
            }
        }
        .padding(.top, 4)

        if records.isEmpty {
            TipsCard()
        } else {
            ForEach(records) { record in
                JustCapturedCard(
                    record: record,
                    store: store,
                    workspace: workspace,
                    filer: capture.filer,
                    settings: settings,
                    onEdit: { editingItem = EditTarget(id: $0) }
                )
                .id(record.id)
            }
        }
    }
}

/// Identifies the item an editor sheet is open for.
struct EditTarget: Identifiable, Hashable {
    let id: UUID
}

struct CaptureButton: View {
    let phase: QuickCaptureCoordinator.Phase
    let level: Float
    let action: () -> Void

    private var isRecording: Bool { phase == .starting || phase == .listening }
    private var isWorking: Bool { phase == .finishing || phase == .organizing }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill((isRecording ? Theme.recording : Theme.primary).opacity(0.18))
                    .frame(width: 176, height: 176)
                    .scaleEffect(isRecording ? 1 + CGFloat(min(level, 1)) * 0.22 : 1)
                    .animation(.easeOut(duration: 0.12), value: level)
                Circle()
                    .fill(
                        LinearGradient(
                            colors: isRecording ? [Theme.recording, Theme.recording.opacity(0.75)] : [Theme.primary, Theme.primaryDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 132, height: 132)
                    .shadow(color: (isRecording ? Theme.recording : Theme.primary).opacity(0.45), radius: 18)
                if isWorking {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                } else {
                    Image(systemName: isRecording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 48, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isWorking)
        .sensoryFeedback(.impact(weight: .medium), trigger: isRecording)
        .accessibilityLabel(isRecording ? "Stop and organize" : "Start capturing a thought")
        .accessibilityIdentifier("captureButton")
    }
}

struct LiveTranscriptView: View {
    let text: String
    let phase: QuickCaptureCoordinator.Phase
    let engine: String?
    /// Whether, and how long, this capture's audio is kept.
    let audioNote: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text.isEmpty ? (phase == .listening ? "Say what's on your mind…" : "…") : text)
                .font(.body)
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("liveTranscript")
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                Text("\(engine ?? "On-device speech") · \(audioNote)")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct BannerView: View {
    let banner: CaptureBanner
    var onAction: (CaptureBanner.Action) -> Void = { _ in }
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 8) {
                Text(banner.text)
                    .font(.callout)
                if let action = banner.action {
                    Button(actionTitle(action)) { onAction(action) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("bannerAction")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("captureBanner")
    }

    private func actionTitle(_ action: CaptureBanner.Action) -> String {
        switch action {
        case .downloadSpeechModel: return "Download speech model"
        }
    }

    private var icon: String {
        switch banner.tone {
        case .info: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch banner.tone {
        case .info: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

/// Shown when the organized-items file is locked or unreadable; nothing is overwritten (spec: Organized store).
struct StoreStateBanner: View {
    @ObservedObject var store: OrganizerStore
    @State private var confirmFresh = false
    @State private var movedTo: String?

    var body: some View {
        switch store.state {
        case .loaded, .notLoaded:
            if let error = store.lastSaveError {
                BannerView(banner: CaptureBanner(tone: .error, text: "Couldn't save your organized items: \(error)")) {}
            }
            if let movedTo {
                BannerView(banner: CaptureBanner(tone: .info, text: "Started fresh. The old file was kept as \(movedTo).")) {
                    self.movedTo = nil
                }
            }
        case .locked:
            BannerView(banner: CaptureBanner(
                tone: .info,
                text: "Your iPhone is locked. New thoughts are still organized right away and move into your lists when you unlock."
            )) {}
        case .unreadable(let why):
            VStack(alignment: .leading, spacing: 10) {
                Label("Your organized items can't be opened", systemImage: "exclamationmark.lock.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(why).font(.callout)
                Text("Nothing has been changed or overwritten. Try again, or keep the file aside and start with empty lists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Try again") { store.load() }
                        .buttonStyle(.borderedProminent)
                    Button("Keep a copy and start fresh") { confirmFresh = true }
                        .buttonStyle(.bordered)
                }
            }
            .card()
            .confirmationDialog("Start with empty lists?", isPresented: $confirmFresh, titleVisibility: .visible) {
                Button("Keep a copy and start fresh") {
                    movedTo = store.keepCopyAndStartFresh()?.lastPathComponent
                }
            } message: {
                Text("The unreadable file is moved aside (not deleted) so it can still be recovered.")
            }
        }
    }
}

struct PendingBanner: View {
    let count: Int
    let isWorking: Bool
    let canWork: Bool
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if isWorking {
                ProgressView()
            } else {
                Image(systemName: "lock.rotation").foregroundStyle(Theme.primary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "1 thought said while locked" : "\(count) thoughts said while locked")
                    .font(.callout.weight(.semibold))
                Text(isWorking ? "Organizing now…" : canWork ? "They're saved; organizing them now." : "They're saved and will be organized after you unlock.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !isWorking && canWork {
                Button("Organize", action: retry).font(.caption)
            }
        }
        .card()
    }
}

struct TipsCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Say it the way you think it")
                .font(.headline)
            tip("checkmark.circle", .task, "\"Call the bank tomorrow at 11 and add milk to my groceries list\"")
            tip("bell", .reminder, "\"Remind me to take my medicine at 9 pm\"")
            tip("tray.full", .later, "\"Add this to my stack: read about SpeechAnalyzer\" or \"baad mein dekhna\"")
            tip("lightbulb", .note, "\"Idea: a widget that shows my Later count\"")
            Text("Everything is transcribed and organized on this iPhone. Each result says which organizer filed it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func tip(_ icon: String, _ kind: OrganizedItemKind, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(Theme.color(for: kind))
                .frame(width: 22)
            Text(text).font(.callout)
        }
    }
}

/// One-time setup when the capture language has no on-device speech model yet (spec: Speech and organizers). The
/// download starts only from this button; it comes from Apple and never includes audio.
struct SpeechModelSetupCard: View {
    @ObservedObject var setup: SpeechModelSetup
    let language: CaptureLanguage

    var body: some View {
        if setup.language == language, let status = setup.status, !status.isReady {
            VStack(alignment: .leading, spacing: 10) {
                Label("Set up speech for \(language.label)", systemImage: "waveform.badge.mic")
                    .font(.headline)
                Text(status.summary)
                    .font(.callout)
                if status.canDownloadBetterModel {
                    Text("It's a one-time download from Apple. Your voice is always transcribed on this iPhone and never uploaded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if setup.downloading == language {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Downloading…").font(.callout)
                        }
                    } else {
                        Button("Download speech model") {
                            Task { await setup.download(language) }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("downloadSpeechModel")
                    }
                }
                if let error = setup.downloadError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("speechModelSetupCard")
        }
    }
}
