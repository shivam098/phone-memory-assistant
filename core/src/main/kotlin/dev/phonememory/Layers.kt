package dev.phonememory

import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.ZoneId
import java.util.UUID

enum class ClaimKind(val label: String) {
    STATED_FACT("Stated"),
    USER_CORRECTION("User correction"),
    INFERENCE("Inference"),
    CONFLICT("Conflicting statements"),
    UNKNOWN("Unstated / unknown")
}

data class EpisodeTopic(
    val label: String,
    val span: EvidenceSpan
)

data class EpisodeClaim(
    val kind: ClaimKind,
    val statement: String,
    val spans: List<EvidenceSpan>
)

/**
 * Spoken or written commitment.
 * [owner] is null whenever the speaker/assignee is not explicitly stated.
 * [statedDue] keeps exact spoken wording (e.g. "Friday", "tonight") with [capturedAtMs], never an invented timestamp.
 */
data class EpisodeCommitment(
    val task: String,
    val owner: String?,
    val statedDue: String?,
    val capturedAtMs: Long,
    val span: EvidenceSpan
)

data class EpisodeNumberEntity(
    val expression: String,
    val context: String,
    val span: EvidenceSpan
)

/**
 * Layer 1 derived card for one [Episode]. Rebuildable and disposable; never treated as primary evidence.
 */
data class EpisodeCard(
    val episodeId: UUID,
    val sourceId: UUID,
    val revision: Long,
    val startMs: Long,
    val endMs: Long,
    val startedAtWallMs: Long,
    val localStartDay: String,
    val producer: String,
    val egressBadge: String,
    val topics: List<EpisodeTopic>,
    val keyPoints: List<EpisodeClaim>,
    val commitments: List<EpisodeCommitment>,
    val numbersAndDates: List<EpisodeNumberEntity>,
    val openQuestions: List<EpisodeClaim>
) {
    val isEmpty: Boolean
        get() = topics.isEmpty() && keyPoints.isEmpty() && commitments.isEmpty() &&
            numbersAndDates.isEmpty() && openQuestions.isEmpty()
}

/**
 * Layer 2 derived daily digest for one local calendar day (`YYYY-MM-DD`) in [zoneId].
 * Every item carries direct Layer 0 [EvidenceSpan]s — never citing EpisodeCard or DailyDigest IDs.
 */
data class DailyDigest(
    val localDay: String,
    val zoneId: String,
    val sourceStateSignature: String,
    val producer: String,
    val egressBadge: String,
    val recapClaims: List<EpisodeClaim>,
    val commitments: List<EpisodeCommitment>,
    val unresolvedItems: List<EpisodeClaim>
) {
    val isEmpty: Boolean
        get() = recapClaims.isEmpty() && commitments.isEmpty() && unresolvedItems.isEmpty()
}

object LayerValidation {
    fun segmentLocalDay(source: Source, segment: Segment, zoneId: ZoneId): String {
        val wallMs = if (source.captureMode != null && segment.startMs != null) {
            source.wallTimeAtSessionMs(segment.startMs)
        } else {
            source.createdAt
        }
        return Instant.ofEpochMilli(wallMs).atZone(zoneId).toLocalDate().toString()
    }

    fun segmentWallRangeMs(source: Source, segment: Segment): LongRange {
        return if (source.captureMode != null && segment.startMs != null) {
            val start = source.wallTimeAtSessionMs(segment.startMs)
            val end = source.wallTimeAtSessionMs(segment.endMs ?: segment.startMs)
            start..maxOf(start, end)
        } else {
            source.createdAt..source.createdAt
        }
    }

    fun isValidEpisodeSpan(span: EvidenceSpan, source: Source, allowedSegments: Set<UUID>): Boolean {
        if (span.source != source.id || span.revision != source.revision) return false
        if (span.segment !in allowedSegments) return false
        val resolved = span.resolve(source) ?: return false
        return resolved.isNotBlank()
    }

