import Foundation

/// Shared Dictaphone & Companion session state machine enforcing Spec 0.5 capture invariants:
/// - Dictaphone records continuously without VAD dropping, supports live bookmarks + notes, and retains playable encrypted audio.
/// - Companion gates speech, splits episodes after configurable quiet gaps (default 5 min), and manages rolling audio retention.
/// - Neither mode auto-resumes after a call, route loss, or sleep interruption; resume always requires an explicit user gesture.
public final class CaptureSessionController: @unchecked Sendable {
    public static let defaultEpisodeGapMs: Int64 = 5 * 60 * 1000

    private let lock = NSLock()
    public private(set) var mode: CaptureMode
    public private(set) var processPolicy: DictaphoneProcessPolicy
    public private(set) var bufferPolicy: RollingBufferPolicy
    public let episodeGapMs: Int64

    public private(set) var currentSourceId: UUID
    public private(set) var sessionStartedAtMs: Int64
    public private(set) var phase: CapturePhase = .stopped
    public private(set) var totalSamples: Int64 = 0
    public private(set) var speechSamples: Int64 = 0
    public private(set) var sequence: Int64 = 0
    public private(set) var episodeIndex: Int = 0
    public private(set) var lastSpeechEndedAtMs: Int64?
    public private(set) var boundaries: [Boundary] = []
    public private(set) var pendingBookmarks: [PendingBookmark] = []
    public private(set) var completedEpisodeIds: [UUID] = []

    public init(
        mode: CaptureMode,
        processPolicy: DictaphoneProcessPolicy = .onStop,
        bufferPolicy: RollingBufferPolicy = .off,
        episodeGapMs: Int64 = CaptureSessionController.defaultEpisodeGapMs,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.mode = mode
        self.processPolicy = processPolicy
        self.bufferPolicy = bufferPolicy
        self.episodeGapMs = episodeGapMs
        self.currentSourceId = UUID()
        self.sessionStartedAtMs = nowMs
    }

    public func start(nowMs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .stopped else { return }
        sessionStartedAtMs = nowMs
        phase = .active
    }

    /// Records incoming audio frame statistics. In Companion mode, splits into a new episode Source ID if quiet >= episodeGapMs.
    @discardableResult
    public func ingestAudioWindow(
        samplesCount: Int,
        containsSpeech: Bool,
        nowMs: Int64
    ) -> (episodeId: UUID, didSplitEpisode: Bool, keepAudioFrame: Bool, completedCoverage: Coverage?) {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .active else {
            return (currentSourceId, false, false, nil)
        }

        var completed: Coverage?
        if mode == .companion && containsSpeech {
            if let lastEnd = lastSpeechEndedAtMs, nowMs - lastEnd >= episodeGapMs, speechSamples > 0 {
                completed = snapshotCoverageLocked(nowMs: nowMs)
                completed?.phase = .stopped
                completedEpisodeIds.append(currentSourceId)
                currentSourceId = UUID()
                episodeIndex += 1
                totalSamples = 0
                speechSamples = 0
                sequence = 0
                boundaries.removeAll()
                pendingBookmarks.removeAll()
                sessionStartedAtMs = nowMs
            }
            lastSpeechEndedAtMs = nowMs
        }

        totalSamples += Int64(samplesCount)
        if mode == .dictaphone {
            speechSamples += Int64(samplesCount)
            return (currentSourceId, completed != nil, true, completed)
        } else {
            if containsSpeech {
                speechSamples += Int64(samplesCount)
            }
            return (currentSourceId, completed != nil, containsSpeech, completed)
        }
    }

    @discardableResult
    public func addBookmark(note: String = "", nowMs: Int64) -> PendingBookmark? {
        lock.lock()
        defer { lock.unlock() }
        guard mode == .dictaphone, phase != .stopped else { return nil }
        let bm = PendingBookmark(sample: totalSamples, createdAt: nowMs, note: note)
        pendingBookmarks.append(bm)
        return bm
    }

    public func updateBookmarkNote(id: UUID, note: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = pendingBookmarks.firstIndex(where: { $0.id == id }) else { return }
        pendingBookmarks[idx].note = note
    }

    /// Interrupts or pauses capture with an explicit EndReason. Never auto-resumes when the interruption clears.
    public func interruptOrPause(reason: EndReason, nowMs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .active else { return }
        phase = .paused
        boundaries.append(Boundary(at: nowMs, sample: totalSamples, reason: reason, resumedAt: nil))
    }

    /// Explicit user Resume gesture.
    public func resumeByUser(nowMs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .paused else { return }
        if !boundaries.isEmpty && boundaries[boundaries.count - 1].resumedAt == nil {
            boundaries[boundaries.count - 1].resumedAt = nowMs
        }
        phase = .active
    }

    /// Stops session and returns whether immediate foreground processing should trigger (`Dictaphone` + `On Stop`).
    public func stop(nowMs: Int64) -> (coverage: Coverage, shouldProcessImmediately: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if phase != .stopped {
            boundaries.append(Boundary(at: nowMs, sample: totalSamples, reason: .stop, resumedAt: nil))
            phase = .stopped
        }
        let cov = snapshotCoverageLocked(nowMs: nowMs)
        let immediate = (mode == .dictaphone && processPolicy == .onStop)
        return (cov, immediate)
    }

    public func makeRetainedChunkDescriptor(
        startMs: Int64,
        endMs: Int64,
        samples: Int,
        encodedBytes: Int64,
        nowMs: Int64
    ) -> RetainedAudioChunk? {
        lock.lock()
        defer { lock.unlock() }
        sequence += 1
        switch mode {
        case .dictaphone:
            return RetainedAudioChunk(
                sequence: sequence,
                startMs: startMs,
                endMs: endMs,
                samples: samples,
                capturedAtMs: nowMs,
                retention: .dictaphoneKept,
                expiresAtMs: nil,
                bytes: encodedBytes,
                state: .available
            )
        case .companion:
            guard let ttl = bufferPolicy.durationMs else { return nil }
            return RetainedAudioChunk(
                sequence: sequence,
                startMs: startMs,
                endMs: endMs,
                samples: samples,
                capturedAtMs: nowMs,
                retention: .companionRolling,
                expiresAtMs: nowMs + ttl,
                bytes: encodedBytes,
                state: .available
            )
        }
    }

    public func currentCoverage(nowMs: Int64) -> Coverage {
        lock.lock()
        defer { lock.unlock() }
        return snapshotCoverageLocked(nowMs: nowMs)
    }

    private func snapshotCoverageLocked(nowMs: Int64) -> Coverage {
        Coverage(
            phase: phase,
            sample: totalSamples,
            lastAt: nowMs,
            sequence: sequence,
            boundaries: boundaries,
            speechSamples: speechSamples,
            mode: mode,
            processPolicy: processPolicy,
            bufferPolicy: bufferPolicy,
            pendingBookmarks: pendingBookmarks,
            episodeIndex: episodeIndex
        )
    }
}
