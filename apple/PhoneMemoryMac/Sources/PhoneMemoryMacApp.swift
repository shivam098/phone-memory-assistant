import AppKit
import MemoryCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MacAppEnvironment: ObservableObject {
    let workspace: MemoryWorkspaceModel?
    let capture: MacAudioCaptureController
    let startupError: String?
    private let powerMonitor = MacPowerThermalMonitor()
    @Published var powerEligibility: PowerThermalEligibility = MacPowerThermalMonitor.currentEligibility()

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        // `.noindex` prevents Spotlight indexing; ProtectedFileSystem sets `isExcludedFromBackup = true` for Time Machine.
        let baseDir = appSupport.appendingPathComponent("dev.phonememory.mac.noindex", isDirectory: true)
        let keyStore = AppleKeychainStore(service: "dev.phonememory.mac")
        let credStore = AppleKeychainCredentialStore(service: "dev.phonememory.mac.credentials")

        var builtWorkspace: MemoryWorkspaceModel?
        var initErr: String?
        do {
            builtWorkspace = try MemoryWorkspaceModel(
                baseDirectoryURL: baseDir,
                keyStore: keyStore,
                credentialStore: credStore
            )
        } catch {
            initErr = "Signed Data Protection Keychain required on macOS (\(error.localizedDescription)). Sign target to unlock vault."
        }
        self.workspace = builtWorkspace
        self.startupError = initErr
        self.capture = MacAudioCaptureController(workspace: builtWorkspace)

        if let ws = builtWorkspace {
            powerMonitor.startMonitoring { [weak self, weak ws] elig in
                Task { @MainActor in
                    self?.powerEligibility = elig
                    if elig.canRunAutomaticInference {
                        await ws?.runAutomaticChargingPass { MacPowerThermalMonitor.currentEligibility() }
                    }
                }
            }
        }
    }
}

@main
struct PhoneMemoryMacApp: App {
    @StateObject private var env = MacAppEnvironment()
    @State private var bookmarkNoteDraft: String = ""