    /**
     * Returns a sanitized [EpisodeCard] keeping only items whose [EvidenceSpan]s resolve against
     * the live [source] at its current revision and episode segments, or null if invalid/stale.
     */
    fun validateEpisodeCard(card: EpisodeCard, episode: Episode, source: Source): EpisodeCard? {
        if (card.episodeId != episode.id || card.sourceId != source.id || card.revision != source.revision) {
            return null
        }
        val allowed = episode.segmentIds.toSet()
        fun adjustKind(kind: ClaimKind, spans: List<EvidenceSpan>): ClaimKind {
            val anyCorrected = spans.any { sp ->
                source.segments.firstOrNull { it.id == sp.segment }?.provenance == Provenance.USER_CORRECTED
            }
            return if (anyCorrected && kind == ClaimKind.STATED_FACT) ClaimKind.USER_CORRECTION else kind
        }
        val topics = card.topics.filter { isValidEpisodeSpan(it.span, source, allowed) }
        val keyPoints = card.keyPoints.filter {
            it.spans.isNotEmpty() && it.spans.all { sp -> isValidEpisodeSpan(sp, source, allowed) }
        }.map { it.copy(kind = adjustKind(it.kind, it.spans)) }
        val commitments = card.commitments.filter { isValidEpisodeSpan(it.span, source, allowed) }
        val numbers = card.numbersAndDates.filter { isValidEpisodeSpan(it.span, source, allowed) }
        val openQuestions = card.openQuestions.filter {
            it.spans.isNotEmpty() && it.spans.all { sp -> isValidEpisodeSpan(sp, source, allowed) }
        }
        return card.copy(
            topics = topics,
            keyPoints = keyPoints,
            commitments = commitments,
            numbersAndDates = numbers,
            openQuestions = openQuestions
        )
    }

    fun computeDaySignature(localDay: String, zoneId: ZoneId, sources: Collection<Source>): String {
        val entries = mutableListOf<String>()
        for (src in sources.sortedBy { it.id.toString() }) {
            for (seg in src.segments.sortedBy { it.order }) {
                if (segmentLocalDay(src, seg, zoneId) == localDay) {
                    entries.add("${src.id}:${src.revision}:${seg.id}")
                }
            }
        }
        return entries.joinToString("|")
    }

    fun validateDailyDigest(digest: DailyDigest, sourcesById: Map<UUID, Source>): DailyDigest? {
        val zone = ZoneId.of(digest.zoneId)
        val expectedSig = computeDaySignature(digest.localDay, zone, sourcesById.values)
        if (digest.sourceStateSignature != expectedSig) return null

        fun validDaySpan(span: EvidenceSpan): Boolean {
            val src = sourcesById[span.source] ?: return false
            if (src.revision != span.revision) return false
            val seg = src.segments.firstOrNull { it.id == span.segment } ?: return false
            if (segmentLocalDay(src, seg, zone) != digest.localDay) return false
            return !span.resolve(src).isNullOrBlank()
        }

        val recaps = digest.recapClaims.filter { it.spans.isNotEmpty() && it.spans.all(::validDaySpan) }
        val commitments = digest.commitments.filter { validDaySpan(it.span) }
        val unresolved = digest.unresolvedItems.filter { it.spans.isNotEmpty() && it.spans.all(::validDaySpan) }
        return digest.copy(
            recapClaims = recaps,
            commitments = commitments,
            unresolvedItems = unresolved
        )
    }
}

object LayerJsonCodec {
    internal fun encodeSpan(span: EvidenceSpan): JSONObject = JSONObject()
        .put("source", span.source.toString())
        .put("revision", span.revision)
        .put("segment", span.segment.toString())
        .put("from", span.from)
        .put("until", span.until)

    internal fun decodeSpan(obj: JSONObject): EvidenceSpan = EvidenceSpan(
        source = UUID.fromString(obj.getString("source")),
        revision = obj.getLong("revision"),
        segment = UUID.fromString(obj.getString("segment")),
        from = obj.getInt("from"),
        until = obj.getInt("until")
    )

    private fun encodeClaim(claim: EpisodeClaim): JSONObject = JSONObject()
        .put("kind", claim.kind.name)
        .put("statement", claim.statement)
        .put("spans", JSONArray().apply { claim.spans.forEach { put(encodeSpan(it)) } })

    private fun decodeClaim(obj: JSONObject): EpisodeClaim {
        val arr = obj.getJSONArray("spans")
        val spans = List(arr.length()) { decodeSpan(arr.getJSONObject(it)) }
        return EpisodeClaim(
            kind = ClaimKind.valueOf(obj.getString("kind")),
            statement = obj.getString("statement"),
            spans = spans
        )
    }

    private fun encodeCommitment(c: EpisodeCommitment): JSONObject = JSONObject()
        .put("task", c.task)
        .put("owner", c.owner ?: JSONObject.NULL)
        .put("statedDue", c.statedDue ?: JSONObject.NULL)
        .put("capturedAtMs", c.capturedAtMs)
        .put("span", encodeSpan(c.span))

    private fun decodeCommitment(obj: JSONObject): EpisodeCommitment = EpisodeCommitment(
        task = obj.getString("task"),
        owner = if (obj.isNull("owner")) null else obj.getString("owner"),
        statedDue = if (obj.isNull("statedDue")) null else obj.getString("statedDue"),
        capturedAtMs = obj.getLong("capturedAtMs"),
        span = decodeSpan(obj.getJSONObject("span"))
    )

