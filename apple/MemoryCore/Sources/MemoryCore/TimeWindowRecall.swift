import Foundation

public struct PendingAudioItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String { "\(source.uuidString):\(sequence)" }
    public var source: UUID
    public var sequence: Int64
    public var startSample: Int64
    public var endSample: Int64
    public var samples: Int
    public var capturedAtMs: Int64
    public var bytes: Int64

    public init(
        source: UUID,
        sequence: Int64,
        startSample: Int64,
        endSample: Int64,
        samples: Int,
        capturedAtMs: Int64,
        bytes: Int64
    ) {
        self.source = source
        self.sequence = sequence
        self.startSample = startSample
        self.endSample = endSample
        self.samples = samples
        self.capturedAtMs = capturedAtMs
        self.bytes = bytes
    }
}

public enum TimeWindowKind: String, Codable, CaseIterable, Sendable {
    case today = "TODAY"
    case yesterday = "YESTERDAY"
    case last24Hours = "LAST_24_HOURS"
    case last7Days = "LAST_7_DAYS"
    case custom = "CUSTOM"

    public var label: String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .last24Hours: return "Last 24 hours"
        case .last7Days: return "Last 7 days"
        case .custom: return "Custom range"
        }
    }
}

public struct TimeWindowSpec: Equatable, Sendable {
    public var kind: TimeWindowKind
    public var timeZone: TimeZone
    public var customStartMs: Int64?
    public var customEndMs: Int64?
    public var selectedSourceIds: Set<UUID>?
    public var captureModes: Set<CaptureMode>?

    public init(
        kind: TimeWindowKind,
        timeZone: TimeZone,
        customStartMs: Int64? = nil,
        customEndMs: Int64? = nil,
        selectedSourceIds: Set<UUID>? = nil,
        captureModes: Set<CaptureMode>? = nil
    ) {
        self.kind = kind
        self.timeZone = timeZone
        self.customStartMs = customStartMs
        self.customEndMs = customEndMs
        self.selectedSourceIds = selectedSourceIds
        self.captureModes = captureModes
    }

    public func resolve(nowMs: Int64) -> ResolvedTimeWindow {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)

        let start: Int64
        let end: Int64
        switch kind {
        case .last24Hours:
            start = nowMs - 24 * 3_600_000
            end = nowMs
        case .last7Days:
            start = nowMs - 7 * 24 * 3_600_000
            end = nowMs
        case .today:
            let sod = cal.startOfDay(for: nowDate)
            let nextDay = cal.date(byAdding: .day, value: 1, to: sod) ?? sod.addingTimeInterval(86_400)
            start = Int64((sod.timeIntervalSince1970 * 1000.0).rounded())
            end = Int64((nextDay.timeIntervalSince1970 * 1000.0).rounded())
        case .yesterday:
            let todayStart = cal.startOfDay(for: nowDate)
            let yStart = cal.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart.addingTimeInterval(-86_400)
            start = Int64((yStart.timeIntervalSince1970 * 1000.0).rounded())
            end = Int64((todayStart.timeIntervalSince1970 * 1000.0).rounded())
        case .custom:
            let s = customStartMs ?? nowMs
            let e = max(s, customEndMs ?? nowMs)
            start = s
            end = e
        }
        return ResolvedTimeWindow(
            kind: kind,
            startMs: start,
            endMs: end,
            zoneId: timeZone.identifier,
            selectedSourceIds: selectedSourceIds,
            captureModes: captureModes
        )
    }
}

public struct ResolvedTimeWindow: Codable, Equatable, Sendable {
    public var kind: TimeWindowKind
    public var startMs: Int64
    public var endMs: Int64
    public var zoneId: String
    public var selectedSourceIds: Set<UUID>?
    public var captureModes: Set<CaptureMode>?

    public init(
        kind: TimeWindowKind,
        startMs: Int64,
        endMs: Int64,
        zoneId: String,
        selectedSourceIds: Set<UUID>? = nil,
        captureModes: Set<CaptureMode>? = nil
    ) {
        self.kind = kind
        self.startMs = startMs
        self.endMs = endMs
        self.zoneId = zoneId
        self.selectedSourceIds = selectedSourceIds
        self.captureModes = captureModes
    }

    public func overlaps(rangeStartMs: Int64, rangeEndMs: Int64) -> Bool {
        let effectiveEnd = max(rangeStartMs, rangeEndMs)
        let inHalfOpen = effectiveEnd >= startMs && rangeStartMs < endMs
        let atRightBoundary = (rangeStartMs == endMs) &&
            (kind == .last24Hours || kind == .last7Days || kind == .custom)
        return inHalfOpen || atRightBoundary
    }

    public func matchesSource(_ source: Source) -> Bool {
        if let selectedSourceIds, !selectedSourceIds.contains(source.id) {
            return false
        }
        if let captureModes {
            guard let mode = source.captureMode, captureModes.contains(mode) else {
                return false
            }
        }
        return true
    }
}

