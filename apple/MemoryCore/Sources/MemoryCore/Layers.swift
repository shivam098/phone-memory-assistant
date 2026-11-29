import CryptoKit
import Foundation

public let kDefaultEpisodeGapMs: Int64 = 5 * 60 * 1000

public enum EpisodeBoundaryReason: String, Codable, Sendable {
    case sessionStart = "SESSION_START"
    case quietGap = "QUIET_GAP"
    case pause = "PAUSE"
    case interruption = "INTERRUPTION"
    case stop = "STOP"
    case active = "ACTIVE"
    case singleSource = "SINGLE_SOURCE"
}

public struct Episode: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var sourceId: UUID
    public var revision: Int64
    public var index: Int
    public var startMs: Int64
    public var endMs: Int64
    public var startedAtWallMs: Int64
    public var localStartDay: String
    public var startReason: EpisodeBoundaryReason
    public var endReason: EpisodeBoundaryReason
    public var segmentIds: [UUID]

    public init(
        id: UUID,
        sourceId: UUID,
        revision: Int64,
        index: Int,
        startMs: Int64,
        endMs: Int64,
        startedAtWallMs: Int64,
        localStartDay: String,
        startReason: EpisodeBoundaryReason,
        endReason: EpisodeBoundaryReason,
        segmentIds: [UUID]
    ) {
        self.id = id
        self.sourceId = sourceId
        self.revision = revision
        self.index = index
        self.startMs = startMs
        self.endMs = endMs
        self.startedAtWallMs = startedAtWallMs
        self.localStartDay = localStartDay
        self.startReason = startReason
        self.endReason = endReason
        self.segmentIds = segmentIds
    }
}

