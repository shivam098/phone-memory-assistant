import Foundation

public enum CapabilityKind: String, Codable, CaseIterable, Sendable {
    case speechAsr = "SPEECH_ASR"
    case episodeAndDigest = "EPISODE_AND_DIGEST"
    case questionAnswering = "QUESTION_ANSWERING"

    public var label: String {
        switch self {
        case .speechAsr: return "Speech transcription"
        case .episodeAndDigest: return "Episode & Daily Digest"
        case .questionAnswering: return "Question answering"
        }
    }
}

public enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case local = "LOCAL"
    case cloud = "CLOUD"

    public var label: String {
        switch self {
        case .local: return "On device"
        case .cloud: return "Cloud (BYOK)"
        }
    }
}

public enum CredentialClass: String, Codable, Sendable {
    case vaultCloud = "VAULT_CLOUD"
    case pendingCloudAsr = "PENDING_CLOUD_ASR"
}

public enum CloudRequestKind: String, Codable, Sendable {
    case question = "QUESTION"
    case episodeCard = "EPISODE_CARD"
    case dailyDigest = "DAILY_DIGEST"
    case cloudAsr = "CLOUD_ASR"
}

public enum ProviderErrorCode: String, Codable, Sendable {
    case blockedByOfflineOnly = "BLOCKED_BY_OFFLINE_ONLY"
    case localModelUnavailable = "LOCAL_MODEL_UNAVAILABLE"
    case missingCloudConfig = "MISSING_CLOUD_CONFIG"
    case missingCredential = "MISSING_CREDENTIAL"
    case lockedVaultCredentialForbidden = "LOCKED_VAULT_CREDENTIAL_FORBIDDEN"
    case insecureEndpoint = "INSECURE_ENDPOINT"
    case networkOrHttpError = "NETWORK_OR_HTTP_ERROR"
    case invalidProviderOutput = "INVALID_PROVIDER_OUTPUT"
    case consentRequired = "CONSENT_REQUIRED"
}

public struct ProviderFailure: Error, Equatable, Sendable {
    public var code: ProviderErrorCode
    public var message: String
    public var canOfferExplicitLocalAction: Bool

    public init(code: ProviderErrorCode, message: String, canOfferExplicitLocalAction: Bool = false) {
        self.code = code
        self.message = message
        self.canOfferExplicitLocalAction = canOfferExplicitLocalAction
    }
}

public enum ProviderOutcome<T: Sendable>: Sendable {
    case success(value: T, egressBadge: String, producer: String)
    case failure(ProviderFailure)

    public var valueOrNil: T? {
        if case .success(let val, _, _) = self { return val }
        return nil
    }

    public var errorOrNil: ProviderFailure? {
        if case .failure(let err) = self { return err }
        return nil
    }
}

public struct CloudEndpointConfig: Codable, Equatable, Sendable {
    public var endpointUrl: String
    public var modelId: String
    public var credentialKeyId: String

    public init(endpointUrl: String, modelId: String, credentialKeyId: String) {
        self.endpointUrl = endpointUrl
        self.modelId = modelId
        self.credentialKeyId = credentialKeyId
    }

    public var destinationLabel: String {
        guard let url = URL(string: endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty else {
            return "unconfigured"
        }
        return "\(host) (\(modelId))"
    }

    var requestURL: URL? {
        guard let url = URL(string: endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        return url
    }
}

/// Frozen at Start (including split episodes), or explicitly chosen for one queued item.
/// A generation prevents disable/re-enable at the same endpoint from reviving old grants.
public enum AudioProcessingRoute: Codable, Equatable, Sendable {
    case local, held, mode(UUID), recording(id: UUID, generation: UUID, approval: UUID)

    var recordingID: UUID? {
        if case .recording(let id, _, _) = self { return id }
        return nil
    }
}

public struct ProviderSettings: Codable, Equatable, Sendable {
    public var offlineOnly: Bool
    public var selections: [CapabilityKind: ProviderKind]
    public var cloudConfigs: [CapabilityKind: CloudEndpointConfig]
    public var allowLockedCloudAsr: Bool
    var consentVersion: Int? = 1
    var modeGrants: [CaptureMode: UUID]?
    var recordingGeneration: UUID?

    public func captureRoute(for mode: CaptureMode) -> AudioProcessingRoute {
        modeGrants?[mode].map(AudioProcessingRoute.mode) ?? .local
    }

    func permits(_ route: AudioProcessingRoute, mode: CaptureMode, recordingID: UUID?) -> Bool {
        guard !offlineOnly else { return false }
        switch route {
        case .mode(let token): return modeGrants?[mode] == token
        case let .recording(id, generation, _): return id == recordingID && recordingGeneration == generation
        case .local, .held: return false
        }
    }

    public init(
        offlineOnly: Bool = true,
        selections: [CapabilityKind: ProviderKind] = [
            .speechAsr: .local,
            .episodeAndDigest: .local,
            .questionAnswering: .local
        ],
        cloudConfigs: [CapabilityKind: CloudEndpointConfig] = [:],
        allowLockedCloudAsr: Bool = false
    ) {
        self.offlineOnly = offlineOnly
        self.selections = selections
        self.cloudConfigs = cloudConfigs
        self.allowLockedCloudAsr = allowLockedCloudAsr
    }

    public func provider(for capability: CapabilityKind) -> ProviderKind {
        selections[capability] ?? .local
    }
}

public protocol CloudCredentialStore: Sendable {
    func getApiKey(credentialKeyId: String, credentialClass: CredentialClass, deviceUnlocked: Bool) -> String?
    func putApiKey(credentialKeyId: String, credentialClass: CredentialClass, apiKey: String) throws
    func removeApiKey(credentialKeyId: String, credentialClass: CredentialClass) throws
}

public final class InMemoryCredentialStore: CloudCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func getApiKey(credentialKeyId: String, credentialClass: CredentialClass, deviceUnlocked: Bool) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if credentialClass == .vaultCloud && !deviceUnlocked { return nil }
        guard let d = storage["\(credentialKeyId)::\(credentialClass.rawValue)"] else { return nil }
        return String(data: d, encoding: .utf8)
    }

