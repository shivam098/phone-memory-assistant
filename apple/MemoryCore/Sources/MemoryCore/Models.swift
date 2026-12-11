import Foundation

public let kSampleRate: Int = 16_000
public let kChunkSeconds: Int = 60

public enum Origin: String, Codable, CaseIterable, Sendable {
    case note = "NOTE"
    case `import` = "IMPORT"
    case transcript = "TRANSCRIPT"
    case listening = "LISTENING"
    case dictaphone = "DICTAPHONE"
    /// A short spoken thought from Speak-to-organize: one on-device transcript, plus its compressed audio
    /// for as long as the user's Keep audio choice keeps it (`QuickCaptureAudioRetention`).
    case quickCapture = "QUICK_CAPTURE"

    public var label: String {
        switch self {
        case .note: return "Note"
        case .import: return "Imported text"
        case .transcript: return "Reviewed transcript"
        case .listening: return "Listening session"
        case .dictaphone: return "Dictaphone recording"
        case .quickCapture: return "Spoken thought"
        }
    }
}

public enum Provenance: String, Codable, CaseIterable, Sendable {
    case typed = "TYPED"
    case imported = "IMPORTED"
    case legacyReviewed = "LEGACY_REVIEWED"
    case localAsr = "LOCAL_ASR"
    case cloudAsr = "CLOUD_ASR"
    case userReviewed = "USER_REVIEWED"
    case userCorrected = "USER_CORRECTED"
}

public enum CaptureMode: String, Codable, CaseIterable, Sendable {
    case companion = "COMPANION"
    case dictaphone = "DICTAPHONE"

    public var label: String {
        switch self {
        case .companion: return "Companion"
        case .dictaphone: return "Dictaphone"
        }
    }
}

public enum DictaphoneProcessPolicy: String, Codable, CaseIterable, Sendable {
    case onStop = "ON_STOP"
    case onCharge = "ON_CHARGE"

    public var label: String {
        switch self {
        case .onStop: return "On Stop"
        case .onCharge: return "On charge"
        }
    }
}

public enum RollingBufferPolicy: String, Codable, CaseIterable, Sendable {
    case off = "OFF"
    case hours24 = "HOURS_24"
    case days3 = "DAYS_3"
    case days7 = "DAYS_7"

    public var label: String {
        switch self {
        case .off: return "Off"
        case .hours24: return "24 hours"
        case .days3: return "3 days"
        case .days7: return "7 days"
        }
    }

    public var durationMs: Int64? {
        switch self {
        case .off: return nil
        case .hours24: return 24 * 3_600_000
        case .days3: return 3 * 24 * 3_600_000
        case .days7: return 7 * 24 * 3_600_000
        }
    }

    public var storageEstimate: String {
        switch self {
        case .off: return "Audio deleted once its transcript is sealed."
        case .hours24: return "~12.6 MB per hour of speech (~40–100 MB typical, ~300 MB continuous)"
        case .days3: return "~12.6 MB per hour of speech (~120–300 MB typical, ~900 MB continuous)"
        case .days7: return "~12.6 MB per hour of speech (~280–700 MB typical, ~2.1 GB continuous)"
        }
    }
}

public enum AudioInputKind: String, Codable, Sendable {
    case losslessFlac = "LOSSLESS_FLAC"
    case compressedPlayback = "COMPRESSED_PLAYBACK"
}

public enum AudioRetentionKind: String, Codable, Sendable {
    case dictaphoneKept = "DICTAPHONE_KEPT"
    case companionRolling = "COMPANION_ROLLING"
    /// A Speak capture's playback copy, kept as `QuickCaptureAudioRetention` says.
    case quickCaptureKept = "QUICK_CAPTURE_KEPT"
}

/// How long Speak keeps each capture's compressed, encrypted audio on the device (spec: Spoken capture).
/// The choice applies to every capture's audio, so changing it re-dates audio already kept: a shorter
/// period expires older audio and "Don't keep" deletes it. Expiry is counted from when the capture ended.
public enum QuickCaptureAudioRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case days7 = "DAYS_7"
    case days30 = "DAYS_30"
    case untilDeleted = "UNTIL_DELETED"
    case off = "OFF"

    public static let defaultChoice: QuickCaptureAudioRetention = .days30

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .days7: return "7 days"
        case .days30: return "30 days"
        case .untilDeleted: return "Until I delete"
        case .off: return "Don't keep"
        }
    }

    public var keepsAudio: Bool { self != .off }

    /// How long audio is kept; nil keeps it until the user deletes it (or doesn't keep it at all).
    public var durationMs: Int64? {
        switch self {
        case .days7: return 7 * 24 * 3_600_000
        case .days30: return 30 * 24 * 3_600_000
        case .untilDeleted, .off: return nil
        }
    }

    /// When audio of a capture that ended at `capturedAtMs` expires; nil means it doesn't.
    public func expiresAtMs(capturedAtMs: Int64) -> Int64? {
        durationMs.map { capturedAtMs + $0 }
    }
}