    var body: some Scene {
        WindowGroup("Phone Memory Notebook") {
            MacMainNotebookWindow(env: env)
        }
        .defaultSize(width: 960, height: 680)

        MenuBarExtra {
            VStack(alignment: .leading, spacing: 10) {
                if let ws = env.workspace {
                    Text("Mode: \(ws.captureMode.label) • \(env.capture.phase.rawValue)")
                        .font(.headline)
                    if env.capture.phase != .stopped {
                        Text("Elapsed: \(env.capture.elapsedSeconds)s")
                            .font(.caption.monospacedDigit())
                    }
                    Divider()
                    if env.capture.phase == .stopped {
                        Picker("Capture Mode", selection: Binding(
                            get: { ws.captureMode },
                            set: { ws.captureMode = $0 }
                        )) {
                            ForEach(CaptureMode.allCases, id: \.self) { m in
                                Text(m.label).tag(m)
                            }
                        }
                        Button("Start Recording") {
                            Task { await env.capture.startCapture() }
                        }
                    } else if env.capture.phase == .active {
                        Button("Pause") {
                            env.capture.pauseByUser()
                        }
                        if ws.captureMode == .dictaphone {
                            Button("Add Bookmark") {
                                env.capture.addBookmark(note: bookmarkNoteDraft)
                                bookmarkNoteDraft = ""
                            }
                        }
                        Button("Stop") {
                            env.capture.stopCapture()
                        }
                    } else if env.capture.phase == .paused {
                        Button("Resume Recording") {
                            env.capture.resumeByUser()
                        }
                        Button("Stop") {
                            env.capture.stopCapture()
                        }
                    }
                } else {
                    Text(env.startupError ?? "Vault unavailable")
                        .font(.caption)
                }
                Divider()
                Button("Quit Phone Memory") {
                    env.capture.stopCapture()
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(8)
        } label: {
            Label(
                env.capture.phase == .active ? "REC \(env.capture.elapsedSeconds)s" : "Memory",
                systemImage: env.capture.phase == .active ? "waveform.circle.fill" : (env.capture.phase == .paused ? "pause.circle" : "mic")
            )
        }
    }
}

struct MacMainNotebookWindow: View {
    @ObservedObject var env: MacAppEnvironment
    @State private var bookmarkNoteDraft: String = ""
    @State private var selectedSection: Int = 0

    var body: some View {
        if let ws = env.workspace {
            NavigationSplitView {
                List(selection: $selectedSection) {
                    Label("Capture & Import", systemImage: "mic.badge.plus").tag(0)
                    Label("Notebook & Sources", systemImage: "book.closed").tag(1)
                    Label("Episodes & Digest", systemImage: "rectangle.stack").tag(2)
                    Label("Ask (1d / 7d)", systemImage: "bubble.left.and.bubble.right").tag(3)
                    Label("Providers & Offline Lock", systemImage: "network.slash").tag(4)
                }
                .navigationTitle("Phone Memory")
            } detail: {
                VStack(spacing: 0) {
                    if let banner = ws.statusBanner {
                        HStack {
                            Text(banner)
                                .font(.caption)
                            Spacer()
                            Button("Dismiss") { ws.statusBanner = nil }
                                .controlSize(.mini)
                        }
                        .padding(8)
                        .background(Color.yellow.opacity(0.18))
                    }

                    switch selectedSection {
                    case 0:
                        macCaptureAndImportPanel(ws: ws)
                    case 1:
                        NotebookRecallView(workspace: ws)
                    case 2:
                        EpisodesAndDigestView(workspace: ws)
                    case 3:
                        TimeWindowAskView(workspace: ws)
                    case 4:
                        ProviderSettingsView(workspace: ws)
                    default:
                        NotebookRecallView(workspace: ws)
                    }
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                for u in urls {
                    do {
                        try ws.importFile(from: u)
                    } catch {
                        ws.statusBanner = error.localizedDescription
                    }
                }
                return !urls.isEmpty
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.largeTitle)
                Text("Data Protection Keychain Entitlement Needed")
                    .font(.headline)
                Text(env.startupError ?? "")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 460)
            }
            .padding()
        }
    }

    private func macCaptureAndImportPanel(ws: MemoryWorkspaceModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("macOS Microphone Capture (No System Audio / No Login Auto-Start)") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Picker("Mode", selection: Binding(
                                get: { ws.captureMode },
                                set: { ws.captureMode = $0 }
                            )) {
                                ForEach(CaptureMode.allCases, id: \.self) { m in
                                    Text(m.label).tag(m)
                                }
                            }
                            .disabled(env.capture.phase != .stopped)

                            if ws.captureMode == .dictaphone {
                                Picker("Process Policy", selection: Binding(
                                    get: { ws.dictaphonePolicy },
                                    set: { ws.dictaphonePolicy = $0 }
                                )) {
                                    ForEach(DictaphoneProcessPolicy.allCases, id: \.self) { p in
                                        Text(p.label).tag(p)
                                    }
                                }
                                .disabled(env.capture.phase != .stopped)
                            } else {
                                Picker("Rolling Audio Buffer", selection: Binding(
                                    get: { ws.rollingBufferPolicy },
                                    set: { ws.rollingBufferPolicy = $0 }
                                )) {
                                    ForEach(RollingBufferPolicy.allCases, id: \.self) { b in
                                        Text(b.label).tag(b)
                                    }
                                }
                                .disabled(env.capture.phase != .stopped)
                            }
                        }

                        HStack(spacing: 12) {
                            if env.capture.phase == .stopped {
                                Button("Start Recording") {
                                    Task { await env.capture.startCapture() }
                                }
                                .buttonStyle(.borderedProminent)
                            } else if env.capture.phase == .active {
                                Label("Recording (\(env.capture.elapsedSeconds)s)", systemImage: "record.circle.fill")
                                    .foregroundStyle(.red)
                                Button("Pause") { env.capture.pauseByUser() }
                                Button("Stop") { env.capture.stopCapture() }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Label("Paused (\(env.capture.lastInterruptionReason?.label ?? "Paused"))", systemImage: "pause.circle.fill")
                                    .foregroundStyle(.orange)
                                Button("Resume") { env.capture.resumeByUser() }
                                    .buttonStyle(.borderedProminent)
                                Button("Stop") { env.capture.stopCapture() }
                            }
                        }

                        if ws.captureMode == .dictaphone && env.capture.phase != .stopped {
                            HStack {
                                TextField("Optional bookmark note (user annotation, not spoken evidence)…", text: $bookmarkNoteDraft)
                                    .textFieldStyle(.roundedBorder)
                                Button("Bookmark @ \(env.capture.elapsedSeconds)s") {
                                    env.capture.addBookmark(note: bookmarkNoteDraft)
                                    bookmarkNoteDraft = ""
                                }
                            }
                        }
                    }
                }

                GroupBox("AC Power & Thermal Inference Gate") {
                    Text("AC Power: \(env.powerEligibility.isOnExternalPower ? "Connected" : "Battery") • Low Power Mode: \(env.powerEligibility.isLowPowerModeEnabled ? "On" : "Off") • Eligible for background ASR: \(env.powerEligibility.canRunAutomaticInference ? "Yes" : "No")")
                        .font(.caption)
                }

                GroupBox("Import Selected File (NSOpenPanel or Drag & Drop)") {
                    HStack {
                        Text("Import plain UTF-8 notes/transcripts (≤ 16 KiB) or audio recordings. Forgotten SHA-256 items are blocked from silent re-import.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose File…") {
                            openImportPanel(ws: ws)
                        }
                    }
                }
            }
            .padding()
        }
    }

    private func openImportPanel(ws: MemoryWorkspaceModel) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.plainText, .utf8PlainText, .audio]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try ws.importFile(from: url)
            } catch {
                ws.statusBanner = error.localizedDescription
            }
        }
    }
}
