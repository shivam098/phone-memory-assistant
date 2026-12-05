import AVFoundation
import BackgroundTasks
import Foundation
import MediaPlayer
import MemoryCore
import UIKit

/// Schedules and runs iOS `BGProcessingTask` passes on external power (`requiresExternalPower = true`),
/// checking battery state, Low Power Mode, `ProcessInfo.thermalState`, and Class C pending access,
/// and checkpointing cleanly on task expiration.
public final class IOSBackgroundProcessingCoordinator: @unchecked Sendable {
    public static let localTaskId = "dev.phonememory.ios.processing.local"
    public static let cloudTaskId = "dev.phonememory.ios.processing.cloud"

    public init() {}

    @MainActor
    public func registerTasks(workspaceProvider: @escaping @MainActor () -> MemoryWorkspaceModel?) {
        UIDevice.current.isBatteryMonitoringEnabled = true

        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.localTaskId, using: nil) { task in
            guard let bgTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleProcessingTask(bgTask, workspaceProvider: workspaceProvider)
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.cloudTaskId, using: nil) { task in
            guard let bgTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleProcessingTask(bgTask, workspaceProvider: workspaceProvider)
        }
    }

    @MainActor
    public static func currentEligibility() -> PowerThermalEligibility {
        let batteryState = UIDevice.current.batteryState
        let charging = (batteryState == .charging || batteryState == .full)
        let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState
        return PowerThermalEligibility(
            isOnExternalPower: charging,
            isLowPowerModeEnabled: lpm,
            thermalState: thermal
        )
    }

    public func scheduleIfPending(hasPendingWork: Bool, usesOptedInCloudAsr: Bool) {
        guard hasPendingWork else { return }
        let identifier = usesOptedInCloudAsr ? Self.cloudTaskId : Self.localTaskId
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = usesOptedInCloudAsr
        try? BGTaskScheduler.shared.submit(request)
    }

    private final class UncheckedBGTaskBox: @unchecked Sendable {
        let task: BGProcessingTask
        init(_ task: BGProcessingTask) { self.task = task }
    }

    private static func handleProcessingTask(
        _ task: BGProcessingTask,
        workspaceProvider: @escaping @MainActor () -> MemoryWorkspaceModel?
    ) {
        let box = UncheckedBGTaskBox(task)
        let workerTask = Task { @MainActor in
            guard let ws = workspaceProvider() else {
                box.task.setTaskCompleted(success: false)
                return
            }
            // Verify Class C pending access works even if the iPhone relocked
            guard (try? ws.pendingStore.loadOrCreatePendingKeyData()) != nil else {
                box.task.setTaskCompleted(success: false)
                return
            }
            await ws.runAutomaticChargingPass { Self.currentEligibility() }
            let remaining = (try? ws.pendingStore.listRecords().isEmpty) == false
            box.task.setTaskCompleted(success: !remaining)
        }

        box.task.expirationHandler = {
            // Cancelling triggers PendingCaptureStore checkpointing inside drainPendingQueue
            workerTask.cancel()
        }
    }
}

/// iOS `AVAudioSession(.record)` + `AVAudioEngine` + Lock-screen `MPRemoteCommandCenter` capture controller:
/// - Activates background-capable `.record` session ONLY during an ongoing user-started recording; deactivates on Pause/Stop.
/// - Publishes Pause, Stop, and (in Dictaphone) Bookmark lock-screen controls; pauses with `.controls` if controls cannot be kept available.
/// - Pauses on phone call / audio interruption or headset route loss, and NEVER auto-resumes when the interruption ends.
@MainActor
public final class IOSAudioCaptureController: ObservableObject {
    @Published public private(set) var phase: CapturePhase = .stopped
    @Published public private(set) var elapsedSeconds: Int = 0
    @Published public private(set) var lastInterruptionReason: EndReason?
    @Published public private(set) var liveBookmarks: [PendingBookmark] = []
    /// True while a speak-to-organize capture owns the microphone; the recorder then won't start.
    public var isExternallyBusy: (@MainActor () -> Bool)?

    private let engine = AVAudioEngine()
    private var requestingMicrophone = false
    private var sessionController: CaptureSessionController?
    private var aacWriter: InMemoryAacCaptureWriter?
    private var timer: Timer?
    private var sessionStartedWallMs: Int64 = 0
    private weak var workspace: MemoryWorkspaceModel?
    private let bgCoordinator: IOSBackgroundProcessingCoordinator
    private var pauseCommandTarget: Any?
    private var stopCommandTarget: Any?
    private var bookmarkCommandTarget: Any?

    public init(workspace: MemoryWorkspaceModel?, bgCoordinator: IOSBackgroundProcessingCoordinator) {
        self.workspace = workspace
        self.bgCoordinator = bgCoordinator
        registerAudioAndProtectionObservers()
    }

