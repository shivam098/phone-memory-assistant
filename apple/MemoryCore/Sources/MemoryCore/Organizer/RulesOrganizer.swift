import Foundation

/// Deterministic on-device organizer: turns one spoken transcript into typed items with evidence.
///
/// Order of precedence for a clause: Later > Reminder > Task > Note (`docs/product-spec.md`, Speech and organizers).
public struct RulesOrganizer: Sendable {
    public var now: Date
    public var calendar: Calendar

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    public func organize(_ transcript: String, mode: QuickCaptureMode = .organize, listNames: [String] = []) -> OrganizerOutput {
        let ctx = Context(
            scalars: Array(transcript.unicodeScalars),
            tokens: SpokenTokenizer.tokenize(transcript),
            parser: SpokenDateParser(now: now, calendar: calendar),
            listNames: listNames
        )
        guard !ctx.tokens.isEmpty else { return OrganizerOutput(engine: .rules, candidates: []) }

        var drafts: [Draft] = []
        for clause in Self.clauses(tokens: ctx.tokens, scalars: ctx.scalars, listNames: listNames, parser: ctx.parser) {
            for draft in analyze(clause, ctx) {
                merge(draft, into: &drafts, ctx)
            }
        }
        if mode == .laterStack {
            drafts = drafts.map { d in
                var d = d
                if d.kind != .later {
                    d.kind = .later
                    d.listName = nil
                    d.fixedTitle = d.listItem ? d.fixedTitle : nil
                    d.reason = "Captured with “Add to my Later stack”"
                }
                return d
            }
        }
        return OrganizerOutput(engine: .rules, candidates: drafts.compactMap { $0.candidate(ctx, organizer: self) })
    }

    // MARK: - Clauses

    struct Clause: Equatable {
        var tokens: Range<Int>
        var sentence: Int
    }

    /// Sentences split on . ! ? । and new lines; sentences split again on "and / then / aur / phir / ,"
    /// only when a new command starts after them, so "milk, eggs and bread" stays one clause. Hindi
    /// commands end with their verb and often arrive without punctuation, so a sentence also splits right
    /// after "… yaad dilana", "… karna hai" or "… list mein daal do" when another command follows.
    static func clauses(
        tokens: [SpokenToken],
        scalars: [Unicode.Scalar],
        listNames: [String] = [],
        parser: SpokenDateParser = SpokenDateParser()
    ) -> [Clause] {
        guard !tokens.isEmpty else { return [] }
        func gap(_ k: Int) -> ArraySlice<Unicode.Scalar> {
            scalars[tokens[k - 1].range.upperBound..<tokens[k].range.lowerBound]
        }
        var sentences: [Range<Int>] = []
        var start = 0
        if tokens.count > 1 {
            for k in 1..<tokens.count where isSentenceBreak(tokens, k, gap: gap(k), scalars: scalars) {
                sentences.append(start..<k)
                start = k
            }
        }
        sentences.append(start..<tokens.count)

        var out: [Clause] = []
        for (si, s) in sentences.enumerated() {
            var pieces: [Range<Int>] = []
            var cStart = s.lowerBound
            var k = s.lowerBound + 1
            while k < s.upperBound {
                if k > cStart, gap(k).contains(","), isStarter(tokens, k, s.upperBound), !pointsForward(tokens, cStart..<k) {
                    pieces.append(cStart..<k)
                    cStart = k
                    k += 1
                    continue
                }
                if k > cStart, let cEnd = OV.connectors.longestMatch(in: tokens, at: k, limit: s.upperBound), cEnd < s.upperBound,
                   isStarter(tokens, cEnd, s.upperBound) || endsHindiClause(tokens[k - 1], connector: tokens[k]) {
                    pieces.append(cStart..<k)
                    cStart = cEnd
                    k = cEnd + 1
                    continue
                }
                if let end = OV.hindiCommandEnds.longestMatch(in: tokens, at: k, limit: s.upperBound), end < s.upperBound,
                   hasContent(tokens, cStart..<k, parser: parser),
                   startsAnotherCommand(tokens, end, s.upperBound, parser: parser) {
                    pieces.append(cStart..<end)
                    cStart = end
                    k = end + 1
                    continue
                }
                k += 1
            }
            if cStart < s.upperBound {
                pieces.append(cStart..<s.upperBound)
            }
            for piece in pieces {
                for part in splitLaterBeforeList(tokens, scalars, piece, listNames: listNames) {
                    out.append(Clause(tokens: part, sentence: si))
                }
            }
        }
        return out
    }

    /// A lead-in ("remind me daily, call Mom") points at what comes next, not back at the previous item
    /// ("buy milk, add it to my stack").
    private static func pointsForward(_ t: [SpokenToken], _ r: Range<Int>) -> Bool {
        var s = r.lowerBound
        while s < r.upperBound, let e = OV.fillers.longestMatch(in: t, at: s, limit: r.upperBound) {
            s = e
        }
        guard s < r.upperBound else { return false }
        while s < r.upperBound, V.frequencies.contains(t[s].key) { s += 1 }
        if s == r.upperBound { return true }
        let leadIn = OV.laterLeadIns.longestMatch(in: t, at: s, limit: r.upperBound)
            ?? OV.reminderLeadIns.longestMatch(in: t, at: s, limit: r.upperBound)
        guard let leadIn, (leadIn..<r.upperBound).allSatisfy({ V.frequencies.contains(t[$0].key) }) else { return false }
        return !(s..<r.upperBound).contains { OV.backReferences.contains(t[$0].key) }
    }

