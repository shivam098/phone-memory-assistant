import Foundation

/// One item suggested by an on-device language model. Untrusted until `OrganizerVerifier` ties it
/// back to the spoken words.
public struct ModelProposal: Equatable, Sendable {
    public var kind: OrganizedItemKind
    public var title: String
    /// Words copied from the transcript that support the item.
    public var quote: String
    /// The date or time phrase exactly as spoken ("kal shaam 5 baje"), if any.
    public var when: String?
    public var listName: String?

    public init(kind: OrganizedItemKind, title: String, quote: String, when: String? = nil, listName: String? = nil) {
        self.kind = kind
        self.title = title
        self.quote = quote
        self.when = when
        self.listName = listName
    }
}

/// Checks model suggestions against the transcript (`docs/product-spec.md` §17.3):
/// - every item must quote words that were actually said (exact, then fuzzy clause match), otherwise it is
///   dropped and listed as "not filed";
/// - dates are never taken from the model: only `SpokenDateParser` reads them, from the quoted words or a
///   spoken `when` phrase;
/// - a list name must be one of your lists or have been said out loud.
public struct OrganizerVerifier: Sendable {
    public var now: Date
    public var calendar: Calendar
    public static let maxItems = 12
    public static let maxTitleLength = 120

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    public func verify(
        _ proposals: [ModelProposal],
        transcript: String,
        mode: QuickCaptureMode = .organize,
        listNames: [String] = []
    ) -> OrganizerOutput {
        let scalars = Array(transcript.unicodeScalars)
        let tokens = SpokenTokenizer.tokenize(transcript)
        let clauses = RulesOrganizer.clauses(tokens: tokens, scalars: scalars)
        let parser = SpokenDateParser(now: now, calendar: calendar)
        var candidates: [OrganizerCandidate] = []
        var dropped: [String] = []
        var seen = Set<String>()

        for proposal in proposals {
            let shownTitle = SpokenText.trimmed(proposal.title)
            guard candidates.count < Self.maxItems else {
                if !shownTitle.isEmpty { dropped.append(shownTitle) }
                continue
            }
            guard let evidence = anchor(proposal, tokens: tokens, clauses: clauses) else {
                dropped.append(shownTitle.isEmpty ? SpokenText.trimmed(proposal.quote) : shownTitle)
                continue
            }
            let kind: OrganizedItemKind = mode == .laterStack ? .later : proposal.kind
            let evidenceText = tokens.text(in: scalars, keeping: Array(evidence))

            var title = shownTitle
            let evidenceKeys = Set(evidence.map { tokens[$0].key }).subtracting(OV.stopwords)
            let titleKeys = Set(SpokenTokenizer.tokenize(title).map(\.key)).subtracting(OV.stopwords)
            if title.isEmpty || evidenceKeys.isDisjoint(with: titleKeys) {
                title = SpokenText.trimmed(evidenceText)
            }
            title = SpokenText.capitalizeFirst(Self.capped(title))
            guard !title.isEmpty else {
                dropped.append(SpokenText.trimmed(proposal.quote))
                continue
            }

            var candidate = OrganizerCandidate(
                kind: kind,
                title: title,
                evidenceRange: tokens[evidence.lowerBound].range.lowerBound..<tokens[evidence.upperBound - 1].range.upperBound,
                reason: "Apple Intelligence filed this from “\(Self.capped(SpokenText.trimmed(evidenceText), limit: 60))”"
            )
            if kind != .note, let date = spokenDate(for: proposal, evidence: evidence, tokens: tokens, clauses: clauses, parser: parser) {
                candidate.dueDate = date.date
                candidate.dueHasTime = date.hasTime
                if kind == .reminder && date.hasTime { candidate.remindAt = date.date }
            }
            if kind == .task, let name = proposal.listName.map(SpokenText.trimmed), !name.isEmpty {
                candidate.listName = verifiedListName(name, tokens: tokens, listNames: listNames)
            }
            let dedupeKey = kind.rawValue + "|" + SpokenTokenizer.tokenize(title).map(\.key).joined(separator: " ")
            guard seen.insert(dedupeKey).inserted else { continue }
            candidates.append(candidate)
        }
        return OrganizerOutput(engine: .appleIntelligence, candidates: candidates, dropped: dropped)
    }

    // MARK: - Anchoring

