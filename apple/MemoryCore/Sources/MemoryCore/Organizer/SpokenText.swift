import Foundation

/// One spoken word with its position in the transcript.
public struct SpokenToken: Equatable, Sendable {
    /// Lowercased NFC text; digits from any script become ASCII.
    public var raw: String
    /// Cross-script phonetic key from `HinglishNormalizer` (Devanagari and Roman spellings meet here).
    public var key: String
    /// Unicode-scalar offsets in the tokenized text.
    public var range: Range<Int>

    public var intValue: Int? { Int(raw) }
}

/// Splits spoken text into words while keeping Unicode-scalar offsets (the unit `EvidenceSpan` uses).
public enum SpokenTokenizer {
    public static func tokenize(_ text: String) -> [SpokenToken] {
        let scalars = Array(text.unicodeScalars)
        var tokens: [SpokenToken] = []
        var i = 0
        while i < scalars.count {
            guard isWordScalar(scalars[i]) else {
                i += 1
                continue
            }
            let start = i
            var buffer = String.UnicodeScalarView()
            while i < scalars.count {
                let sc = scalars[i]
                if isWordScalar(sc) {
                    buffer.append(asciiDigit(sc) ?? sc)
                    i += 1
                    continue
                }
                // Keep clock times like 5:30 or 5.30 together as "5:30".
                if (sc == ":" || sc == "."), allDigits(buffer), buffer.count <= 2, i + 2 < scalars.count,
                   let d1 = asciiDigit(scalars[i + 1]), let d2 = asciiDigit(scalars[i + 2]),
                   !(i + 3 < scalars.count && asciiDigit(scalars[i + 3]) != nil) {
                    buffer.append(":")
                    buffer.append(d1)
                    buffer.append(d2)
                    i += 3
                    continue
                }
                break
            }
            let raw = String(buffer).precomposedStringWithCanonicalMapping.lowercased()
            tokens.append(SpokenToken(raw: raw, key: key(for: raw), range: start..<i))
        }
        return tokens
    }

    static func key(for raw: String) -> String {
        if raw.unicodeScalars.allSatisfy({ ($0.value >= 0x30 && $0.value <= 0x39) || $0 == ":" }) {
            return raw
        }
        return HinglishNormalizer.normalizeToken(raw)
    }

    static func isWordScalar(_ sc: Unicode.Scalar) -> Bool {
        if sc.value == 0x200C || sc.value == 0x200D { return true }
        switch sc.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber:
            return true
        default:
            return false
        }
    }

    static func asciiDigit(_ sc: Unicode.Scalar) -> Unicode.Scalar? {
        guard sc.properties.numericType == .decimal, let v = sc.properties.numericValue,
              v >= 0, v <= 9 else { return nil }
        return Unicode.Scalar(UInt32(0x30 + Int(v)))
    }

    private static func allDigits(_ view: String.UnicodeScalarView) -> Bool {
        !view.isEmpty && view.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }
}

/// A set of spoken phrases written like `"remind me (to|about)?"` and matched on phonetic keys,
/// so one pattern covers Roman and Devanagari spellings of the same Hinglish word.
public struct SpokenPhraseSet: Sendable {
    let phrases: [[String]]
    private let byFirstKey: [String: [[String]]]

    public init(_ patterns: [String]) {
        var all: [[String]] = []
        for p in patterns {
            all.append(contentsOf: SpokenPhraseSet.expand(p))
        }
        var seen = Set<[String]>()
        phrases = all.filter { !$0.isEmpty && seen.insert($0).inserted }
        var index: [String: [[String]]] = [:]
        for p in phrases {
            index[p[0], default: []].append(p)
        }
        byFirstKey = index
    }