    /// Words other than fillers, pronouns, glue words and a date.
    private static func hasContent(_ t: [SpokenToken], _ r: Range<Int>, parser: SpokenDateParser) -> Bool {
        guard !r.isEmpty else { return false }
        let dateTokens = Set(parser.parse(tokens: t, in: r)?.tokenIndices ?? [])
        return r.contains { i in
            !dateTokens.contains(i) && !OV.stopwords.contains(t[i].key) && !OV.fillers.contains(t[i].key)
                && !OV.softLeads.contains(t[i].key) && !OV.hindiConnectors.contains(t[i].key)
        }
    }

    /// After a Hindi command's verb: does another command follow, rather than more of the same one
    /// (its time, as in "… call karna hai kal subah")?
    private static func startsAnotherCommand(_ t: [SpokenToken], _ e: Int, _ limit: Int, parser: SpokenDateParser) -> Bool {
        var j = e
        while j < limit, OV.softLeads.contains(t[j].key) || OV.hindiConnectors.contains(t[j].key) {
            j += 1
        }
        guard j < limit else { return false }
        if !OV.dateStarters.contains(t[j].key), isStarter(t, j, limit) { return true }
        var m = j
        while m < limit {
            if OV.hindiCommandEnds.longestMatch(in: t, at: m, limit: limit) != nil {
                return hasContent(t, j..<m, parser: parser)
            }
            m += 1
        }
        return false
    }

    /// "baad mein dekhna naya camera review, doodh aur bread groceries list mein daal do": a Later item
    /// said marker-first, then a list said verb-last, with no full stop between them. Splits where the
    /// list's items start: after a comma; else at a word the recognizer capitalized mid-sentence, if that
    /// leaves the first item one or two words long; else one word before the first "aur".
    private static func splitLaterBeforeList(
        _ t: [SpokenToken],
        _ scalars: [Unicode.Scalar],
        _ r: Range<Int>,
        listNames: [String]
    ) -> [Range<Int>] {
        var s = r.lowerBound
        while s < r.upperBound, let e = OV.fillers.longestMatch(in: t, at: s, limit: r.upperBound) {
            s = e
        }
        guard s < r.upperBound, let markerEnd = OV.laterMarkers.longestMatch(in: t, at: s, limit: r.upperBound),
              let listIdx = (markerEnd..<r.upperBound).first(where: { i in
                  OV.listWords.contains(t[i].key) && i + 1 < r.upperBound && OV.hindiIn.contains(t[i + 1].key)
                      && ((i + 2)..<r.upperBound).allSatisfy {
                          OV.hindiListVerbs.contains(t[$0].key) || OV.trailingFillers.contains(t[$0].key)
                      }
              }) else { return [r] }
        let known = listNames.map { ListNameMatcher.keys($0) }.filter { !$0.isEmpty }
        var nameStart = listIdx - 1
        for len in stride(from: 3, through: 1, by: -1) where listIdx - len > markerEnd {
            if known.contains(((listIdx - len)..<listIdx).map { ListNameMatcher.singular(t[$0].key) }) {
                nameStart = listIdx - len
                break
            }
        }
        while nameStart - 1 > markerEnd, OV.possessives.contains(t[nameStart - 1].key) {
            nameStart -= 1
        }
        // The Later item and the list each keep at least one word.
        guard nameStart - markerEnd >= 2 else { return [r] }
        let candidates = (markerEnd + 1)..<nameStart

        func isLatin(_ i: Int, upper: Bool) -> Bool {
            guard let c = scalars[t[i].range].first, c.isASCII, c.properties.isAlphabetic else { return false }
            return upper ? c.properties.isUppercase : c.properties.isLowercase
        }
        let split: Int
        if let comma = candidates.first(where: { i in
            scalars[t[i - 1].range.upperBound..<t[i].range.lowerBound].contains(",")
        }) {
            split = comma
        } else {
            let firstItemEnd = candidates.first(where: { OV.itemSeparators.contains(t[$0].key) }) ?? nameStart
            let capital = candidates.last(where: { i in
                i < firstItemEnd && isLatin(i, upper: true) && isLatin(i - 1, upper: false)
            })
            if let capital, firstItemEnd - capital <= 2 {
                split = capital
            } else {
                split = max(firstItemEnd - 1, markerEnd + 1)
            }
        }
        guard split > markerEnd, split < nameStart else { return [r] }
        return [r.lowerBound..<split, split..<r.upperBound]
    }

    private static func isSentenceBreak(_ t: [SpokenToken], _ k: Int, gap: ArraySlice<Unicode.Scalar>, scalars: [Unicode.Scalar]) -> Bool {
        let previous = t[k - 1], next = t[k]
        if gap.contains(where: { $0 == "!" || $0 == "?" || $0 == "\n" || $0 == ";" || $0 == "\u{0964}" || $0 == "\u{0965}" }) {
            return true
        }
        guard gap.contains(".") else { return false }
        // "at 6 p.m. I need to …": the period after a.m./p.m. ends the sentence only before a new command.
        if k >= 2, previous.raw.lowercased() == "m", ["a", "p"].contains(t[k - 2].raw.lowercased()),
           String(String.UnicodeScalarView(scalars[t[k - 2].range.upperBound..<previous.range.lowerBound])) == "." {
            return isStarter(t, k, t.count)
        }
        if previous.raw.count == 1, previous.raw.unicodeScalars.first.map({ $0.value < 0x80 && $0.properties.isAlphabetic }) == true {
            return false
        }
        if OV.abbreviations.contains(previous.raw) { return false }
        if previous.intValue != nil, next.raw.first?.isNumber == true, gap.count == 1 { return false }
        return true
    }