    fun encodeCard(card: EpisodeCard): String = JSONObject()
        .put("episodeId", card.episodeId.toString())
        .put("sourceId", card.sourceId.toString())
        .put("revision", card.revision)
        .put("startMs", card.startMs)
        .put("endMs", card.endMs)
        .put("startedAtWallMs", card.startedAtWallMs)
        .put("localStartDay", card.localStartDay)
        .put("producer", card.producer)
        .put("egressBadge", card.egressBadge)
        .put("topics", JSONArray().apply {
            card.topics.forEach { put(JSONObject().put("label", it.label).put("span", encodeSpan(it.span))) }
        })
        .put("keyPoints", JSONArray().apply { card.keyPoints.forEach { put(encodeClaim(it)) } })
        .put("commitments", JSONArray().apply { card.commitments.forEach { put(encodeCommitment(it)) } })
        .put("numbersAndDates", JSONArray().apply {
            card.numbersAndDates.forEach {
                put(JSONObject().put("expression", it.expression).put("context", it.context).put("span", encodeSpan(it.span)))
            }
        })
        .put("openQuestions", JSONArray().apply { card.openQuestions.forEach { put(encodeClaim(it)) } })
        .toString()

    fun decodeCard(raw: String): EpisodeCard {
        val obj = JSONObject(raw)
        val topicsArr = obj.getJSONArray("topics")
        val kpArr = obj.getJSONArray("keyPoints")
        val commArr = obj.getJSONArray("commitments")
        val numArr = obj.getJSONArray("numbersAndDates")
        val oqArr = obj.getJSONArray("openQuestions")
        return EpisodeCard(
            episodeId = UUID.fromString(obj.getString("episodeId")),
            sourceId = UUID.fromString(obj.getString("sourceId")),
            revision = obj.getLong("revision"),
            startMs = obj.getLong("startMs"),
            endMs = obj.getLong("endMs"),
            startedAtWallMs = obj.getLong("startedAtWallMs"),
            localStartDay = obj.getString("localStartDay"),
            producer = obj.getString("producer"),
            egressBadge = obj.getString("egressBadge"),
            topics = List(topicsArr.length()) {
                val t = topicsArr.getJSONObject(it)
                EpisodeTopic(t.getString("label"), decodeSpan(t.getJSONObject("span")))
            },
            keyPoints = List(kpArr.length()) { decodeClaim(kpArr.getJSONObject(it)) },
            commitments = List(commArr.length()) { decodeCommitment(commArr.getJSONObject(it)) },
            numbersAndDates = List(numArr.length()) {
                val n = numArr.getJSONObject(it)
                EpisodeNumberEntity(n.getString("expression"), n.getString("context"), decodeSpan(n.getJSONObject("span")))
            },
            openQuestions = List(oqArr.length()) { decodeClaim(oqArr.getJSONObject(it)) }
        )
    }

    fun encodeDigest(digest: DailyDigest): String = JSONObject()
        .put("localDay", digest.localDay)
        .put("zoneId", digest.zoneId)
        .put("sourceStateSignature", digest.sourceStateSignature)
        .put("producer", digest.producer)
        .put("egressBadge", digest.egressBadge)
        .put("recapClaims", JSONArray().apply { digest.recapClaims.forEach { put(encodeClaim(it)) } })
        .put("commitments", JSONArray().apply { digest.commitments.forEach { put(encodeCommitment(it)) } })
        .put("unresolvedItems", JSONArray().apply { digest.unresolvedItems.forEach { put(encodeClaim(it)) } })
        .toString()

    fun decodeDigest(raw: String): DailyDigest {
        val obj = JSONObject(raw)
        val rcArr = obj.getJSONArray("recapClaims")
        val commArr = obj.getJSONArray("commitments")
        val unArr = obj.getJSONArray("unresolvedItems")
        return DailyDigest(
            localDay = obj.getString("localDay"),
            zoneId = obj.getString("zoneId"),
            sourceStateSignature = obj.getString("sourceStateSignature"),
            producer = obj.getString("producer"),
            egressBadge = obj.getString("egressBadge"),
            recapClaims = List(rcArr.length()) { decodeClaim(rcArr.getJSONObject(it)) },
            commitments = List(commArr.length()) { decodeCommitment(commArr.getJSONObject(it)) },
            unresolvedItems = List(unArr.length()) { decodeClaim(unArr.getJSONObject(it)) }
        )
    }
}
