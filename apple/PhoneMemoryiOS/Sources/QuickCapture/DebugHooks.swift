#if DEBUG
import AVFoundation
import Foundation
import MemoryCore
import UserNotifications

/// DEBUG-only hooks for simulator validation. None of this is compiled into Release builds.
///
/// - `-PMDebugAudioFile <path>[|<path>…]`: captures read these WAV files (in turn, in real time)
///   instead of the microphone.
/// - `-PMDebugDumpState YES`: after each capture, prints a `PMDEBUG {json}` line to stderr (and appends it
///   to `Library/Caches/pmdebug.jsonl`) with the transcript, engines, organizer, reason and filed items
///   (with their evidence quotes).
/// - `phonememory://debug/dump` prints every list and item the same way.
/// - `-PMDebugTranscriptReplay YES`: the iOS Simulator can't run Apple's on-device speech models (they
///   ship as device-specific bundles), so the capture's engine replays `<file>.wav.host-asr.json`,
///   written next to the WAV by running this app's own `LiveSpeechEngines.swift` on the Mac host. The
///   audio still flows through the real source, relay and meter; the card names the replayed engine.
/// - `-PMDebugSimulateLock YES`: the app behaves as on a locked iPhone (protected data unavailable:
///   organizer closed, vault locked) until `phonememory://debug/unlock` or a launch without it, so
///   locked capture (spec: Locked capture) can be driven in the simulator, which can't lock protected data.
/// - `-PMDebugInputChangeAfter <seconds>`: the audio stops after that many seconds and the source reports
///   that the microphone changed, as `AVAudioEngine` does when the input's format changes.
/// - `-PMDebugLateEngineFailure YES`: the first capture's speech engine never starts in time; it fails
///   only once the next capture is listening (a stale startup failing late).
@MainActor
enum DebugHooks {
    private static var nextIndex = 0
    private static var currentAudioURL: URL?
    private static var listeningCaptures = 0
    private static var lateEngineUsed = false

    static var dumpEnabled: Bool { launchFlag("PMDebugDumpState") }
    static var simulatedLock = launchFlag("PMDebugSimulateLock")

    #if targetEnvironment(simulator)
    static var notebookFixture: UUID? {
        ProcessInfo.processInfo.environment["PM_NOTEBOOK_FIXTURE"].flatMap(UUID.init(uuidString:))
    }

    /// Simulates finalized ASR only; the rendered rows are produced by the real filers and journal.
    static func seedNotebook(workspace: MemoryWorkspaceModel, filer: CaptureFiler) {
        let date = Date()
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        do {
            try workspace.vault.saveSource(Source(createdAt: ms, origin: .dictaphone, text: "I need to pack the amber compass."))
            try workspace.vault.saveSource(Source(createdAt: ms, origin: .listening,
                text: "Idea: violet lanterns. Remind me to inspect the violet lamps tomorrow at 9 am."))
            try workspace.saveTypedNote("The cobalt notebook is a typed note.")
            let source = Source.quickCapture(createdAt: date, text: "Idea: mint postcards.", producer: "UI fixture", durationMs: 2000)
            let record = CaptureRecord(sourceId: source.id, createdAt: date, durationMs: 2000, localeIdentifier: "en-IN",
                speechEngine: "UI fixture", mode: .organize, trigger: "Speak", organizer: nil, organizerReason: "")
            Task { _ = await filer.save(source: source, record: record, language: .englishIndia) }
        } catch { assertionFailure("Could not seed the isolated Notebook UI fixture: \(error)") }
    }
    #endif

