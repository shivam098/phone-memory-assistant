import SwiftUI

public enum ProviderDisclosure {
    public static func audio(_ destination: CloudEndpointConfig) -> String {
        "Sends the audio file (including any metadata embedded in an import), format, sample rate, duration and language hint directly to \(destination.endpointUrl) (\(destination.modelId)) with your bearer key. The provider’s terms govern retention and charges. Revoking stops further sends; it cannot recall data already sent."
    }

    static func question(_ destination: CloudEndpointConfig) -> String {
        "Sends your question and selected transcript or note snippets, relative times and request-local IDs to \(destination.endpointUrl) (\(destination.modelId)) with your bearer key. No audio, index, embeddings or entire vault. The provider’s terms govern retention and charges."
    }
}

/// Cross-platform Notebook & Source inspector supporting timestamped segment jump, bookmark notes, user correction, and complete Forget.
public struct NotebookRecallView<SourceDetails: View>: View {
    @ObservedObject var workspace: MemoryWorkspaceModel
    private let section: NotebookSection?
    private let sourceDetails: (Source) -> SourceDetails
    @State private var noteDraft: String = ""
    @State private var searchQuery: String = ""
    @State private var editing: NotebookCorrectionDraft?
    @State private var approval: PendingApproval?
    @State private var discardID: UUID?

    private struct PendingApproval: Identifiable {
        var id: UUID
        var destination: CloudEndpointConfig
    }

    public init(workspace: MemoryWorkspaceModel) where SourceDetails == EmptyView {
        self.workspace = workspace
        self.section = nil
        self.sourceDetails = { _ in EmptyView() }
    }

    public init(workspace: MemoryWorkspaceModel, section: NotebookSection, @ViewBuilder sourceDetails: @escaping (Source) -> SourceDetails) {
        self.workspace = workspace
        self.section = section
        self.sourceDetails = sourceDetails
    }

    private var sources: [Source] {
        workspace.sources.filter { section == nil || $0.notebookSection == section }
    }