    static func isStarter(_ t: [SpokenToken], _ k: Int, _ limit: Int) -> Bool {
        var j = k
        while j < limit, OV.softLeads.contains(t[j].key) || V.frequencies.contains(t[j].key) { j += 1 }
        guard j < limit else { return false }
        let key = t[j].key
        if OV.starterWords.contains(key) { return true }
        if OV.laterMarkers.longestMatch(in: t, at: j, limit: limit) != nil { return true }
        if OV.reminderMarkers.longestMatch(in: t, at: j, limit: limit) != nil { return true }
        if OV.taskLeadIns.longestMatch(in: t, at: j, limit: limit) != nil { return true }
        if OV.noteMarkers.longestMatch(in: t, at: j, limit: limit) != nil { return true }
        return false
    }

    private static func endsHindiClause(_ previous: SpokenToken, connector: SpokenToken) -> Bool {
        guard OV.hindiConnectors.contains(connector.key) else { return false }
        if OV.hindiClauseEnders.contains(previous.key) { return true }
        let k = previous.key
        return k.count >= 4 && (k.hasSuffix("na") || k.hasSuffix("ni") || k.hasSuffix("ne")) && !OV.stopwords.contains(k)
    }

    // MARK: - Analysis

    struct Context {
        let scalars: [Unicode.Scalar]
        let tokens: [SpokenToken]
        let parser: SpokenDateParser
        let listNames: [String]

        func text(_ indices: [Int]) -> String {
            tokens.text(in: scalars, keeping: indices)
        }
    }

    struct Draft {
        var kind: OrganizedItemKind
        /// Content tokens (after leading fillers) used for the title.
        var content: Range<Int>
        /// Tokens covered by evidence (may grow when a follow-up clause merges in).
        var evidence: Range<Int>
        var sentence: Int
        var date: SpokenDate?
        var listName: String?
        var fixedTitle: String?
        var listItem = false
        var reason: String
        var explicitNote: Bool
        var pronounOnly: Bool
        var startsWithPronoun: Bool
        var notes: [String] = []
        /// Token indices of marker words to drop from the title, per kind.
        var markerTokens: Set<Int>
        /// A lead-in or a lone "I" with nothing after it ("Also, I need to", "Also, I"): the capture ended
        /// mid-sentence.
        var cutOff = false

        func candidate(_ ctx: Context, organizer: RulesOrganizer) -> OrganizerCandidate? {
            let title = fixedTitle ?? organizer.title(kind: kind, content: content, date: date, markers: markerTokens, ctx)
            guard !title.isEmpty else { return nil }
            let startScalar = ctx.tokens[evidence.lowerBound].range.lowerBound
            let endScalar = ctx.tokens[evidence.upperBound - 1].range.upperBound
            var c = OrganizerCandidate(
                kind: kind,
                title: title,
                notes: notes.joined(separator: " "),
                listName: kind == .task ? listName : nil,
                evidenceRange: startScalar..<endScalar,
                reason: reason
            )
            if let date, kind != .note {
                c.dueDate = date.date
                c.dueHasTime = date.hasTime
                if kind == .reminder && date.hasTime {
                    c.remindAt = date.date
                }
            }
            return c
        }
    }

    private func analyze(_ clause: Clause, _ ctx: Context) -> [Draft] {
        let t = ctx.tokens
        let r = clause.tokens
        var s = r.lowerBound
        while s < r.upperBound, let e = OV.fillers.longestMatch(in: t, at: s, limit: r.upperBound) {
            s = e
        }
        guard s < r.upperBound else { return [] }
        let content = s..<r.upperBound
        let date = ctx.parser.parse(tokens: t, in: content)
        let dateSet = Set(date?.tokenIndices ?? [])

        func firstMatch(_ set: SpokenPhraseSet) -> Range<Int>? {
            set.allMatches(in: t, from: content.lowerBound, to: content.upperBound)
                .first { m in !m.contains(where: { dateSet.contains($0) }) }
        }
        func allMatches(_ set: SpokenPhraseSet) -> [Range<Int>] {
            set.allMatches(in: t, from: content.lowerBound, to: content.upperBound)
                .filter { m in !m.contains(where: { dateSet.contains($0) }) }
        }
        func quote(_ m: Range<Int>) -> String {
            ctx.text(Array(m))
        }

        let laterMatch = firstMatch(OV.laterMarkers)
        let reminderMatch = firstMatch(OV.reminderMarkers)
        var kind: OrganizedItemKind
        var reason: String
        var markers = Set<Int>()
        var explicitNote = false

        if let rm = reminderMatch, !(laterMatch != nil && date == nil) {
            kind = .reminder
            reason = "Heard “\(quote(rm))”"
            for m in allMatches(OV.reminderMarkers) { markers.formUnion(m) }
        } else if let lm = laterMatch {
            kind = .later
            reason = "Heard “\(quote(lm))”"
            for m in allMatches(OV.laterMarkers) { markers.formUnion(m) }
            if let rm = reminderMatch { markers.formUnion(rm) }
        } else if let list = detectListTarget(content, dateSet: dateSet, ctx) {
            return list.items.map { item in
                Draft(
                    kind: .task,
                    content: content,
                    evidence: content,
                    sentence: clause.sentence,
                    date: date,
                    listName: list.name,
                    fixedTitle: item,
                    listItem: true,
                    reason: list.reason,
                    explicitNote: false,
                    pronounOnly: false,
                    startsWithPronoun: false,
                    markerTokens: []
                )
            }
        } else if let tm = taskSignal(content, ctx) {
            kind = .task
            reason = tm
        } else if let nm = OV.noteMarkers.longestMatch(in: t, at: content.lowerBound, limit: content.upperBound) {
            kind = .note
            explicitNote = true
            reason = "Heard “\(quote(content.lowerBound..<nm))”"
        } else {
            kind = .note
            reason = "No task, reminder or later words, so it’s kept as a note"
        }

        let titleText = title(kind: kind, content: content, date: date, markers: markers, ctx)
        let lonePronoun = content.count == 1 && OV.subjectPronouns.contains(t[content.lowerBound].key)
        let pronounOnly = lonePronoun || titleText.isEmpty
            || keptTokens(kind: kind, content: content, date: date, markers: markers, ctx)
            .allSatisfy { OV.stopwords.contains(t[$0].key) }
        return [Draft(
            kind: kind,
            content: content,
            evidence: content,
            sentence: clause.sentence,
            date: date,
            listName: nil,
            fixedTitle: nil,
            reason: reason,
            explicitNote: explicitNote,
            pronounOnly: pronounOnly,
            startsWithPronoun: OV.continuationPronouns.contains(t[content.lowerBound].key),
            markerTokens: markers,
            cutOff: lonePronoun || (kind == .task && date == nil && isCutOff(content, ctx))
        )]
    }

