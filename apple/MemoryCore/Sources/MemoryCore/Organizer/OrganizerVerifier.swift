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

/// Checks model suggestions against the transcript (`docs/product-spec.md`, Speech and organizers):
/// - every item must quote words that were actually said (exact, then fuzzy clause match), otherwise it is
///   dropped and listed as "not filed";
/// - dates are never taken from the model: only `SpokenDateParser` reads them, from the quoted words or a
///   spoken `when` phrase;
/// - a list name must be one of your lists or have been said out loud;
/// - a suggestion that only repeats a command ("add this to my stack", "remind me") isn't an item of its own;
/// - spoken commands win: where the rules organizer hears "add this to my stack" or "remind me" for the same
///   words, a task or note suggestion becomes Later or Reminder.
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
        let context = RulesOrganizer.Context(scalars: scalars, tokens: tokens, parser: parser, listNames: listNames)
        let commands = mode == .laterStack ? [] : RulesOrganizer(now: now, calendar: calendar)
            .organize(transcript, mode: mode, listNames: listNames)
            .candidates.filter { $0.kind == .later || $0.kind == .reminder }
        var candidates: [OrganizerCandidate] = []
        var dropped: [String] = []

        for proposal in proposals {
            let shownTitle = SpokenText.trimmed(proposal.title)
            guard candidates.count < Self.maxItems else {
                if !shownTitle.isEmpty { dropped.append(shownTitle) }
                continue
            }
            guard var evidence = anchor(proposal, tokens: tokens, clauses: clauses) else {
                dropped.append(shownTitle.isEmpty ? SpokenText.trimmed(proposal.quote) : shownTitle)
                continue
            }
            if Self.isOnlyCommand(evidence, tokens: tokens) {
                // The quote only says where something goes; keep it only if the title names what.
                let titleTokens = SpokenTokenizer.tokenize(proposal.title)
                guard !Self.isOnlyCommand(0..<titleTokens.count, tokens: titleTokens),
                      let named = bestClause(for: titleTokens.map(\.key), tokens: tokens, clauses: clauses),
                      !Self.isOnlyCommand(named, tokens: tokens) else { continue }
                evidence = named
            }
            var kind: OrganizedItemKind = mode == .laterStack ? .later : proposal.kind
            var heardCommand: String?
            if kind == .task || kind == .note, let command = Self.spokenCommand(covering: evidence, tokens: tokens, commands: commands) {
                kind = command.kind
                heardCommand = command.reason
            }
            let evidenceText = tokens.text(in: scalars, keeping: Array(evidence))
            let scope = Self.scope(of: evidence, clauses: clauses)
            let date = kind == .note ? nil : spokenDate(for: proposal, evidence: evidence, scope: scope, tokens: tokens, clauses: clauses, parser: parser)

            // The title must be made of words said where the item was quoted; otherwise it is rebuilt from them.
            var title = shownTitle
            if title.isEmpty || !Self.isGrounded(title, in: scope, tokens: tokens) {
                title = spokenTitle(kind: kind, evidence: evidence, date: date, context: context)
                if title.isEmpty { title = SpokenText.trimmed(evidenceText) }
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
                    + (heardCommand.map { " · \($0)" } ?? "")
            )
            if let date {
                candidate.dueDate = date.date
                candidate.dueHasTime = date.hasTime
                if kind == .reminder && date.hasTime { candidate.remindAt = date.date }
            }
            if kind == .task, let name = proposal.listName.map(SpokenText.trimmed), !name.isEmpty {
                candidate.listName = verifiedListName(name, tokens: tokens, listNames: listNames)
            }
            // A repeat of an item already kept (same words, same destination and time) adds nothing.
            guard !candidates.contains(where: { Self.isSameItem($0, candidate) }) else { continue }
            candidates.append(candidate)
        }
        return OrganizerOutput(engine: .appleIntelligence, candidates: candidates, dropped: dropped)
    }

    /// Same kind, title, list and time, quoted from overlapping words.
    static func isSameItem(_ a: OrganizerCandidate, _ b: OrganizerCandidate) -> Bool {
        a.kind == b.kind
            && SpokenTokenizer.tokenize(a.title).map(\.key) == SpokenTokenizer.tokenize(b.title).map(\.key)
            && a.listName == b.listName
            && a.dueDate == b.dueDate
            && a.dueHasTime == b.dueHasTime
            && a.remindAt == b.remindAt
            && a.evidenceRange.overlaps(b.evidenceRange)
    }

    // MARK: - Titles

    /// The quoted words plus the clauses they sit in: the only words a title or date may come from.
    static func scope(of evidence: Range<Int>, clauses: [RulesOrganizer.Clause]) -> Range<Int> {
        clauses.filter { $0.tokens.overlaps(evidence) }.reduce(evidence) { r, c in
            min(r.lowerBound, c.tokens.lowerBound)..<max(r.upperBound, c.tokens.upperBound)
        }
    }

    /// True when every content word of `title` was said within `scope`, allowing other forms of a word
    /// ("calling" for "call", "plants" for "plant").
    static func isGrounded(_ title: String, in scope: Range<Int>, tokens: [SpokenToken]) -> Bool {
        let words = SpokenTokenizer.tokenize(title).map(\.key).filter { !OV.stopwords.contains($0) }
        guard !words.isEmpty else { return false }
        let said = Set(scope.map { tokens[$0].key })
        return words.allSatisfy { word in said.contains(word) || said.contains { isFormOfSameWord($0, word) } }
    }

    private static let wordEndings = ["s", "es", "ed", "d", "ing", "er", "ers", "ies", "ied"]

    static func isFormOfSameWord(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard short.count >= 3 else { return false }
        var stems = [short]
        if short.hasSuffix("e") || short.hasSuffix("y") { stems.append(String(short.dropLast())) }
        return stems.contains { stem in
            long.hasPrefix(stem) && wordEndings.contains(String(long.dropFirst(stem.count)))
        }
    }

    /// The title the rules organizer would give these words: lead-ins, commands and the date removed.
    private func spokenTitle(kind: OrganizedItemKind, evidence: Range<Int>, date: SpokenDate?, context ctx: RulesOrganizer.Context) -> String {
        let t = ctx.tokens
        var start = evidence.lowerBound
        while start < evidence.upperBound, let e = OV.fillers.longestMatch(in: t, at: start, limit: evidence.upperBound) {
            start = e
        }
        guard start < evidence.upperBound else { return "" }
        let dateTokens = Set(date?.tokenIndices ?? [])
        var markers = Set<Int>()
        if kind == .reminder || kind == .later {
            for set in [OV.reminderMarkers, OV.laterMarkers] {
                for m in set.allMatches(in: t, from: start, to: evidence.upperBound) where !m.contains(where: dateTokens.contains) {
                    markers.formUnion(m)
                }
            }
        }
        return RulesOrganizer(now: now, calendar: calendar)
            .title(kind: kind, content: start..<evidence.upperBound, date: date, markers: markers, ctx)
    }

    // MARK: - Spoken commands

    private static let commandPhrases = [OV.laterMarkers, OV.reminderMarkers, OV.reminderLeadIns, OV.taskLeadIns, OV.noteLabels, OV.fillers]

    /// True when these words only say where something goes ("add this to my stack", "remind me to",
    /// "baad mein dekhna") and name nothing to remember.
    static func isOnlyCommand(_ range: Range<Int>, tokens: [SpokenToken]) -> Bool {
        var i = range.lowerBound
        while i < range.upperBound {
            if let end = commandPhrases.compactMap({ $0.longestMatch(in: tokens, at: i, limit: range.upperBound) }).max() {
                i = end
            } else if OV.stopwords.contains(tokens[i].key) {
                i += 1
            } else {
                return false
            }
        }
        return true
    }

    /// The rules organizer's Later or Reminder item that holds most of these words, if it heard one.
    static func spokenCommand(covering evidence: Range<Int>, tokens: [SpokenToken], commands: [OrganizerCandidate]) -> OrganizerCandidate? {
        let content = evidence.filter { !OV.stopwords.contains(tokens[$0].key) }
        guard !content.isEmpty else { return nil }
        return commands.first { command in
            content.filter { command.evidenceRange.contains(tokens[$0].range.lowerBound) }.count * 2 > content.count
        }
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
        scope: Range<Int>,
        tokens: [SpokenToken],
        clauses: [RulesOrganizer.Clause],
        parser: SpokenDateParser
    ) -> SpokenDate? {
        // A repeat said around the quote ("every Monday at 9 am", quoted as "Monday at 9 am") isn't one date.
        let repeating = parser.repeatingTokens(tokens, in: scope)
        if let d = parser.parse(tokens: tokens, in: evidence) {
            guard repeating.isDisjoint(with: d.tokenIndices) else { return nil }
            // The quote may leave out part of the date ("Remind me tomorrow to call mom at 6 pm" quoted as
            // "call mom at 6 pm"): the clause's reading wins when it includes every date word of the quote.
            if let said = parser.parse(tokens: tokens, in: scope), Set(d.tokenIndices).isSubset(of: said.tokenIndices) {
                return said
            }
            return d
        }
        // The quote may be narrower than what was said: also read the clause it sits in.
        if let d = parser.parse(tokens: tokens, in: scope) { return d }
        guard repeating.isEmpty else { return nil }
        // A "when" phrase counts only if those exact words were spoken in the same sentence, read together
        // with the clause they were said in.
        if let when = p.when, !when.isEmpty,
           let sentenceRange = sentence(containing: evidence.lowerBound, clauses: clauses),
           let found = Self.find(SpokenTokenizer.tokenize(when).map(\.key), in: tokens, within: sentenceRange),
           let d = parser.parse(tokens: tokens, in: Self.scope(of: found, clauses: clauses)),
           !Set(d.tokenIndices).isDisjoint(with: found) {
            return d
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