    public func putApiKey(credentialKeyId: String, credentialClass: CredentialClass, apiKey: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage["\(credentialKeyId)::\(credentialClass.rawValue)"] = Data(apiKey.utf8)
    }

    public func removeApiKey(credentialKeyId: String, credentialClass: CredentialClass) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: "\(credentialKeyId)::\(credentialClass.rawValue)")
    }
}

/// Keychain-backed BYOK credential store using Data Protection Keychain (`WhenUnlockedThisDeviceOnly` vs `AfterFirstUnlockThisDeviceOnly`).
public final class AppleKeychainCredentialStore: CloudCredentialStore, Sendable {
    private let keyStore: AppleKeychainStore

    public init(service: String = "dev.phonememory.apple.byok") {
        self.keyStore = AppleKeychainStore(service: service)
    }

    private func tier(for cls: CredentialClass) -> KeyProtectionTier {
        switch cls {
        case .vaultCloud: return .vaultUnlockedOnly
        case .pendingCloudAsr: return .pendingAfterFirstUnlock
        }
    }

    public func getApiKey(credentialKeyId: String, credentialClass: CredentialClass, deviceUnlocked: Bool) -> String? {
        if credentialClass == .vaultCloud && !deviceUnlocked { return nil }
        guard let data = try? keyStore.loadKey(account: credentialKeyId, tier: tier(for: credentialClass)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func putApiKey(credentialKeyId: String, credentialClass: CredentialClass, apiKey: String) throws {
        try keyStore.saveKey(Data(apiKey.utf8), account: credentialKeyId, tier: tier(for: credentialClass))
    }

    public func removeApiKey(credentialKeyId: String, credentialClass: CredentialClass) throws {
        try keyStore.deleteKey(account: credentialKeyId, tier: tier(for: credentialClass))
    }
}

public enum EgressBadges {
    public static let offline = "Offline"

    public static func cloudSnippets(count: Int, destination: String) -> String {
        "Cloud · \(count) \(count == 1 ? "snippet" : "snippets") · \(destination)"
    }

    public static func cloudAudio(durationSeconds: Int64, destination: String) -> String {
        "Cloud · audio (\(max(1, durationSeconds))s) · \(destination)"
    }
}

public struct MinimizedSnippetRef: Sendable {
    public var opaqueId: String
    public var sourceId: UUID
    public var revision: Int64
    public var segmentId: UUID
    public var relativeTime: String
    public var text: String
}

public struct BuiltCloudPayload: Sendable {
    public var requestKind: CloudRequestKind
    public var jsonBody: String
    public var snippetLookup: [String: MinimizedSnippetRef]
    public var snippetCount: Int
}

public enum CloudPayloadBuilder {
    private static func makeSnippets(_ items: [(Source, Segment)]) -> ([[String: Any]], [String: MinimizedSnippetRef]) {
        var list: [[String: Any]] = []
        var lookup: [String: MinimizedSnippetRef] = [:]
        for (idx, pair) in items.enumerated() {
            let opaque = "s\(idx + 1)"
            let relMs = pair.1.startMs ?? 0
            let relStr = "+\(relMs / 1000)s"
            list.append([
                "opaqueId": opaque,
                "relativeTime": relStr,
                "text": pair.1.text
            ])
            lookup[opaque] = MinimizedSnippetRef(
                opaqueId: opaque,
                sourceId: pair.0.id,
                revision: pair.0.revision,
                segmentId: pair.1.id,
                relativeTime: relStr,
                text: pair.1.text
            )
        }
        return (list, lookup)
    }

    private static func encodeJsonObject(_ dict: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func forQuestion(_ question: String, items: [(Source, Segment)]) -> BuiltCloudPayload {
        let (snips, lookup) = makeSnippets(items)
        let body = encodeJsonObject([
            "requestKind": CloudRequestKind.question.rawValue,
            "question": question,
            "snippets": snips
        ])
        return BuiltCloudPayload(requestKind: .question, jsonBody: body, snippetLookup: lookup, snippetCount: snips.count)
    }

    public static func forEpisodeCard(items: [(Source, Segment)]) -> BuiltCloudPayload {
        let (snips, lookup) = makeSnippets(items)
        let body = encodeJsonObject([
            "requestKind": CloudRequestKind.episodeCard.rawValue,
            "snippets": snips
        ])
        return BuiltCloudPayload(requestKind: .episodeCard, jsonBody: body, snippetLookup: lookup, snippetCount: snips.count)
    }

    public static func forDailyDigest(localDay: String, items: [(Source, Segment)]) -> BuiltCloudPayload {
        let (snips, lookup) = makeSnippets(items)
        let body = encodeJsonObject([
            "requestKind": CloudRequestKind.dailyDigest.rawValue,
            "localDay": localDay,
            "snippets": snips
        ])
        return BuiltCloudPayload(requestKind: .dailyDigest, jsonBody: body, snippetLookup: lookup, snippetCount: snips.count)
    }

    public static func forCloudAsrMetadata(codec: String, sampleRate: Int, durationSeconds: Int64, languageHint: String = "hi-en") -> String {
        encodeJsonObject([
            "requestKind": CloudRequestKind.cloudAsr.rawValue,
            "codec": codec,
            "sampleRate": sampleRate,
            "durationSeconds": max(1, durationSeconds),
            "languageHint": languageHint
        ])
    }
}

/// Deterministic extractive local memory provider guaranteeing grounded EvidenceSpans without hallucinated owners/dates.
public final class LocalMemoryProvider: @unchecked Sendable {
    public let producerId: String
    public var isModelAvailable: Bool

    public init(producerId: String = "local-extractive-v1", isModelAvailable: Bool = true) {
        self.producerId = producerId
        self.isModelAvailable = isModelAvailable
    }

    public func buildEpisodeCard(episode: Episode, source: Source) -> ProviderOutcome<EpisodeCard> {
        guard isModelAvailable else {
            return .failure(ProviderFailure(code: .localModelUnavailable, message: "Local language model is not installed."))
        }
        let segs = episode.segmentIds.compactMap { id in source.segments.first(where: { $0.id == id }) }
        var topics: [EpisodeTopic] = []
        var keyPoints: [EpisodeClaim] = []
        var commitments: [EpisodeCommitment] = []
        var numbers: [EpisodeNumberEntity] = []
        var openQuestions: [EpisodeClaim] = []

        for seg in segs {
            let fullSpan = EvidenceSpan(
                source: source.id,
                revision: source.revision,
                segment: seg.id,
                from: 0,
                until: UnicodeScalarSlice.count(seg.text)
            )
            guard fullSpan.until > 0 else { continue }
            let claimKind: ClaimKind = seg.provenance == .userCorrected ? .userCorrection : .statedFact

            let clauses = splitClauses(seg.text)
            for clause in clauses {
                guard let range = UnicodeScalarSlice.findScalarRange(in: seg.text, needle: clause) else { continue }
                let sp = EvidenceSpan(
                    source: source.id,
                    revision: source.revision,
                    segment: seg.id,
                    from: range.lowerBound,
                    until: range.upperBound
                )
                if isUndecidedOrQuestion(clause) {
                    openQuestions.append(EpisodeClaim(kind: .unknown, statement: clause, spans: [sp]))
                } else {
                    keyPoints.append(EpisodeClaim(kind: claimKind, statement: clause, spans: [sp]))
                }
                if let comm = extractCommitment(clause: clause, span: sp, source: source, segment: seg) {
                    commitments.append(comm)
                }
            }

            if topics.count < 4, let label = extractTopicLabel(seg.text) {
                topics.append(EpisodeTopic(label: label, span: fullSpan))
            }
            for numExpr in extractNumbersAndDays(seg.text) {
                if let nr = UnicodeScalarSlice.findScalarRange(in: seg.text, needle: numExpr) {
                    let nsp = EvidenceSpan(
                        source: source.id,
                        revision: source.revision,
                        segment: seg.id,
                        from: nr.lowerBound,
                        until: nr.upperBound
                    )
                    numbers.append(EpisodeNumberEntity(expression: numExpr, context: seg.text, span: nsp))
                }
            }
        }

        let card = EpisodeCard(
            episodeId: episode.id,
            sourceId: source.id,
            revision: source.revision,
            startMs: episode.startMs,
            endMs: episode.endMs,
            startedAtWallMs: episode.startedAtWallMs,
            localStartDay: episode.localStartDay,
            producer: producerId,
            egressBadge: EgressBadges.offline,
            topics: topics,
            keyPoints: keyPoints,
            commitments: commitments,
            numbersAndDates: numbers,
            openQuestions: openQuestions
        )
        return .success(value: card, egressBadge: EgressBadges.offline, producer: producerId)
    }

    public func buildDailyDigest(localDay: String, timeZone: TimeZone, sources: [Source]) -> ProviderOutcome<DailyDigest> {
        guard isModelAvailable else {
            return .failure(ProviderFailure(code: .localModelUnavailable, message: "Local language model is not installed."))
        }
        let sig = LayerValidation.digestStateSignature(localDay: localDay, timeZone: timeZone, sources: sources)
        var recaps: [EpisodeClaim] = []
        var commitments: [EpisodeCommitment] = []
        var unresolved: [EpisodeClaim] = []

        for src in sources.sorted(by: { $0.createdAt < $1.createdAt }) {
            for seg in src.segments.sorted(by: { $0.order < $1.order }) {
                guard LayerValidation.segmentLocalDay(source: src, segment: seg, timeZone: timeZone) == localDay else {
                    continue
                }
                let kind: ClaimKind = seg.provenance == .userCorrected ? .userCorrection : .statedFact
                for clause in splitClauses(seg.text) {
                    guard let r = UnicodeScalarSlice.findScalarRange(in: seg.text, needle: clause) else { continue }
                    let sp = EvidenceSpan(source: src.id, revision: src.revision, segment: seg.id, from: r.lowerBound, until: r.upperBound)
                    if isUndecidedOrQuestion(clause) {
                        unresolved.append(EpisodeClaim(kind: .unknown, statement: clause, spans: [sp]))
                    } else {
                        recaps.append(EpisodeClaim(kind: kind, statement: clause, spans: [sp]))
                    }
                    if let comm = extractCommitment(clause: clause, span: sp, source: src, segment: seg) {
                        commitments.append(comm)
                    }
                }
            }
        }

        let digest = DailyDigest(
            localDay: localDay,
            zoneId: timeZone.identifier,
            sourceStateSignature: sig,
            producer: producerId,
            egressBadge: EgressBadges.offline,
            recapClaims: recaps,
            commitments: commitments,
            unresolvedItems: unresolved
        )
        return .success(value: digest, egressBadge: EgressBadges.offline, producer: producerId)
    }

    public func answerQuestion(
        question: String,
        route: QueryRoute,
        window: ResolvedTimeWindow,
        coverage: CoverageSummary,
        hits: [RecallHit],
        sourcesById: [UUID: Source],
        nowMs: Int64
    ) -> ProviderOutcome<TimeWindowAnswer> {
        guard isModelAvailable else {
            return .failure(ProviderFailure(code: .localModelUnavailable, message: "Local language model is not installed."))
        }

        let windowSources = sourcesById.values.filter { src in
            guard window.matchesSource(src) else { return false }
            if src.captureMode == nil {
                return window.overlaps(rangeStartMs: src.createdAt, rangeEndMs: src.createdAt)
            }
            return src.segments.contains { seg in
                let wr = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
                return window.overlaps(rangeStartMs: wr.lowerBound, rangeEndMs: wr.upperBound)
            }
        }

        if windowSources.isEmpty {
            let reason: AbstentionReason = coverage.pendingChunkCount > 0 ? .pendingOnlyInWindow : .emptyWindow
            let msg = reason == .pendingOnlyInWindow
                ? "Audio in this window is still waiting for transcription."
                : "No captured memories or notes fall in \(window.kind.label)."
            return .success(
                value: TimeWindowAnswer(
                    question: question,
                    route: route,
                    coverage: coverage,
                    abstained: true,
                    abstentionReason: reason,
                    summaryText: msg,
                    claims: [],
                    egressBadge: EgressBadges.offline,
                    producer: producerId
                ),
                egressBadge: EgressBadges.offline,
                producer: producerId
            )
        }

        var claims: [AnswerClaim] = []

        if route == .broad {
            let askCommitmentsOnly = question.lowercased().contains("commit")
            for src in windowSources.sorted(by: { $0.createdAt < $1.createdAt }) {
                for seg in src.segments.sorted(by: { $0.order < $1.order }) {
                    let wr = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
                    guard window.overlaps(rangeStartMs: wr.lowerBound, rangeEndMs: wr.upperBound) else { continue }
                    for clause in splitClauses(seg.text) {
                        guard let r = UnicodeScalarSlice.findScalarRange(in: seg.text, needle: clause) else { continue }
                        let sp = EvidenceSpan(source: src.id, revision: src.revision, segment: seg.id, from: r.lowerBound, until: r.upperBound)
                        guard let cit = CitationVerifier.verify(span: sp, sourcesById: sourcesById, window: window, nowMs: nowMs) else {
                            continue
                        }
                        if askCommitmentsOnly {
                            if let comm = extractCommitment(clause: clause, span: sp, source: src, segment: seg) {
                                claims.append(
                                    AnswerClaim(
                                        kind: seg.provenance == .userCorrected ? .userCorrection : .statedFact,
                                        text: comm.task,
                                        owner: comm.owner,
                                        statedDue: comm.statedDue,
                                        citations: [cit]
                                    )
                                )
                            }
                        } else {
                            let kind: ClaimKind = isUndecidedOrQuestion(clause)
                                ? .unknown
                                : (seg.provenance == .userCorrected ? .userCorrection : .statedFact)
                            let comm = extractCommitment(clause: clause, span: sp, source: src, segment: seg)
                            claims.append(
                                AnswerClaim(
                                    kind: kind,
                                    text: clause,
                                    owner: comm?.owner,
                                    statedDue: comm?.statedDue,
                                    citations: [cit]
                                )
                            )
                        }
                    }
                }
            }
        } else {
            for hit in hits.prefix(3) {
                guard let src = sourcesById[hit.sourceId],
                      let seg = src.segments.first(where: { $0.id == hit.segmentId }) else {
                    continue
                }
                for clause in splitClauses(seg.text) {
                    guard let r = UnicodeScalarSlice.findScalarRange(in: seg.text, needle: clause) else { continue }
                    let sp = EvidenceSpan(source: src.id, revision: src.revision, segment: seg.id, from: r.lowerBound, until: r.upperBound)
                    guard let cit = CitationVerifier.verify(span: sp, sourcesById: sourcesById, window: window, nowMs: nowMs) else {
                        continue
                    }
                    let kind: ClaimKind = isUndecidedOrQuestion(clause)
                        ? .unknown
                        : (seg.provenance == .userCorrected ? .userCorrection : .statedFact)
                    let comm = extractCommitment(clause: clause, span: sp, source: src, segment: seg)
                    claims.append(
                        AnswerClaim(
                            kind: kind,
                            text: clause,
                            owner: comm?.owner,
                            statedDue: comm?.statedDue,
                            citations: [cit]
                        )
                    )
                }
            }
        }

        if claims.isEmpty {
            return .success(
                value: TimeWindowAnswer(
                    question: question,
                    route: route,
                    coverage: coverage,
                    abstained: true,
                    abstentionReason: .noMatchingEvidence,
                    summaryText: "Insufficient evidence in \(window.kind.label) to answer this question.",
                    claims: [],
                    egressBadge: EgressBadges.offline,
                    producer: producerId
                ),
                egressBadge: EgressBadges.offline,
                producer: producerId
            )
        }

        let summary = claims.map(\.text).joined(separator: " ")
        return .success(
            value: TimeWindowAnswer(
                question: question,
                route: route,
                coverage: coverage,
                abstained: false,
                abstentionReason: nil,
                summaryText: summary,
                claims: claims,
                egressBadge: EgressBadges.offline,
                producer: producerId
            ),
            egressBadge: EgressBadges.offline,
            producer: producerId
        )
    }

    private func splitClauses(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if ch == "." || ch == "।" || ch == "?" || ch == "!" || ch == "\n" {
                let trimmed = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { out.append(trimmed) }
                cur = ""
            }
        }
        let rem = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rem.isEmpty { out.append(rem) }
        return out
    }

    private func isUndecidedOrQuestion(_ clause: String) -> Bool {
        let norm = HinglishNormalizer.searchKeyTokens(clause)
        if clause.contains("?") { return true }
        if norm.contains("tay") && norm.contains("nahi") { return true }
        let lower = clause.lowercased()
        return lower.contains("not decided") || lower.contains("tbd") || lower.contains("undecided")
    }

    private func extractCommitment(clause: String, span: EvidenceSpan, source: Source, segment: Segment) -> EpisodeCommitment? {
        if isUndecidedOrQuestion(clause) { return nil }
        let lower = clause.lowercased()
        let norm = HinglishNormalizer.searchKeyTokens(clause)
        let isCommitment = lower.contains("i will ") || lower.contains("we will ") ||
            lower.contains("need to ") || lower.contains("must ") ||
            (norm.contains("lana") && norm.contains("hai")) ||
            norm.contains("bhejunga") || norm.contains("bhejna")
        guard isCommitment else { return nil }

        // Per Spec 0.5: "I will..." in single-stream capture does NOT invent a named speaker unless explicitly stated.
        var explicitOwner: String? = nil
        let words = clause.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        if words.count >= 2 && words[1].lowercased() == "will" {
            let first = words[0]
            let pronouns: Set<String> = ["i", "we", "you", "they", "he", "she", "it"]
            if !pronouns.contains(first.lowercased()), first.first?.isUppercase == true {
                explicitOwner = first
            }
        }

        let dueCandidates = ["Friday", "Monday", "Tuesday", "Wednesday", "Thursday", "Saturday", "Sunday", "tonight", "tomorrow morning", "tomorrow", "आज", "कल", "शुक्रवार"]
        let statedDue = dueCandidates.first { clause.range(of: $0, options: .caseInsensitive) != nil }
        let wallMs = LayerValidation.segmentWallRangeMs(source: source, segment: segment).lowerBound

        return EpisodeCommitment(
            task: clause,
            owner: explicitOwner,
            statedDue: statedDue,
            capturedAtMs: wallMs,
            span: span
        )
    }

    private func extractTopicLabel(_ text: String) -> String? {
        let tokens = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.prefix(3)
        guard !tokens.isEmpty else { return nil }
        return tokens.joined(separator: " ")
    }

    private func extractNumbersAndDays(_ text: String) -> [String] {
        let candidates = ["Friday", "Monday", "two", "three", "tonight", "tomorrow"]
        var found: [String] = []
        for c in candidates where text.contains(c) {
            found.append(c)
        }
        return found
    }
}

public protocol CloudTransport: Sendable {
    @MainActor func postJson(url: URL, apiKey: String, jsonBody: String) async throws -> String
    @MainActor func postAudio(url: URL, apiKey: String, metadataJson: String, audioBytes: Data, mimeType: String) async throws -> String
    @MainActor func cancelInFlight()
}

private final class RefuseProviderRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionCloudTransport: CloudTransport, Sendable {
    @MainActor private var requests: [UUID: Task<(Data, URLResponse), Error>] = [:]
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = 30
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        self.session = URLSession(configuration: config, delegate: RefuseProviderRedirects(), delegateQueue: nil)
    }

    public func cancelInFlight() {
        for request in requests.values { request.cancel() }
    }

    public func postJson(url: URL, apiKey: String, jsonBody: String) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(jsonBody.utf8)
        return try await execute(req)
    }