    /// `-name value` from the launch arguments, read directly: in one UI-test launch the defaults
    /// argument domain came back without `-PMDebugAudioFile` although the process had it.
    private static func launchValue(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-\(name)"), index + 1 < arguments.count {
            return arguments[index + 1]
        }
        return UserDefaults.standard.string(forKey: name)
    }

    private static func launchFlag(_ name: String) -> Bool {
        ["yes", "true", "1"].contains(launchValue(name)?.lowercased() ?? "")
    }

    /// Records what this launch was given, so a test run can tell a missing argument from an app bug.
    static func launched() {
        guard dumpEnabled else { return }
        let language = CaptureLanguage(rawValue: UserDefaults.standard.string(forKey: "captureLanguage") ?? "") ?? .englishIndia
        emit([
            "event": "launch",
            "audioFiles": audioPaths.count,
            "audioFileInDefaults": UserDefaults.standard.string(forKey: "PMDebugAudioFile")?.isEmpty == false,
            "captureLanguageInDefaults": UserDefaults.standard.string(forKey: "captureLanguage") ?? "",
            "appleIntelligence": CaptureOrganizerRunner.appleIntelligenceAvailability(for: language).reason,
            "simulatedLock": simulatedLock,
            "transcriptReplay": launchFlag("PMDebugTranscriptReplay")
        ])
    }

    private static var audioPaths: [String] {
        (launchValue("PMDebugAudioFile") ?? "")
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The file the next capture reads; `peek` leaves it in place.
    static func nextAudioFileURL(peek: Bool) -> URL? {
        let paths = audioPaths
        guard !paths.isEmpty else { return nil }
        let path = paths[nextIndex % paths.count]
        let url = URL(fileURLWithPath: path)
        if !peek {
            nextIndex += 1
            currentAudioURL = url
        }
        return url
    }

    static var inputChangeAfterSeconds: Double? {
        launchValue("PMDebugInputChangeAfter").flatMap(Double.init)
    }

    static func captureListening() {
        listeningCaptures += 1
    }

    /// See `-PMDebugLateEngineFailure`. Like a real engine's startup, it doesn't end early when its
    /// capture gives up on it.
    static func lateEngineStartup() async throws {
        guard launchFlag("PMDebugLateEngineFailure"), !lateEngineUsed else { return }
        lateEngineUsed = true
        while listeningCaptures < 2 {
            await uncancellableSleep(0.2)
        }
        await uncancellableSleep(1)
        throw LiveSpeechError.engineFailed("DEBUG: a speech engine that started too late failed")
    }

    private static func uncancellableSleep(_ seconds: Double) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { continuation.resume() }
        }
    }

    /// The replay engine for the file the current capture is reading, when replay is on.
    static func replayTranscriber(onPartial: @escaping @Sendable (String) -> Void) throws -> (any LiveOnDeviceSpeechTranscriber)? {
        guard launchFlag("PMDebugTranscriptReplay"), let audio = currentAudioURL else { return nil }
        let sidecar = audio.appendingPathExtension("host-asr.json")
        guard let data = try? Data(contentsOf: sidecar),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let transcript = json["transcript"] else {
            throw LiveSpeechError.engineFailed("DEBUG replay: no host transcript at \(sidecar.lastPathComponent)")
        }
        let file = try? AVAudioFile(forReading: audio)
        let seconds = file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 1
        return DebugReplayTranscriber(
            transcript: transcript,
            engine: json["engine"] ?? "host engine",
            audioSeconds: seconds,
            onPartial: onPartial
        )
    }

    static func captureFinished(
        transcript: String,
        record: CaptureRecord?,
        locked: LockedCaptureResult?,
        store: OrganizerStore,
        note: String?
    ) {
        guard dumpEnabled else { return }
        var payload: [String: Any] = [
            "event": "capture",
            "transcript": transcript,
            "note": note ?? "",
            "filedWhileLocked": locked != nil
        ]
        if let record = record ?? locked?.record {
            payload["captureId"] = record.id.uuidString
            payload["sourceId"] = record.sourceId.uuidString
            payload["speechEngine"] = record.speechEngine
            payload["organizer"] = record.organizer?.rawValue ?? "NONE"
            payload["organizerReason"] = record.organizerReason
            payload["egressBadge"] = record.egressBadge
            payload["status"] = record.status.rawValue
            payload["problem"] = record.problem ?? ""
            payload["dropped"] = record.droppedSuggestions
        }
        if let locked {
            payload["items"] = locked.items.map { item in
                describe(item, listTitle: locked.listTitle(for: item) ?? "", transcript: transcript)
            }
        } else if let record {
            payload["items"] = store.items(forCapture: record.id).map { describe($0, store: store, transcript: transcript) }
        }
        emit(payload)
    }

    /// Pending captures, sealed results, scheduled and delivered reminder notifications (with their
    /// interruption level and the app's Time Sensitive setting) and the Live Activity's last state, so a
    /// test can check that nothing waits for unlock that shouldn't.
    static func dumpCaptureState(filer: CaptureFiler, liveActivity: CaptureLiveActivityController) {
        guard dumpEnabled else { return }
        let pending: [[String: Any]] = filer.pending.all().map { entry in
            [
                "sourceId": entry.sourceId.uuidString,
                "hasSealedResult": entry.hasSealedResult,
                "reminderItemIds": entry.reminderItemIds.map(\.uuidString),
                "interrupted": entry.interrupted,
                "savedWhileLocked": entry.savedWhileLocked
            ]
        }
        var activity: [String: Any] = [:]
        if let state = liveActivity.lastState {
            activity = [
                "phase": state.phase.rawValue,
                "headline": state.headline,
                "summary": state.summary ?? "",
                "heard": state.heard ?? "",
                "lines": state.lines.map { "\($0.kind)|\($0.title)|\($0.detail)" },
                "more": state.moreCount,
                "organizer": state.organizer ?? "",
                "note": state.note ?? ""
            ]
        }
        let snapshot: [String: Any] = [
            "event": "captureState",
            "simulatedLock": simulatedLock,
            "storeState": "\(filer.store.state)",
            "pending": pending,
            "sealedResults": filer.lockedStage.sourceIds().map(\.uuidString),
            "liveActivity": activity,
            "liveActivityError": liveActivity.lastError ?? ""
        ]
        // Snapshot this capture now; neither Stop nor the next capture waits for diagnostic IPC.
        Task { await emitWithNotifications(snapshot) }
    }

    private static func emitWithNotifications(_ snapshot: [String: Any]) async {
        let center = UNUserNotificationCenter.current()
        let requests = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        let settings = await center.notificationSettings()
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let notifications: [[String: Any]] = requests.map { request in
            let date = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
            return [
                "id": request.identifier,
                "body": request.content.body,
                "at": date.map { formatter.string(from: $0) } ?? "",
                "level": name(of: request.content.interruptionLevel)
            ]
        }
        let deliveredNotifications: [[String: Any]] = delivered.map { notification in
            [
                "id": notification.request.identifier,
                "body": notification.request.content.body,
                "at": formatter.string(from: notification.date),
                "level": name(of: notification.request.content.interruptionLevel)
            ]
        }
        var payload = snapshot
        payload["notifications"] = notifications
        payload["deliveredNotifications"] = deliveredNotifications
        payload["timeSensitiveSetting"] = name(of: settings.timeSensitiveSetting)
        emit(payload)
    }

    private static func name(of level: UNNotificationInterruptionLevel) -> String {
        switch level {
        case .passive: return "passive"
        case .active: return "active"
        case .timeSensitive: return "timeSensitive"
        case .critical: return "critical"
        @unknown default: return "unknown(\(level.rawValue))"
        }
    }

    private static func name(of setting: UNNotificationSetting) -> String {
        switch setting {
        case .notSupported: return "notSupported"
        case .disabled: return "disabled"
        case .enabled: return "enabled"
        @unknown default: return "unknown(\(setting.rawValue))"
        }
    }

    static func dumpStore(_ store: OrganizerStore, workspace: MemoryWorkspaceModel?) {
        guard dumpEnabled else { return }
        let lists: [[String: Any]] = store.lists.map { list in
            ["title": list.title, "openTasks": store.openTaskCount(inList: list.id)]
        }
        let items: [[String: Any]] = store.document.items.map { item in
            let transcript = workspace?.sources.first { $0.id == item.evidence?.source }?.segments.first?.text ?? ""
            return describe(item, store: store, transcript: transcript)
        }
        let captures: [[String: Any]] = store.captures.map { record in
            [
                "id": record.id.uuidString,
                "sourceId": record.sourceId.uuidString,
                "organizer": record.organizer?.rawValue ?? "NONE",
                "status": record.status.rawValue,
                "reason": record.organizerReason,
                "afterUnlock": record.organizedAfterUnlock,
                "whileLocked": record.organizedWhileLocked,
                "recovered": record.recoveredAfterInterruption,
                "items": record.itemIds.count,
                "itemIds": record.itemIds.map(\.uuidString)
            ]
        }
        emit(["event": "dump", "state": "\(store.state)", "lists": lists, "items": items, "captures": captures])
    }

    private static func describe(_ item: OrganizedItem, store: OrganizerStore, transcript: String) -> [String: Any] {
        describe(item, listTitle: store.list(item.listId)?.title ?? "", transcript: transcript)
    }

    private static func describe(_ item: OrganizedItem, listTitle: String, transcript: String) -> [String: Any] {
        var quote = ""
        if let span = item.evidence {
            quote = UnicodeScalarSlice.slice(transcript, startScalar: span.from, endScalar: span.until) ?? ""
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return [
            "id": item.id.uuidString,
            "kind": item.kind.rawValue,
            "title": item.title,
            "list": listTitle,
            "due": item.dueDate.map { formatter.string(from: $0) } ?? "",
            "dueHasTime": item.dueHasTime,
            "remindAt": item.remindAt.map { formatter.string(from: $0) } ?? "",
            "done": item.isDone,
            "parent": item.parentId?.uuidString ?? "",
            "evidence": quote,
            "createdBy": item.createdBy.rawValue,
            "reason": item.reason ?? ""
        ]
    }

    private static func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data("PMDEBUG \(json)\n".utf8)
        FileHandle.standardError.write(line)
        // Also appended to Library/Caches/pmdebug.jsonl, since UI-test runs don't capture stderr.
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let url = caches.appendingPathComponent("pmdebug.jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}
/// Reveals a host-produced transcript in step with the audio it is fed (see `-PMDebugTranscriptReplay`).
final class DebugReplayTranscriber: LiveOnDeviceSpeechTranscriber, @unchecked Sendable {
    let producerId = "debug-host-asr-replay"
    let engineLabel: String

    private let transcript: String
    private let words: [Substring]
    private let audioSeconds: Double
    private let onPartial: @Sendable (String) -> Void
    private let lock = NSLock()
    private var heardSeconds: Double = 0
    private var revealed = 0

    init(transcript: String, engine: String, audioSeconds: Double, onPartial: @escaping @Sendable (String) -> Void) {
        self.transcript = transcript
        words = transcript.split(separator: " ")
        self.audioSeconds = max(audioSeconds, 0.1)
        self.onPartial = onPartial
        engineLabel = "\(engine) (Mac replay, DEBUG)"
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate > 0 else { return }
        let partial: String? = lock.withLock {
            heardSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
            // The file source leads with half a second of silence.
            let fraction = min(1, max(0, (heardSeconds - 0.5) / audioSeconds))
            let count = Int((Double(words.count) * fraction).rounded(.down))
            guard count > revealed else { return nil }
            revealed = count
            return words.prefix(count).joined(separator: " ")
        }
        if let partial { onPartial(partial) }
    }

    func finish() async throws -> String {
        // Stopped before the end of the file: only the words heard so far, as a recognizer would return.
        let text: String = lock.withLock {
            heardSeconds - 0.5 >= audioSeconds - 0.05 ? transcript : words.prefix(revealed).joined(separator: " ")
        }
        onPartial(text)
        return text
    }

    func cancel() {}
}
#else
import Foundation
import MemoryCore

@MainActor
enum DebugHooks {
    static func captureFinished(
        transcript: String,
        record: CaptureRecord?,
        locked: LockedCaptureResult?,
        store: OrganizerStore,
        note: String?
    ) {}
    static func dumpStore(_ store: OrganizerStore, workspace: MemoryWorkspaceModel?) {}
}
#endif