    /// Token range in the transcript that supports the proposal, or `nil` when it can't be found.
    func anchor(_ p: ModelProposal, tokens: [SpokenToken], clauses: [RulesOrganizer.Clause]) -> Range<Int>? {
        let quoteKeys = SpokenTokenizer.tokenize(p.quote).map(\.key)
        if !quoteKeys.isEmpty, let exact = Self.find(quoteKeys, in: tokens) {
            return exact
        }
        if let fuzzy = bestClause(for: quoteKeys, tokens: tokens, clauses: clauses) {
            return fuzzy
        }
        return bestClause(for: SpokenTokenizer.tokenize(p.title).map(\.key), tokens: tokens, clauses: clauses)
    }

    static func find(_ keys: [String], in tokens: [SpokenToken], within range: Range<Int>? = nil) -> Range<Int>? {
        let r = range ?? 0..<tokens.count
        guard !keys.isEmpty, keys.count <= r.count else { return nil }
        var i = r.lowerBound
        while i + keys.count <= r.upperBound {
            var ok = true
            for (offset, key) in keys.enumerated() where tokens[i + offset].key != key {
                ok = false
                break
            }
            if ok { return i..<(i + keys.count) }
            i += 1
        }
        return nil
    }

    /// The clause sharing at least 60% of the content words, best overlap first.
    private func bestClause(for keys: [String], tokens: [SpokenToken], clauses: [RulesOrganizer.Clause]) -> Range<Int>? {
        let content = Set(keys).subtracting(OV.stopwords)
        guard !content.isEmpty else { return nil }
        var best: (score: Double, range: Range<Int>)?
        for clause in clauses {
            let clauseKeys = Set(clause.tokens.map { tokens[$0].key })
            let score = Double(content.intersection(clauseKeys).count) / Double(content.count)
            if score >= 0.6, best == nil || score > best!.score {
                best = (score, clause.tokens)
            }
        }
        return best?.range
    }

    // MARK: - Dates and lists

    private func spokenDate(
        for p: ModelProposal,
        evidence: Range<Int>,
        tokens: [SpokenToken],
        clauses: [RulesOrganizer.Clause],
        parser: SpokenDateParser
    ) -> SpokenDate? {
        if let d = parser.parse(tokens: tokens, in: evidence) { return d }
        // The quote may be narrower than what was said: also read the clause it sits in.
        if let clause = clauses.first(where: { $0.tokens.contains(evidence.lowerBound) }),
           let d = parser.parse(tokens: tokens, in: clause.tokens) {
            return d
        }
        // A "when" phrase counts only if those exact words were spoken in the same sentence.
        if let when = p.when, !when.isEmpty,
           let sentenceRange = sentence(containing: evidence.lowerBound, clauses: clauses),
           let found = Self.find(SpokenTokenizer.tokenize(when).map(\.key), in: tokens, within: sentenceRange) {
            return parser.parse(tokens: tokens, in: found)
        }
        return nil
    }

    private func sentence(containing index: Int, clauses: [RulesOrganizer.Clause]) -> Range<Int>? {
        guard let s = clauses.first(where: { $0.tokens.contains(index) })?.sentence else { return nil }
        let inSentence = clauses.filter { $0.sentence == s }
        guard let lo = inSentence.map(\.tokens.lowerBound).min(), let hi = inSentence.map(\.tokens.upperBound).max() else { return nil }
        return lo..<hi
    }

    private func verifiedListName(_ name: String, tokens: [SpokenToken], listNames: [String]) -> String? {
        let spokenKeys = ListNameMatcher.keys(name)
        guard !spokenKeys.isEmpty else { return nil }
        if let existing = listNames.first(where: { ListNameMatcher.keys($0) == spokenKeys }) {
            return existing
        }
        let transcriptKeys = tokens.map { ListNameMatcher.singular($0.key) }
        var i = 0
        while i + spokenKeys.count <= transcriptKeys.count {
            if Array(transcriptKeys[i..<(i + spokenKeys.count)]) == spokenKeys { return name }
            i += 1
        }
        return nil
    }

    static func capped(_ s: String, limit: Int = OrganizerVerifier.maxTitleLength) -> String {
        guard s.count > limit else { return s }
        let cut = s.prefix(limit)
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > limit / 2 {
            return String(cut[..<space]) + "…"
        }
        return String(cut) + "…"
    }
}