    public func postAudio(url: URL, apiKey: String, metadataJson: String, audioBytes: Data, mimeType: String) async throws -> String {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.setValue(metadataJson, forHTTPHeaderField: "X-Memory-Asr-Metadata")
        req.httpBody = audioBytes
        return try await execute(req)
    }

    @MainActor private func execute(_ request: URLRequest) async throws -> String {
        try Task.checkCancellation()
        let id = UUID()
        let task = Task {
            try Task.checkCancellation()
            return try await session.data(for: request)
        }
        requests[id] = task
        defer { requests[id] = nil }
        let (data, response) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// BYOK Cloud provider enforcing HTTPS, Offline Only hard-gate, payload minimization, and verified EvidenceSpans.
public final class CloudMemoryProvider: @unchecked Sendable {
    private let credentials: any CloudCredentialStore
    private let transport: any CloudTransport
    private let isOfflineOnly: @Sendable () -> Bool

    public init(
        credentials: any CloudCredentialStore,
        transport: any CloudTransport = URLSessionCloudTransport(),
        isOfflineOnly: @escaping @Sendable () -> Bool
    ) {
        self.credentials = credentials
        self.transport = transport
        self.isOfflineOnly = isOfflineOnly
    }

    @MainActor public func cancelAllInFlight() {
        transport.cancelInFlight()
    }

    private func validateConfigAndKey(
        config: CloudEndpointConfig?,
        credentialClass: CredentialClass,
        deviceUnlocked: Bool,
        canOfferLocal: Bool
    ) -> Result<(URL, String), ProviderFailure> {
        if isOfflineOnly() {
            return .failure(ProviderFailure(
                code: .blockedByOfflineOnly,
                message: "Offline Only is active; network egress is blocked.",
                canOfferExplicitLocalAction: canOfferLocal
            ))
        }
        guard let config, !config.endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(ProviderFailure(
                code: .missingCloudConfig,
                message: "Cloud endpoint URL is not configured.",
                canOfferExplicitLocalAction: canOfferLocal
            ))
        }
        guard let url = config.requestURL else {
            return .failure(ProviderFailure(
                code: .insecureEndpoint,
                message: "Cloud provider endpoints must use HTTPS.",
                canOfferExplicitLocalAction: canOfferLocal
            ))
        }
        if credentialClass == .vaultCloud && !deviceUnlocked {
            return .failure(ProviderFailure(
                code: .lockedVaultCredentialForbidden,
                message: "Vault cloud credentials cannot be read while the device is locked.",
                canOfferExplicitLocalAction: false
            ))
        }
        guard let key = credentials.getApiKey(
            credentialKeyId: config.credentialKeyId,
            credentialClass: credentialClass,
            deviceUnlocked: deviceUnlocked
        ), !key.isEmpty else {
            return .failure(ProviderFailure(
                code: .missingCredential,
                message: "BYOK API key is missing or unavailable.",
                canOfferExplicitLocalAction: canOfferLocal
            ))
        }
        return .success((url, key))
    }

    @MainActor public func answerQuestion(
        question: String,
        route: QueryRoute,
        window: ResolvedTimeWindow,
        coverage: CoverageSummary,
        candidateSnippets: [(Source, Segment)],
        sourcesById: [UUID: Source],
        config: CloudEndpointConfig?,
        deviceUnlocked: Bool,
        nowMs: Int64,
        onEgress: (String) -> Void
    ) async -> ProviderOutcome<TimeWindowAnswer> {
        switch validateConfigAndKey(config: config, credentialClass: .vaultCloud, deviceUnlocked: deviceUnlocked, canOfferLocal: true) {
        case .failure(let err):
            return .failure(err)
        case .success(let (url, apiKey)):
            let cfg = config!
            if candidateSnippets.isEmpty {
                let badge = EgressBadges.offline
                return .success(
                    value: TimeWindowAnswer(
                        question: question,
                        route: route,
                        coverage: coverage,
                        abstained: true,
                        abstentionReason: coverage.pendingChunkCount > 0 ? .pendingOnlyInWindow : .noMatchingEvidence,
                        summaryText: "No matching snippets in \(window.kind.label); nothing was sent to the cloud.",
                        claims: [],
                        egressBadge: badge,
                        producer: "cloud:\(cfg.modelId)"
                    ),
                    egressBadge: badge,
                    producer: "cloud:\(cfg.modelId)"
                )
            }

            let payload = CloudPayloadBuilder.forQuestion(question, items: candidateSnippets)
            let badge = EgressBadges.cloudSnippets(count: payload.snippetCount, destination: cfg.destinationLabel)
            let producer = "cloud:\(cfg.modelId)"

            let rawResponse: String
            do {
                onEgress(badge)
                rawResponse = try await transport.postJson(url: url, apiKey: apiKey, jsonBody: payload.jsonBody)
            } catch {
                return .failure(ProviderFailure(
                    code: .networkOrHttpError,
                    message: "Cloud Q&A request failed: \(error.localizedDescription)",
                    canOfferExplicitLocalAction: true
                ))
            }

            guard let obj = (try? JSONSerialization.jsonObject(with: Data(rawResponse.utf8))) as? [String: Any] else {
                return .failure(ProviderFailure(
                    code: .invalidProviderOutput,
                    message: "Cloud response was not valid JSON.",
                    canOfferExplicitLocalAction: true
                ))
            }

            if (obj["abstained"] as? Bool) == true {
                return .success(
                    value: TimeWindowAnswer(
                        question: question,
                        route: route,
                        coverage: coverage,
                        abstained: true,
                        abstentionReason: .noMatchingEvidence,
                        summaryText: (obj["summaryText"] as? String) ?? "Insufficient evidence.",
                        claims: [],
                        egressBadge: badge,
                        producer: producer
                    ),
                    egressBadge: badge,
                    producer: producer
                )
            }

            guard let rawClaims = obj["claims"] as? [[String: Any]] else {
                return .failure(ProviderFailure(
                    code: .invalidProviderOutput,
                    message: "Cloud response omitted grounded claims.",
                    canOfferExplicitLocalAction: true
                ))
            }

            var verifiedClaims: [AnswerClaim] = []
            for rc in rawClaims {
                guard let text = rc["text"] as? String,
                      let citesArr = rc["citations"] as? [[String: Any]] else { continue }
                var cites: [VerifiedCitation] = []
                for cObj in citesArr {
                    guard let opaque = cObj["opaqueId"] as? String,
                          let ref = payload.snippetLookup[opaque] else { continue }
                    let from = (cObj["from"] as? Int) ?? 0
                    let until = (cObj["until"] as? Int) ?? UnicodeScalarSlice.count(ref.text)
                    let span = EvidenceSpan(source: ref.sourceId, revision: ref.revision, segment: ref.segmentId, from: from, until: until)
                    if let vc = CitationVerifier.verify(span: span, sourcesById: sourcesById, window: window, nowMs: nowMs) {
                        cites.append(vc)
                    }
                }
                if !cites.isEmpty {
                    let kindRaw = (rc["kind"] as? String) ?? ClaimKind.statedFact.rawValue
                    let kind = ClaimKind(rawValue: kindRaw) ?? .statedFact
                    verifiedClaims.append(
                        AnswerClaim(
                            kind: kind,
                            text: text,
                            owner: rc["owner"] as? String,
                            statedDue: rc["statedDue"] as? String,
                            citations: cites
                        )
                    )
                }
            }

            guard !verifiedClaims.isEmpty else {
                return .failure(ProviderFailure(
                    code: .invalidProviderOutput,
                    message: "Cloud response contained no verifiable Layer 0 citations.",
                    canOfferExplicitLocalAction: true
                ))
            }

            let summary = (obj["summaryText"] as? String) ?? verifiedClaims.map(\.text).joined(separator: " ")
            return .success(
                value: TimeWindowAnswer(
                    question: question,
                    route: route,
                    coverage: coverage,
                    abstained: false,
                    abstentionReason: nil,
                    summaryText: summary,
                    claims: verifiedClaims,
                    egressBadge: badge,
                    producer: producer
                ),
                egressBadge: badge,
                producer: producer
            )
        }
    }

    func audioSetupFailure(config: CloudEndpointConfig?, deviceUnlocked: Bool, allowLockedCloudAsr: Bool) -> ProviderFailure? {
        let tier: CredentialClass = deviceUnlocked || !allowLockedCloudAsr ? .vaultCloud : .pendingCloudAsr
        if case .failure(let failure) = validateConfigAndKey(config: config, credentialClass: tier, deviceUnlocked: deviceUnlocked, canOfferLocal: true) {
            return failure
        }
        return nil
    }

    @MainActor func transcribeAudio(
        audioBytes: Data,
        codec: String,
        sampleRate: Int,
        durationSeconds: Int64,
        config: CloudEndpointConfig?,
        deviceUnlocked: Bool,
        allowLockedCloudAsr: Bool
    ) async -> ProviderOutcome<[Segment]> {
        let credClass: CredentialClass = deviceUnlocked ? .vaultCloud : (allowLockedCloudAsr ? .pendingCloudAsr : .vaultCloud)
        switch validateConfigAndKey(config: config, credentialClass: credClass, deviceUnlocked: deviceUnlocked, canOfferLocal: true) {
        case .failure(let err):
            return .failure(err)
        case .success(let (url, apiKey)):
            let cfg = config!
            let meta = CloudPayloadBuilder.forCloudAsrMetadata(codec: codec, sampleRate: sampleRate, durationSeconds: durationSeconds)
            let badge = EgressBadges.cloudAudio(durationSeconds: durationSeconds, destination: cfg.destinationLabel)
            let producer = "cloud-asr:\(cfg.modelId)"
            do {
                let raw = try await transport.postAudio(url: url, apiKey: apiKey, metadataJson: meta, audioBytes: audioBytes, mimeType: "audio/\(codec)")
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
                      let segArr = obj["segments"] as? [[String: Any]], !segArr.isEmpty else {
                    return .failure(ProviderFailure(code: .invalidProviderOutput, message: "Cloud ASR returned invalid transcript JSON.", canOfferExplicitLocalAction: true))
                }
                var out: [Segment] = []
                for (idx, item) in segArr.enumerated() {
                    guard let txt = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !txt.isEmpty else { continue }
                    out.append(
                        Segment(
                            order: Int64(idx + 1),
                            text: txt,
                            provenance: .cloudAsr,
                            producer: producer,
                            startMs: (item["startMs"] as? NSNumber)?.int64Value ?? 0,
                            endMs: (item["endMs"] as? NSNumber)?.int64Value ?? (durationSeconds * 1000)
                        )
                    )
                }
                guard !out.isEmpty else {
                    return .failure(ProviderFailure(code: .invalidProviderOutput, message: "Cloud ASR returned empty segments.", canOfferExplicitLocalAction: true))
                }
                return .success(value: out, egressBadge: badge, producer: producer)
            } catch {
                return .failure(ProviderFailure(code: .networkOrHttpError, message: "Cloud ASR failed: \(error.localizedDescription)", canOfferExplicitLocalAction: true))
            }
        }
    }
}

/// Orchestrates Local vs Cloud providers with zero silent fallback and derived-card invalidation.
public final class RecallCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    public let index: MemoryIndex
    public let localProvider: LocalMemoryProvider
    public let cloudProvider: CloudMemoryProvider
    private var settingsState: ProviderSettings
    private var cardCache: [UUID: EpisodeCard] = [:]
    private var digestCache: [String: DailyDigest] = [:]