public struct CoverageSummary: Codable, Equatable, Sendable {
    public var window: ResolvedTimeWindow
    public var transcribedSpeechMs: Int64
    public var typedOrImportedCount: Int
    public var pendingSpeechMs: Int64
    public var pendingChunkCount: Int
    public var gatedSilenceMs: Int64
    public var interruptedGapMs: Int64
    public var interruptionReasons: [EndReason]

    public init(
        window: ResolvedTimeWindow,
        transcribedSpeechMs: Int64,
        typedOrImportedCount: Int,
        pendingSpeechMs: Int64,
        pendingChunkCount: Int,
        gatedSilenceMs: Int64,
        interruptedGapMs: Int64,
        interruptionReasons: [EndReason]
    ) {
        self.window = window
        self.transcribedSpeechMs = transcribedSpeechMs
        self.typedOrImportedCount = typedOrImportedCount
        self.pendingSpeechMs = pendingSpeechMs
        self.pendingChunkCount = pendingChunkCount
        self.gatedSilenceMs = gatedSilenceMs
        self.interruptedGapMs = interruptedGapMs
        self.interruptionReasons = interruptionReasons
    }

    public func bannerText() -> String {
        var parts: [String] = [
            "\(window.kind.label) (\(window.zoneId))",
            "Transcribed: \(transcribedSpeechMs / 1000)s"
        ]
        if typedOrImportedCount > 0 {
            parts.append("Notes/imports: \(typedOrImportedCount)")
        }
        if pendingSpeechMs > 0 || pendingChunkCount > 0 {
            parts.append("Pending ASR: \(max(1, pendingSpeechMs / 1000))s (\(pendingChunkCount) chunks waiting)")
        }
        if gatedSilenceMs > 0 {
            parts.append("Quiet gated: \(gatedSilenceMs / 1000)s")
        }
        if interruptedGapMs > 0 {
            parts.append("Paused/interrupted: \(interruptedGapMs / 1000)s")
        }
        return parts.joined(separator: " · ")
    }
}

public enum CoverageCalculator {
    private static func overlapMs(_ aStart: Int64, _ aEnd: Int64, _ bStart: Int64, _ bEnd: Int64) -> Int64 {
        let s = max(aStart, bStart)
        let e = min(max(aStart, aEnd), max(bStart, bEnd))
        return max(0, e - s)
    }

    public static func compute(
        window: ResolvedTimeWindow,
        sources: [Source],
        pendingItems: [PendingAudioItem]
    ) -> CoverageSummary {
        var transcribedMs: Int64 = 0
        var textCount = 0
        var silenceMs: Int64 = 0
        var interruptedMs: Int64 = 0
        var reasons: [EndReason] = []
        var seenReason = Set<EndReason>()

        for src in sources {
            guard window.matchesSource(src) else { continue }
            if src.captureMode == nil {
                if window.overlaps(rangeStartMs: src.createdAt, rangeEndMs: src.createdAt) {
                    textCount += 1
                }
                continue
            }
            for seg in src.segments {
                let wall = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
                if window.overlaps(rangeStartMs: wall.lowerBound, rangeEndMs: wall.upperBound) {
                    transcribedMs += overlapMs(wall.lowerBound, wall.upperBound, window.startMs, window.endMs)
                }
            }
            if let cov = src.coverage {
                let totalSessionMs = cov.sample * 1000 / Int64(kSampleRate)
                let sessionEndWall = src.wallTimeAtSessionMs(totalSessionMs)
                let activeOverlap = overlapMs(src.createdAt, sessionEndWall, window.startMs, window.endMs)
                var sourceInterruptedInWindow: Int64 = 0
                for b in cov.boundaries where b.reason != .stop {
                    let gapEnd = b.resumedAt ?? cov.lastAt
                    let gapOverlap = overlapMs(b.at, gapEnd, window.startMs, window.endMs)
                    if gapOverlap > 0 {
                        sourceInterruptedInWindow += gapOverlap
                        if seenReason.insert(b.reason).inserted {
                            reasons.append(b.reason)
                        }
                    }
                }
                interruptedMs += sourceInterruptedInWindow
                if src.captureMode == .companion && activeOverlap > 0 {
                    let totalSpeechMs = cov.speechSamples * 1000 / Int64(kSampleRate)
                    let totalSilenceMs = max(0, totalSessionMs - totalSpeechMs)
                    if totalSessionMs > 0 && totalSilenceMs > 0 {
                        let activeExcludingGaps = max(0, activeOverlap - sourceInterruptedInWindow)
                        let totalWallActive = max(totalSessionMs, activeExcludingGaps)
                        let scaled = Int64((Double(totalSilenceMs) * (Double(activeExcludingGaps) / Double(totalWallActive))).rounded())
                        silenceMs += scaled
                    }
                }
            }
        }

        var pendingMs: Int64 = 0
        var pendingChunks = 0
        for item in pendingItems {
            if let selected = window.selectedSourceIds, !selected.contains(item.source) {
                continue
            }
            let itemDurMs = Int64(item.samples) * 1000 / Int64(kSampleRate)
            let itemStart = item.capturedAtMs - itemDurMs
            if window.overlaps(rangeStartMs: itemStart, rangeEndMs: item.capturedAtMs) {
                pendingChunks += 1
                pendingMs += overlapMs(itemStart, item.capturedAtMs, window.startMs, window.endMs)
            }
        }

        return CoverageSummary(
            window: window,
            transcribedSpeechMs: transcribedMs,
            typedOrImportedCount: textCount,
            pendingSpeechMs: pendingMs,
            pendingChunkCount: pendingChunks,
            gatedSilenceMs: silenceMs,
            interruptedGapMs: interruptedMs,
            interruptionReasons: reasons
        )
    }
}