    private func registerAudioAndProtectionObservers() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                guard let self, let typeVal, let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
                switch type {
                case .began:
                    self.pauseForSystemEvent(reason: .call)
                case .ended:
                    // Spec 0.5 invariant: call/interruption end is NEVER a Resume gesture, even if .shouldResume is present.
                    break
                @unknown default:
                    self.pauseForSystemEvent(reason: .call)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reasonVal = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard let self, let reasonVal, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
                if reason == .oldDeviceUnavailable {
                    self.pauseForSystemEvent(reason: .route)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Release Class A vault & index handles/keys without disabling Class C ongoing recording or pending queue!
                self?.workspace?.handleVaultLockTransition(locked: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Unlock Class A vault & merge Class B ECDH staged outputs
                self?.workspace?.handleVaultLockTransition(locked: false)
            }
        }
    }

    public func startCapture() async {
        await startCapture(permission: AVAudioApplication.shared.recordPermission,
                           requestPermission: { await AVAudioApplication.requestRecordPermission() },
                           record: beginRecording)
    }

    func startCapture(permission: AVAudioApplication.recordPermission,
                      requestPermission: @MainActor () async -> Bool,
                      record: (MemoryWorkspaceModel) -> Void) async {
        guard phase == .stopped, !requestingMicrophone, let workspace else { return }
        if isExternallyBusy?() == true {
            workspace.statusBanner = "Finish the spoken thought on the Speak tab first."
            return
        }
        switch permission {
        case .granted:
            workspace.statusBanner = nil
            record(workspace)
            return
        case .undetermined:
            requestingMicrophone = true
            defer { requestingMicrophone = false }
            if await requestPermission() {
                lastInterruptionReason = nil
                workspace.statusBanner = "Microphone allowed. Tap Start Recording again to record."
                return
            }
        default:
            break
        }
        lastInterruptionReason = .permission
        workspace.statusBanner = "Microphone access is off. Allow it in Settings to use the recorder."
    }

    private func beginRecording(_ workspace: MemoryWorkspaceModel) {
        do {
            try activateRecordAudioSession()
            let writer = try InMemoryAacCaptureWriter()
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let controller = CaptureSessionController(
                mode: workspace.captureMode,
                processPolicy: workspace.dictaphonePolicy,
                bufferPolicy: workspace.rollingBufferPolicy,
                nowMs: nowMs
            )
            controller.start(nowMs: nowMs)
            self.aacWriter = writer
            self.sessionController = controller
            self.sessionStartedWallMs = nowMs
            self.liveBookmarks = []
            self.lastInterruptionReason = nil

            guard installLockScreenControls(mode: workspace.captureMode) else {
                controller.interruptOrPause(reason: .controls, nowMs: nowMs)
                deactivateAudioSession()
                phase = .paused
                lastInterruptionReason = .controls
                workspace.statusBanner = EndReason.controls.label
                return
            }

            try installTapAndStartEngine(controller: controller, writer: writer)
            self.phase = .active
            updateLockScreenNowPlaying(mode: workspace.captureMode)
            startElapsedTimer()
        } catch {
            deactivateAudioSession()
            clearLockScreenControls()
            phase = .stopped
            workspace.statusBanner = "Failed to start iOS recording: \(error.localizedDescription)"
        }
    }

    public func pauseByUser() {
        pauseForSystemEvent(reason: .pause)
    }

    public func pauseForSystemEvent(reason: EndReason) {
        guard phase == .active, let controller = sessionController else { return }
        stopEngineTapOnly()
        deactivateAudioSession()
        clearLockScreenControls()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        controller.interruptOrPause(reason: reason, nowMs: nowMs)
        phase = .paused
        lastInterruptionReason = reason
        workspace?.statusBanner = "Recording paused: \(reason.label). Tap Resume explicitly in app to continue."
    }

    public func resumeByUser() {
        guard phase == .paused, let controller = sessionController, let writer = aacWriter, let workspace else { return }
        do {
            try activateRecordAudioSession()
            guard installLockScreenControls(mode: controller.mode) else {
                deactivateAudioSession()
                lastInterruptionReason = .controls
                workspace.statusBanner = EndReason.controls.label
                return
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            controller.resumeByUser(nowMs: nowMs)
            try installTapAndStartEngine(controller: controller, writer: writer)
            phase = .active
            lastInterruptionReason = nil
            updateLockScreenNowPlaying(mode: controller.mode)
        } catch {
            deactivateAudioSession()
            workspace.statusBanner = "Could not resume recording: \(error.localizedDescription)"
        }
    }

    public func addBookmark(note: String) {
        guard let controller = sessionController else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if controller.addBookmark(note: note, nowMs: nowMs) != nil {
            liveBookmarks = controller.pendingBookmarks
        }
    }

    public func stopCapture() {
        guard phase != .stopped, let controller = sessionController, let writer = aacWriter else { return }
        stopEngineTapOnly()
        deactivateAudioSession()
        clearLockScreenControls()
        timer?.invalidate()
        timer = nil

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let stopped = controller.stop(nowMs: nowMs)
        let aacData = writer.flushAndReset()

        if !aacData.isEmpty, let workspace {
            do {
                try workspace.enqueueCompletedCapture(
                    aacData: aacData,
                    createdAtMs: sessionStartedWallMs,
                    mode: controller.mode,
                    processPolicy: controller.processPolicy,
                    bufferPolicy: controller.bufferPolicy,
                    coverage: stopped.coverage,
                    shouldProcessImmediately: stopped.shouldProcessImmediately
                )
                let usesCloudAsr = !workspace.providerSettings.offlineOnly && workspace.providerSettings.provider(for: .speechAsr) == .cloud
                bgCoordinator.scheduleIfPending(hasPendingWork: !stopped.shouldProcessImmediately, usesOptedInCloudAsr: usesCloudAsr)
            } catch {
                workspace.statusBanner = error.localizedDescription
            }
        }

        phase = .stopped
        elapsedSeconds = 0
        liveBookmarks = []
        sessionController = nil
        aacWriter = nil
    }

    private func activateRecordAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setActive(true)
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func installLockScreenControls(mode: CaptureMode) -> Bool {
        clearLockScreenControls()
        let center = MPRemoteCommandCenter.shared()
        // Never allow remote playCommand to auto-resume after interruption
        center.playCommand.isEnabled = false
        center.togglePlayPauseCommand.isEnabled = false

        center.pauseCommand.isEnabled = true
        pauseCommandTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pauseByUser() }
            return .success
        }