    public init(
        index: MemoryIndex,
        localProvider: LocalMemoryProvider,
        cloudProvider: CloudMemoryProvider,
        settings: ProviderSettings = ProviderSettings()
    ) {
        self.index = index
        self.localProvider = localProvider
        self.cloudProvider = cloudProvider
        self.settingsState = settings
    }

    public var settings: ProviderSettings {
        lock.lock()
        defer { lock.unlock() }
        return settingsState
    }

    @MainActor public func updateSettings(_ newSettings: ProviderSettings) {
        lock.lock()
        let changed = settingsState != newSettings
        settingsState = newSettings
        lock.unlock()
        if changed {
            cloudProvider.cancelAllInFlight()
        }
    }

    public func clearDerivedCaches() {
        lock.lock()
        defer { lock.unlock() }
        cardCache.removeAll()
        digestCache.removeAll()
    }

    public func ensureEpisodeCards(source: Source, timeZone: TimeZone) -> [EpisodeCard] {
        let episodes = deriveEpisodes(source: source, timeZone: timeZone)
        var result: [EpisodeCard] = []
        for ep in episodes {
            lock.lock()
            let cached = cardCache[ep.id]
            lock.unlock()
            if let cached, let valid = LayerValidation.validateEpisodeCard(cached, episode: ep, source: source) {
                result.append(valid)
                continue
            }
            if case .success(let built, _, _) = localProvider.buildEpisodeCard(episode: ep, source: source),
               let valid = LayerValidation.validateEpisodeCard(built, episode: ep, source: source) {
                lock.lock()
                cardCache[ep.id] = valid
                lock.unlock()
                result.append(valid)
            }
        }
        return result
    }

