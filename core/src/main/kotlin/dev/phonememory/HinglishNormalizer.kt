package dev.phonememory

import java.text.Normalizer
import java.util.Locale

/**
 * Deterministic on-device cross-script Hinglish (Devanagari <-> Latin) phonetic normalizer.
 *
 * Normalized tokens are derived search keys only and must never replace source quotations.
 */
object HinglishNormalizer {
    private val splitNonWord = Regex("[^\\p{L}\\p{M}\\p{N}]+")

    private val independentVowels = mapOf(
        'अ' to "a",
        'आ' to "a",
        'इ' to "i",
        'ई' to "i",
        'उ' to "u",
        'ऊ' to "u",
        'ऋ' to "ri",
        'ए' to "e",
        'ऐ' to "ai",
        'ओ' to "o",
        'औ' to "au",
        'ऑ' to "o",
        'ऍ' to "e"
    )

    private val matras = mapOf(
        'ा' to "a",
        'ि' to "i",
        'ी' to "i",
        'ु' to "u",
        'ू' to "u",
        'ृ' to "ri",
        'े' to "e",
        'ै' to "ai",
        'ो' to "o",
        'ौ' to "au",
        'ॉ' to "o",
        'ॅ' to "e"
    )

    private val longMatras = setOf('ा', 'ी', 'ू', 'े', 'ै', 'ो', 'ौ')

    private val consonants = mapOf(
        'क' to "k", 'ख' to "kh", 'ग' to "g", 'घ' to "gh", 'ङ' to "n",
        'च' to "ch", 'छ' to "chh", 'ज' to "j", 'झ' to "jh", 'ञ' to "n",
        'ट' to "t", 'ठ' to "th", 'ड' to "d", 'ढ' to "dh", 'ण' to "n",
        'त' to "t", 'थ' to "th", 'द' to "d", 'ध' to "dh", 'न' to "n",
        'प' to "p", 'फ' to "ph", 'ब' to "b", 'भ' to "bh", 'म' to "m",
        'य' to "y", 'र' to "r", 'ल' to "l", 'व' to "v", 'ळ' to "l",
        'श' to "sh", 'ष' to "sh", 'स' to "s", 'ह' to "h",
        '\u0958' to "q", '\u0959' to "kh", '\u095A' to "gh", '\u095B' to "z",
        '\u095C' to "r", '\u095D' to "rh", '\u095E' to "f"
    )

    private val nuktaPrecomposed = mapOf(
        'क' to "q",
        'ख' to "kh",
        'ग' to "gh",
        'ज' to "z",
        'ड' to "r",
        'ढ' to "rh",
        'फ' to "f"
    )

    private val devanagariDigits = mapOf(
        '०' to '0', '१' to '1', '२' to '2', '३' to '3', '४' to '4',
        '५' to '5', '६' to '6', '७' to '7', '८' to '8', '९' to '9'
    )

    private const val VIRAMA = '्'
    private const val NUKTA = '़'

    fun normalizeToken(raw: String): String {
        val nfc = Normalizer.normalize(raw.trim(), Normalizer.Form.NFC).lowercase(Locale.ROOT)
        if (nfc.isEmpty()) return ""
        val latin = if (nfc.any { it.code in 0x0900..0x097F }) transliterateDevanagari(nfc) else nfc
        return foldPhoneticLatin(latin)
    }

    fun searchKeyTokens(text: String): List<String> {
        val nfc = Normalizer.normalize(text, Normalizer.Form.NFC)
        return splitNonWord.split(nfc)
            .map { normalizeToken(it) }
            .filter { it.isNotEmpty() }
    }

    fun searchKeysString(text: String): String = searchKeyTokens(text).distinct().joinToString(" ")

    fun areEquivalent(a: String, b: String): Boolean {
        val na = normalizeToken(a)
        val nb = normalizeToken(b)
        return na.isNotEmpty() && na == nb
    }