        center.stopCommand.isEnabled = true
        stopCommandTarget = center.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.stopCapture() }
            return .success
        }

        if mode == .dictaphone {
            center.bookmarkCommand.isEnabled = true
            center.bookmarkCommand.localizedTitle = "Bookmark"
            bookmarkCommandTarget = center.bookmarkCommand.addTarget { [weak self] _ in
                Task { @MainActor in self?.addBookmark(note: "") }
                return .success
            }
        } else {
            center.bookmarkCommand.isEnabled = false
        }

        return pauseCommandTarget != nil && stopCommandTarget != nil
    }

    private func updateLockScreenNowPlaying(mode: CaptureMode) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Phone Memory — \(mode.label) Recording",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(elapsedSeconds),
            MPNowPlayingInfoPropertyPlaybackRate: phase == .active ? 1.0 : 0.0
        ]
    }

    private func clearLockScreenControls() {
        let center = MPRemoteCommandCenter.shared()
        if let t = pauseCommandTarget { center.pauseCommand.removeTarget(t); pauseCommandTarget = nil }
        if let t = stopCommandTarget { center.stopCommand.removeTarget(t); stopCommandTarget = nil }
        if let t = bookmarkCommandTarget { center.bookmarkCommand.removeTarget(t); bookmarkCommandTarget = nil }
        center.pauseCommand.isEnabled = false
        center.stopCommand.isEnabled = false
        center.bookmarkCommand.isEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func installTapAndStartEngine(controller: CaptureSessionController, writer: InMemoryAacCaptureWriter) throws {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0 && hwFormat.sampleRate > 0 else {
            throw VaultError.corruptedRecord(EndReason.noInput.label)
        }
        inputNode.removeTap(onBus: 0)

        let ws = self.workspace
        let bg = self.bgCoordinator
        let mode = controller.mode
        let procPolicy = controller.processPolicy
        let bufPolicy = controller.bufferPolicy

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { buffer, _ in
            let mono = writer.extract16kMonoSamples(from: buffer)
            guard !mono.isEmpty else { return }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let speech = mono.withUnsafeBufferPointer { SpeechEnergyDetector.containsSpeech(samples: $0) }

            let prevStartWallMs = controller.sessionStartedAtMs
            let step = controller.ingestAudioWindow(samplesCount: mono.count, containsSpeech: speech, nowMs: nowMs)
            if step.didSplitEpisode {
                let completedData = writer.flushAndReset()
                if !completedData.isEmpty {
                    let epCov = Coverage(
                        phase: .stopped,
                        sample: Int64(completedData.count * 4),
                        lastAt: nowMs,
                        speechSamples: Int64(completedData.count * 4),
                        mode: .companion,
                        processPolicy: procPolicy,
                        bufferPolicy: bufPolicy
                    )
                    Task { @MainActor in
                        try? ws?.enqueueCompletedCapture(
                            aacData: completedData,
                            createdAtMs: prevStartWallMs,
                            mode: mode,
                            processPolicy: procPolicy,
                            bufferPolicy: bufPolicy,
                            coverage: epCov,
                            shouldProcessImmediately: false
                        )
                        let usesCloud = !(ws?.providerSettings.offlineOnly ?? true) && ws?.providerSettings.provider(for: .speechAsr) == .cloud
                        bg.scheduleIfPending(hasPendingWork: true, usesOptedInCloudAsr: usesCloud)
                    }
                }
            }
            if step.keepAudioFrame {
                writer.appendMono16kSamples(mono)
            }
        }
        engine.prepare()
        try engine.start()
    }

    private func stopEngineTapOnly() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
    }

    private func startElapsedTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let controller = self.sessionController else { return }
                self.elapsedSeconds = Int(controller.totalSamples / Int64(kSampleRate))
                self.updateLockScreenNowPlaying(mode: controller.mode)
            }
        }
    }
}