    /// End index (exclusive) of the longest phrase that starts at `start`.
    public func longestMatch(in tokens: [SpokenToken], at start: Int, limit: Int? = nil) -> Int? {
        let end = limit ?? tokens.count
        guard start < end, let candidates = byFirstKey[tokens[start].key] else { return nil }
        var best: Int?
        for phrase in candidates where start + phrase.count <= end {
            var ok = true
            for (offset, key) in phrase.enumerated() where tokens[start + offset].key != key {
                ok = false
                break
            }
            if ok, best == nil || start + phrase.count > best! {
                best = start + phrase.count
            }
        }
        return best
    }

    /// First match at or after `from` (longest at that position).
    public func firstMatch(in tokens: [SpokenToken], from: Int, to: Int) -> Range<Int>? {
        var i = from
        while i < to {
            if let end = longestMatch(in: tokens, at: i, limit: to) {
                return i..<end
            }
            i += 1
        }
        return nil
    }

    public func allMatches(in tokens: [SpokenToken], from: Int, to: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var i = from
        while i < to {
            if let end = longestMatch(in: tokens, at: i, limit: to) {
                out.append(i..<end)
                i = end
            } else {
                i += 1
            }
        }
        return out
    }

    public func contains(_ key: String) -> Bool {
        byFirstKey[key]?.contains(where: { $0.count == 1 }) ?? false
    }

    /// Expands `"(look at|check) (this|it)? later"` into every concrete word sequence (as keys).
    static func expand(_ pattern: String) -> [[String]] {
        var results: [[String]] = [[]]
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == " " {
                i += 1
                continue
            }
            if c == "(" {
                var j = i + 1
                while j < chars.count && chars[j] != ")" { j += 1 }
                let inner = String(chars[(i + 1)..<min(j, chars.count)])
                i = j + 1
                var optional = false
                if i < chars.count && chars[i] == "?" {
                    optional = true
                    i += 1
                }
                var options = inner.split(separator: "|", omittingEmptySubsequences: false).map { keys(of: String($0)) }
                if optional { options.append([]) }
                results = results.flatMap { r in options.map { r + $0 } }
                continue
            }
            var j = i
            while j < chars.count && chars[j] != " " && chars[j] != "(" { j += 1 }
            let word = String(chars[i..<j])
            i = j
            let k = keys(of: word)
            results = results.map { $0 + k }
        }
        return results
    }

    private static func keys(of text: String) -> [String] {
        SpokenTokenizer.tokenize(text).map(\.key)
    }
}

extension Array where Element == SpokenToken {
    /// The original text covered by tokens `range`, keeping the speaker's own separators
    /// between adjacent kept words and joining across removed words with a single space.
    func text(in source: [Unicode.Scalar], keeping indices: [Int]) -> String {
        var out = String.UnicodeScalarView()
        var previous: Int?
        for idx in indices {
            let tok = self[idx]
            if let p = previous {
                if p == idx - 1 {
                    let gap = source[self[p].range.upperBound..<tok.range.lowerBound]
                    let cleaned = gap.filter { !SpokenText.isClauseBreak($0) }
                    if cleaned.isEmpty || cleaned.allSatisfy({ $0.properties.isWhitespace }) {
                        out.append(" ")
                    } else {
                        out.append(contentsOf: cleaned)
                    }
                } else {
                    out.append(" ")
                }
            }
            out.append(contentsOf: source[tok.range])
            previous = idx
        }
        return String(out)
    }
}

enum SpokenText {
    static func isClauseBreak(_ sc: Unicode.Scalar) -> Bool {
        sc == "." || sc == "!" || sc == "?" || sc == "\n" || sc == "\u{0964}" || sc == "\u{0965}" || sc == ";"
    }

    /// Uppercases a leading Latin letter; other scripts are left as spoken.
    static func capitalizeFirst(_ s: String) -> String {
        guard let first = s.unicodeScalars.first,
              first.value >= 0x61, first.value <= 0x7A else { return s }
        return String(Character(first).uppercased()) + String(s.unicodeScalars.dropFirst())
    }

    static func trimmed(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let edge = CharacterSet(charactersIn: ",;:-–—.!?।॥\"'“”‘’()[]").union(.whitespacesAndNewlines)
        t = t.trimmingCharacters(in: edge)
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        return t
    }
}
