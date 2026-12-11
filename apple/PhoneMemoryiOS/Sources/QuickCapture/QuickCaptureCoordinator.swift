import AVFoundation
import Foundation
import MemoryCore
import Speech
import UIKit

enum CaptureStartResult: Equatable {
    case started
    case alreadyRunning
    /// The microphone (or speech) permission prompt needs the app on screen.
    case needsForeground(String)
    /// A permission prompt was answered. Granting one never starts the microphone: the next press does.
    case permissionGranted
    case failed(String)
}

struct CaptureBanner: Equatable, Identifiable {
    enum Tone: Equatable {
        case info
        case warning
        case error
    }

    enum Action: Equatable {
        /// One-time download of Apple's on-device speech model, only when the user taps it.
        case downloadSpeechModel(CaptureLanguage)
    }

    let id = UUID()
    var tone: Tone
    var text: String
    var action: Action?
}

/// One gesture → haptic → listening → stop (same control, Live Activity Stop, or silence) → on-device
/// transcript → organized items on a "Just captured" card (spec: Speak to organize).
///
/// Audio goes straight to the on-device speech engine. Unless Keep audio is off, a compressed copy is
/// encoded in memory as it arrives and saved, encrypted, with the transcript (a `QUICK_CAPTURE` source in
/// the vault, checkpointed every few seconds while speaking so it survives the app being closed), so the
/// capture can be replayed on this iPhone; it is never uploaded. Capture never starts by itself: every
/// start comes from an explicit press in the app, a control, a widget, Siri/Shortcuts or the Action button.
@MainActor
final class QuickCaptureCoordinator: ObservableObject, IntentCapture {
    enum Phase: Equatable {
        case idle
        case starting
        case listening
        case finishing
        case organizing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var mode: QuickCaptureMode = .organize
    @Published private(set) var liveTranscript = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var engineLabel: String?
    @Published var banner: CaptureBanner?
    /// The most recent capture that produced a card, so the Speak screen can scroll to it.
    @Published private(set) var lastCaptureId: UUID?

    var isRecording: Bool { phase == .starting || phase == .listening }
    var activeCaptureID: UUID? { isRecording ? captureSourceId : nil }
    var isBusy: Bool { phase != .idle }

    /// Called whenever capture state changes (shared widget snapshot, control reload).
    var onStateChange: (@MainActor () -> Void)?

    let filer: CaptureFiler
    private let settings: CaptureSettings
    private let liveActivity: CaptureLiveActivityController
    private let isRecorderBusy: @MainActor () -> Bool
    private let audio: CaptureAudioAccess

    private var audioSource: (any CaptureAudioSource)?
    private var relay: CaptureAudioRelay?
    private var engineTask: Task<(any LiveOnDeviceSpeechTranscriber)?, Never>?
    private var engineFailure: String?
    private var engineFailureAction: CaptureBanner.Action?
    private var tickTask: Task<Void, Never>?
    private var trigger = CaptureTriggerLabel.app
    private var language: CaptureLanguage = .englishIndia
    private var stopRequestedWhileStarting = false
    /// Which capture a callback belongs to. It changes when a capture starts, when it gives up on a
    /// speech engine that is starting too slowly, and when it ends, so a late callback (an engine that
    /// starts or fails after its capture ended, a stale stop) never touches a newer capture.
    private var generation = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var observers: [NSObjectProtocol] = []

    // The capture's transcript id, fixed at start so checkpoints and the final save are one source.
    private var captureSourceId = UUID()
    private var lastCheckpointAt = Date.distantPast
    private var lastCheckpointText = ""
    private var engineProducerId: String?
    private static let checkpointInterval: TimeInterval = 4

    // Silence auto-stop.
    private var noiseFloor: Float = 0.002
    private var heardSpeech = false
    private var lastActivityAt = Date()

    init(
        filer: CaptureFiler,
        settings: CaptureSettings,
        liveActivity: CaptureLiveActivityController,
        isRecorderBusy: @escaping @MainActor () -> Bool,
        audio: CaptureAudioAccess = SystemCaptureAudioAccess()
    ) {
        self.filer = filer
        self.settings = settings
        self.liveActivity = liveActivity
        self.isRecorderBusy = isRecorderBusy
        self.audio = audio
        observeAudioSession()
    }

    // MARK: - Start

