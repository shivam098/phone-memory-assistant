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
/// - dates come from the action clause, never the model; a spoken `when` can distinguish repeated quotes;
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
        let parser = SpokenDateParser(now: now, calendar: calendar)
        let actions = RulesOrganizer.clauses(tokens: tokens, scalars: scalars, listNames: listNames, parser: parser).map { clause in
            Action(range: clause.tokens, reading: parser.scan(tokens: tokens, in: clause.tokens))
        }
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
            guard var support = anchor(proposal, tokens: tokens, actions: actions) else {
                dropped.append(shownTitle.isEmpty ? SpokenText.trimmed(proposal.quote) : shownTitle)
                continue
            }
            if Self.isOnlyCommand(support.evidence, tokens: tokens) {
                // The quote only says where something goes; keep it only if the title names what.
                let titleTokens = SpokenTokenizer.tokenize(proposal.title)
                guard !Self.isOnlyCommand(0..<titleTokens.count, tokens: titleTokens) else { continue }
                let named = bestClauses(for: titleTokens.map(\.key), tokens: tokens, actions: actions)
                guard let match = select(named, for: proposal, tokens: tokens),
                      !Self.isOnlyCommand(match.evidence, tokens: tokens) else {
                    dropped.append(shownTitle)
                    continue
                }
                support = match
            }
            let evidence = support.evidence
            var kind: OrganizedItemKind = mode == .laterStack ? .later : proposal.kind
            var heardCommand: String?
            if kind == .task || kind == .note, let command = Self.spokenCommand(covering: evidence, tokens: tokens, commands: commands) {
                kind = command.kind
                heardCommand = command.reason
            }
            let evidenceText = tokens.text(in: scalars, keeping: Array(evidence))
            if kind != .note, case .conflictingClocks = support.action.reading {
                dropped.append(shownTitle.isEmpty ? SpokenText.trimmed(proposal.quote) : shownTitle)
                continue
            }
            let date = kind == .note ? nil : support.action.reading.date

            // The title must be made of words said where the item was quoted; otherwise it is rebuilt from them.
            var title = shownTitle
            if title.isEmpty || !Self.isGrounded(title, in: support.action.range, tokens: tokens) {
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

    private struct Action {
        let range: Range<Int>
        let reading: SpokenDateParser.Reading
    }

    private struct Anchor {
        let evidence: Range<Int>
        let action: Action
    }

    private func anchor(_ p: ModelProposal, tokens: [SpokenToken], actions: [Action]) -> Anchor? {
        let quoteKeys = SpokenTokenizer.tokenize(p.quote).map(\.key)
        let exact = Self.matches(quoteKeys, in: tokens, within: 0..<tokens.count)
        if !exact.isEmpty {
            // If the quote spans commands, only its part supporting the title can establish an action.
            let anchors = exact.flatMap { evidence in
                actions.compactMap { action -> Anchor? in
                    let local = evidence.clamped(to: action.range)
                    guard !local.isEmpty, local == evidence || Self.isGrounded(p.title, in: local, tokens: tokens) else { return nil }
                    return Anchor(evidence: local, action: action)
                }
            }
            return select(anchors, for: p, tokens: tokens)
        }
        let fuzzy = bestClauses(for: quoteKeys, tokens: tokens, actions: actions)
        if !fuzzy.isEmpty { return select(fuzzy, for: p, tokens: tokens) }
        return select(bestClauses(for: SpokenTokenizer.tokenize(p.title).map(\.key), tokens: tokens, actions: actions),
                      for: p, tokens: tokens)
    }

    private static func matches(_ keys: [String], in tokens: [SpokenToken], within range: Range<Int>) -> [Range<Int>] {
        guard !keys.isEmpty, keys.count <= range.count else { return [] }
        return (range.lowerBound...(range.upperBound - keys.count)).compactMap { start in
            let match = start..<(start + keys.count)
            return tokens[match].lazy.map(\.key).elementsEqual(keys) ? match : nil
        }
    }

    /// Keep tied clauses: a transcript position or a proposal's position in the output isn't evidence.
    private func bestClauses(for keys: [String], tokens: [SpokenToken], actions: [Action]) -> [Anchor] {
        let content = Set(keys).subtracting(OV.stopwords)
        guard !content.isEmpty else { return [] }
        var best = 0
        var matches: [Anchor] = []
        for action in actions {
            let overlap = content.intersection(tokens[action.range].map(\.key)).count
            guard overlap * 5 >= content.count * 3, overlap >= best else { continue }
            if overlap > best {
                best = overlap
                matches.removeAll()
            }
            matches.append(Anchor(evidence: action.range, action: action))
        }
        return matches
    }

    private func select(_ anchors: [Anchor], for p: ModelProposal, tokens: [SpokenToken]) -> Anchor? {
        guard anchors.count > 1 else { return anchors.first }
        let named = anchors.filter { Self.isGrounded(p.title, in: $0.action.range, tokens: tokens) }
        let choices = named.isEmpty ? anchors : named
        if choices.count == 1 { return choices[0] }
        guard let when = p.when else { return nil }
        let keys = SpokenTokenizer.tokenize(when).map(\.key)
        let timed = choices.filter { choice in
            Self.matches(keys, in: tokens, within: choice.action.range).contains { match in
                match.allSatisfy(choice.action.reading.timeWords.contains)
            }
        }
        return timed.count == 1 ? timed[0] : nil
    }

    // MARK: - Lists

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
