import AppKit
import AVFoundation
import Foundation
import IOKit.ps
import MemoryCore

/// Observes AC power (`IOKit.ps`), Low Power Mode, and `ProcessInfo.thermalState` on macOS.
public final class MacPowerThermalMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var runLoopSource: CFRunLoopSource?
    private var onChange: (@Sendable (PowerThermalEligibility) -> Void)?

    public init() {}

    public static func currentEligibility() -> PowerThermalEligibility {
        var onAC = false
        if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sourceTypeCF = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() {
            let sourceType = sourceTypeCF as String
            onAC = (sourceType == (kIOPMACPowerKey as String))
        }
        let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState
        return PowerThermalEligibility(
            isOnExternalPower: onAC,
            isLowPowerModeEnabled: lpm,
            thermalState: thermal
        )
    }

    public func startMonitoring(handler: @escaping @Sendable (PowerThermalEligibility) -> Void) {
        lock.lock()
        self.onChange = handler
        lock.unlock()

        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        if let rls = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<MacPowerThermalMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.notifyChanged()
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), rls, .defaultMode)
            lock.lock()
            self.runLoopSource = rls
            lock.unlock()
        }

        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.notifyChanged()
        }

        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.notifyChanged()
        }
    }

    private func notifyChanged() {
        lock.lock()
        let cb = onChange
        lock.unlock()
        cb?(Self.currentEligibility())
    }
}

/// macOS `AVAudioEngine` microphone capture controller enforcing Spec 0.5 rules:
/// - Records strictly from microphone input (no system-audio loopback, no login item auto-start).
/// - Pauses on lid sleep (`NSWorkspace.willSleepNotification`), screen lock (`com.apple.screenIsLocked`, since menu-bar controls are hidden behind the lock screen), and USB/route configuration change, requiring an explicit user Resume.
@MainActor
public final class MacAudioCaptureController: ObservableObject {
    @Published public private(set) var phase: CapturePhase = .stopped
    @Published public private(set) var elapsedSeconds: Int = 0
    @Published public private(set) var lastInterruptionReason: EndReason?
    @Published public private(set) var liveBookmarks: [PendingBookmark] = []

    private let engine = AVAudioEngine()
    private var sessionController: CaptureSessionController?
    private var aacWriter: InMemoryAacCaptureWriter?
    private var timer: Timer?
    private var sessionStartedWallMs: Int64 = 0
    private weak var workspace: MemoryWorkspaceModel?

    public init(workspace: MemoryWorkspaceModel?) {
        self.workspace = workspace
        registerSystemObservers()
    }

    public func bind(workspace: MemoryWorkspaceModel) {
        self.workspace = workspace
    }

    private func registerSystemObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.pauseForSystemEvent(reason: .sleep)
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Menu-bar extra controls are not accessible on the macOS lock screen -> must pause capture and lock vault.
                self?.pauseForSystemEvent(reason: .controls)
                self?.workspace?.handleVaultLockTransition(locked: true)
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Unlock vault & merge staged items, but NEVER auto-resume paused audio capture.
                self?.workspace?.handleVaultLockTransition(locked: false)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.pauseForSystemEvent(reason: .route)
            }
        }
    }

    public func startCapture() async {
        guard let workspace else { return }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            lastInterruptionReason = .permission
            workspace.statusBanner = EndReason.permission.label
            return
        }

        do {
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

            try installTapAndStartEngine(controller: controller, writer: writer)
            self.phase = .active
            startElapsedTimer()
        } catch {
            workspace.statusBanner = "Microphone capture failed to start: \(error.localizedDescription)"
            phase = .stopped
        }
    }

    public func pauseByUser() {
        pauseForSystemEvent(reason: .pause)
    }

    public func pauseForSystemEvent(reason: EndReason) {
        guard phase == .active, let controller = sessionController else { return }
        stopEngineTapOnly()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        controller.interruptOrPause(reason: reason, nowMs: nowMs)
        phase = .paused
        lastInterruptionReason = reason
        workspace?.statusBanner = "Recording paused: \(reason.label). Explicit Resume required."
    }

    public func resumeByUser() {
        guard phase == .paused, let controller = sessionController, let writer = aacWriter else { return }
        do {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            controller.resumeByUser(nowMs: nowMs)
            try installTapAndStartEngine(controller: controller, writer: writer)
            phase = .active
            lastInterruptionReason = nil
        } catch {
            workspace?.statusBanner = "Could not resume audio input: \(error.localizedDescription)"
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

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { buffer, _ in
            let mono = writer.extract16kMonoSamples(from: buffer)
            guard !mono.isEmpty else { return }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let speech = mono.withUnsafeBufferPointer { SpeechEnergyDetector.containsSpeech(samples: $0) }

            let prevStartWallMs = controller.sessionStartedAtMs
            let step = controller.ingestAudioWindow(samplesCount: mono.count, containsSpeech: speech, nowMs: nowMs)
            if step.didSplitEpisode {
                // Flush completed Companion episode before writing new speech!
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
            }
        }
    }
}