public enum AudioAvailability: String, Codable, Sendable {
    case none = "NONE"
    case available = "AVAILABLE"
    case expired = "EXPIRED"
    case deleted = "DELETED"

    public var label: String {
        switch self {
        case .none: return "No retained audio"
        case .available: return "Audio available"
        case .expired: return "audio expired"
        case .deleted: return "Audio deleted"
        }
    }
}

public enum CapturePhase: String, Codable, Sendable {
    case active = "ACTIVE"
    case paused = "PAUSED"
    case stopped = "STOPPED"
}

public enum EndReason: String, Codable, CaseIterable, Sendable {
    case pause = "PAUSE"
    case stop = "STOP"
    case call = "CALL"
    case silenced = "SILENCED"
    case permission = "PERMISSION"
    case muted = "MUTED"
    case route = "ROUTE"
    case noInput = "NO_INPUT"
    case controls = "CONTROLS"
    case backlog = "BACKLOG"
    case storage = "STORAGE"
    case process = "PROCESS"
    case service = "SERVICE"
    case mic = "MIC"
    case lowBattery = "LOW_BATTERY"
    case saver = "SAVER"
    case gate = "GATE"
    case codec = "CODEC"
    case sleep = "SLEEP"

    public var label: String {
        switch self {
        case .pause: return "Paused by you"
        case .stop: return "Stopped by you"
        case .call: return "Call or communication audio active"
        case .silenced: return "Microphone silenced or in use"
        case .permission: return "Microphone permission lost"
        case .muted: return "Microphone muted or privacy switch on"
        case .route: return "Input route changed or lost"
        case .noInput: return "No usable microphone data"
        case .controls: return "Recording controls unavailable"
        case .backlog: return "Pending audio limit reached"
        case .storage: return "Storage unavailable or too low"
        case .process: return "Process ended; exact cause and time unknown"
        case .service: return "Service interrupted"
        case .mic: return "Microphone unavailable"
        case .lowBattery: return "Battery threshold reached"
        case .saver: return "Low Power Mode enabled"
        case .gate: return "Speech gate unavailable"
        case .codec: return "Audio encoding unavailable"
        case .sleep: return "System sleep or lid closed"
        }
    }
}

public struct PendingBookmark: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var sample: Int64
    public var createdAt: Int64
    public var note: String

    public init(id: UUID = UUID(), sample: Int64, createdAt: Int64, note: String = "") {
        self.id = id
        self.sample = sample
        self.createdAt = createdAt
        self.note = note
    }

    public var atMs: Int64 {
        sample * 1000 / Int64(kSampleRate)
    }
}

public struct Bookmark: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var sourceId: UUID
    public var atMs: Int64
    public var sample: Int64
    public var createdAt: Int64
    public var note: String

    public init(
        id: UUID = UUID(),
        sourceId: UUID,
        atMs: Int64,
        sample: Int64,
        createdAt: Int64,
        note: String = ""
    ) {
        self.id = id
        self.sourceId = sourceId
        self.atMs = atMs
        self.sample = sample
        self.createdAt = createdAt
        self.note = note
    }

    /// Bookmark notes are user annotations, never spoken evidence.
    public var isSpokenEvidence: Bool { false }
    public var noteLabel: String { "User note (not spoken evidence)" }
}

public struct RetainedAudioChunk: Codable, Equatable, Sendable {
    public var sequence: Int64
    public var startMs: Int64
    public var endMs: Int64
    public var samples: Int
    public var codec: String
    public var bitrateBps: Int
    public var capturedAtMs: Int64
    public var retention: AudioRetentionKind
    public var expiresAtMs: Int64?
    public var bytes: Int64
    public var state: AudioAvailability

    public init(
        sequence: Int64,
        startMs: Int64,
        endMs: Int64,
        samples: Int,
        codec: String = "audio/mp4a-latm",
        bitrateBps: Int = 28_000,
        capturedAtMs: Int64,
        retention: AudioRetentionKind,
        expiresAtMs: Int64? = nil,
        bytes: Int64,
        state: AudioAvailability = .available
    ) {
        self.sequence = sequence
        self.startMs = startMs
        self.endMs = endMs
        self.samples = samples
        self.codec = codec
        self.bitrateBps = bitrateBps
        self.capturedAtMs = capturedAtMs
        self.retention = retention
        self.expiresAtMs = expiresAtMs
        self.bytes = bytes
        self.state = state
    }