    /// Starts listening. `canPrompt` is true only when the app is on screen, so permission prompts can show.
    /// `requiresLiveActivity` is true for App Intents, which may only record while the Live Activity shows.
    func start(
        mode: QuickCaptureMode,
        trigger: String,
        canPrompt: Bool,
        requiresLiveActivity: Bool = false
    ) async -> CaptureStartResult {
        guard phase == .idle else { return .alreadyRunning }
        guard filer.workspace != nil else {
            return fail("Mera Saathi's vault couldn't be opened, so a capture can't be saved.")
        }
        if isRecorderBusy() {
            return fail("The recorder is running. Stop it in More › Recorder first.")
        }
        captureSourceId = UUID()
        phase = .starting
        stopRequestedWhileStarting = false
        self.mode = mode
        self.trigger = trigger
        language = settings.language
        liveTranscript = ""
        engineLabel = nil
        engineProducerId = nil
        engineFailure = nil
        engineFailureAction = nil
        banner = nil
        level = 0

        var askedForMicrophone = false
        switch audio.recordPermission {
        case .granted:
            break
        case .undetermined:
            guard canPrompt else {
                phase = .idle
                return .needsForeground("Mera Saathi needs to ask for the microphone first.")
            }
            askedForMicrophone = true
            guard await audio.requestRecordPermission() else {
                return fail(LiveSpeechError.microphoneDenied.localizedDescription)
            }
        default:
            return fail(LiveSpeechError.microphoneDenied.localizedDescription)
        }
        var askedForSpeech = false
        var speechAllowed = true
        if canPrompt, audio.speechAuthorization == .notDetermined {
            askedForSpeech = true
            speechAllowed = await audio.requestSpeechAuthorization() == .authorized
        }
        // Granting a permission never starts the microphone (AGENTS.md): the user presses again.
        if askedForMicrophone || askedForSpeech {
            phase = .idle
            let answered = askedForMicrophone ? "Microphone allowed."
                : speechAllowed ? "Speech recognition allowed." : "Speech recognition is off for Mera Saathi."
            banner = CaptureBanner(tone: .info, text: "\(answered) Tap the microphone again to start.")
            return .permissionGranted
        }
        if stopRequestedWhileStarting {
            phase = .idle
            return .failed("Stopped before listening started.")
        }

        // The haptic comes first so the press feels instant.
        if settings.haptics {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }

        // The Live Activity comes before any audio: iOS stops an audio-recording intent that records
        // without one (the iOS 26.5 Simulator terminates the app), so an intent records only with it.
        let now = Date()
        liveActivity.start(mode: mode == .laterStack ? mode.label : "Mera Saathi", startedAt: now, captureID: captureSourceId)
        if requiresLiveActivity, !liveActivity.isRunning {
            let why = liveActivity.lastError ?? "Mera Saathi couldn't show its Live Activity."
            return fail("\(why) iOS needs the Live Activity to listen from the Action button, a control or Siri. Open Mera Saathi and tap the microphone instead.")
        }

        // Kept audio being played gives the session back first.
        filer.workspace?.stopSourceAudio()
        let usesMicrophone = Self.debugAudioURL() == nil
        do {
            try audio.activateSession()
        } catch where usesMicrophone {
            liveActivity.endAllImmediately()
            if !canPrompt {
                // Off screen, iOS can still refuse the microphone: the intent opens the app, which starts
                // again from there (`CaptureIntentRunner.start`), rather than failing.
                phase = .idle
                return .needsForeground(Self.openToListen)
            }
            return fail("Couldn't start the microphone: \(error.localizedDescription)")
        } catch {
            // DEBUG file input doesn't need the session.
        }

        generation &+= 1
        let gen = generation
        let relay = CaptureAudioRelay(keepsAudio: settings.audioRetention.keepsAudio)
        let source = makeAudioSource()
        do {
            try source.start(
                onBuffer: { buffer in relay.receive(buffer) },
                onEnd: { [weak self] in
                    Task { @MainActor in await self?.stop(generation: gen) }
                },
                onInterrupted: { [weak self] reason in
                    Task { @MainActor in self?.audioInputStopped(reason, generation: gen) }
                }
            )
        } catch {
            audio.deactivateSession()
            liveActivity.endAllImmediately()
            return fail("Couldn't start listening: \(error.localizedDescription)")
        }

        self.relay = relay
        audioSource = source
        startedAt = now
        heardSpeech = false
        lastActivityAt = now
        noiseFloor = 0.002
        lastCheckpointAt = now
        lastCheckpointText = ""
        filer.beginCapture(sourceId: captureSourceId)
        phase = .listening
        onStateChange?()
        #if DEBUG
        DebugHooks.captureListening()
        #endif
        filer.runner.prewarm(preference: settings.organizer, language: language, listNames: filer.store.lists.map(\.title))
        startTicker()
        startEngine(relay: relay, generation: gen)
        return .started
    }

