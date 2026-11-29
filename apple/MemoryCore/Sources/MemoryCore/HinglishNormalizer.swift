import Foundation

/// Deterministic on-device cross-script Hinglish (Devanagari <-> Latin) phonetic normalizer.
/// Normalized tokens are derived search keys only and must never replace source quotations.
public enum HinglishNormalizer {
    private static let independentVowels: [UInt32: String] = [
        0x0905: "a",  0x0906: "a",  0x0907: "i",  0x0908: "i",
        0x0909: "u",  0x090A: "u",  0x090B: "ri", 0x090F: "e",
        0x0910: "ai", 0x0913: "o",  0x0914: "au", 0x0911: "o", 0x090D: "e"
    ]

    private static let matras: [UInt32: String] = [
        0x093E: "a",  0x093F: "i",  0x0940: "i",  0x0941: "u",
        0x0942: "u",  0x0943: "ri", 0x0947: "e",  0x0948: "ai",
        0x094B: "o",  0x094C: "au", 0x0949: "o",  0x0945: "e"
    ]

    private static let longMatras: Set<UInt32> = [0x093E, 0x0940, 0x0942, 0x0947, 0x0948, 0x094B, 0x094C]

    private static let consonants: [UInt32: String] = [
        0x0915: "k",  0x0916: "kh", 0x0917: "g",  0x0918: "gh", 0x0919: "n",
        0x091A: "ch", 0x091B: "chh", 0x091C: "j", 0x091D: "jh", 0x091E: "n",
        0x091F: "t",  0x0920: "th", 0x0921: "d",  0x0922: "dh", 0x0923: "n",
        0x0924: "t",  0x0925: "th", 0x0926: "d",  0x0927: "dh", 0x0928: "n",
        0x0929: "n",
        0x092A: "p",  0x092B: "ph", 0x092C: "b",  0x092D: "bh", 0x092E: "m",
        0x092F: "y",  0x0930: "r",  0x0931: "r",  0x0932: "l",  0x0933: "l",
        0x0935: "v",  0x0936: "sh", 0x0937: "sh", 0x0938: "s",  0x0939: "h",
        0x0958: "q",  0x0959: "kh", 0x095A: "gh", 0x095B: "z",  0x095C: "r",
        0x095D: "rh", 0x095E: "f",  0x095F: "y"
    ]

    private static let nuktaPrecomposed: [UInt32: String] = [
        0x0915: "q", 0x0916: "kh", 0x0917: "gh", 0x091C: "z",
        0x0921: "r", 0x0922: "rh", 0x092B: "f"
    ]

    private static let devanagariDigits: [UInt32: String] = [
        0x0966: "0", 0x0967: "1", 0x0968: "2", 0x0969: "3", 0x096A: "4",
        0x096B: "5", 0x096C: "6", 0x096D: "7", 0x096E: "8", 0x096F: "9"
    ]

    private static let labialConsonants: Set<UInt32> = [0x092A, 0x092B, 0x092C, 0x092D, 0x092E]
    private static let virama: UInt32 = 0x094D
    private static let nukta: UInt32 = 0x093C
    private static let anusvara: UInt32 = 0x0902
    private static let chandrabindu: UInt32 = 0x0901
    private static let visarga: UInt32 = 0x0903

    public static func normalizeToken(_ raw: String) -> String {
        let nfc = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        guard !nfc.isEmpty else { return "" }
        let scalars = Array(nfc.unicodeScalars).map(\.value)
        let hasDeva = scalars.contains { (0x0900...0x097F).contains($0) }
        let latin = hasDeva ? transliterateDevanagari(scalars) : nfc
        return foldPhoneticLatin(latin)
    }

    public static func searchKeyTokens(_ text: String) -> [String] {
        let nfc = text.precomposedStringWithCanonicalMapping
        var tokens: [String] = []
        var cur = ""
        for sc in nfc.unicodeScalars {
            let cp = sc.value
            let isDevaMarkOrLetter = (0x0900...0x097F).contains(cp) && cp != 0x0964 && cp != 0x0965
            let isAlnum = CharacterSet.alphanumerics.contains(sc)
            if isDevaMarkOrLetter || isAlnum {
                cur.unicodeScalars.append(sc)
            } else if !cur.isEmpty {
                let norm = normalizeToken(cur)
                if !norm.isEmpty { tokens.append(norm) }
                cur = ""
            }
        }
        if !cur.isEmpty {
            let norm = normalizeToken(cur)
            if !norm.isEmpty { tokens.append(norm) }
        }
        return tokens
    }

