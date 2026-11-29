import MemoryCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class IOSAppEnvironment: ObservableObject {
    let workspace: MemoryWorkspaceModel?
    let capture: IOSAudioCaptureController
    let bgCoordinator = IOSBackgroundProcessingCoordinator()
    let startupError: String?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let baseDir = appSupport.appendingPathComponent("PhoneMemoryVault", isDirectory: true)
        let keyStore = AppleKeychainStore(service: "dev.phonememory.ios")
        let credStore = AppleKeychainCredentialStore(service: "dev.phonememory.ios.credentials")

        var builtWorkspace: MemoryWorkspaceModel?
        var initErr: String?
        do {
            builtWorkspace = try MemoryWorkspaceModel(
                baseDirectoryURL: baseDir,
                keyStore: keyStore,
                credentialStore: credStore
            )
        } catch {
            initErr = error.localizedDescription
        }
        self.workspace = builtWorkspace
        self.startupError = initErr
        self.capture = IOSAudioCaptureController(workspace: builtWorkspace, bgCoordinator: bgCoordinator)

        let weakWs = builtWorkspace
        bgCoordinator.registerTasks { [weak weakWs] in
            weakWs
        }
    }
}

@main
struct PhoneMemoryiOSApp: App {
    @StateObject private var env = IOSAppEnvironment()

    var body: some Scene {
        WindowGroup {
            IOSRootTabView(env: env)
        }
    }
}

struct IOSRootTabView: View {
    @ObservedObject var env: IOSAppEnvironment
    @State private var bookmarkNoteDraft: String = ""
    @State private var showFileImporter: Bool = false

    var body: some View {
        if let ws = env.workspace {
            TabView {
                NavigationStack {
                    iosCaptureScreen(ws: ws)
                        .navigationTitle("Capture")
                }
                .tabItem { Label("Capture", systemImage: "mic.fill") }

                NavigationStack {
                    NotebookRecallView(workspace: ws)
                        .navigationTitle("Notebook")
                }
                .tabItem { Label("Notebook", systemImage: "book.closed.fill") }

                NavigationStack {
                    EpisodesAndDigestView(workspace: ws)
                        .navigationTitle("Digest & Cards")
                }
                .tabItem { Label("Digest", systemImage: "rectangle.stack.fill") }

                NavigationStack {
                    TimeWindowAskView(workspace: ws)
                        .navigationTitle("Ask")
                }
                .tabItem { Label("Ask", systemImage: "bubble.left.and.bubble.right.fill") }

                NavigationStack {
                    ProviderSettingsView(workspace: ws)
                        .navigationTitle("Providers")
                }
                .tabItem { Label("Providers", systemImage: "lock.shield.fill") }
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
                            try ws.importFile(from: first)
                        } catch {
                            ws.statusBanner = error.localizedDescription
                        }
                    }
                case .failure(let err):
                    ws.statusBanner = err.localizedDescription
                }
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.largeTitle)
                Text("Keychain Initialization Required")
                    .font(.headline)
                Text(env.startupError ?? "")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    private func iosCaptureScreen(ws: MemoryWorkspaceModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let banner = ws.statusBanner {
                    HStack {
                        Text(banner)
                            .font(.caption)
                        Spacer()
                        Button("Dismiss") { ws.statusBanner = nil }
                            .controlSize(.mini)
                    }
                    .padding(10)
                    .background(Color.yellow.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                GroupBox("Capture Mode") {
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("Mode", selection: Binding(
                            get: { ws.captureMode },
                            set: { ws.captureMode = $0 }
                        )) {
                            ForEach(CaptureMode.allCases, id: \.self) { m in
                                Text(m.label).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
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
                }

                GroupBox("Active Session & Lock-Screen Controls") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Background audio activates strictly during a user-started session with lock-screen Pause/Stop controls. Calls or headset loss pause recording and require explicit Resume.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            if env.capture.phase == .stopped {
                                Button("Start Recording") {
                                    Task { await env.capture.startCapture() }
                                }
                                .buttonStyle(.borderedProminent)
                            } else if env.capture.phase == .active {
                                Label("\(env.capture.elapsedSeconds)s", systemImage: "waveform")
                                    .foregroundStyle(.red)
                                Button("Pause") { env.capture.pauseByUser() }
                                    .buttonStyle(.bordered)
                                Button("Stop") { env.capture.stopCapture() }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Label("Paused (\(env.capture.lastInterruptionReason?.label ?? "Paused"))", systemImage: "pause.circle")
                                    .foregroundStyle(.orange)
                                Button("Resume") { env.capture.resumeByUser() }
                                    .buttonStyle(.borderedProminent)
                                Button("Stop") { env.capture.stopCapture() }
                                    .buttonStyle(.bordered)
                            }
                        }

                        if ws.captureMode == .dictaphone && env.capture.phase != .stopped {
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Optional bookmark note (user annotation)…", text: $bookmarkNoteDraft)
                                    .textFieldStyle(.roundedBorder)
                                Button("Bookmark @ \(env.capture.elapsedSeconds)s") {
                                    env.capture.addBookmark(note: bookmarkNoteDraft)
                                    bookmarkNoteDraft = ""
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                GroupBox("Import Selected Document or Audio") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Imports only user-selected UTF-8 text (≤ 16 KiB) or audio files via the system document picker.")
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
    }
}