    public func availability(at nowMs: Int64) -> AudioAvailability {
        if state != .available { return state }
        if let exp = expiresAtMs, nowMs >= exp { return .expired }
        return .available
    }
}

public struct Boundary: Codable, Equatable, Sendable {
    public var at: Int64
    public var sample: Int64
    public var reason: EndReason
    public var resumedAt: Int64?

    public init(at: Int64, sample: Int64, reason: EndReason, resumedAt: Int64? = nil) {
        self.at = at
        self.sample = sample
        self.reason = reason
        self.resumedAt = resumedAt
    }
}

public struct Coverage: Codable, Equatable, Sendable {
    public var phase: CapturePhase
    public var sample: Int64
    public var lastAt: Int64
    public var sequence: Int64
    public var boundaries: [Boundary]
    public var speechSamples: Int64
    public var mode: CaptureMode
    public var processPolicy: DictaphoneProcessPolicy
    public var bufferPolicy: RollingBufferPolicy
    public var pendingBookmarks: [PendingBookmark]
    public var episodeIndex: Int

    public init(
        phase: CapturePhase = .stopped,
        sample: Int64 = 0,
        lastAt: Int64 = 0,
        sequence: Int64 = 0,
        boundaries: [Boundary] = [],
        speechSamples: Int64 = 0,
        mode: CaptureMode = .companion,
        processPolicy: DictaphoneProcessPolicy = .onStop,
        bufferPolicy: RollingBufferPolicy = .off,
        pendingBookmarks: [PendingBookmark] = [],
        episodeIndex: Int = 0
    ) {
        self.phase = phase
        self.sample = sample
        self.lastAt = lastAt
        self.sequence = sequence
        self.boundaries = boundaries
        self.speechSamples = speechSamples
        self.mode = mode
        self.processPolicy = processPolicy
        self.bufferPolicy = bufferPolicy
        self.pendingBookmarks = pendingBookmarks
        self.episodeIndex = episodeIndex
    }
}

public struct Segment: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var order: Int64
    public var text: String
    public var provenance: Provenance
    public var producer: String
    public var startMs: Int64?
    public var endMs: Int64?
    public var confidence: Float?
    public var priorText: String?
    public var audioInput: AudioInputKind?

    public init(
        id: UUID = UUID(),
        order: Int64 = 0,
        text: String,
        provenance: Provenance,
        producer: String = "user",
        startMs: Int64? = nil,
        endMs: Int64? = nil,
        confidence: Float? = nil,
        priorText: String? = nil,
        audioInput: AudioInputKind? = nil
    ) {
        self.id = id
        self.order = order
        self.text = text
        self.provenance = provenance
        self.producer = producer
        self.startMs = startMs
        self.endMs = endMs
        self.confidence = confidence
        self.priorText = priorText
        self.audioInput = audioInput
    }
}