public enum QueryRoute: String, Codable, Sendable {
    case specific = "SPECIFIC"
    case broad = "BROAD"
}

public enum QuestionRouter {
    private static let broadPatterns: [String] = [
        "summarize", "summary", "recap", "overview", "digest",
        "what did i commit", "commitments", "action items", "open items",
        "unresolved", "undecided", "this week", "today's summary",
        "सारांश", "हफ़्ते", "सप्ताह"
    ]

    public static func route(_ question: String) -> QueryRoute {
        let q = question.lowercased()
        for pat in broadPatterns where q.contains(pat) {
            return .broad
        }
        return .specific
    }
}

public enum AbstentionReason: String, Codable, Sendable {
    case emptyWindow = "EMPTY_WINDOW"
    case pendingOnlyInWindow = "PENDING_ONLY_IN_WINDOW"
    case noMatchingEvidence = "NO_MATCHING_EVIDENCE"
}

public struct VerifiedCitation: Codable, Equatable, Sendable {
    public var span: EvidenceSpan
    public var resolvedQuote: String
    public var provenance: Provenance
    public var audioAvailability: AudioAvailability
    public var playFromMs: Int64?

    public init(
        span: EvidenceSpan,
        resolvedQuote: String,
        provenance: Provenance,
        audioAvailability: AudioAvailability,
        playFromMs: Int64?
    ) {
        self.span = span
        self.resolvedQuote = resolvedQuote
        self.provenance = provenance
        self.audioAvailability = audioAvailability
        self.playFromMs = playFromMs
    }
}

public struct AnswerClaim: Codable, Equatable, Sendable {
    public var kind: ClaimKind
    public var text: String
    public var owner: String?
    public var statedDue: String?
    public var citations: [VerifiedCitation]

    public init(
        kind: ClaimKind,
        text: String,
        owner: String? = nil,
        statedDue: String? = nil,
        citations: [VerifiedCitation]
    ) {
        self.kind = kind
        self.text = text
        self.owner = owner
        self.statedDue = statedDue
        self.citations = citations
    }
}

public struct TimeWindowAnswer: Codable, Equatable, Sendable {
    public var question: String
    public var route: QueryRoute
    public var coverage: CoverageSummary
    public var abstained: Bool
    public var abstentionReason: AbstentionReason?
    public var summaryText: String
    public var claims: [AnswerClaim]
    public var egressBadge: String
    public var producer: String

    public init(
        question: String,
        route: QueryRoute,
        coverage: CoverageSummary,
        abstained: Bool,
        abstentionReason: AbstentionReason? = nil,
        summaryText: String,
        claims: [AnswerClaim],
        egressBadge: String,
        producer: String
    ) {
        self.question = question
        self.route = route
        self.coverage = coverage
        self.abstained = abstained
        self.abstentionReason = abstentionReason
        self.summaryText = summaryText
        self.claims = claims
        self.egressBadge = egressBadge
        self.producer = producer
    }
}

public enum CitationVerifier {
    public static func verify(
        span: EvidenceSpan,
        sourcesById: [UUID: Source],
        window: ResolvedTimeWindow,
        nowMs: Int64
    ) -> VerifiedCitation? {
        guard let src = sourcesById[span.source], window.matchesSource(src) else { return nil }
        guard let quote = span.resolve(in: src),
              !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let seg = src.segments.first(where: { $0.id == span.segment }) else {
            return nil
        }
        let wallRange = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
        guard window.overlaps(rangeStartMs: wallRange.lowerBound, rangeEndMs: wallRange.upperBound) else {
            return nil
        }
        let offsetMs = seg.startMs ?? 0
        let avail = src.captureMode != nil ? src.audioAvailability(for: offsetMs, nowMs: nowMs) : .none
        let playMs: Int64? = (avail == .available) ? offsetMs : nil
        return VerifiedCitation(
            span: span,
            resolvedQuote: quote,
            provenance: seg.provenance,
            audioAvailability: avail,
            playFromMs: playMs
        )
    }
}