    /// True when the clause is only a task lead-in that needs words after it ("I need to", "mujhe"), not a
    /// whole command such as "add a task".
    private func isCutOff(_ content: Range<Int>, _ ctx: Context) -> Bool {
        let t = ctx.tokens
        var j = content.lowerBound
        while j < content.upperBound, OV.softLeads.contains(t[j].key) { j += 1 }
        guard j < content.upperBound,
              OV.taskLeadIns.longestMatch(in: t, at: j, limit: content.upperBound) == content.upperBound else { return false }
        return OV.taskCommands.longestMatch(in: t, at: j, limit: content.upperBound) != content.upperBound
    }

    private func merge(_ d: Draft, into drafts: inout [Draft], _ ctx: Context) {
        if d.pronounOnly {
            guard !d.cutOff, var prev = drafts.last, !prev.listItem || d.kind == .task else { return }
            if d.kind != .note {
                prev.date = d.date ?? prev.date
                // "I need to do it" after a reminder keeps the reminder and its alert.
                if !(d.kind == .task && prev.kind == .reminder) {
                    prev.kind = d.kind
                    prev.reason = d.reason
                    if d.kind != .task { prev.listName = nil }
                }
            }
            prev.evidence = prev.evidence.lowerBound..<d.evidence.upperBound
            drafts[drafts.count - 1] = prev
            return
        }
        if d.kind == .note, !d.explicitNote, var prev = drafts.last, !prev.listItem,
           prev.kind == .note || d.startsWithPronoun {
            let text = SpokenText.trimmed(ctx.text(Array(d.content)))
            if !text.isEmpty { prev.notes.append(SpokenText.capitalizeFirst(text) + (text.hasSuffix(".") ? "" : ".")) }
            prev.evidence = prev.evidence.lowerBound..<d.evidence.upperBound
            drafts[drafts.count - 1] = prev
            return
        }
        drafts.append(d)
    }

    // MARK: - Titles

    private func keptTokens(kind: OrganizedItemKind, content: Range<Int>, date: SpokenDate?, markers: Set<Int>, _ ctx: Context) -> [Int] {
        let t = ctx.tokens
        var removed = markers
        if kind != .note, let date { removed.formUnion(date.tokenIndices) }

        // Lead-ins at the start (repeat: "okay so remind me to …").
        var start = content.lowerBound
        var changed = true
        while changed {
            changed = false
            while start < content.upperBound, removed.contains(start) {
                start += 1
                changed = true
            }
            guard start < content.upperBound else { break }
            let leadSets: [SpokenPhraseSet]
            switch kind {
            case .task: leadSets = [OV.fillers, OV.taskLeadIns]
            case .reminder: leadSets = [OV.fillers, OV.reminderLeadIns, OV.taskLeadIns]
            case .later: leadSets = [OV.fillers, OV.laterLeadIns, OV.thinkingLeadIns]
            case .note: leadSets = [OV.fillers, OV.thinkingLeadIns]
            }
            for set in leadSets {
                if let e = set.longestMatch(in: t, at: start, limit: content.upperBound), e < content.upperBound || kind != .note {
                    removed.formUnion(start..<e)
                    start = e
                    changed = true
                }
            }
            if kind == .note, let e = OV.noteLabels.longestMatch(in: t, at: start, limit: content.upperBound), e < content.upperBound {
                let gap = ctx.scalars[t[e - 1].range.upperBound..<t[e].range.lowerBound]
                if gap.contains(where: { $0 == ":" || $0 == "," || $0 == "-" || $0 == "—" }) || OV.labelJoiners.contains(t[e].key) {
                    removed.formUnion(start..<e)
                    start = e
                    if start < content.upperBound, OV.labelJoiners.contains(t[start].key) {
                        removed.insert(start)
                        start += 1
                    }
                    changed = true
                }
            }
        }

        var kept = (content.lowerBound..<content.upperBound).filter { !removed.contains($0) }
        // Trailing fillers and Hindi auxiliaries ("hai", "please", "okay").
        while let last = kept.last, OV.trailingFillers.contains(t[last].key) {
            kept.removeLast()
        }
        // Leading glue left behind by removed phrases ("to", "about", "ki").
        while let first = kept.first, OV.leadingGlue.contains(t[first].key) {
            kept.removeFirst()
        }
        while let last = kept.last, OV.trailingGlue.contains(t[last].key) {
            kept.removeLast()
        }
        return kept
    }

    func title(kind: OrganizedItemKind, content: Range<Int>, date: SpokenDate?, markers: Set<Int>, _ ctx: Context) -> String {
        let kept = keptTokens(kind: kind, content: content, date: date, markers: markers, ctx)
        guard !kept.isEmpty, !kept.allSatisfy({ OV.stopwords.contains(ctx.tokens[$0].key) }) else { return "" }
        let text = SpokenText.trimmed(ctx.text(kept))
        return SpokenText.capitalizeFirst(text)
    }