    public static func searchKeysString(_ text: String) -> String {
        var unique: [String] = []
        var seen = Set<String>()
        for t in searchKeyTokens(text) where seen.insert(t).inserted {
            unique.append(t)
        }
        return unique.joined(separator: " ")
    }

    public static func areEquivalent(_ a: String, _ b: String) -> Bool {
        let na = normalizeToken(a)
        let nb = normalizeToken(b)
        return !na.isEmpty && na == nb
    }

    private static func transliterateDevanagari(_ token: [UInt32]) -> String {
        var out = ""
        var i = 0
        var syllableCount = 0

        while i < token.count {
            let cp = token[i]
            if let d = devanagariDigits[cp] {
                out.append(d)
                i += 1
                continue
            }
            if let iv = independentVowels[cp] {
                out.append(iv)
                syllableCount += 1
                i += 1
                if i < token.count && (token[i] == anusvara || token[i] == chandrabindu) {
                    out.append("n")
                    i += 1
                }
                continue
            }
            if cp == anusvara || cp == chandrabindu {
                out.append("n")
                i += 1
                continue
            }
            if cp == visarga {
                out.append("h")
                i += 1
                continue
            }
            let hasNukta = (i + 1 < token.count) && (token[i + 1] == nukta)
            let baseCons = hasNukta ? (nuktaPrecomposed[cp] ?? consonants[cp]) : consonants[cp]
            if let baseCons {
                let precededByVirama = i > 0 && token[i - 1] == virama
                out.append(baseCons)
                i += hasNukta ? 2 : 1

                if i < token.count && token[i] == virama {
                    i += 1
                    continue
                }
                if i < token.count, let matra = matras[token[i]] {
                    out.append(matra)
                    syllableCount += 1
                    i += 1
                } else {
                    var postIdx = i
                    var nasalAfter = false
                    if postIdx < token.count && (token[postIdx] == anusvara || token[postIdx] == chandrabindu) {
                        nasalAfter = true
                        postIdx += 1
                    }
                    let atWordEnd = postIdx >= token.count
                    let syncopeMedial = !atWordEnd && !nasalAfter && !precededByVirama &&
                        syllableCount >= 1 && isSingleConsonantWithLongMatra(token, idx: postIdx)
                    let dropFinalSchwa = atWordEnd && !nasalAfter && syllableCount >= 1
                    if !dropFinalSchwa && !syncopeMedial {
                        out.append("a")
                        syllableCount += 1
                    }
                }
                if i < token.count && (token[i] == anusvara || token[i] == chandrabindu) {
                    let nextCp = (i + 1 < token.count) ? token[i + 1] : nil
                    let nasal = (nextCp != nil && labialConsonants.contains(nextCp!)) ? "m" : "n"
                    out.append(nasal)
                    i += 1
                }
                continue
            }
            if let sc = UnicodeScalar(cp), CharacterSet.alphanumerics.contains(sc) {
                out.unicodeScalars.append(sc)
            }
            i += 1
        }
        return out
    }

    private static func isSingleConsonantWithLongMatra(_ token: [UInt32], idx: Int) -> Bool {
        guard idx < token.count else { return false }
        var pos = idx
        guard consonants[token[pos]] != nil else { return false }
        pos += 1
        if pos < token.count && token[pos] == nukta { pos += 1 }
        return pos < token.count && longMatras.contains(token[pos])
    }

    private static func foldPhoneticLatin(_ input: String) -> String {
        var s = input.lowercased()
            .replacingOccurrences(of: "aa", with: "a")
            .replacingOccurrences(of: "ee", with: "i")
            .replacingOccurrences(of: "oo", with: "u")
            .replacingOccurrences(of: "w", with: "v")
            .replacingOccurrences(of: "shh", with: "sh")
            .replacingOccurrences(of: "chh", with: "ch")

        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        var dedup = ""
        for ch in s {
            if let last = dedup.last,
               last == ch,
               ch >= "a" && ch <= "z",
               !vowels.contains(ch) {
                continue
            }
            dedup.append(ch)
        }
        s = dedup

        if s.count > 3 && s.hasSuffix("aya") {
            s.removeLast()
        }
        if s.count >= 4 && s.hasSuffix("ahin") {
            s.removeLast()
        }
        if s.count >= 5 && (s.hasSuffix("sar") || s.hasSuffix("sor") || s.hasSuffix("ser")) {
            s.removeLast(2)
            s.append("r")
        }
        return s
    }
}
