import AppIntents
import MemoryCore
import SwiftUI
import UniformTypeIdentifiers

/// The rest of Mera Saathi: capture settings, access points, the recorder, digest and providers.
struct MoreView: View {
    @ObservedObject var services: AppServices
    @ObservedObject var workspace: MemoryWorkspaceModel

    var body: some View {
        List {
            Section("Speak to organize") {
                NavigationLink {
                    CaptureSettingsView(settings: services.settings, reminders: services.reminders, speechModel: services.speechModel, workspace: workspace)
                } label: {
                    Label("Capture settings", systemImage: "slider.horizontal.3")
                }
                NavigationLink {
                    AccessHelpView()
                } label: {
                    Label("Action button, Control Center & Siri", systemImage: "hand.tap")
                }
                .accessibilityIdentifier("accessHelpLink")
            }
            Section("Memory") {
                NavigationLink {
                    RecorderView(workspace: workspace, recorder: services.recorder)
                        .navigationTitle("Recorder")
                } label: {
                    Label("Recorder: Dictaphone & Companion", systemImage: "record.circle")
                }
                NavigationLink {
                    EpisodesAndDigestView(workspace: workspace)
                        .navigationTitle("Digest & Cards")
                } label: {
                    Label("Digest & cards", systemImage: "rectangle.stack.fill")
                }
                NavigationLink {
                    ProviderSettingsView(workspace: workspace)
                        .navigationTitle("Providers")
                } label: {
                    Label("Providers", systemImage: "lock.shield.fill")
                }
            }
            Section("Privacy") {
                NavigationLink("Privacy & data use") {
                    List {
                        Section("Speak to organize") {
                            Text("Speech and organization run on this iPhone. Speak keeps a compressed copy of each capture's audio, encrypted on this iPhone and never uploaded, so you can play it back: for 30 days unless you choose 7 days, Until I delete or Don't keep under Keep audio in Capture settings. Audio past its time is deleted automatically, and Delete Audio removes it but keeps the transcript.")
                            Text("The Notebook stores your transcript encrypted; Organized stores the items filed from it. The Live Activity can show your words and reminder notifications can show their titles on the Lock Screen.")
                        }
                        Section("Recorder and imports") {
                            Text("Record only with everyone’s agreement. Pause when someone joins. Recording can continue through screen lock. Dictaphone keeps playable audio; Companion keeps speech and uses your rolling-buffer setting. Pending audio stays encrypted until processed. Selecting a file imports it; it does not authorize an upload.")
                            Text("Once transcribed, Recorder files to-dos, ideas and other mentions beside the recording in Notebook. Classification reads only that transcript on this iPhone. It never schedules reminders from a recording.")
                            Text("In Notebook, Delete Audio keeps the transcript; Forget removes the saved source and its dependent recall results on this device. These actions cannot delete copies a provider already received.")
                        }
                        Section("Optional provider transfers") {
                            Text("Offline Only is on by default. In Providers you can separately allow transcription of new recordings in a mode, or allow questions and selected Notebook snippets to go to your HTTPS endpoint. In Notebook you can authorize a single pending item, including an import. Your bearer key authenticates requests. Check the recipient’s retention, deletion and billing terms before enabling it.")
                            Text("Locked cloud transcription requires an additional setting. Turn on Offline Only to cancel provider requests and clear sharing approvals. Apple speech asset downloads are separate and do not send your recordings.")
                        }
                        if let policy = Bundle.main.object(forInfoDictionaryKey: "PhoneMemoryPrivacyPolicyURL") as? String,
                           let url = URL(string: policy), url.scheme == "https", url.host != nil {
                            Link("Publisher’s privacy policy", destination: url)
                                .accessibilityIdentifier("publisherPrivacyPolicy")
                                .accessibilityValue(url.absoluteString)
                        }
                    }
                    .navigationTitle("Privacy & data use")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("More")
    }
}

/// Capture preferences (spec: Speak to organize).
struct CaptureSettingsView: View {
    @ObservedObject var settings: CaptureSettings
    @ObservedObject var reminders: ReminderScheduler
    @ObservedObject var speechModel: SpeechModelSetup
    let workspace: MemoryWorkspaceModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    /// A Keep audio choice that would delete audio already kept, waiting for confirmation.
    @State private var pendingRetention: QuickCaptureAudioRetention?
    @State private var capturesLosingAudio = 0

    var body: some View {
        Form {
            Section {
                Picker("Language", selection: $settings.language) {
                    ForEach(CaptureLanguage.allCases) { language in
                        Text(language.label).tag(language)
                    }
                }
                if let status = speechModel.status, speechModel.language == settings.language {
                    Text(status.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("speechModelStatus")
                    if status.canDownloadBetterModel {
                        let downloading = speechModel.downloading != nil
                        Button {
                            let language = settings.language
                            Task { await speechModel.download(language) }
                        } label: {
                            HStack {
                                Text(downloading ? "Downloading…" : "Download on-device model")
                                if downloading { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(downloading)
                        .accessibilityIdentifier("downloadSpeechModelSettings")
                    }
                } else {
                    ProgressView()
                }
                if let downloadError = speechModel.downloadError {
                    Text(downloadError).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Speech")
            } footer: {
                Text("Speech is recognized on this iPhone only. Hindi + English understands Hinglish in Roman and Devanagari. Model downloads come from Apple and never include your audio.")
            }

            Section {
                Picker("Stop automatically", selection: $settings.silenceAutoStop) {
                    ForEach(SilenceAutoStop.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
            } header: {
                Text("Stopping")
            } footer: {
                Text("You can always stop by pressing the same button, control or Action button again, or Stop in the Live Activity. A capture ends after 5 minutes.")
            }

            Section {
                Picker("Keep audio", selection: Binding(
                    get: { settings.audioRetention },
                    set: { chooseRetention($0) }
                )) {
                    ForEach(QuickCaptureAudioRetention.allCases) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
                .accessibilityIdentifier("keepAudioPicker")
            } header: {
                Text("Audio")
            } footer: {
                Text(settings.audioRetention.explanation)
            }
            .confirmationDialog(
                capturesLosingAudio == 1 ? "Delete the audio of 1 capture?" : "Delete the audio of \(capturesLosingAudio) captures?",
                isPresented: Binding(get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }),
                titleVisibility: .visible,
                presenting: pendingRetention
            ) { retention in
                Button("Delete Audio", role: .destructive) { applyRetention(retention) }
            } message: { retention in
                Text(retention.keepsAudio
                     ? "Audio older than \(retention.label) is deleted now. Transcripts and anything filed from them stay."
                     : "Audio already kept is deleted now. Transcripts and anything filed from them stay.")
            }

            Section {
                Picker("Organizer", selection: $settings.organizer) {
                    ForEach(OrganizerPreference.allCases) { preference in
                        Text(preference.label).tag(preference)
                    }
                }
                Text(settings.organizer.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let availability = CaptureOrganizerRunner.appleIntelligenceAvailability(for: settings.language)
                Label(
                    availability.isAvailable ? "Apple Intelligence is ready on this iPhone." : availability.reason,
                    systemImage: availability.isAvailable ? "sparkles" : "info.circle"
                )
                .font(.caption)
                .foregroundStyle(availability.isAvailable ? Theme.primary : .secondary)
            } header: {
                Text("Organizing")
            } footer: {
                Text("This choice applies to Speak and Recorder transcripts. Organization runs on this iPhone, never sends audio or text, and each result names the organizer and the reason it ran. Recorder transcription has its own sharing settings.")
            }

            Section("Feedback") {
                Toggle("Haptic when listening starts and stops", isOn: $settings.haptics)
            }

            Section {
                switch reminders.authorization {
                case .authorized, .provisional, .ephemeral:
                    Label("Notifications are on for reminders.", systemImage: "bell.badge")
                    switch reminders.timeSensitive {
                    case .enabled:
                        Label("Reminders are Time Sensitive, so they can come through a Focus.", systemImage: "clock.badge.exclamationmark")
                    case .disabled:
                        Label("Time Sensitive is off in Settings, so reminders arrive like other notifications.", systemImage: "clock")
                    default:
                        EmptyView()
                    }
                case .denied:
                    Label("Notifications are off, so reminders can't alert you.", systemImage: "bell.slash")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                default:
                    Button("Allow reminder notifications") {
                        Task { _ = await reminders.requestAuthorization() }
                    }
                }
            } header: {
                Text("Reminders")
            } footer: {
                Text("A reminder's notification shows its title, which may be visible on the Lock Screen depending on your notification preview settings.")
            }
        }
        .navigationTitle("Capture settings")
        .task(id: settings.language) {
            await speechModel.refresh(for: settings.language)
        }
        .task {
            await reminders.refreshAuthorization()
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings, where notifications or Time Sensitive may have been switched.
            if phase == .active {
                Task { await reminders.refreshAuthorization() }
            }
        }
    }

    /// A choice that would delete audio already kept asks first; any other applies at once.
    private func chooseRetention(_ retention: QuickCaptureAudioRetention) {
        guard retention != settings.audioRetention else { return }
        let losing = workspace.capturesLosingAudio(under: retention)
        guard losing == 0 else {
            capturesLosingAudio = losing
            pendingRetention = retention
            return
        }
        applyRetention(retention)
    }

    private func applyRetention(_ retention: QuickCaptureAudioRetention) {
        pendingRetention = nil
        settings.audioRetention = retention
        workspace.applyQuickCaptureAudioRetention(retention)
    }
}

/// How to reach capture from anywhere (spec: Access points). Every route is an explicit press.
struct AccessHelpView: View {
    @State private var showSiriTip = true

    var body: some View {
        List {
            Section {
                SiriTipView(intent: CaptureThoughtIntent(), isVisible: $showSiriTip)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                step(1, "Open Settings › Action Button.")
                step(2, "Swipe to Controls, tap Choose a Control, then pick Mera Saathi › Capture thought.")
                step(3, "Press the Action button: listening starts with a haptic. Press it again to stop and organize.")
                Text("Or choose Shortcut › Mera Saathi › Capture a thought / Add to my Later stack.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label("Action button", systemImage: "button.horizontal.top.press")
            }
            Section {
                step(1, "Lock Screen: touch and hold, tap Customize › Lock Screen, tap a control at the bottom, then add Capture thought.")
                step(2, "Control Center: swipe down, tap +, Add a Control, then Mera Saathi.")
                step(3, "Lock Screen widgets: under the clock, add Mera Saathi's capture or Later count widget.")
            } header: {
                Label("Lock Screen and Control Center", systemImage: "lock.iphone")
            }
            Section {
                step(1, "Touch and hold the Home Screen, tap Edit › Add Widget, then Mera Saathi.")
                step(2, "The widget has a capture button and your Later count.")
            } header: {
                Label("Home Screen", systemImage: "apps.iphone")
            }
            Section {
                Text("“Capture a thought in Mera Saathi”")
                Text("“Add to my Later stack in Mera Saathi”")
                Text("“Show my Later stack in Mera Saathi”")
                ShortcutsLink()
                    .shortcutsLinkStyle(.automaticOutline)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            } header: {
                Label("Siri, Spotlight and Shortcuts", systemImage: "waveform.circle")
            }
            Section {
                Text("Listening only starts when you press something. While it listens, a Live Activity shows on the Lock Screen and in the Dynamic Island with a Stop button. If the iPhone is locked, what you say is still organized right away: the Live Activity shows what was heard and where it went, and reminders are set at once. It's kept encrypted and moves into your lists when you unlock.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Quick access")
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.caption.weight(.bold))
                .frame(width: 22, height: 22)
                .background(Theme.primary.opacity(0.25), in: Circle())
            Text(text).font(.callout)
        }
    }
}

/// The original capture screen: Dictaphone / Companion recording and file import.
struct RecorderView: View {
    @ObservedObject var workspace: MemoryWorkspaceModel
    @ObservedObject var recorder: IOSAudioCaptureController
    @State private var bookmarkNoteDraft = ""
    @State private var showFileImporter = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let banner = workspace.statusBanner {
                    HStack {
                        Text(banner)
                            .font(.caption)
                        Spacer()
                        Button("Dismiss") { workspace.statusBanner = nil }
                            .controlSize(.mini)
                    }
                    .padding(10)
                    .background(Color.yellow.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                GroupBox("Capture Mode") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Mode", selection: Binding(
                            get: { workspace.captureMode },
                            set: { workspace.captureMode = $0 }
                        )) {
                            ForEach(CaptureMode.allCases, id: \.self) { m in
                                Text(m.label).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(recorder.phase != .stopped)

                        Text(workspace.captureMode == .dictaphone
                             ? "After transcription, find this recording and its on-device classifications in Notebook → Intentional."
                             : "After transcription and unlock, find these episodes in Notebook → Companion. Mentioned tasks and reminders never trigger alerts.")
                            .font(.footnote).foregroundStyle(.secondary)

                        if workspace.captureMode == .dictaphone {
                            Picker("Process Policy", selection: Binding(
                                get: { workspace.dictaphonePolicy },
                                set: { workspace.dictaphonePolicy = $0 }
                            )) {
                                ForEach(DictaphoneProcessPolicy.allCases, id: \.self) { p in
                                    Text(p.label).tag(p)
                                }
                            }
                            .disabled(recorder.phase != .stopped)
                        } else {
                            Picker("Rolling Audio Buffer", selection: Binding(
                                get: { workspace.rollingBufferPolicy },
                                set: { workspace.rollingBufferPolicy = $0 }
                            )) {
                                ForEach(RollingBufferPolicy.allCases, id: \.self) { b in
                                    Text(b.label).tag(b)
                                }
                            }
                            .disabled(recorder.phase != .stopped)
                        }
                    }
                }

                GroupBox("Active Session & Lock-Screen Controls") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Background audio activates strictly during a user-started session with lock-screen Pause/Stop controls. Calls or headset loss pause recording and require explicit Resume.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            if recorder.phase == .stopped {
                                Button("Review & Start…") { recorder.reviewCapture() }
                                .buttonStyle(.borderedProminent)
                            } else if recorder.phase == .active {
                                Label(recorder.waitingForFrames ? "Starting…" : "\(recorder.elapsedSeconds)s", systemImage: "waveform")
                                    .foregroundStyle(.red)
                                Button("Pause") { recorder.pauseByUser() }
                                    .buttonStyle(.bordered)
                                Button("Stop") { recorder.stopCapture() }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Label("Paused (\(recorder.lastInterruptionReason?.label ?? "Paused"))", systemImage: "pause.circle")
                                    .foregroundStyle(.orange)
                                Button("Review & Resume…") { recorder.reviewCapture() }
                                    .buttonStyle(.borderedProminent)
                                Button("Stop") { recorder.stopCapture() }
                                    .buttonStyle(.bordered)
                            }
                            if recorder.phase != .active {
                                Button("Check local Speech Recognition permission") {
                                    Task { await recorder.requestLocalSpeechSetup() }
                                }
                            }
                        }

                        if workspace.captureMode == .dictaphone && recorder.phase != .stopped {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Optional bookmark note (user annotation)…", text: $bookmarkNoteDraft)
                                    .textFieldStyle(.roundedBorder)
                                Button("Bookmark @ \(recorder.elapsedSeconds)s") {
                                    recorder.addBookmark(note: bookmarkNoteDraft)
                                    bookmarkNoteDraft = ""
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                GroupBox("Import Selected Document or Audio") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Select UTF-8 text (≤ 16 KiB) or audio. Imported audio waits in Notebook for a processing choice; selecting a file never permits uploading it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Import via Document Picker…") {
                            showFileImporter = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding()
        }
        .sheet(item: Binding(get: { recorder.review }, set: { if $0 == nil { recorder.cancelReview() } })) { review in
            RecorderConsentView(recorder: recorder, review: review)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.plainText, .utf8PlainText, .audio],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first {
                    do {
                        try workspace.importFile(from: first)
                    } catch {
                        workspace.statusBanner = error.localizedDescription
                    }
                }
            case .failure(let err):
                workspace.statusBanner = err.localizedDescription
            }
        }
    }
}

private struct RecorderConsentView: View {
    @ObservedObject var recorder: IOSAudioCaptureController
    let review: RecorderReview
    @State private var participantsAgree = false
    @State private var shareThisRecording = false

    var body: some View {
        NavigationStack {
            Form {
                Section(review.mode.label) {
                    Text("This microphone can record everyone nearby, even when the phone locks. Use Pause or Stop in the app or on the Lock Screen. Pause when someone new joins. If anyone objects, do not record.")
                    if review.mode == .dictaphone {
                        Text("Records continuously. Processing: \(review.policy.label). Playable audio is kept encrypted unless you delete it.")
                    } else {
                        Text("Keeps speech for transcription on charge. After processing, the rolling audio buffer is \(review.buffer.label); Off means no retained playback.")
                    }
                    if review.route != .local, let destination = review.destination {
                        Text(ProviderDisclosure.audio(destination))
                    } else if review.canChooseIndividualCloud, let destination = review.destination {
                        Text("On-device transcription unless you enable this one-recording exception:")
                        Text(ProviderDisclosure.audio(destination))
                        Toggle("Allow cloud for this recording and its retries only", isOn: $shareThisRecording)
                            .onChange(of: shareThisRecording) { _, _ in participantsAgree = false }
                    } else {
                        Text("Transcription: on this device. No recording audio is sent to a provider.")
                    }
                }
                Section("Confirm before recording") {
                    Toggle("I have informed everyone present and they agree to this recording and the processing shown above.", isOn: $participantsAgree)
                    Button(review.resuming ? "Resume Recording" : "Start Recording") {
                        Task { await recorder.confirmCapture(review.id, participantsAgree: participantsAgree, shareThisRecording: shareThisRecording) }
                    }
                    .disabled(!participantsAgree)
                    Button("Cancel", role: .cancel) { recorder.cancelReview() }
                }
            }
            .navigationTitle(review.resuming ? "Review before resuming" : "Review recording")
        }
    }
}