    private fun transliterateDevanagari(token: String): String {
        val out = StringBuilder(token.length * 2)
        var i = 0
        var syllableCount = 0
        while (i < token.length) {
            val ch = token[i]
            val digit = devanagariDigits[ch]
            if (digit != null) {
                out.append(digit)
                i++
                continue
            }
            val indepVowel = independentVowels[ch]
            if (indepVowel != null) {
                out.append(indepVowel)
                syllableCount++
                i++
                if (i < token.length && (token[i] == 'ं' || token[i] == 'ँ')) {
                    out.append('n')
                    i++
                }
                continue
            }
            if (ch == 'ं' || ch == 'ँ') {
                out.append('n')
                i++
                continue
            }
            if (ch == 'ः') {
                out.append('h')
                i++
                continue
            }
            val hasNukta = i + 1 < token.length && token[i + 1] == NUKTA
            val baseConsonant = if (hasNukta) nuktaPrecomposed[ch] ?: consonants[ch] else consonants[ch]
            if (baseConsonant != null) {
                val precededByVirama = i > 0 && token[i - 1] == VIRAMA
                out.append(baseConsonant)
                i += if (hasNukta) 2 else 1

                if (i < token.length && token[i] == VIRAMA) {
                    i++
                    continue
                }
                val matra = if (i < token.length) matras[token[i]] else null
                if (matra != null) {
                    out.append(matra)
                    syllableCount++
                    i++
                } else {
                    var postIdx = i
                    var nasalAfter = false
                    if (postIdx < token.length && (token[postIdx] == 'ं' || token[postIdx] == 'ँ')) {
                        nasalAfter = true
                        postIdx++
                    }
                    val atWordEnd = postIdx >= token.length
                    val syncopeMedial = !atWordEnd && !nasalAfter && !precededByVirama &&
                        syllableCount >= 1 && isSingleConsonantWithLongMatra(token, postIdx)
                    val dropFinalSchwa = atWordEnd && !nasalAfter && syllableCount >= 1
                    if (!dropFinalSchwa && !syncopeMedial) {
                        out.append('a')
                        syllableCount++
                    }
                }
                if (i < token.length && (token[i] == 'ं' || token[i] == 'ँ')) {
                    val nextChar = if (i + 1 < token.length) token[i + 1] else null
                    val nasal = if (nextChar != null && nextChar in setOf('प', 'फ', 'ब', 'भ', 'म')) 'm' else 'n'
                    out.append(nasal)
                    i++
                }
                continue
            }
            if (ch.isLetterOrDigit()) {
                out.append(ch)
            }
            i++
        }
        return out.toString()
    }

    private fun isSingleConsonantWithLongMatra(token: String, idx: Int): Boolean {
        if (idx >= token.length) return false
        var pos = idx
        if (token[pos] !in consonants) return false
        pos++
        if (pos < token.length && token[pos] == NUKTA) pos++
        return pos < token.length && token[pos] in longMatras
    }

    private fun foldPhoneticLatin(input: String): String {
        var s = input.lowercase(Locale.ROOT)
            .replace("aa", "a")
            .replace("ee", "i")
            .replace("oo", "u")
            .replace('w', 'v')
            .replace("shh", "sh")
            .replace("chh", "ch")

        // Collapse geminate ASCII consonants (e.g. dibba -> diba, dilli -> dili) while keeping 'ch', 'sh', 'th', etc.
        val dedup = StringBuilder(s.length)
        for (ch in s) {
            if (dedup.isNotEmpty() && dedup.last() == ch && ch in 'a'..'z' && ch !in "aeiou") {
                continue
            }
            dedup.append(ch)
        }
        s = dedup.toString()

        if (s.length > 3 && s.endsWith("aya")) {
            s = s.dropLast(1) // taya -> tay, naya -> nay
        }
        if (s.length >= 4 && s.endsWith("ahin")) {
            s = s.dropLast(1) // nahin -> nahi, kahin -> kahi, yahin -> yahi
        }
        if (s.length >= 5 && (s.endsWith("sar") || s.endsWith("sor") || s.endsWith("ser"))) {
            s = s.dropLast(2) + "r" // sensar / sensor -> sensr
        }
        return s
    }
}