    // MARK: - Task signals

    private func taskSignal(_ content: Range<Int>, _ ctx: Context) -> String? {
        let t = ctx.tokens
        var j = content.lowerBound
        while j < content.upperBound, OV.softLeads.contains(t[j].key) { j += 1 }
        guard j < content.upperBound else { return nil }
        if let e = OV.taskLeadIns.longestMatch(in: t, at: j, limit: content.upperBound) {
            return "Heard “\(ctx.text(Array(j..<e)))”"
        }
        if OV.imperatives.contains(t[j].key) {
            return "Starts with “\(ctx.text([j]))”"
        }
        if let m = OV.taskMarkers.firstMatch(in: t, from: content.lowerBound, to: content.upperBound) {
            return "Heard “\(ctx.text(Array(m)))”"
        }
        // Hinglish verb-final tasks: "… lena hai", "… jaana padega", "… karna chahiye".
        let lastIdx = content.upperBound - 1
        if lastIdx > content.lowerBound, OV.hindiAuxiliaries.contains(t[lastIdx].key) {
            let verb = t[lastIdx - 1].key
            if verb.count >= 3, verb.hasSuffix("na") || verb.hasSuffix("ni") || verb.hasSuffix("ne") {
                return "Heard “\(ctx.text([lastIdx - 1, lastIdx]))”"
            }
        }
        if let last = content.last, OV.hindiImperativeEnds.contains(t[last].key) {
            return "Heard “\(ctx.text([last]))”"
        }
        return nil
    }

    // MARK: - List targets

    private struct ListTarget {
        var name: String?
        var items: [String]
        var reason: String
    }

    private func detectListTarget(_ content: Range<Int>, dateSet: Set<Int>, _ ctx: Context) -> ListTarget? {
        let t = ctx.tokens
        let knownLists = ctx.listNames.map { (name: $0, keys: ListNameMatcher.keys($0)) }.filter { !$0.keys.isEmpty }

        func matchesKnown(_ range: Range<Int>) -> String? {
            let keys = range.map { ListNameMatcher.singular(t[$0].key) }
            return knownLists.first(where: { $0.keys == keys })?.name
        }
        func items(from range: [Int]) -> [String] {
            var groups: [[Int]] = [[]]
            for idx in range {
                if OV.itemSeparators.contains(t[idx].key) {
                    groups.append([])
                    continue
                }
                if let last = groups[groups.count - 1].last, last + 1 == idx {
                    let gap = ctx.scalars[t[last].range.upperBound..<t[idx].range.lowerBound]
                    if gap.contains(",") { groups.append([]) }
                }
                groups[groups.count - 1].append(idx)
            }
            return groups.compactMap { g -> String? in
                var g = g
                while let f = g.first, OV.itemArticles.contains(t[f].key) { g.removeFirst() }
                guard !g.isEmpty else { return nil }
                let text = SpokenText.trimmed(ctx.text(g))
                return text.isEmpty ? nil : SpokenText.capitalizeFirst(text)
            }
        }
        func resolvedName(_ range: Range<Int>) -> String? {
            if let known = matchesKnown(range) { return known }
            let raw = SpokenText.trimmed(ctx.text(Array(range)))
            guard !raw.isEmpty, OV.inboxListNames.longestMatch(in: t, at: range.lowerBound, limit: range.upperBound) != range.upperBound else {
                return nil
            }
            return raw.split(separator: " ").map { SpokenText.capitalizeFirst(String($0)) }.joined(separator: " ")
        }

        var start = content.lowerBound
        while start < content.upperBound, OV.softLeads.contains(t[start].key) { start += 1 }
        let usable = (start..<content.upperBound).filter { !dateSet.contains($0) }

        // English: "add milk, eggs and bread to my groceries list" / "put X on the shopping list" / "add X to groceries".
        // Recognizers sometimes drop the verb ("milk, eggs and bread to my groceries list"); then the word "list" is required.
        if let first = usable.first {
            let verbFirst = OV.listVerbs.contains(t[first].key)
            let verbless = !verbFirst && !OV.starterWords.contains(t[first].key) && !OV.stopwords.contains(t[first].key)
            for (pos, p) in usable.enumerated() where (verbFirst || verbless) && pos > 0 && OV.listPrepositions.contains(t[p].key) {
                var nameStart = p + 1
                while nameStart < content.upperBound, OV.possessives.contains(t[nameStart].key) { nameStart += 1 }
                let after = usable.filter { $0 >= nameStart }
                guard !after.isEmpty else { continue }
                let itemIdx = usable.filter { (verbFirst ? $0 > first : $0 >= first) && $0 < p }
                guard !itemIdx.isEmpty else { continue }
                if let listPos = after.firstIndex(where: { OV.listWords.contains(t[$0].key) }), listPos > 0 {
                    let nameRange = after[0]..<after[listPos]
                    let trailing = after[(listPos + 1)...]
                    guard trailing.allSatisfy({ OV.trailingFillers.contains(t[$0].key) }) else { continue }
                    if verbless, nameRange.count > 3 || nameRange.contains(where: { OV.stopwords.contains(t[$0].key) }) { continue }
                    let name = resolvedName(nameRange)
                    let found = items(from: itemIdx)
                    guard !found.isEmpty else { continue }
                    return ListTarget(name: name, items: found, reason: "Heard “\(ctx.text(Array(p..<(after[listPos] + 1))))”")
                }
                guard verbFirst else { continue }
                // Without the word "list": the name must be one of your lists.
                let trimmedAfter = after.filter { !OV.trailingFillers.contains(t[$0].key) }
                if let lastName = trimmedAfter.last, let known = matchesKnown(trimmedAfter[0]..<(lastName + 1)),
                   trimmedAfter == Array(trimmedAfter[0]...lastName) {
                    let found = items(from: itemIdx)
                    guard !found.isEmpty else { continue }
                    return ListTarget(name: known, items: found, reason: "Heard “\(ctx.text(Array(p...lastName)))”")
                }
            }
        }

        // Hinglish: "groceries list mein doodh aur ande add karo" / "doodh groceries list mein daal do"
        if let listPos = usable.firstIndex(where: { OV.listWords.contains(t[$0].key) }), listPos > 0,
           listPos + 1 < usable.count, OV.hindiIn.contains(t[usable[listPos + 1]].key) {
            let listIdx = usable[listPos]
            var nameRange: Range<Int>?
            for len in stride(from: 3, through: 1, by: -1) where listIdx - len >= start {
                let r = (listIdx - len)..<listIdx
                if matchesKnown(r) != nil {
                    nameRange = r
                    break
                }
            }
            // "meri list mein …" names no list: the items go to the Inbox.
            let nr = nameRange ?? ((listIdx - 1)..<listIdx)
            let namesAList = !OV.possessives.contains(t[nr.lowerBound].key)
            var possessiveStart = namesAList ? nr.lowerBound : listIdx
            while possessiveStart - 1 >= start, OV.possessives.contains(t[possessiveStart - 1].key) { possessiveStart -= 1 }
            let after = usable[(listPos + 2)...].filter { !OV.hindiListVerbs.contains(t[$0].key) && !OV.trailingFillers.contains(t[$0].key) }
            let before = usable.filter { $0 < possessiveStart && !OV.hindiListVerbs.contains(t[$0].key) && !OV.koWords.contains(t[$0].key) }
            let found = items(from: before + after)
            guard !found.isEmpty else { return nil }
            let reason = "Heard “\(ctx.text(Array(possessiveStart...usable[listPos + 1])))”"
            return ListTarget(name: namesAList ? resolvedName(nr) : nil, items: found, reason: reason)
        }
        return nil
    }
}

