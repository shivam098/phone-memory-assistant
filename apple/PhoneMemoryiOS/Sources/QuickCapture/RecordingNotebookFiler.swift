import Foundation
import MemoryCore

/// The durable queue is the encrypted journal itself: a finalized Recorder source without a filing
/// is retried after unlock or relaunch. No microphone, audio bytes, notification center or list store.
@MainActor
final class RecordingNotebookFiler: ObservableObject {
    private let workspace: MemoryWorkspaceModel
    private let settings: CaptureSettings
    private let organize: CaptureFiler.Organize
    private let eligibility: @MainActor () -> PowerThermalEligibility
    @Published private(set) var power: PowerThermalEligibility
    private enum Request {
        case missing
        case retry(OrganizerPreference)
    }
    private var requests: [UUID: Request] = [:]
    @Published private(set) var activeId: UUID?
    private var activeRevision: Int64?
    @Published private(set) var failedWrites = Set<UUID>()
    private(set) var worker: Task<Void, Never>?

    init(workspace: MemoryWorkspaceModel, settings: CaptureSettings,
         eligibility: @escaping @MainActor () -> PowerThermalEligibility = IOSBackgroundProcessingCoordinator.currentEligibility,
         organize: CaptureFiler.Organize? = nil) {
        self.workspace = workspace
        self.settings = settings
        self.eligibility = eligibility
        power = eligibility()
        // A separate runner: never reuse a prewarmed Speak session containing personal list names.
        let runner = CaptureOrganizerRunner()
        self.organize = organize ?? { await runner.organize(transcript: $0, mode: $1, listNames: $2,
                                                           preference: $3, language: $4, now: $5) }
        workspace.onSourcesLoaded = { [weak self] in self?.enqueueMissing() }
        enqueueMissing()
    }

    func enqueueMissing() {
        let current = eligibility()
        if current != power { power = current }
        guard ProtectedData.isAvailable, !workspace.isVaultLocked else { return }
        for source in workspace.sources where source.isRecorderTranscript && source.recordingFiling == nil {
            guard automaticAllowed(for: source, power: current), requests[source.id] == nil,
                  activeId != source.id || activeRevision != source.revision else { continue }
            requests[source.id] = .missing
        }
        startWorker()
    }

    func retry(_ id: UUID, with preference: OrganizerPreference? = nil) {
        guard activeId != id, let source = workspace.sources.first(where: { $0.id == id }),
              source.isRecorderTranscript, source.recordingFiling?.engine == nil else { return }
        requests[id] = .retry(preference ?? settings.organizer)
        startWorker()
    }

    func automaticAllowed(for source: Source, power: PowerThermalEligibility) -> Bool {
        let onCharge = source.notebookSection == .companion || source.coverage?.processPolicy == .onCharge
        return onCharge ? power.canRunAutomaticInference : power.canRunOnBattery
    }

    private func startWorker() {
        guard worker == nil, !requests.isEmpty else { return }
        worker = Task {
            defer {
                activeId = nil
                activeRevision = nil
                worker = nil
            }
            while let (id, request) = requests.first {
                requests.removeValue(forKey: id)
                guard ProtectedData.isAvailable, !workspace.isVaultLocked else {
                    requests.removeAll()
                    break
                }
                guard let source = workspace.sources.first(where: { $0.id == id }), source.isRecorderTranscript else { continue }
                let preference: OrganizerPreference
                switch request {
                case .missing:
                    guard source.recordingFiling == nil, automaticAllowed(for: source, power: eligibility()) else { continue }
                    preference = settings.organizer
                case .retry(let selected):
                    guard eligibility().canRunOnBattery else { continue }
                    preference = selected
                }
                activeId = id
                activeRevision = source.revision
                failedWrites.remove(id)
                let transcript = RecordingTranscript(source)
                let date = Date(timeIntervalSince1970: Double(source.createdAt) / 1000)
                let result = await organize(transcript.text, .organize, [], preference, settings.language, date)
                let current = eligibility()
                guard ProtectedData.isAvailable, !workspace.isVaultLocked, current.canRunOnBattery else { continue }
                if case .missing = request, !automaticAllowed(for: source, power: current) { continue }
                let filing: RecordingFiling
                switch result {
                case .organized(let output, let reason): filing = transcript.filing(output, reason: reason)
                case .needsAttention(let problem): filing = RecordingFiling(needsAttention: problem)
                }
                do {
                    try workspace.fileRecording(filing, id: id, revision: source.revision)
                } catch {
                    failedWrites.insert(id)
                }
            }
        }
    }
}