    private var pending: [PendingAudioRecord] {
        workspace.pendingRecords.filter { section == nil || $0.notebookSection == section }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if workspace.isVaultLocked {
                    Label("Vault is locked. Capture and Class C pending queue remain available; unlock device to inspect sources.", systemImage: "lock.fill")
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    if section == nil || section == .other { quickNoteSection }
                    pendingQueueSection
                    hybridSearchSection
                    sourcesListSection
                }
            }
            .padding()
        }
        .sheet(item: $editing) { draft in
            NotebookCorrectionSheet(draft: draft, workspace: workspace)
        }
        .alert(item: $approval) { item in
            Alert(title: Text("Allow cloud for item \(item.id.uuidString.prefix(8)) only?"),
                  message: Text(ProviderDisclosure.audio(item.destination) + " Includes retries until revoked."),
                  primaryButton: .default(Text("Allow this item")) { setCloud(item.id, item.destination) },
                  secondaryButton: .cancel())
        }
        .confirmationDialog("Discard this pending audio? This cannot recall data already sent.",
                            isPresented: Binding(get: { discardID != nil }, set: { if !$0 { discardID = nil } }),
                            titleVisibility: .visible, presenting: discardID) { id in
            Button("Discard pending audio", role: .destructive) {
                do { try workspace.discardPending(id: id) }
                catch { workspace.statusBanner = error.localizedDescription }
            }
        }
    }

    private func setCloud(_ id: UUID, _ destination: CloudEndpointConfig?) {
        do { try workspace.setPendingCloud(id: id, destination: destination) }
        catch { workspace.statusBanner = error.localizedDescription }
    }

    private var quickNoteSection: some View {
        GroupBox("Quick Note (UTF-8, ≤ 16 KiB)") {
            VStack(alignment: .leading, spacing: 8) {
                TextEditor(text: $noteDraft)
                    .frame(minHeight: 68)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                HStack {
                    Text("\(noteDraft.utf8.count) / \(kMaxTextBytes) bytes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Save Note") {
                        do {
                            try workspace.saveTypedNote(noteDraft)
                            noteDraft = ""
                        } catch {
                            workspace.statusBanner = error.localizedDescription
                        }
                    }
                    .disabled(noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    @ViewBuilder
    private var pendingQueueSection: some View {
        if !pending.isEmpty || (section == nil && workspace.isProcessingNow) {
            GroupBox("Pending Capture Queue (\(pending.count))") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(pending) { rec in
                        VStack(alignment: .leading) {
                            Label("\(rec.importedAudio == true ? "Imported audio" : rec.mode.label) • \(max(rec.durationMs / 1000, 1))s · \(rec.id.uuidString.prefix(8))", systemImage: "waveform")
                            Text(Date(timeIntervalSince1970: Double(rec.createdAtMs) / 1000), format: .dateTime)
                                .font(.caption)
                            if workspace.mayUpload(rec), let dest = workspace.providerSettings.cloudConfigs[.speechAsr] {
                                Text("Cloud · audio · \(dest.destinationLabel)")
                                Button("Revoke cloud for this item") { setCloud(rec.id, nil) }
                                if section != nil {
                                    Button("Process this authorized item") { workspace.startForegroundProcessNow(only: rec.id) }
                                        .disabled(workspace.isProcessingNow)
                                }
                            } else {
                                Text(rec.processingRoute == .local ? "Offline" : "Held — choose how to process")
                                if !workspace.providerSettings.offlineOnly, let dest = workspace.providerSettings.cloudConfigs[.speechAsr] {
                                    Button("Review cloud sharing for this item…") { approval = PendingApproval(id: rec.id, destination: dest) }
                                }
                            }
                            Button("Process this item on device") {
                                workspace.startForegroundProcessNow(forceLocalForThisRun: true, only: rec.id)
                            }
                            .disabled(workspace.isProcessingNow)
                            Button("Discard pending audio…", role: .destructive) { discardID = rec.id }
                            if section != nil, let problem = workspace.pendingFailures[rec.id] {
                                Text(problem).font(.caption)
                            }
                        }
                        Divider()
                    }
                    if section == nil, let message = workspace.statusBanner { Text(message).font(.caption) }
                    HStack {
                        if workspace.isProcessingNow {
                            ProgressView()
                                .controlSize(.small)
                            Text("Transcribing pending audio in foreground…")
                                .font(.caption)
                            Spacer()
                            Button("Cancel", role: .destructive) {
                                workspace.cancelForegroundProcessNow()
                            }
                        } else if section == nil {
                            Button("Process now") {
                                workspace.startForegroundProcessNow()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
    }

    private var hybridSearchSection: some View {
        GroupBox(section == nil ? "Cross-Script Hybrid Search (FTS5 + Accelerate)" : "Search this section") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("Search Hindi / Hinglish / English (e.g. 'neela box', 'शुक्रवार', 'drawer')…", text: $searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            workspace.runSearch(query: searchQuery, section: section)
                        }
                    Button("Search") {
                        workspace.runSearch(query: searchQuery, section: section)
                    }
                }
                let revisions = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.revision) })
                ForEach(workspace.searchHits.filter { revisions[$0.sourceId] == $0.revision }) { hit in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hit.snippet)
                            .font(.subheadline)
                        Text("Provenance: \(hit.provenance.rawValue) • Score: \(String(format: "%.3f", hit.score))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
    }

    private var sourcesListSection: some View {
        GroupBox("\(section.map { "\($0.rawValue) sources" } ?? "Captured & Imported Sources") (\(sources.count))") {
            if sources.isEmpty {
                Text(section == nil ? "No sources stored yet." : "Nothing saved in this section yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(sources) { src in
                        sourceCard(src)
                        Divider()
                    }
                }
            }
        }
    }

    private func sourceCard(_ src: Source) -> some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(src.importedAudio == true ? "Imported audio" : src.origin.label) (rev \(src.revision))")
                    .font(.headline)
                Spacer()
                let audioState = src.audioAvailability(for: 0, nowMs: nowMs)
                Text("Audio: \(audioState.rawValue)")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
                if audioState == .available {
                    Button("Delete Audio") {
                        try? workspace.deleteAudioOnly(sourceId: src.id)
                    }
                    .controlSize(.small)
                }
                Button("Forget", role: .destructive) {
                    try? workspace.forgetSource(id: src.id)
                }
                .controlSize(.small)
            }

            if section != nil {
                Text(Date(timeIntervalSince1970: Double(src.createdAt) / 1000), format: .dateTime)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let badge = src.transcriptionBadge { Text("Transcription: \(badge)").font(.caption.bold()) }
            sourceDetails(src)
            if section != nil && (src.isRecorderTranscript || src.origin == .quickCapture) {
                DisclosureGroup("Transcript & playback") { transcriptDetails(src, nowMs: nowMs) }
            } else {
                transcriptDetails(src, nowMs: nowMs)
            }
        }
    }

    private func transcriptDetails(_ src: Source, nowMs: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !src.sortedBookmarks.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bookmarks")
                        .font(.caption.bold())
                    ForEach(src.sortedBookmarks) { bm in
                        HStack {
                            Image(systemName: "bookmark.fill")
                                .foregroundStyle(.blue)
                            Text("@ \(bm.atMs / 1000)s")
                                .font(.caption.monospacedDigit())
                            if !bm.note.isEmpty {
                                Text("“\(bm.note)” — \(bm.noteLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if src.audioAvailability(for: bm.atMs, nowMs: nowMs) == .available {
                                Button("Play @ \(bm.atMs / 1000)s") {
                                    workspace.playSourceAudio(source: src, offsetMs: bm.atMs)
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
                .padding(8)
                .background(Color.blue.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            ForEach(src.segments) { seg in
                VStack(alignment: .leading, spacing: 4) {
                    if let start = seg.startMs, src.audioAvailability(for: start, nowMs: nowMs) == .available {
                        // Tapping the words plays the audio from where they start.
                        Button {
                            workspace.playSourceAudio(source: src, offsetMs: start)
                        } label: {
                            Text(seg.text)
                                .font(.body)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Plays the audio from here")
                    } else {
                        Text(seg.text)
                            .font(.body)
                    }
                    HStack(spacing: 8) {
                        Text("\(seg.provenance.rawValue) (\(seg.producer))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let start = seg.startMs {
                            Text("\(start / 1000)s")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if src.audioAvailability(for: start, nowMs: nowMs) == .available {
                                Button("Jump & Play") {
                                    workspace.playSourceAudio(source: src, offsetMs: start)
                                }
                                .controlSize(.mini)
                            }
                        }
                        Spacer()
                        Button("Correct") {
                            editing = NotebookCorrectionDraft(sourceId: src.id, id: seg.id, text: seg.text)
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

struct NotebookCorrectionDraft: Identifiable {
    let sourceId: UUID
    let id: UUID
    var text: String
    private(set) var saveError: String?

    @MainActor
    mutating func save(in workspace: MemoryWorkspaceModel) -> Bool {
        do {
            try workspace.correctSegment(sourceId: sourceId, segmentId: id, newText: text)
            saveError = nil
            return true
        } catch {
            saveError = "Correction not saved: \(error.localizedDescription)"
            return false
        }
    }
}

private struct NotebookCorrectionSheet: View {
    @State var draft: NotebookCorrectionDraft
    let workspace: MemoryWorkspaceModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Correct Transcript Segment")
                .font(.headline)
            Text("Saving increments Source revision, marks provenance USER_CORRECTED, and invalidates stale cards/answers.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $draft.text)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            if let error = draft.saveError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save Correction") {
                    if draft.save(in: workspace) { dismiss() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(minWidth: 340, minHeight: 240)
    }
}

/// Episode Cards & Daily Digest recall surface.
public struct EpisodesAndDigestView: View {
    @ObservedObject var workspace: MemoryWorkspaceModel

    public init(workspace: MemoryWorkspaceModel) {
        self.workspace = workspace
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Today's Daily Digest") {
                    if let digest = workspace.todayDigest {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(digest.localDay)
                                    .font(.headline)
                                Spacer()
                                Text(digest.egressBadge)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                            if digest.isEmpty {
                                Text("No grounded items recorded for \(digest.localDay) yet.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(digest.recapClaims.enumerated()), id: \.offset) { _, claim in
                                Text("• [\(claim.kind.rawValue)] \(claim.statement)")
                                    .font(.subheadline)
                            }
                            if !digest.commitments.isEmpty {
                                Text("Commitments")
                                    .font(.caption.bold())
                                ForEach(Array(digest.commitments.enumerated()), id: \.offset) { _, c in
                                    Text("• \(c.task) (Owner: \(c.owner ?? "Unassigned"), Due: \(c.statedDue ?? "Unspecified"))")
                                        .font(.caption)
                                }
                            }
                            if !digest.unresolvedItems.isEmpty {
                                Text("Open / Undecided")
                                    .font(.caption.bold())
                                ForEach(Array(digest.unresolvedItems.enumerated()), id: \.offset) { _, u in
                                    Text("• \(u.statement)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else {
                        Text("Unlock vault or add today's memories to generate Daily Digest.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                GroupBox("Episode Cards (\(workspace.episodeCards.count))") {
                    if workspace.episodeCards.isEmpty {
                        Text("No derived Episode Cards yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(workspace.episodeCards, id: \.episodeId) { card in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("\(card.localStartDay) • \(card.topics.map(\.label).joined(separator: ", "))")
                                            .font(.subheadline.bold())
                                        Spacer()
                                        Text(card.egressBadge)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    ForEach(Array(card.keyPoints.enumerated()), id: \.offset) { _, kp in
                                        Text("• \(kp.statement)")
                                            .font(.caption)
                                    }
                                    ForEach(Array(card.openQuestions.enumerated()), id: \.offset) { _, oq in
                                        Text("? \(oq.statement)")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                }
            }
            .padding()
        }
    }
}

/// 1-Day / 7-Day Time-Window Q&A view with coverage banner, verified EvidenceSpans, audio badges, and zero silent fallback.
public struct TimeWindowAskView: View {
    @ObservedObject var workspace: MemoryWorkspaceModel
    @State private var question: String = ""
    @State private var selectedWindow: TimeWindowKind = .last7Days

    public init(workspace: MemoryWorkspaceModel) {
        self.workspace = workspace
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Ask Over Bounded Time Window") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Window", selection: $selectedWindow) {
                            Text("Today").tag(TimeWindowKind.today)
                            Text("Yesterday").tag(TimeWindowKind.yesterday)
                            Text("Last 24h").tag(TimeWindowKind.last24Hours)
                            Text("Last 7 days").tag(TimeWindowKind.last7Days)
                        }
                        .pickerStyle(.segmented)

                        HStack {
                            TextField("Ask in English, Hindi, or Hinglish (e.g. 'Demo कब है?')…", text: $question)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    Task { await workspace.askQuestion(question, windowKind: selectedWindow) }
                                }
                            Button("Ask") {
                                Task { await workspace.askQuestion(question, windowKind: selectedWindow) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }

                if let egress = workspace.questionEgress { Text(egress).font(.caption.bold()) }
                if let err = workspace.lastProviderError {
                    GroupBox("Provider Blocked / Failed (Zero Silent Fallback)") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(err.code.rawValue): \(err.message)")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                            if err.canOfferExplicitLocalAction {
                                Button("Use local for this request") {
                                    Task { await workspace.askQuestion(question, windowKind: selectedWindow, forceLocalThisRequest: true) }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }

                if let ans = workspace.lastAnswer {
                    GroupBox("Coverage Banner (\(ans.coverage.window.kind.label))") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Transcribed speech: \(ans.coverage.transcribedSpeechMs / 1000)s • Typed/Imported: \(ans.coverage.typedOrImportedCount) • Pending chunks: \(ans.coverage.pendingChunkCount) (\(ans.coverage.pendingSpeechMs / 1000)s)")
                                .font(.caption)
                            Text("Companion gated silence: \(ans.coverage.gatedSilenceMs / 1000)s • Interrupted gaps: \(ans.coverage.interruptedGapMs / 1000)s")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GroupBox("Grounded Answer • \(ans.egressBadge)") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(ans.summaryText)
                                .font(.body)
                            ForEach(Array(ans.claims.enumerated()), id: \.offset) { _, claim in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("[\(claim.kind.rawValue)] \(claim.text)")
                                        .font(.subheadline.bold())
                                    ForEach(Array(claim.citations.enumerated()), id: \.offset) { _, cite in
                                        HStack {
                                            Text("“\(cite.resolvedQuote)”")
                                                .font(.caption)
                                                .italic()
                                            Spacer()
                                            Text("\(cite.provenance.rawValue) • Audio: \(cite.audioAvailability.rawValue)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                            if cite.audioAvailability == .available,
                                               let playMs = cite.playFromMs,
                                               let src = workspace.sources.first(where: { $0.id == cite.span.source }) {
                                                Button("Play") {
                                                    workspace.playSourceAudio(source: src, offsetMs: playMs)
                                                }
                                                .controlSize(.mini)
                                            }
                                        }
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                }
            }
            .padding()
        }
    }
}

/// Pluggable Local vs BYOK Cloud provider settings with `Offline Only` master lock and Keychain storage.
public struct ProviderSettingsView: View {
    @ObservedObject var workspace: MemoryWorkspaceModel
    @State private var qaEndpoint: String = ""
    @State private var qaModel: String = ""
    @State private var asrEndpoint: String = ""
    @State private var asrModel: String = ""
    @State private var apiKeyDraft: String = ""
    @State private var savedKeyStatus: String = ""

    public init(workspace: MemoryWorkspaceModel) {
        self.workspace = workspace
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Master Network Lock") {
                    Toggle("Offline Only — block optional provider requests", isOn: Binding(
                        get: { workspace.providerSettings.offlineOnly },
                        set: { newValue in
                            var copy = workspace.providerSettings
                            copy.offlineOnly = newValue
                            workspace.updateProviderSettings(copy)
                        }
                    ))
                    .font(.headline)
                    Text("On by default. Turning this on cancels provider requests and clears cloud approvals. Turning it off does not send anything. Apple speech asset downloads are separate.")
                        .font(.caption)
                }

                GroupBox("Capability Provider Routing") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Speak, Episode Cards and Daily Digest run on device in this build. Saving an endpoint or key does not approve any transfer.")
                        if let dest = workspace.providerSettings.cloudConfigs[.speechAsr] {
                            Text(ProviderDisclosure.audio(dest))
                            Text("Approve future recordings separately for each mode, including Companion episodes and retries. This never approves imports or earlier recordings. You can instead approve one queued item in Notebook.")
                            ForEach(CaptureMode.allCases, id: \.self) { mode in
                                Toggle("Allow cloud for new \(mode.label) recordings", isOn: Binding(
                                    get: { workspace.providerSettings.captureRoute(for: mode) != .local },
                                    set: { allow in
                                        do { try workspace.setModeCloud(mode, destination: allow ? dest : nil) }
                                        catch { workspace.statusBanner = error.localizedDescription }
                                    }))
                                .disabled(workspace.providerSettings.offlineOnly)
                            }
                        }
                        if let dest = workspace.providerSettings.cloudConfigs[.questionAnswering] {
                            Text(ProviderDisclosure.question(dest))
                            Toggle("Allow cloud for Q&A", isOn: Binding(
                                get: { workspace.providerSettings.provider(for: .questionAnswering) == .cloud },
                                set: { allow in
                                    var copy = workspace.providerSettings
                                    guard copy.cloudConfigs[.questionAnswering] == dest else { return }
                                    copy.selections[.questionAnswering] = allow ? .cloud : .local
                                    workspace.updateProviderSettings(copy)
                                }))
                            .disabled(workspace.providerSettings.offlineOnly)
                        }
                        if let message = workspace.statusBanner { Text(message).font(.caption) }
                    }
                }

                GroupBox("BYOK Cloud Endpoints & Keychain Credentials") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("API keys are stored exclusively in the Apple Data Protection Keychain (`ThisDeviceOnly`, non-synchronizing) and never written to settings files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("HTTPS Q&A Endpoint URL", text: $qaEndpoint)
                            .textFieldStyle(.roundedBorder)
                        TextField("Q&A Model ID", text: $qaModel)
                            .textFieldStyle(.roundedBorder)
                        TextField("HTTPS Cloud ASR Endpoint URL (Optional)", text: $asrEndpoint)
                            .textFieldStyle(.roundedBorder)
                        TextField("Cloud ASR Model ID (Optional)", text: $asrModel)
                            .textFieldStyle(.roundedBorder)
                        Toggle("Allow opted-in Cloud ASR while device is locked (Class C credential)", isOn: Binding(
                            get: { workspace.providerSettings.allowLockedCloudAsr },
                            set: { val in
                                var copy = workspace.providerSettings
                                do {
                                    if val {
                                        guard let key = workspace.credentialStore.getApiKey(credentialKeyId: "default-byok", credentialClass: .vaultCloud, deviceUnlocked: !workspace.isVaultLocked) else {
                                            throw VaultError.corruptedRecord("Save the BYOK key first.")
                                        }
                                        try workspace.credentialStore.putApiKey(credentialKeyId: "default-byok", credentialClass: .pendingCloudAsr, apiKey: key)
                                    }
                                    copy.allowLockedCloudAsr = val
                                    try workspace.persistSettings(copy)
                                } catch { savedKeyStatus = error.localizedDescription }
                            }
                        ))
                        .disabled(workspace.providerSettings.offlineOnly || workspace.providerSettings.cloudConfigs[.speechAsr] == nil)
                        SecureField("BYOK Bearer API Key", text: $apiKeyDraft)
                            .textFieldStyle(.roundedBorder)

                        HStack {
                            Button("Save Cloud Configuration") {
                                do {
                                    var copy = workspace.providerSettings
                                    copy.cloudConfigs[.questionAnswering] = qaEndpoint.isEmpty ? nil : CloudEndpointConfig(
                                        endpointUrl: qaEndpoint, modelId: qaModel.isEmpty ? "byok-qa" : qaModel, credentialKeyId: "default-byok")
                                    copy.cloudConfigs[.speechAsr] = asrEndpoint.isEmpty ? nil : CloudEndpointConfig(
                                        endpointUrl: asrEndpoint, modelId: asrModel.isEmpty ? "byok-asr" : asrModel, credentialKeyId: "default-byok")
                                    try workspace.persistSettings(copy)
                                    if !apiKeyDraft.isEmpty {
                                        try workspace.credentialStore.putApiKey(credentialKeyId: "default-byok", credentialClass: .vaultCloud, apiKey: apiKeyDraft)
                                        if workspace.providerSettings.allowLockedCloudAsr {
                                            try workspace.credentialStore.putApiKey(credentialKeyId: "default-byok", credentialClass: .pendingCloudAsr, apiKey: apiKeyDraft)
                                        }
                                        apiKeyDraft = ""
                                        savedKeyStatus = "Saved BYOK key in Data Protection Keychain."
                                    } else {
                                        savedKeyStatus = "Updated endpoint configuration."
                                    }
                                } catch { savedKeyStatus = error.localizedDescription }
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Clear Stored Key", role: .destructive) {
                                do { try workspace.clearProviderKey(); savedKeyStatus = "Cleared key and cloud approvals; Offline Only is on." }
                                catch { savedKeyStatus = error.localizedDescription }
                            }
                        }
                        if !savedKeyStatus.isEmpty {
                            Text(savedKeyStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding()
            .onAppear {
                if let qa = workspace.providerSettings.cloudConfigs[.questionAnswering] {
                    qaEndpoint = qa.endpointUrl
                    qaModel = qa.modelId
                }
                if let asr = workspace.providerSettings.cloudConfigs[.speechAsr] {
                    asrEndpoint = asr.endpointUrl
                    asrModel = asr.modelId
                }
            }
        }
    }
}