    /// The big button in the app: starts, or stops when listening.
    func toggleFromApp(mode: QuickCaptureMode) {
        Task {
            switch phase {
            case .starting, .listening:
                await stop()
            case .idle:
                let result = await start(mode: mode, trigger: CaptureTriggerLabel.app, canPrompt: true)
                if case .needsForeground(let why) = result {
                    banner = CaptureBanner(tone: .warning, text: why)
                }
            case .finishing, .organizing:
                break
            }
        }
    }

    /// Replaces the "Open Mera Saathi once to allow reminder alerts" banner once iOS has asked.
    func reminderAlertsDecided(allowed: Bool) {
        guard banner?.text == ReminderScheduleOutcome.needsPermission.note else { return }
        banner = allowed ? nil : ReminderScheduleOutcome.notAllowed.note.map { CaptureBanner(tone: .warning, text: $0) }
    }

    private func startEngine(relay: CaptureAudioRelay, generation gen: Int) {
        let language = language
        let onPartial: @Sendable (String) -> Void = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in self.receivePartial(text, generation: gen) }
        }
        engineTask = Task { [weak self] in
            do {
                let engine = try await Self.makeEngine(language: language, onPartial: onPartial)
                // Started too late: its capture already ended without it, or a newer one is running.
                guard let self, self.generation == gen else {
                    engine.cancel()
                    return nil
                }
                relay.attach(engine)
                self.engineLabel = engine.engineLabel
                self.engineProducerId = engine.producerId
                return engine
            } catch {
                self?.engineDidFail(error, generation: gen)
                return nil
            }
        }
    }

    private func engineDidFail(_ error: Error, generation gen: Int) {
        guard gen == generation else { return }
        engineFailure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if case LiveSpeechError.modelNotDownloaded(let language) = error {
            engineFailureAction = .downloadSpeechModel(language)
        }
        guard isRecording else { return }
        // A separate task: stop() waits for the engine task, which is the caller.
        Task { await self.stop(generation: gen) }
    }

    /// The microphone stopped by itself (iOS stops the audio engine when the input changes): the
    /// capture stops and files what was heard, rather than showing Listening with a dead microphone.
    /// It never resumes by itself.
    private func audioInputStopped(_ reason: String, generation gen: Int) {
        guard gen == generation, phase == .listening else { return }
        banner = CaptureBanner(tone: .warning, text: "\(reason) Capture stopped; what you said so far was kept.")
        Task { await stop(generation: gen) }
    }

    private func receivePartial(_ text: String, generation gen: Int) {
        guard gen == generation, phase == .listening || phase == .finishing, text != liveTranscript else { return }
        if text.count > liveTranscript.count {
            heardSpeech = true
            lastActivityAt = Date()
        }
        liveTranscript = text
    }

    // MARK: - Stop

    /// Stops the capture a callback belongs to, if it is still the current one.
    private func stop(generation gen: Int) async {
        guard gen == generation else { return }
        await stop()
    }

    /// Stops listening, transcribes, saves and organizes. Safe to call more than once.
    func stop(ifCurrent expectedID: UUID? = nil) async {
        // Check at the state transition too: an asynchronous Stop must not cross capture boundaries.
        if let expectedID, activeCaptureID != expectedID { return }
        switch phase {
        case .starting:
            stopRequestedWhileStarting = true
            return
        case .listening:
            break
        case .idle, .finishing, .organizing:
            return
        }
        phase = .finishing
        let endedAt = Date()
        tickTask?.cancel()
        tickTask = nil
        audioSource?.stop()
        audioSource = nil
        audio.deactivateSession()
        level = 0
        if settings.haptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        beginBackgroundTask()
        liveActivity.update(.organizing, endedAt: endedAt)
        onStateChange?()

        var engine: (any LiveOnDeviceSpeechTranscriber)?
        if let engineTask {
            engine = await Self.value(of: engineTask, within: 15)
            if engine == nil {
                // Given up: if the engine starts or fails after all, it belongs to no capture (a late
                // engine releases itself), so it can't touch the next one.
                generation &+= 1
                engineTask.cancel()
            }
        }
        var transcript = ""
        var failure = engineFailure
        if let engine {
            engineLabel = engine.engineLabel
            do {
                transcript = try await engine.finish()
            } catch {
                failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        } else if failure == nil {
            failure = "The on-device speech engine didn't start in time."
        }
        let durationMs = max(relay?.durationMs ?? 0, 0)
        // The compressed copy of what was heard, if Keep audio is on; nil otherwise.
        let heardAudio = relay?.close()
        relay = nil
        engineTask = nil

        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcript = liveTranscript
        }
        transcript = Self.clamp(transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        let startedAt = self.startedAt ?? endedAt

        guard !transcript.isEmpty else {
            if let failure {
                banner = CaptureBanner(tone: .error, text: failure, action: engineFailureAction)
                liveActivity.finish(CaptureActivityOutcome(phase: .failed, note: failure), endedAt: endedAt)
            } else {
                banner = CaptureBanner(tone: .info, text: "Didn't catch anything, so nothing was saved.")
                liveActivity.finish(CaptureActivityOutcome(phase: .nothingHeard), endedAt: endedAt)
            }
            DebugHooks.captureFinished(transcript: "", record: nil, locked: nil, store: filer.store, note: failure ?? "nothing heard")
            finishIdle()
            return
        }

        phase = .organizing
        liveActivity.update(.organizing, endedAt: endedAt, heard: transcript)
        let spokenMs = max(durationMs, Int64(endedAt.timeIntervalSince(startedAt) * 1000))
        let source = Source.quickCapture(
            id: captureSourceId,
            createdAt: startedAt,
            text: transcript,
            producer: engine?.producerId ?? "apple-speech-ondevice",
            durationMs: spokenMs
        )
        let record = makeRecord(startedAt: startedAt, durationMs: spokenMs)
        let result = await filer.save(source: source, record: record, language: language, audio: heardAudio)
        var stored: CaptureRecord?
        var locked: LockedCaptureResult?
        switch result {
        case .filed(let r, _, _):
            stored = r
            lastCaptureId = r.id
            if settings.haptics {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        case .needsAttention(let r):
            stored = r
            lastCaptureId = r.id
        case .filedWhileLocked(let result, _):
            locked = result
            if settings.haptics {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        case .savedForLater, .forgotten, .failed:
            break
        }
        let shown = Self.presentation(of: result, heard: transcript, store: filer.store)
        if let shownBanner = shown.banner {
            banner = shownBanner
        }
        liveActivity.finish(shown.outcome, endedAt: endedAt)
        if let failure, banner == nil {
            banner = CaptureBanner(tone: .warning, text: "Transcription stopped early (\(failure)). What was heard was saved.")
        }
        DebugHooks.captureFinished(transcript: transcript, record: stored, locked: locked, store: filer.store, note: failure)
        #if DEBUG
        DebugHooks.dumpCaptureState(filer: filer, liveActivity: liveActivity)
        #endif
        finishIdle()
    }

    /// What a capture's filing shows: the banner in the app (nil keeps the current one) and the Live
    /// Activity's last state.
    static func presentation(
        of result: CaptureFilingResult,
        heard transcript: String,
        store: OrganizerStore
    ) -> (banner: CaptureBanner?, outcome: CaptureActivityOutcome) {
        switch result {
        case .filed(let r, let items, let reminders):
            let shown = CaptureActivityOutcome.lines(for: items) { item in
                item.kind == .task ? store.list(item.listId)?.title ?? "Inbox" : nil
            }
            let outcome = CaptureActivityOutcome(
                phase: .filed,
                summary: CaptureRecord.summary(of: items),
                heard: transcript,
                lines: shown.lines,
                moreCount: shown.more,
                organizer: r.organizer?.shortLabel,
                note: reminders.note
            )
            return (reminders.note.map { CaptureBanner(tone: .warning, text: $0) }, outcome)
        case .needsAttention(let r):
            let outcome = CaptureActivityOutcome(
                phase: .failed,
                summary: "Saved · needs a look",
                heard: transcript,
                organizer: r.organizer?.shortLabel,
                note: r.problem
            )
            return (nil, outcome)
        case .filedWhileLocked(let result, let reminders):
            let shown = CaptureActivityOutcome.lines(for: result.items) { result.listTitle(for: $0) }
            let summary = CaptureRecord.summary(of: result.items)
            let outcome = CaptureActivityOutcome(
                phase: result.items.isEmpty ? .failed : .filedWhileLocked,
                summary: summary,
                heard: transcript,
                lines: shown.lines,
                moreCount: shown.more,
                organizer: result.record.organizer?.shortLabel,
                note: result.items.isEmpty ? (reminders.note ?? result.record.problem)
                    : "Moves into your lists when you unlock." + (reminders.note.map { " \($0)" } ?? "")
            )
            let banner = CaptureBanner(
                tone: reminders.note == nil ? .info : .warning,
                text: "Filed while locked: \(summary). It moves into your lists when you unlock." + (reminders.note.map { " \($0)" } ?? "")
            )
            return (banner, outcome)
        case .savedForLater(let note):
            return (
                CaptureBanner(tone: .info, text: "Saved. It will be organized when you unlock your iPhone." + (note.map { " \($0)" } ?? "")),
                CaptureActivityOutcome(phase: .savedWhileLocked, heard: transcript, note: note)
            )
        case .forgotten:
            // Forgotten in Notebook while it was being filed: its words aren't shown again.
            return (
                CaptureBanner(tone: .info, text: "You forgot this capture in Notebook, so nothing was filed."),
                CaptureActivityOutcome(phase: .failed, note: "Forgotten, so nothing was filed.")
            )
        case .failed(let why):
            return (
                CaptureBanner(tone: .error, text: why),
                CaptureActivityOutcome(phase: .failed, heard: transcript, note: why)
            )
        }
    }

    private func finishIdle() {
        generation &+= 1
        phase = .idle
        startedAt = nil
        level = 0
        filer.endCapture(sourceId: captureSourceId)
        onStateChange?()
        endBackgroundTask()
    }

    private func makeRecord(startedAt: Date, durationMs: Int64) -> CaptureRecord {
        CaptureRecord(
            sourceId: captureSourceId,
            createdAt: startedAt,
            durationMs: durationMs,
            localeIdentifier: language.rawValue,
            speechEngine: "\(engineLabel ?? "On-device speech") · \(language.label)",
            mode: mode,
            trigger: trigger,
            organizer: nil,
            organizerReason: ""
        )
    }

    /// Seals what has been heard so far (spec: Locked capture), with its audio so far when Keep audio is
    /// on, at most every few seconds and only when the words changed.
    private func checkpointIfDue(now: Date) {
        guard let startedAt, !liveTranscript.isEmpty, liveTranscript != lastCheckpointText,
              now.timeIntervalSince(lastCheckpointAt) >= Self.checkpointInterval else { return }
        lastCheckpointAt = now
        lastCheckpointText = liveTranscript
        let elapsedMs = Int64(now.timeIntervalSince(startedAt) * 1000)
        let source = Source.quickCapture(
            id: captureSourceId,
            createdAt: startedAt,
            text: Self.clamp(liveTranscript),
            producer: engineProducerId ?? "apple-speech-ondevice",
            durationMs: elapsedMs
        )
        filer.checkpoint(source: source, record: makeRecord(startedAt: startedAt, durationMs: elapsedMs), audio: relay?.playbackSoFar())
    }

    private func fail(_ message: String) -> CaptureStartResult {
        phase = .idle
        banner = CaptureBanner(tone: .error, text: message)
        return .failed(message)
    }

    /// Why an intent opens the app to listen: iOS refused the microphone while the app was off screen.
    static let openToListen = "iOS didn't let Mera Saathi start the microphone in the background."

    // MARK: - Silence auto-stop and level

    private func startTicker() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        guard phase == .listening, let relay, let startedAt else { return }
        let reading = relay.meter.read()
        level = level * 0.4 + reading.level * 0.6
        let now = Date()
        let rms = reading.rms
        if rms > 0 {
            // Tracks the room's noise floor: falls at once, rises slowly.
            noiseFloor = rms < noiseFloor ? max(rms, 0.000_1) : min(noiseFloor * 1.03, rms)
        }
        if rms > max(CaptureLevelMeter.speechThreshold, noiseFloor * 2.5) {
            heardSpeech = true
            lastActivityAt = now
        }
        liveActivity.updateHeard(liveTranscript)
        checkpointIfDue(now: now)
        let elapsed = now.timeIntervalSince(startedAt)
        let gen = generation
        if elapsed >= SharedCaptureState.maxCaptureSeconds {
            banner = CaptureBanner(tone: .info, text: "Stopped after 5 minutes. Everything you said was kept.")
            Task { await stop(generation: gen) }
            return
        }
        guard let silence = settings.silenceAutoStop.seconds else { return }
        if heardSpeech {
            if now.timeIntervalSince(lastActivityAt) >= silence {
                Task { await stop(generation: gen) }
            }
        } else if elapsed >= max(8, silence + 5) {
            Task { await stop(generation: gen) }
        }
    }

    // MARK: - Audio session

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began else { return }
            MainActor.assumeIsolated {
                self?.stopForSystemEvent("A call or another app took the microphone.")
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated {
                self?.stopForSystemEvent("The microphone was disconnected.")
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopForSystemEvent("iOS restarted its audio services.")
            }
        })
    }

    /// Interruptions end the capture and keep what was said; it never resumes by itself.
    private func stopForSystemEvent(_ reason: String) {
        guard phase == .listening, Self.debugAudioURL() == nil else { return }
        banner = CaptureBanner(tone: .warning, text: "\(reason) Capture stopped; what you said so far was kept.")
        let gen = generation
        Task { await stop(generation: gen) }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "pm.quick-capture.organize") { [weak self] in
            MainActor.assumeIsolated {
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Helpers

    private static func makeEngine(
        language: CaptureLanguage,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any LiveOnDeviceSpeechTranscriber {
        #if DEBUG
        try await DebugHooks.lateEngineStartup()
        if let replay = try DebugHooks.replayTranscriber(onPartial: onPartial) {
            return replay
        }
        #endif
        return try await LiveSpeechEngineFactory.make(language: language, onPartial: onPartial)
    }

    private func makeAudioSource() -> any CaptureAudioSource {
        #if DEBUG
        if let url = DebugHooks.nextAudioFileURL(peek: false) {
            return DebugFileAudioSource(url: url, inputChangeAfter: DebugHooks.inputChangeAfterSeconds)
        }
        #endif
        return MicrophoneAudioSource()
    }

    private static func debugAudioURL() -> URL? {
        #if DEBUG
        return DebugHooks.nextAudioFileURL(peek: true)
        #else
        return nil
        #endif
    }

    private static func value(
        of task: Task<(any LiveOnDeviceSpeechTranscriber)?, Never>,
        within seconds: Double
    ) async -> (any LiveOnDeviceSpeechTranscriber)? {
        let box = EngineBox()
        await awaitAtMost(seconds: seconds) {
            box.set(await task.value)
        }
        return box.get()
    }

    /// Keeps a transcript within the vault's 16 KiB text limit.
    static func clamp(_ text: String) -> String {
        guard text.utf8.count > kMaxTextBytes else { return text }
        var result = ""
        var bytes = 0
        for character in text {
            let size = String(character).utf8.count
            if bytes + size > kMaxTextBytes { break }
            result.append(character)
            bytes += size
        }
        return result
    }
}

private final class EngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: (any LiveOnDeviceSpeechTranscriber)?

    func set(_ value: (any LiveOnDeviceSpeechTranscriber)?) {
        lock.lock()
        engine = value
        lock.unlock()
    }

    func get() -> (any LiveOnDeviceSpeechTranscriber)? {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }
}

/// The microphone and speech permissions and the shared audio session, as a capture uses them. A test
/// replaces them, so it never prompts or opens the microphone.
@MainActor
protocol CaptureAudioAccess {
    var recordPermission: AVAudioApplication.recordPermission { get }
    func requestRecordPermission() async -> Bool
    var speechAuthorization: SFSpeechRecognizerAuthorizationStatus { get }
    func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus
    func activateSession() throws
    func deactivateSession()
}

/// The real permissions and session. The session mixes with other apps' audio, ducked while listening:
/// from the background, where the Action button, the controls, Siri and Shortcuts start a capture, iOS
/// refuses to activate a session that would interrupt others ("Session activation failed").
struct SystemCaptureAudioAccess: CaptureAudioAccess {
    var recordPermission: AVAudioApplication.recordPermission { AVAudioApplication.shared.recordPermission }

    func requestRecordPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    var speechAuthorization: SFSpeechRecognizerAuthorizationStatus { SFSpeechRecognizer.authorizationStatus() }

    func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await Self.askForSpeech()
    }

    func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .duckOthers, .allowBluetoothHFP, .defaultToSpeaker])
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Speech's callback arrives off the main thread.
    nonisolated private static func askForSpeech() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}
