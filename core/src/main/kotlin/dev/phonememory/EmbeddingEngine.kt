package dev.phonememory

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.sqrt

interface EmbeddingEngine {
    val id: String
    val dimension: Int
    fun isAvailable(): Boolean
    fun embed(text: String, isQuery: Boolean = false): FloatArray
}

object VectorMath {
    fun l2Normalize(vec: FloatArray): FloatArray {
        var sumSq = 0.0
        for (v in vec) sumSq += v.toDouble() * v.toDouble()
        val norm = sqrt(sumSq).toFloat()
        if (norm <= 1e-8f) return vec
        val out = FloatArray(vec.size)
        for (i in vec.indices) out[i] = vec[i] / norm
        return out
    }

    fun cosineSimilarity(a: FloatArray, b: FloatArray): Float {
        if (a.isEmpty() || a.size != b.size) return 0f
        var dot = 0f
        var normA = 0f
        var normB = 0f
        for (i in a.indices) {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        val denom = sqrt(normA) * sqrt(normB)
        return if (denom <= 1e-8f) 0f else dot / denom
    }

    fun exactTopK(
        queryVector: FloatArray,
        candidates: Iterable<Pair<UUID, FloatArray>>,
        k: Int,
        minSimilarity: Float = 0.25f
    ): List<Pair<UUID, Float>> {
        if (k <= 0 || queryVector.isEmpty()) return emptyList()
        return candidates
            .map { (id, vec) -> id to cosineSimilarity(queryVector, vec) }
            .filter { it.second >= minSimilarity }
            .sortedWith(compareByDescending<Pair<UUID, Float>> { it.second }.thenBy { it.first.toString() })
            .take(k)
    }

    fun encodeFloats(vec: FloatArray): ByteArray {
        val buf = ByteBuffer.allocate(vec.size * 4).order(ByteOrder.LITTLE_ENDIAN)
        for (v in vec) buf.putFloat(v)
        return buf.array()
    }

    fun decodeFloats(bytes: ByteArray): FloatArray {
        require(bytes.size % 4 == 0) { "Invalid float vector byte length" }
        val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        return FloatArray(bytes.size / 4) { buf.getFloat() }
    }

    /**
     * Reciprocal Rank Fusion over ranked candidate lists.
     * Higher scores rank first; ties break by first-seen priority (so exact FTS5 rank-1 beats embedding-only rank-1).
     */
    fun reciprocalRankFusion(
        rankedLists: List<List<UUID>>,
        rrfK: Int = 60,
        limit: Int = 20
    ): List<Pair<UUID, Double>> {
        val scores = linkedMapOf<UUID, Double>()
        val firstSeenOrder = linkedMapOf<UUID, Int>()
        var ordinal = 0
        for (list in rankedLists) {
            list.forEachIndexed { idx, id ->
                val rank = idx + 1
                scores[id] = (scores[id] ?: 0.0) + (1.0 / (rrfK + rank))
                if (id !in firstSeenOrder) firstSeenOrder[id] = ordinal++
            }
        }
        return scores.entries
            .sortedWith(
                compareByDescending<Map.Entry<UUID, Double>> { it.value }
                    .thenBy { firstSeenOrder[it.key] ?: Int.MAX_VALUE }
            )
            .take(limit)
            .map { it.key to it.value }
    }
}

/**
 * Deterministic multilingual character + cross-script phonetic n-gram feature embedder.
 * Used in unit/conformance tests and when comparing FTS-only vs hybrid RRF without external model files.
 */
class CrossScriptFeatureEmbedder(override val dimension: Int = 192) : EmbeddingEngine {
    override val id: String = "local-cross-script-ngram-$dimension"
    override fun isAvailable(): Boolean = true

    private val stopTokens = setOf(
        "ka", "ki", "ke", "ko", "hai", "he", "ho", "hoga", "aur",
        "is", "in", "the", "to", "my", "did", "what", "will",
        "kab", "kya", "kahan", "kaunsa", "kitne", "baje"
    )

    override fun embed(text: String, isQuery: Boolean): FloatArray {
        val vec = FloatArray(dimension)
        val rawTokens = HinglishNormalizer.searchKeyTokens(text)
        val tokens = rawTokens.filterNot { it in stopTokens }.ifEmpty { rawTokens }
        for (tok in tokens) {
            accumulateFeature(vec, "tok:$tok", 2.5f)
            val padded = "^$tok$"
            for (n in 3..4) {
                if (padded.length >= n) {
                    for (i in 0..(padded.length - n)) {
                        accumulateFeature(vec, "ng:${padded.substring(i, i + n)}", 1.0f)
                    }
                }
            }
        }
        return VectorMath.l2Normalize(vec)
    }

    private fun accumulateFeature(vec: FloatArray, feature: String, weight: Float) {
        var h = -0x7ee3623b
        for (ch in feature) {
            h = (h xor ch.code) * 0x01000193
        }
        val idx = (h and 0x7fffffff) % vec.size
        val sign = if ((h ushr 31) == 0) 1f else -1f
        vec[idx] += sign * weight
    }
}