public struct Source: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var createdAt: Int64
    public var origin: Origin
    public var revision: Int64
    public var segments: [Segment]
    public var coverage: Coverage?
    public var bookmarks: [Bookmark]
    public var retainedAudio: [RetainedAudioChunk]
    public var transcriptionBadge: String?
    public var importedAudio: Bool?
    public var recordingFiling: RecordingFiling?

    public init(
        id: UUID = UUID(),
        createdAt: Int64,
        origin: Origin,
        revision: Int64 = 1,
        segments: [Segment],
        coverage: Coverage? = nil,
        bookmarks: [Bookmark] = [],
        retainedAudio: [RetainedAudioChunk] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.origin = origin
        self.revision = revision
        self.segments = segments
        self.coverage = coverage
        self.bookmarks = bookmarks
        self.retainedAudio = retainedAudio
    }

    public init(id: UUID = UUID(), createdAt: Int64, origin: Origin, text: String) {
        let segProv: Provenance
        switch origin {
        case .note: segProv = .typed
        case .import: segProv = .imported
        case .transcript: segProv = .legacyReviewed
        case .listening, .dictaphone, .quickCapture: segProv = .localAsr
        }
        self.init(
            id: id,
            createdAt: createdAt,
            origin: origin,
            revision: 1,
            segments: [Segment(order: 0, text: text, provenance: segProv)]
        )
    }

    public var captureMode: CaptureMode? {
        if let cov = coverage { return cov.mode }
        switch origin {
        case .dictaphone: return .dictaphone
        case .listening: return .companion
        case .note, .import, .transcript, .quickCapture: return nil
        }
    }

    public func wallTimeAtSessionMs(_ offsetMs: Int64) -> Int64 {
        guard let cov = coverage else { return createdAt + offsetMs }
        var extraGapMs: Int64 = 0
        for b in cov.boundaries where b.reason != .stop {
            let bSessionMs = b.sample * 1000 / Int64(kSampleRate)
            if bSessionMs <= offsetMs, let resumed = b.resumedAt, resumed > b.at {
                extraGapMs += (resumed - b.at)
            }
        }
        return createdAt + offsetMs + extraGapMs
    }

    public func nearestSegment(for bookmark: Bookmark) -> Segment? {
        guard let idx = nearestSegmentIndex(for: bookmark.atMs) else { return nil }
        return segments[idx]
    }

    public var text: String {
        textAndScalarOffsets().text
    }

    public var sortedBookmarks: [Bookmark] {
        bookmarks.sorted { a, b in
            if a.atMs != b.atMs { return a.atMs < b.atMs }
            return a.createdAt < b.createdAt
        }
    }

    /// Concatenates segments in order and computes Unicode scalar ranges for each segment.
    public func textAndScalarOffsets() -> (text: String, ranges: [Range<Int>]) {
        if segments.isEmpty { return ("", []) }
        var out = ""
        var ranges: [Range<Int>] = []
        var cursor = 0
        for s in segments {
            if !out.isEmpty && !out.hasSuffix("\n") && !out.hasSuffix(" ") {
                out.append("\n")
                cursor += 1
            }
            let start = cursor
            out.append(s.text)
            let len = s.text.unicodeScalars.count
            cursor += len
            ranges.append(start..<(start + len))
        }
        return (out, ranges)
    }

    public func audioAvailability(for offsetMs: Int64, nowMs: Int64) -> AudioAvailability {
        if retainedAudio.isEmpty { return .none }
        let covering = retainedAudio.first { offsetMs >= $0.startMs && offsetMs <= $0.endMs }
            ?? retainedAudio.first { offsetMs < $0.startMs }
            ?? retainedAudio.last
        guard let chunk = covering else { return .none }
        return chunk.availability(at: nowMs)
    }

    public func nearestSegmentIndex(for offsetMs: Int64) -> Int? {
        guard !segments.isEmpty else { return nil }
        for (idx, seg) in segments.enumerated() {
            guard let s = seg.startMs else { continue }
            let e = seg.endMs ?? s
            let contains = e > s ? (offsetMs >= s && offsetMs < e) : (offsetMs == s)
            if contains {
                return idx
            }
        }
        var bestIdx: Int?
        var bestDist = Int64.max
        for (idx, seg) in segments.enumerated() {
            let s = seg.startMs ?? 0
            let e = seg.endMs ?? s
            let dist: Int64
            if offsetMs < s {
                dist = s - offsetMs
            } else if offsetMs >= e && e > s {
                dist = offsetMs - e + 1
            } else if offsetMs > e {
                dist = offsetMs - e
            } else {
                dist = 0
            }
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx ?? 0
    }
}

/// Unicode scalar helpers matching Kotlin codePointOffset semantics in spec/fixtures.
public enum UnicodeScalarSlice {
    public static func count(_ text: String) -> Int {
        text.unicodeScalars.count
    }

    public static func slice(_ text: String, startScalar: Int, endScalar: Int) -> String? {
        guard startScalar >= 0, endScalar >= startScalar else { return nil }
        let scalars = text.unicodeScalars
        guard endScalar <= scalars.count else { return nil }
        let sIdx = scalars.index(scalars.startIndex, offsetBy: startScalar)
        let eIdx = scalars.index(scalars.startIndex, offsetBy: endScalar)
        return String(scalars[sIdx..<eIdx])
    }

    public static func findScalarRange(in haystack: String, needle: String) -> Range<Int>? {
        guard !needle.isEmpty, let range = haystack.range(of: needle) else { return nil }
        let startScalar = haystack.unicodeScalars.distance(
            from: haystack.unicodeScalars.startIndex,
            to: range.lowerBound.samePosition(in: haystack.unicodeScalars) ?? haystack.unicodeScalars.startIndex
        )
        let len = needle.unicodeScalars.count
        return startScalar..<(startScalar + len)
    }
}

/// Layer 0 EvidenceSpan: points to exact Unicode scalar offsets in a specific segment & source revision.
public struct EvidenceSpan: Codable, Equatable, Hashable, Sendable {
    public var source: UUID
    public var revision: Int64
    public var segment: UUID
    public var from: Int
    public var until: Int

    public init(
        source: UUID,
        revision: Int64,
        segment: UUID,
        from: Int,
        until: Int
    ) {
        self.source = source
        self.revision = revision
        self.segment = segment
        self.from = from
        self.until = until
    }

    public func resolve(in src: Source) -> String? {
        guard src.id == source, src.revision == revision else { return nil }
        guard let seg = src.segments.first(where: { $0.id == segment }) else { return nil }
        guard until > from, from >= 0 else { return nil }
        return UnicodeScalarSlice.slice(seg.text, startScalar: from, endScalar: until)
    }
}