/// Matches spoken list names to your lists ("grocery" ≈ "Groceries", "किराना" stays as said).
public enum ListNameMatcher {
    public static func keys(_ name: String) -> [String] {
        SpokenTokenizer.tokenize(name).map { singular($0.key) }.filter { !OV.possessives.contains($0) && !OV.listWords.contains($0) }
    }

    public static func singular(_ key: String) -> String {
        if key.count > 4 && key.hasSuffix("ies") { return String(key.dropLast(3)) + "y" }
        if key.count > 3 && key.hasSuffix("s") && !key.hasSuffix("ss") { return String(key.dropLast()) }
        return key
    }

    public static func match(_ spoken: String, in lists: [TaskListInfo]) -> TaskListInfo? {
        let k = keys(spoken)
        guard !k.isEmpty else { return nil }
        return lists.first { keys($0.title) == k }
    }
}

/// Organizer vocabulary, stored as phonetic keys so Roman and Devanagari spellings match.
enum OV {
    static func keys(_ words: [String]) -> Set<String> {
        Set(words.flatMap { SpokenTokenizer.tokenize($0).map(\.key) })
    }

    static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "st", "sr", "jr", "vs", "etc", "approx", "no", "e", "i", "a", "p"]

    static let fillers = SpokenPhraseSet([
        "okay", "ok", "so", "um", "umm", "uh", "uhh", "hmm", "well", "also", "and", "then", "please", "hey",
        "listen", "alright", "all right", "actually", "basically", "right so", "and then", "and also", "oh",
        "one more thing", "another thing", "toh", "aur", "phir", "fir", "acha", "achha", "accha", "haan", "han", "yaar",
        "ek aur (baat|cheez|chiz)", "और", "फिर", "तो", "अच्छा", "हां", "हाँ", "एक और (बात|चीज़|चीज)"
    ])
    static let softLeads = keys(["please", "also", "then", "now", "just", "toh", "तो", "bhi"])
    static let connectors = SpokenPhraseSet([
        "and", "and then", "and also", "then", "also", "plus", "aur", "aur phir", "phir", "fir", "और", "और फिर", "फिर",
        "one more thing", "another thing", "ek aur (baat|cheez|chiz)"
    ])
    static let hindiConnectors = keys(["aur", "और", "phir", "fir", "फिर"])
    static let hindiClauseEnders = keys([
        "hai", "h", "hain", "है", "हैं", "padega", "padegi", "पड़ेगा", "पड़ेगी", "hoga", "hogi", "होगा", "chahiye", "चाहिए",
        "karo", "करो", "dena", "देना", "dijiye", "do"
    ])

    static let imperatives = keys([
        "add", "buy", "get", "call", "phone", "ring", "email", "mail", "text", "message", "whatsapp", "send", "pay",
        "book", "schedule", "reschedule", "cancel", "renew", "order", "pick", "drop", "collect", "bring", "take", "return",
        "submit", "finish", "complete", "start", "prepare", "review", "check", "fix", "clean", "wash", "cook", "water",
        "feed", "write", "read", "watch", "learn", "practice", "practise", "research", "find", "follow", "reply", "respond",
        "ask", "tell", "meet", "visit", "go", "plan", "organise", "organize", "update", "file", "print", "sign", "sort",
        "set", "make", "put", "try", "charge", "backup", "download", "install", "upload", "share", "post", "invite",
        "confirm", "apply", "register", "transfer", "deposit", "withdraw", "move", "change", "replace", "repair",
        "refill", "recharge", "buy", "grab", "remove", "delete", "clear", "fill", "draft", "edit", "test", "ship",
        "deploy", "contact", "message", "inform", "remember"
    ])
    static let starterWords = imperatives.union(keys([
        "i", "we", "let's", "lets", "mujhe", "muje", "hume", "humein", "hamein", "मुझे", "हमें", "kal", "aaj", "parso",
        "कल", "आज", "परसों", "ye", "yeh", "isko", "ise", "यह", "ये", "इसे", "इसको", "remind", "note", "idea", "todo",
        "maybe", "it", "this", "baad", "बाद", "yaad", "याद"
    ]))

    static let laterMarkers = SpokenPhraseSet([
        "(add|put|move|throw|send|save|keep|drop) (this|it|that|these|those|them)? (to|on|in|into|onto) (my|the)? (later)? stack",
        "(add|put|save|keep) (this|it|that|these|those|them)? (to|on|in|into|onto) (my|the)? later (list|pile|queue)?",
        "(to|on|in|into|onto) (my|the) (later)? stack",
        "(my|the)? later stack", "my stack",
        "(look|check|go) (at|into|through|over)? (this|it|that|them)? later",
        "(look|check) (this|it|that) (out|up)? later",
        "(look into|think about|deal with|come back to|get back to|revisit|explore) (this|it|that|them)? later",
        "(save|keep) (this|it|that|them)? for later", "for later", "later",
        "(baad|bad) (mein|me|main|men) (dekhna|dekhenge|dekhunga|dekhungi|dekh|dekhte|dekhlo|dekhna hai|sochna|sochenge|sochte|karna|karenge|karte|padhna|check)?",
        "(baad|bad) ke liye", "later (dekhna|dekhenge|karna|check)",
        "stack (mein|me|main|men) (daal|dal|daalo|dalo|add|rakh|rakho|daalna|dalna)? (do|dena|karo|kar do|kar dena)?",
        "(mere|meri|my) stack (mein|me|main|men)",
        "बाद में (देखना|देखेंगे|देखूंगा|देखूँगा|सोचना|करना|देख)?", "बाद के लिए", "स्टैक में (डाल|डालो|डाल दो|रखो|रख दो)?"
    ])
    /// Where a Hindi command ends: its verb ("… yaad dilana", "… karna hai", "… list mein daal do", "… baad mein dekhna").
    static let hindiCommandEnds = SpokenPhraseSet([
        "yaad (dila|dilana|dilao|dila do|dila dena|dilaana|dilaiye|dilaye|dilaa|dila dijiye)",
        "remind (karna|karo|kar do|kar dena|kar dijiye)", "reminder (laga|lagao|laga do|set karo|set kar do)",
        "याद (दिला|दिलाना|दिलाओ|दिला दो|दिला देना|दिलाइए)", "रिमाइंड (करना|करो|कर दो|कर देना)",
        "(karna|karni) (hai|h|he|padega|padegi|hoga|chahiye)", "(lena|lana|jana|jaana|dena|bhejna|bharna) (hai|h|he|padega)",
        "(करना|करनी) (है|पड़ेगा|होगा|चाहिए)", "(लेना|लाना|जाना|देना|भेजना|भरना) है",
        "(list|lists|लिस्ट|suchi|सूची) (mein|me|main|men|में|par|pe|पर|पे) (add|daal|dal|daalo|dalo|likh|likho|jod|jodo|डाल|डालो|लिखो|जोड़ो|ऐड) (do|dena|de|karo|kar do|kar dena|दो|देना|करो|कर दो)?",
        "(baad|bad) (mein|me|main|men) (dekhna|dekhenge|dekhunga|dekhungi|sochna|sochenge|padhna)",
        "बाद में (देखना|देखेंगे|देखूंगा|देखूँगा|सोचना)"
    ])
    /// Pronouns that point back at the previous item ("buy milk, add it to my stack").
    static let backReferences = keys(["it", "that", "them", "those"])
    /// Starter words that are really a date ("… karna hai, kal subah …").
    static let dateStarters = keys(["kal", "aaj", "parso", "कल", "आज", "परसों"])
    static let laterLeadIns = SpokenPhraseSet([
        "(add|put|save|keep) (this|it|that)? (to|on|in|into) (my|the)? (later)? stack",
        "for later", "later"
    ])
    static let thinkingLeadIns = SpokenPhraseSet([
        "(i am|i'm|im|i was|we are|we're) thinking (about|of)", "thinking (about|of)",
        "i've been thinking (about|of)", "i have been thinking (about|of)", "i was wondering (about|if)?",
        "mai soch (raha|rahi) (hun|hu|tha|thi)", "main soch (raha|rahi) (hun|hu|tha|thi)", "soch (raha|rahi) (hun|hu|tha|thi)"
    ])

    static let reminderMarkers = SpokenPhraseSet([
        "remind me", "remind me (to|about|that|of)", "remind (to|about)", "set (a|an)? reminder (to|for|about|that)?",
        "(a)? reminder (to|for|about|that)?", "alert me (to|about)?", "ping me (to|about)?", "notify me (to|about)?",
        "nudge me (to|about)?", "don't let me forget (to|about)?",
        "yaad (dila|dilana|dilao|dila do|dila dena|dilaana|dilaiye|dilaye|dilaa|dila dijiye)",
        "remind (karna|karo|kar do|kar dena|kar dijiye)", "reminder (laga|lagao|laga do|set karo)",
        "याद (दिला|दिलाना|दिलाओ|दिला दो|दिला देना|दिलाइए)", "रिमाइंड (करना|करो|कर दो|कर देना)"
    ])
    static let reminderLeadIns = SpokenPhraseSet([
        "remind me (to|about|that|of)?", "set (a|an)? reminder (to|for|about|that)?", "(a)? reminder (to|for|about|that)?",
        "alert me (to|about)?", "ping me (to|about)?", "notify me (to|about)?", "nudge me (to|about)?",
        "don't let me forget (to|about)?", "mujhe", "muje", "मुझे"
    ])

    static let taskLeadIns = SpokenPhraseSet([
        "(i|we) (need|have|got|gotta|must|should|ought) (to)?", "(i|we) (will|'ll) (need|have) to",
        "i've got to", "i have got to", "i gotta", "gotta", "need to", "have to", "has to", "got to", "must",
        "(add|create|make) (a|an)? (task|to do|todo|to-do) (to|for|that)?", "(a|an)? (task|todo|to do) (to|for)?",
        "don't forget (to)?", "do not forget (to)?", "remember to", "make sure (to|that|i)?",
        "mujhe", "muje", "hume", "humein", "hamein", "मुझे", "हमें"
    ])
    /// Task lead-ins that are whole commands, so they can stand alone and refer back: "… Add a task."
    static let taskCommands = SpokenPhraseSet([
        "(add|create|make) (a|an)? (task|to do|todo|to-do)", "(a|an)? (task|todo|to do)"
    ])
    static let taskMarkers = SpokenPhraseSet([
        "need to", "have to", "has to", "got to", "gotta", "must", "should", "to do", "todo", "deadline",
        "karna (hai|h|he|padega|padegi|hoga|chahiye)", "karni (hai|h|padegi)", "lena (hai|h|padega)", "lana (hai|h)",
        "jana (hai|h|padega)", "jaana (hai|h|padega)", "dena (hai|h|padega)", "bhejna (hai|h)", "bharna (hai|h)",
        "करना (है|पड़ेगा|होगा|चाहिए)", "लेना है", "लाना है", "जाना है", "देना है", "भेजना है", "भरना है"
    ])
    static let hindiAuxiliaries = keys([
        "hai", "h", "he", "है", "padega", "padegi", "पड़ेगा", "पड़ेगी", "hoga", "hogi", "होगा", "chahiye", "चाहिए"
    ])
    static let hindiImperativeEnds = keys(["karo", "करो", "kar do", "kar dena", "dena", "le aana", "le ana", "lao", "लाओ", "le aao"])

    static let noteMarkers = SpokenPhraseSet([
        "note", "note to self", "note that", "quick note", "make a note", "idea", "my idea", "here's an idea",
        "(i have|i've got|i got|i had) (an)? idea", "random thought", "thought", "what if", "maybe", "i think",
        "(i am|i'm|im|i was) thinking", "i wonder", "i feel", "remember that", "fyi", "socha", "mujhe lagta",
        "idea hai", "note (karo|kar lo|kar lena)", "नोट", "आइडिया", "विचार", "सोचा", "मुझे लगता"
    ])
    static let noteLabels = SpokenPhraseSet([
        "note to self", "note", "quick note", "make a note (that|of)?", "idea", "my idea", "here's an idea",
        "random thought", "thought", "fyi", "नोट", "आइडिया"
    ])
    static let labelJoiners = keys(["is", "that", "hai", "ki", "है", "कि"])

    /// A clause that is only one of these is a sentence cut off after its first word ("Also, I").
    static let subjectPronouns = keys(["i", "we", "main", "mai", "hum", "मैं", "हम"])
    static let continuationPronouns = keys([
        "it", "it's", "its", "this", "that", "they", "he", "she", "which", "ye", "yeh", "vo", "woh", "wo", "यह", "ये", "वो", "वह"
    ])
    static let stopwords = keys([
        "it", "this", "that", "these", "those", "them", "ye", "yeh", "ise", "isko", "is", "isse", "use", "usko", "us",
        "यह", "ये", "इसे", "इसको", "उसे", "to", "the", "a", "an", "my", "about", "for", "of", "on", "in", "me", "mujhe",
        "ko", "ki", "ka", "ke", "hai", "please", "and", "also", "then", "just", "ok", "okay", "so", "karna", "kar", "do",
        "dena", "one", "thing", "too", "as", "well", "को", "का", "की", "के", "है", "भी", "bhi", "mein", "में", "s"
    ])
    static let trailingFillers = keys([
        "please", "okay", "ok", "na", "yaar", "hai", "h", "है", "thanks", "thank", "you", "bhai", "zara", "jaldi"
    ])
    static let leadingGlue = keys(["to", "about", "that", "of", "ki", "ke", "कि", "and", "aur", "और"])
    static let trailingGlue = keys(["to", "and", "aur", "और", "for", "about", "of", "ki", "ke", "ko", "the", "a", "an"])

    static let listWords = keys(["list", "lists", "लिस्ट", "suchi", "सूची"])
    static let listVerbs = keys(["add", "put", "include", "write", "jot", "note", "append", "throw", "stick"])
    static let listPrepositions = keys(["to", "on", "in", "into", "onto"])
    static let possessives = keys(["my", "the", "our", "mere", "meri", "mera", "apni", "apne", "apna", "मेरी", "मेरे", "मेरा"])
    static let itemSeparators = keys(["and", "aur", "और", "plus", "also", "&"])
    static let itemArticles = keys(["a", "an", "some", "the", "more", "bhi"])
    static let inboxListNames = SpokenPhraseSet(["to do", "todo", "to-do", "task", "tasks", "later", "stack", "inbox", "reminder", "reminders"])
    static let hindiIn = keys(["mein", "me", "main", "men", "में", "par", "pe", "पर", "पे"])
    static let koWords = keys(["ko", "को"])
    static let hindiListVerbs = keys([
        "add", "daal", "dal", "daalo", "dalo", "daal do", "likh", "likho", "likh do", "jod", "jodo", "kar", "karo", "karna",
        "do", "dena", "de", "डाल", "डालो", "दो", "लिखो", "जोड़ो", "करो", "करना", "ऐड"
    ])
}