    @MainActor public func ask(
        question: String,
        windowSpec: TimeWindowSpec,
        sources: [Source],
        pendingItems: [PendingAudioItem],
        nowMs: Int64,
        deviceUnlocked: Bool = true,
        useEmbeddings: Bool = true,
        oneShotLocalOverride: Bool = false,
        onEgress: (String) -> Void = { _ in }
    ) async -> ProviderOutcome<TimeWindowAnswer> {
        let resolvedWindow = windowSpec.resolve(nowMs: nowMs)
        let coverage = CoverageCalculator.compute(window: resolvedWindow, sources: sources, pendingItems: pendingItems)
        let route = QuestionRouter.route(question)
        let byId = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let hits = (try? index.search(
            query: question,
            sourcesById: byId,
            options: RecallSearchOptions(useEmbeddings: useEmbeddings, limit: 10, window: resolvedWindow)
        )) ?? []

        let currentSettings = settings
        let chosen: ProviderKind = oneShotLocalOverride ? .local : currentSettings.provider(for: .questionAnswering)

        switch chosen {
        case .local:
            return localProvider.answerQuestion(
                question: question,
                route: route,
                window: resolvedWindow,
                coverage: coverage,
                hits: hits,
                sourcesById: byId,
                nowMs: nowMs
            )
        case .cloud:
            let snippets: [(Source, Segment)]
            if route == .broad {
                snippets = sources
                    .filter { resolvedWindow.matchesSource($0) }
                    .flatMap { src in
                        src.segments.compactMap { seg -> (Source, Segment)? in
                            let wr = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
                            return resolvedWindow.overlaps(rangeStartMs: wr.lowerBound, rangeEndMs: wr.upperBound) ? (src, seg) : nil
                        }
                    }
                    .prefix(12)
                    .map { $0 }
            } else {
                snippets = hits.prefix(6).compactMap { h in
                    guard let src = byId[h.sourceId],
                          let seg = src.segments.first(where: { $0.id == h.segmentId }) else { return nil }
                    return (src, seg)
                }
            }
            return await cloudProvider.answerQuestion(
                question: question,
                route: route,
                window: resolvedWindow,
                coverage: coverage,
                candidateSnippets: snippets,
                sourcesById: byId,
                config: currentSettings.cloudConfigs[.questionAnswering],
                deviceUnlocked: deviceUnlocked,
                nowMs: nowMs,
                onEgress: onEgress
            )
        }
    }
}
