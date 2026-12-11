import AVFoundation
import BackgroundTasks
import Foundation
import MediaPlayer
import MemoryCore
import UIKit
import Speech

struct RecorderReview: Identifiable {
    let id = UUID()
    let resuming: Bool
    let mode: CaptureMode
    let policy: DictaphoneProcessPolicy
    let buffer: RollingBufferPolicy
    var route: AudioProcessingRoute
    let destination: CloudEndpointConfig?
    let canChooseIndividualCloud: Bool
}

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
            thermalState: thermal,
            isBatteryLow: (0...0.15).contains(UIDevice.current.batteryLevel)
        )
    }

    @MainActor public func scheduleQueue(_ ws: MemoryWorkspaceModel) {
        scheduleIfPending(hasPendingWork: ws.pendingRecords.contains { $0.processingRoute == .local }, usesOptedInCloudAsr: false)
        scheduleIfPending(hasPendingWork: ws.pendingRecords.contains(where: ws.mayUpload), usesOptedInCloudAsr: true)
    }

    private func scheduleIfPending(hasPendingWork: Bool, usesOptedInCloudAsr: Bool) {
        let identifier = usesOptedInCloudAsr ? Self.cloudTaskId : Self.localTaskId
        guard hasPendingWork else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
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
            await ws.runAutomaticChargingPass(allowCloud: box.task.identifier == Self.cloudTaskId) { Self.currentEligibility() }
            let remaining = ws.pendingRecords.contains { box.task.identifier == Self.cloudTaskId ? ws.mayUpload($0) : $0.processingRoute == .local }
            if remaining { IOSBackgroundProcessingCoordinator().scheduleQueue(ws) }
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
    @Published private(set) var review: RecorderReview?
    @Published private(set) var waitingForFrames = false
    /// True while a speak-to-organize capture owns the microphone; the recorder then won't start.
    public var isExternallyBusy: (@MainActor () -> Bool)?

    private let engine = AVAudioEngine()
    private var requestingMicrophone = false
    private var sessionRoute: AudioProcessingRoute = .local
    private var sessionController: CaptureSessionController?
    private var aacWriter: InMemoryAacCaptureWriter?
    private var timer: Timer?
    private weak var workspace: MemoryWorkspaceModel?
    private var pauseCommandTarget: Any?
    private var stopCommandTarget: Any?
    private var bookmarkCommandTarget: Any?

    public init(workspace: MemoryWorkspaceModel?) {
        self.workspace = workspace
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

    func reviewCapture() {
        guard phase != .active, !requestingMicrophone, let workspace else { return }
        let resuming = phase == .paused
        let mode = sessionController?.mode ?? workspace.captureMode
        review = RecorderReview(resuming: resuming, mode: mode,
            policy: sessionController?.processPolicy ?? workspace.dictaphonePolicy,
            buffer: sessionController?.bufferPolicy ?? workspace.rollingBufferPolicy,
            route: resuming ? sessionRoute : workspace.providerSettings.captureRoute(for: mode),
            destination: workspace.providerSettings.cloudConfigs[.speechAsr],
            canChooseIndividualCloud: !resuming && mode == .dictaphone && !workspace.providerSettings.offlineOnly
                && workspace.providerSettings.captureRoute(for: mode) == .local)
    }

    func cancelReview() { review = nil }

    func confirmCapture(_ id: UUID, participantsAgree: Bool, shareThisRecording: Bool) async {
        await confirmCapture(id, participantsAgree: participantsAgree, shareThisRecording: shareThisRecording, permission: AVAudioApplication.shared.recordPermission,
            requestPermission: { await AVAudioApplication.requestRecordPermission() }) { [self] ws, approved in
                if approved.resuming { resumeRecording() }
                else { beginRecording(ws) }
            }
    }

    func confirmCapture(_ id: UUID, participantsAgree: Bool, shareThisRecording: Bool = false, permission: AVAudioApplication.recordPermission,
                        requestPermission: @MainActor () async -> Bool,
                        record: (MemoryWorkspaceModel, RecorderReview) -> Void) async {
        guard var approved = review, approved.id == id else { return }
        review = nil
        guard participantsAgree, !requestingMicrophone, let workspace,
              phase == (approved.resuming ? .paused : .stopped) else { return }
        guard approved.mode == workspace.captureMode, approved.policy == workspace.dictaphonePolicy,
              approved.buffer == workspace.rollingBufferPolicy,
              approved.route == (approved.resuming ? sessionRoute : workspace.providerSettings.captureRoute(for: approved.mode)),
              (!shareThisRecording && approved.route == .local) || approved.destination == workspace.providerSettings.cloudConfigs[.speechAsr] else {
            workspace.statusBanner = "Recording settings changed. Review them again."
            return
        }
        if isExternallyBusy?() == true {
            workspace.statusBanner = "Finish the spoken thought on the Speak tab first."
            return
        }
        switch permission {
        case .granted:
            if shareThisRecording {
                guard approved.canChooseIndividualCloud, let destination = approved.destination else { return }
                do { approved.route = try workspace.approveOneRecording(id: approved.id, destination: destination) }
                catch { workspace.statusBanner = error.localizedDescription; return }
            }
            if let reason = workspace.recorderPreflight(mode: approved.mode, route: approved.route) {
                workspace.statusBanner = reason
                return
            }
            workspace.statusBanner = nil
            if !approved.resuming { sessionRoute = approved.route }
            record(workspace, approved)
            return
        case .undetermined:
            requestingMicrophone = true
            defer { requestingMicrophone = false }
            if await requestPermission() {
                lastInterruptionReason = nil
                workspace.statusBanner = "Microphone allowed. Review participants and press Start or Resume again."
                return
            }

        default:
            break
        }
        lastInterruptionReason = .permission
        workspace.statusBanner = "Microphone access is off. Allow it in Settings to use the recorder."
    }

    func requestLocalSpeechSetup() async {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else {
            workspace?.statusBanner = "Check Speech Recognition in Settings and on-device language availability."
            return
        }
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        workspace?.statusBanner = status == .authorized ? "Speech allowed. Recording has not started." : "Speech access is off. Check Settings."
    }

    private func beginRecording(_ workspace: MemoryWorkspaceModel) {
        do {
            workspace.stopSourceAudio()
            try activateRecordAudioSession()
            try prepareRecording(workspace) { controller, writer in
                guard installLockScreenControls(mode: controller.mode) else {
                    clearLockScreenControls()
                    deactivateAudioSession()
                    return false
                }
                waitingForFrames = true
                try installTapAndStartEngine(controller: controller, writer: writer)
                return true
            }
            guard phase == .active else { return }
            updateLockScreenNowPlaying(mode: workspace.captureMode)
            startElapsedTimer()
        } catch {
            waitingForFrames = false
            sessionController = nil
            aacWriter = nil
            deactivateAudioSession()
            clearLockScreenControls()
            phase = .stopped
            workspace.statusBanner = "Failed to start iOS recording: \(error.localizedDescription)"
        }
    }

    func prepareRecording(_ workspace: MemoryWorkspaceModel,
                          startWithControls: (CaptureSessionController, InMemoryAacCaptureWriter) throws -> Bool) throws {
        let writer = try InMemoryAacCaptureWriter()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let controller = CaptureSessionController(mode: workspace.captureMode, processPolicy: workspace.dictaphonePolicy,
            bufferPolicy: workspace.rollingBufferPolicy, nowMs: nowMs)
        controller.start(nowMs: nowMs)
        aacWriter = writer
        sessionController = controller
        liveBookmarks = []
        lastInterruptionReason = nil
        if try startWithControls(controller, writer) {
            phase = .active
        } else {
            controller.interruptOrPause(reason: .controls, nowMs: nowMs)
            phase = .paused
            lastInterruptionReason = .controls
            workspace.statusBanner = EndReason.controls.label
        }
    }

    public func pauseByUser() {
        pauseForSystemEvent(reason: .pause)
    }

    public func pauseForSystemEvent(reason: EndReason) {
        cancelReview()
        guard phase == .active, let controller = sessionController else { return }
        timer?.invalidate()
        timer = nil
        stopEngineTapOnly()
        deactivateAudioSession()
        clearLockScreenControls()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        controller.interruptOrPause(reason: reason, nowMs: nowMs)
        phase = .paused
        waitingForFrames = false
        lastInterruptionReason = reason
        workspace?.statusBanner = "Recording paused: \(reason.label). Tap Resume explicitly in app to continue."
    }

    private func resumeRecording() {
        guard phase == .paused, let controller = sessionController, let writer = aacWriter, let workspace else { return }
        do {
            workspace.stopSourceAudio()
            try activateRecordAudioSession()
            guard installLockScreenControls(mode: controller.mode) else {
                clearLockScreenControls()
                deactivateAudioSession()
                lastInterruptionReason = .controls
                workspace.statusBanner = EndReason.controls.label
                return
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            controller.resumeByUser(nowMs: nowMs)
            waitingForFrames = true
            try installTapAndStartEngine(controller: controller, writer: writer)
            phase = .active
            lastInterruptionReason = nil
            updateLockScreenNowPlaying(mode: controller.mode)
            startElapsedTimer()
        } catch {
            waitingForFrames = false
            controller.interruptOrPause(reason: .noInput, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
            clearLockScreenControls()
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
        cancelReview()
        waitingForFrames = false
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
                    createdAtMs: controller.sessionStartedAtMs,
                    mode: controller.mode,
                    processPolicy: controller.processPolicy,
                    bufferPolicy: controller.bufferPolicy,
                    coverage: stopped.coverage,
                    shouldProcessImmediately: stopped.shouldProcessImmediately,
                    route: sessionRoute
                )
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

    /// Not mixable, unlike Speak's session: the recorder starts only from its review sheet in the app, and
    /// iOS shows lock-screen Pause and Stop (Now Playing) only for an app whose session doesn't mix.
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
            MPMediaItemPropertyTitle: "\(mode.label) recording",
            MPMediaItemPropertyArtist: "Mera Saathi",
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
        let mode = controller.mode
        let procPolicy = controller.processPolicy
        let bufPolicy = controller.bufferPolicy
        let route = sessionRoute
        // Identify the first real buffer of this Start/Resume, not merely an active AVAudioEngine.
        let first = FirstFrame()

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { @Sendable [weak self] buffer, _ in
            let mono = writer.extract16kMonoSamples(from: buffer)
            guard !mono.isEmpty else { return }
            if first.take() {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionController === controller, self.phase == .active else { return }
                    self.waitingForFrames = false
                }
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let speech = mono.withUnsafeBufferPointer { SpeechEnergyDetector.containsSpeech(samples: $0) }

            let prevStartWallMs = controller.sessionStartedAtMs
            let step = controller.ingestAudioWindow(samplesCount: mono.count, containsSpeech: speech, nowMs: nowMs)
            if let epCov = step.completedCoverage {
                let completedData = writer.flushAndReset()
                if !completedData.isEmpty {
                    Task { @MainActor in
                        try? ws?.enqueueCompletedCapture(
                            aacData: completedData,
                            createdAtMs: prevStartWallMs,
                            mode: mode,
                            processPolicy: procPolicy,
                            bufferPolicy: bufPolicy,
                            coverage: epCov,
                            shouldProcessImmediately: false,
                            route: route
                        )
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

    private final class FirstFrame: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = false
        func take() -> Bool {
            lock.withLock {
                if seen { return false }
                seen = true
                return true
            }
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