public enum LocalDateFormatting {
    public static func localDayString(epochMs: Int64, timeZone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let date = Date(timeIntervalSince1970: Double(epochMs) / 1000.0)
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    public static func deterministicUUID(from seed: String) -> UUID {
        let digest = Array(Insecure.MD5.hash(data: Data(seed.utf8)))
        var bytes = digest
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

public func deriveEpisodes(
    source: Source,
    timeZone: TimeZone = .current,
    quietGapMs: Int64 = kDefaultEpisodeGapMs
) -> [Episode] {
    precondition(quietGapMs > 0, "Episode quiet-gap threshold must be positive")
    func dayOf(_ wallMs: Int64) -> String {
        LocalDateFormatting.localDayString(epochMs: wallMs, timeZone: timeZone)
    }
    func episodeId(_ idx: Int) -> UUID {
        LocalDateFormatting.deterministicUUID(from: "episode:\(source.id.uuidString.lowercased()):\(source.revision):\(idx)")
    }

    guard let mode = source.captureMode else {
        guard !source.segments.isEmpty else { return [] }
        return [
            Episode(
                id: episodeId(0),
                sourceId: source.id,
                revision: source.revision,
                index: 0,
                startMs: 0,
                endMs: 0,
                startedAtWallMs: source.createdAt,
                localStartDay: dayOf(source.createdAt),
                startReason: .singleSource,
                endReason: .singleSource,
                segmentIds: source.segments.map(\.id)
            )
        ]
    }

    let totalSessionMs = (source.coverage?.sample ?? 0) * 1000 / Int64(kSampleRate)
    let terminalReason: EpisodeBoundaryReason = {
        switch source.coverage?.phase {
        case .active: return .active
        case .paused:
            let last = source.coverage?.boundaries.last?.reason
            return last == .pause ? .pause : .interruption
        case .stopped, .none:
            return .stop
        }
    }()

    if mode == .dictaphone {
        let startMs = source.segments.compactMap(\.startMs).min() ?? 0
        let endMs = max(totalSessionMs, source.segments.compactMap(\.endMs).max() ?? 0)
        let wallStart = source.wallTimeAtSessionMs(startMs)
        return [
            Episode(
                id: episodeId(0),
                sourceId: source.id,
                revision: source.revision,
                index: 0,
                startMs: startMs,
                endMs: endMs,
                startedAtWallMs: wallStart,
                localStartDay: dayOf(wallStart),
                startReason: .sessionStart,
                endReason: terminalReason,
                segmentIds: source.segments.sorted(by: { $0.order < $1.order }).map(\.id)
            )
        ]
    }

    let ordered = source.segments.sorted { a, b in
        let sa = a.startMs ?? 0
        let sb = b.startMs ?? 0
        if sa != sb { return sa < sb }
        return a.order < b.order
    }
    guard let firstSeg = ordered.first else { return [] }

    struct CutPoint {
        var sessionMs: Int64
        var reason: EpisodeBoundaryReason
    }
    let cuts: [CutPoint] = (source.coverage?.boundaries ?? [])
        .filter { $0.reason != .stop }
        .map { b in
            CutPoint(
                sessionMs: b.sample * 1000 / Int64(kSampleRate),
                reason: b.reason == .pause ? .pause : .interruption
            )
        }
        .sorted { $0.sessionMs < $1.sessionMs }

    var result: [Episode] = []
    var group: [Segment] = [firstSeg]
    var groupStartReason: EpisodeBoundaryReason = .sessionStart

    for i in 1..<ordered.count {
        let prev = ordered[i - 1]
        let curr = ordered[i]
        let prevEnd = prev.endMs ?? prev.startMs ?? 0
        let currStart = curr.startMs ?? prevEnd
        let prevStart = prev.startMs ?? 0

        let cutBetween = cuts.last { $0.sessionMs > prevStart && $0.sessionMs <= currStart }
        let splitReason: EpisodeBoundaryReason?
        if let cutBetween {
            splitReason = cutBetween.reason
        } else if currStart - prevEnd > quietGapMs {
            splitReason = .quietGap
        } else {
            splitReason = nil
        }

        if let splitReason {
            let epIndex = result.count
            let sMs = group.first?.startMs ?? 0
            let lastSeg = group[group.count - 1]
            let eMs = lastSeg.endMs ?? lastSeg.startMs ?? sMs
            let wallStart = source.wallTimeAtSessionMs(sMs)
            result.append(
                Episode(
                    id: episodeId(epIndex),
                    sourceId: source.id,
                    revision: source.revision,
                    index: epIndex,
                    startMs: sMs,
                    endMs: eMs,
                    startedAtWallMs: wallStart,
                    localStartDay: dayOf(wallStart),
                    startReason: groupStartReason,
                    endReason: splitReason,
                    segmentIds: group.map(\.id)
                )
            )
            group = [curr]
            groupStartReason = splitReason
        } else {
            group.append(curr)
        }
    }

    let epIndex = result.count
    let sMs = group.first?.startMs ?? 0
    let lastSeg = group[group.count - 1]
    let eMs = max(lastSeg.endMs ?? lastSeg.startMs ?? sMs, result.isEmpty ? totalSessionMs : 0)
    let wallStart = source.wallTimeAtSessionMs(sMs)
    result.append(
        Episode(
            id: episodeId(epIndex),
            sourceId: source.id,
            revision: source.revision,
            index: epIndex,
            startMs: sMs,
            endMs: eMs,
            startedAtWallMs: wallStart,
            localStartDay: dayOf(wallStart),
            startReason: groupStartReason,
            endReason: terminalReason,
            segmentIds: group.map(\.id)
        )
    )
    return result
}

public enum ClaimKind: String, Codable, Sendable {
    case statedFact = "STATED_FACT"
    case userCorrection = "USER_CORRECTION"
    case inference = "INFERENCE"
    case conflict = "CONFLICT"
    case unknown = "UNKNOWN"

    public var label: String {
        switch self {
        case .statedFact: return "Stated"
        case .userCorrection: return "User correction"
        case .inference: return "Inference"
        case .conflict: return "Conflicting statements"
        case .unknown: return "Unstated / unknown"
        }
    }
}

public struct EpisodeTopic: Codable, Equatable, Sendable {
    public var label: String
    public var span: EvidenceSpan

    public init(label: String, span: EvidenceSpan) {
        self.label = label
        self.span = span
    }
}

public struct EpisodeClaim: Codable, Equatable, Sendable {
    public var kind: ClaimKind
    public var statement: String
    public var spans: [EvidenceSpan]

    public init(kind: ClaimKind, statement: String, spans: [EvidenceSpan]) {
        self.kind = kind
        self.statement = statement
        self.spans = spans
    }
}

public struct EpisodeCommitment: Codable, Equatable, Sendable {
    public var task: String
    public var owner: String?
    public var statedDue: String?
    public var capturedAtMs: Int64
    public var span: EvidenceSpan

    public init(
        task: String,
        owner: String?,
        statedDue: String?,
        capturedAtMs: Int64,
        span: EvidenceSpan
    ) {
        self.task = task
        self.owner = owner
        self.statedDue = statedDue
        self.capturedAtMs = capturedAtMs
        self.span = span
    }
}

public struct EpisodeNumberEntity: Codable, Equatable, Sendable {
    public var expression: String
    public var context: String
    public var span: EvidenceSpan

    public init(expression: String, context: String, span: EvidenceSpan) {
        self.expression = expression
        self.context = context
        self.span = span
    }
}

public struct EpisodeCard: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID { episodeId }
    public var episodeId: UUID
    public var sourceId: UUID
    public var revision: Int64
    public var startMs: Int64
    public var endMs: Int64
    public var startedAtWallMs: Int64
    public var localStartDay: String
    public var producer: String
    public var egressBadge: String
    public var topics: [EpisodeTopic]
    public var keyPoints: [EpisodeClaim]
    public var commitments: [EpisodeCommitment]
    public var numbersAndDates: [EpisodeNumberEntity]
    public var openQuestions: [EpisodeClaim]

    public init(
        episodeId: UUID,
        sourceId: UUID,
        revision: Int64,
        startMs: Int64,
        endMs: Int64,
        startedAtWallMs: Int64,
        localStartDay: String,
        producer: String,
        egressBadge: String,
        topics: [EpisodeTopic],
        keyPoints: [EpisodeClaim],
        commitments: [EpisodeCommitment],
        numbersAndDates: [EpisodeNumberEntity],
        openQuestions: [EpisodeClaim]
    ) {
        self.episodeId = episodeId
        self.sourceId = sourceId
        self.revision = revision
        self.startMs = startMs
        self.endMs = endMs
        self.startedAtWallMs = startedAtWallMs
        self.localStartDay = localStartDay
        self.producer = producer
        self.egressBadge = egressBadge
        self.topics = topics
        self.keyPoints = keyPoints
        self.commitments = commitments
        self.numbersAndDates = numbersAndDates
        self.openQuestions = openQuestions
    }

    public var isEmpty: Bool {
        topics.isEmpty && keyPoints.isEmpty && commitments.isEmpty &&
            numbersAndDates.isEmpty && openQuestions.isEmpty
    }
}

public struct DailyDigest: Codable, Equatable, Sendable {
    public var localDay: String
    public var zoneId: String
    public var sourceStateSignature: String
    public var producer: String
    public var egressBadge: String
    public var recapClaims: [EpisodeClaim]
    public var commitments: [EpisodeCommitment]
    public var unresolvedItems: [EpisodeClaim]

    public init(
        localDay: String,
        zoneId: String,
        sourceStateSignature: String,
        producer: String,
        egressBadge: String,
        recapClaims: [EpisodeClaim],
        commitments: [EpisodeCommitment],
        unresolvedItems: [EpisodeClaim]
    ) {
        self.localDay = localDay
        self.zoneId = zoneId
        self.sourceStateSignature = sourceStateSignature
        self.producer = producer
        self.egressBadge = egressBadge
        self.recapClaims = recapClaims
        self.commitments = commitments
        self.unresolvedItems = unresolvedItems
    }

    public var isEmpty: Bool {
        recapClaims.isEmpty && commitments.isEmpty && unresolvedItems.isEmpty
    }
}

public enum LayerValidation {
    public static func segmentLocalDay(source: Source, segment: Segment, timeZone: TimeZone) -> String {
        let wallMs: Int64
        if source.captureMode != nil, let sMs = segment.startMs {
            wallMs = source.wallTimeAtSessionMs(sMs)
        } else {
            wallMs = source.createdAt
        }
        return LocalDateFormatting.localDayString(epochMs: wallMs, timeZone: timeZone)
    }

    public static func segmentWallRangeMs(source: Source, segment: Segment) -> ClosedRange<Int64> {
        if source.captureMode != nil, let sMs = segment.startMs {
            let start = source.wallTimeAtSessionMs(sMs)
            let end = source.wallTimeAtSessionMs(segment.endMs ?? sMs)
            return start...max(start, end)
        } else {
            return source.createdAt...source.createdAt
        }
    }

    public static func isValidEpisodeSpan(_ span: EvidenceSpan, source: Source, allowedSegments: Set<UUID>) -> Bool {
        guard span.source == source.id, span.revision == source.revision else { return false }
        guard allowedSegments.contains(span.segment) else { return false }
        guard let resolved = span.resolve(in: source) else { return false }
        return !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func validateEpisodeCard(_ card: EpisodeCard, episode: Episode, source: Source) -> EpisodeCard? {
        guard card.episodeId == episode.id,
              card.sourceId == source.id,
              card.revision == source.revision else {
            return nil
        }
        let allowed = Set(episode.segmentIds)
        func adjustKind(_ kind: ClaimKind, spans: [EvidenceSpan]) -> ClaimKind {
            let anyCorrected = spans.contains { sp in
                source.segments.first(where: { $0.id == sp.segment })?.provenance == .userCorrected
            }
            return (anyCorrected && kind == .statedFact) ? .userCorrection : kind
        }
        let topics = card.topics.filter { isValidEpisodeSpan($0.span, source: source, allowedSegments: allowed) }
        let keyPoints = card.keyPoints.filter {
            !$0.spans.isEmpty && $0.spans.allSatisfy { isValidEpisodeSpan($0, source: source, allowedSegments: allowed) }
        }.map { EpisodeClaim(kind: adjustKind($0.kind, spans: $0.spans), statement: $0.statement, spans: $0.spans) }
        let commitments = card.commitments.filter { isValidEpisodeSpan($0.span, source: source, allowedSegments: allowed) }
        let numbers = card.numbersAndDates.filter { isValidEpisodeSpan($0.span, source: source, allowedSegments: allowed) }
        let openQuestions = card.openQuestions.filter {
            !$0.spans.isEmpty && $0.spans.allSatisfy { isValidEpisodeSpan($0, source: source, allowedSegments: allowed) }
        }
        return EpisodeCard(
            episodeId: card.episodeId,
            sourceId: card.sourceId,
            revision: card.revision,
            startMs: card.startMs,
            endMs: card.endMs,
            startedAtWallMs: card.startedAtWallMs,
            localStartDay: card.localStartDay,
            producer: card.producer,
            egressBadge: card.egressBadge,
            topics: topics,
            keyPoints: keyPoints,
            commitments: commitments,
            numbersAndDates: numbers,
            openQuestions: openQuestions
        )
    }

    public static func validateDailyDigest(_ digest: DailyDigest, sourcesById: [UUID: Source]) -> DailyDigest? {
        let tz = TimeZone(identifier: digest.zoneId) ?? .gmt
        func validSpan(_ sp: EvidenceSpan) -> Bool {
            guard let src = sourcesById[sp.source], src.revision == sp.revision else { return false }
            guard let seg = src.segments.first(where: { $0.id == sp.segment }) else { return false }
            guard segmentLocalDay(source: src, segment: seg, timeZone: tz) == digest.localDay else { return false }
            guard let text = sp.resolve(in: src) else { return false }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let recaps = digest.recapClaims.filter { !$0.spans.isEmpty && $0.spans.allSatisfy(validSpan) }
        let comms = digest.commitments.filter { validSpan($0.span) }
        let unres = digest.unresolvedItems.filter { !$0.spans.isEmpty && $0.spans.allSatisfy(validSpan) }
        return DailyDigest(
            localDay: digest.localDay,
            zoneId: digest.zoneId,
            sourceStateSignature: digest.sourceStateSignature,
            producer: digest.producer,
            egressBadge: digest.egressBadge,
            recapClaims: recaps,
            commitments: comms,
            unresolvedItems: unres
        )
    }

    public static func digestStateSignature(localDay: String, timeZone: TimeZone, sources: [Source]) -> String {
        var parts: [String] = []
        for src in sources.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let matching = src.segments.filter { segmentLocalDay(source: src, segment: $0, timeZone: timeZone) == localDay }
            if !matching.isEmpty {
                parts.append("\(src.id.uuidString):\(src.revision):\(matching.count)")
            }
        }
        return parts.joined(separator: "|")
    }
}
