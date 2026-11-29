package dev.phonememory

import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.time.Instant
import java.time.ZoneId
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference

enum class CapabilityKind(val label: String) {
    SPEECH_ASR("Speech transcription"),
    EPISODE_AND_DIGEST("Episode & Daily Digest"),
    QUESTION_ANSWERING("Question answering")
}

enum class ProviderKind(val label: String) {
    LOCAL("On device"),
    CLOUD("Cloud (BYOK)")
}

enum class CredentialClass {
    /** Unlocked-only vault credential for interactive cloud cards, digests, Q&A, or unlocked ASR. */
    VAULT_CLOUD,
    /** Dedicated pending-class credential explicitly opted in for locked background Cloud ASR. */
    PENDING_CLOUD_ASR
}

enum class CloudRequestKind {
    QUESTION,
    EPISODE_CARD,
    DAILY_DIGEST,
    CLOUD_ASR
}

enum class ProviderErrorCode {
    BLOCKED_BY_OFFLINE_ONLY,
    LOCAL_MODEL_UNAVAILABLE,
    MISSING_CLOUD_CONFIG,
    MISSING_CREDENTIAL,
    LOCKED_VAULT_CREDENTIAL_FORBIDDEN,
    INSECURE_ENDPOINT,
    NETWORK_OR_HTTP_ERROR,
    INVALID_PROVIDER_OUTPUT
}

data class ProviderFailure(
    val code: ProviderErrorCode,
    val message: String,
    val canOfferExplicitLocalAction: Boolean = false
)

sealed class ProviderOutcome<out T> {
    data class Success<T>(val value: T, val egressBadge: String, val producer: String) : ProviderOutcome<T>()
    data class Failure(val error: ProviderFailure) : ProviderOutcome<Nothing>()
}

data class CloudEndpointConfig(
    val endpointUrl: String,
    val modelId: String,
    val credentialKeyId: String
) {
    val destinationLabel: String
        get() = try {
            val host = URI(endpointUrl.trim()).host
            if (host.isNullOrBlank()) "unconfigured" else "$host ($modelId)"
        } catch (_: Exception) {
            "invalid-endpoint"
        }
}

data class ProviderSettings(
    val offlineOnly: Boolean = true,
    val selections: Map<CapabilityKind, ProviderKind> = mapOf(
        CapabilityKind.SPEECH_ASR to ProviderKind.LOCAL,
        CapabilityKind.EPISODE_AND_DIGEST to ProviderKind.LOCAL,
        CapabilityKind.QUESTION_ANSWERING to ProviderKind.LOCAL
    ),
    val cloudConfigs: Map<CapabilityKind, CloudEndpointConfig> = emptyMap(),
    val allowLockedCloudAsr: Boolean = false
) {
    fun providerFor(capability: CapabilityKind): ProviderKind =
        selections[capability] ?: ProviderKind.LOCAL
}

interface CloudCredentialStore {
    fun getApiKey(credentialKeyId: String, credentialClass: CredentialClass, deviceUnlocked: Boolean): CharArray?
    fun putApiKey(credentialKeyId: String, credentialClass: CredentialClass, apiKey: CharArray)
    fun removeApiKey(credentialKeyId: String, credentialClass: CredentialClass)
}

class InMemoryCredentialStore : CloudCredentialStore {
    private val map = mutableMapOf<Pair<String, CredentialClass>, ByteArray>()

    @Synchronized override fun getApiKey(
        credentialKeyId: String,
        credentialClass: CredentialClass,
        deviceUnlocked: Boolean
    ): CharArray? {
        if (credentialClass == CredentialClass.VAULT_CLOUD && !deviceUnlocked) {
            return null
        }
        val bytes = map[credentialKeyId to credentialClass] ?: return null
        return String(bytes, Charsets.UTF_8).toCharArray()
    }

    @Synchronized override fun putApiKey(credentialKeyId: String, credentialClass: CredentialClass, apiKey: CharArray) {
        map[credentialKeyId to credentialClass]?.fill(0)
        map[credentialKeyId to credentialClass] = String(apiKey).toByteArray(Charsets.UTF_8)
    }

    @Synchronized override fun removeApiKey(credentialKeyId: String, credentialClass: CredentialClass) {
        map.remove(credentialKeyId to credentialClass)?.fill(0)
    }
}

object EgressBadges {
    const val OFFLINE = "Offline"

    fun cloudSnippets(count: Int, destination: String): String =
        "Cloud · $count ${if (count == 1) "snippet" else "snippets"} · $destination"

    fun cloudAudio(durationSeconds: Long, destination: String): String =
        "Cloud · audio (${maxOf(1L, durationSeconds)}s) · $destination"
}

data class MinimizedSnippetRef(
    val opaqueId: String,
    val sourceId: UUID,
    val revision: Long,
    val segmentId: UUID,
    val relativeTime: String,
    val text: String
)

data class BuiltCloudPayload(
    val requestKind: CloudRequestKind,
    val jsonBody: String,
    val snippetLookup: Map<String, MinimizedSnippetRef>,
    val snippetCount: Int
)

/**
 * Enforces Spec 0.5 strict payload minimization for every cloud request.
 * Never includes source UUIDs, segment UUIDs, embeddings, bookmark notes, or audio in text payloads.
 */
object CloudPayloadBuilder {
    private fun formatRelative(offsetMs: Long): String {
        val totalSec = maxOf(0L, offsetMs / 1000L)
        val m = totalSec / 60L
        val s = totalSec % 60L
        return "%02d:%02d".format(m, s)
    }

    fun buildSnippetRefs(segmentsWithSource: List<Pair<Source, Segment>>): List<MinimizedSnippetRef> =
        segmentsWithSource.mapIndexed { idx, (src, seg) ->
            MinimizedSnippetRef(
                opaqueId = "S${idx + 1}",
                sourceId = src.id,
                revision = src.revision,
                segmentId = seg.id,
                relativeTime = formatRelative(seg.startMs ?: 0L),
                text = seg.text
            )
        }

    private fun snippetsJson(refs: List<MinimizedSnippetRef>): JSONArray = JSONArray().apply {
        for (r in refs) {
            put(
                JSONObject()
                    .put("opaqueId", r.opaqueId)
                    .put("relativeTime", r.relativeTime)
                    .put("text", r.text)
            )
        }
    }

    fun forQuestion(question: String, segmentsWithSource: List<Pair<Source, Segment>>): BuiltCloudPayload {
        val refs = buildSnippetRefs(segmentsWithSource)
        val json = JSONObject()
            .put("requestKind", CloudRequestKind.QUESTION.name)
            .put("question", question)
            .put("snippets", snippetsJson(refs))
            .toString()
        return BuiltCloudPayload(CloudRequestKind.QUESTION, json, refs.associateBy { it.opaqueId }, refs.size)
    }

    fun forEpisodeCard(segmentsWithSource: List<Pair<Source, Segment>>): BuiltCloudPayload {
        val refs = buildSnippetRefs(segmentsWithSource)
        val json = JSONObject()
            .put("requestKind", CloudRequestKind.EPISODE_CARD.name)
            .put("snippets", snippetsJson(refs))
            .toString()
        return BuiltCloudPayload(CloudRequestKind.EPISODE_CARD, json, refs.associateBy { it.opaqueId }, refs.size)
    }

    fun forDailyDigest(localDay: String, segmentsWithSource: List<Pair<Source, Segment>>): BuiltCloudPayload {
        val refs = buildSnippetRefs(segmentsWithSource)
        val json = JSONObject()
            .put("requestKind", CloudRequestKind.DAILY_DIGEST.name)
            .put("localDay", localDay)
            .put("snippets", snippetsJson(refs))
            .toString()
        return BuiltCloudPayload(CloudRequestKind.DAILY_DIGEST, json, refs.associateBy { it.opaqueId }, refs.size)
    }

    fun forCloudAsrMetadata(codec: String, sampleRate: Int, durationSeconds: Long, languageHint: String = "hi-en"): String =
        JSONObject()
            .put("requestKind", CloudRequestKind.CLOUD_ASR.name)
            .put("codec", codec)
            .put("sampleRate", sampleRate)
            .put("durationSeconds", maxOf(1L, durationSeconds))
            .put("languageHint", languageHint)
            .toString()
}

data class CloudHttpRequest(
    val endpointUrl: String,
    val modelId: String,
    val requestKind: CloudRequestKind,
    val jsonPayload: String,
    val audioBytes: ByteArray? = null
)

interface CloudTransport {
    fun send(request: CloudHttpRequest, apiKey: CharArray, shouldAbort: () -> Boolean): String
    fun cancelInFlight()
}

class HttpsCloudTransport(
    private val connectTimeoutMs: Int = 10_000,
    private val readTimeoutMs: Int = 25_000
) : CloudTransport {
    private val activeConn = AtomicReference<HttpURLConnection?>(null)

    override fun send(request: CloudHttpRequest, apiKey: CharArray, shouldAbort: () -> Boolean): String {
        val uri = URI(request.endpointUrl.trim())
        if (!uri.scheme.equals("https", ignoreCase = true)) {
            throw SecurityException("Cloud provider endpoints must use HTTPS.")
        }
        if (shouldAbort()) throw InterruptedException("Aborted by Offline Only")
        val conn = (uri.toURL().openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = connectTimeoutMs
            readTimeout = readTimeoutMs
            doOutput = true
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
            setRequestProperty("Authorization", "Bearer ${String(apiKey)}")
            setRequestProperty("X-Model-Id", request.modelId)
        }
        activeConn.set(conn)
        try {
            if (shouldAbort()) {
                conn.disconnect()
                throw InterruptedException("Aborted by Offline Only")
            }
            val bodyBytes = if (request.audioBytes != null) {
                val b64 = java.util.Base64.getEncoder().encodeToString(request.audioBytes)
                JSONObject(request.jsonPayload)
                    .put("model", request.modelId)
                    .put("audioBase64", b64)
                    .toString()
                    .toByteArray(Charsets.UTF_8)
            } else {
                val promptEnvelope = JSONObject()
                    .put("model", request.modelId)
                    .put("response_format", JSONObject().put("type", "json_object"))
                    .put(
                        "messages",
                        JSONArray()
                            .put(
                                JSONObject()
                                    .put("role", "system")
                                    .put(
                                        "content",
                                        "Return strict JSON grounded only in provided opaque snippet IDs (S1..Sn). " +
                                            "Format: {\"claims\":[{\"kind\":\"STATED_FACT|INFERENCE|UNKNOWN|CONFLICT\",\"text\":\"...\",\"snippetIds\":[\"S1\"],\"owner\":null,\"statedDue\":null}]}. " +
                                            "Never invent owners, times, or unsupported facts; return empty claims array if unsupported."
                                    )
                            )
                            .put(JSONObject().put("role", "user").put("content", request.jsonPayload))
                    )
                promptEnvelope.toString().toByteArray(Charsets.UTF_8)
            }
            conn.outputStream.use { out ->
                out.write(bodyBytes)
                out.flush()
            }
            if (shouldAbort()) {
                conn.disconnect()
                throw InterruptedException("Aborted by Offline Only")
            }
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("Cloud endpoint returned HTTP $code")
            }
            return conn.inputStream.use { it.readBytes().toString(Charsets.UTF_8) }
        } finally {
            activeConn.compareAndSet(conn, null)
            conn.disconnect()
        }
    }

    override fun cancelInFlight() {
        activeConn.getAndSet(null)?.disconnect()
    }
}

/**
 * Deterministic + local-model grounded provider for Episode Cards, Daily Digests, and Time-Window Q&A.
 * Never makes network requests and always labels results `Offline`.
 */
class LocalMemoryProvider(
    private val localModelReady: (CapabilityKind) -> Boolean = { true },
    private val producerLabel: String = "local-on-device"
) {
    private val sentenceSplit = Regex("(?<=[.!?।])\\s+")
    private val dueTokens = listOf(
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
        "tonight", "tomorrow", "today", "morning", "evening",
        "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "शुक्रवार", "शनिवार", "रविवार", "कल", "आज"
    )
    private val commitmentCues = listOf(
        "i will ", "i'll ", "we will ", "need to ", "have to ", "must ",
        "लाना है", "करना है", "भेजना है", "जाना है", "देना है"
    )
    private val undecidedCues = listOf(
        "तय नहीं", "पता नहीं", "अभी तय नहीं", "not decided", "not set", "undecided", "tbd", "unknown"
    )

    private fun spanForSubstring(source: Source, segment: Segment, charStart: Int, charEnd: Int): EvidenceSpan {
        val full = segment.text
        val safeStart = charStart.coerceIn(0, full.length)
        val safeEnd = charEnd.coerceIn(safeStart, full.length)
        val fromCp = full.codePointCount(0, safeStart)
        val untilCp = full.codePointCount(0, safeEnd)
        return EvidenceSpan(source.id, source.revision, segment.id, fromCp, untilCp)
    }

    private fun splitSentencesWithSpans(source: Source, segment: Segment): List<Pair<String, EvidenceSpan>> {
        val text = segment.text
        if (text.isBlank()) return emptyList()
        val results = mutableListOf<Pair<String, EvidenceSpan>>()
        var cursor = 0
        for (part in sentenceSplit.split(text)) {
            val trimmed = part.trim()
            if (trimmed.isEmpty()) continue
            val idx = text.indexOf(trimmed, cursor)
            if (idx >= 0) {
                val end = idx + trimmed.length
                results.add(trimmed to spanForSubstring(source, segment, idx, end))
                cursor = end
            }
        }
        if (results.isEmpty()) {
            results.add(text.trim() to spanForSubstring(source, segment, 0, text.length))
        }
        return results
    }

    private fun extractStatedDue(sentence: String): String? =
        dueTokens.firstOrNull { tok -> sentence.contains(tok, ignoreCase = true) }

    fun buildEpisodeCard(episode: Episode, source: Source): ProviderOutcome<EpisodeCard> {
        if (!localModelReady(CapabilityKind.EPISODE_AND_DIGEST)) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.LOCAL_MODEL_UNAVAILABLE,
                    "Local model is not installed. Set up on-device models to generate Episode Cards.",
                    canOfferExplicitLocalAction = false
                )
            )
        }
        val segMap = source.segments.associateBy { it.id }
        val episodeSegments = episode.segmentIds.mapNotNull { segMap[it] }

        val topics = mutableListOf<EpisodeTopic>()
        val keyPoints = mutableListOf<EpisodeClaim>()
        val commitments = mutableListOf<EpisodeCommitment>()
        val numbers = mutableListOf<EpisodeNumberEntity>()
        val openQuestions = mutableListOf<EpisodeClaim>()

        for (seg in episodeSegments) {
            val wallMs = LayerValidation.segmentWallRangeMs(source, seg).first
            val baseKind = if (seg.provenance == Provenance.USER_CORRECTED) ClaimKind.USER_CORRECTION else ClaimKind.STATED_FACT
            for ((sent, span) in splitSentencesWithSpans(source, seg)) {
                val lower = sent.lowercase(Locale.ROOT)
                val isUndecided = undecidedCues.any { lower.contains(it) } || sent.endsWith("?")
                val isCommitment = commitmentCues.any { lower.contains(it) }

                if (topics.size < 3) {
                    val words = sent.split(Regex("\\s+")).take(4).joinToString(" ").trimEnd('.', '।', '!', '?')
                    if (words.isNotBlank()) topics.add(EpisodeTopic(words, span))
                }

                when {
                    isUndecided -> openQuestions.add(EpisodeClaim(ClaimKind.UNKNOWN, sent, listOf(span)))
                    isCommitment -> {
                        // Never guess speaker identity or convert relative wording into calendar timestamps.
                        commitments.add(
                            EpisodeCommitment(
                                task = sent,
                                owner = null,
                                statedDue = extractStatedDue(sent),
                                capturedAtMs = wallMs,
                                span = span
                            )
                        )
                        keyPoints.add(EpisodeClaim(baseKind, sent, listOf(span)))
                    }
                    else -> keyPoints.add(EpisodeClaim(baseKind, sent, listOf(span)))
                }

                val due = extractStatedDue(sent)
                if (due != null) {
                    numbers.add(EpisodeNumberEntity(due, sent, span))
                } else if (Regex("\\b(\\d+|one|two|three|four|five|एक|दो|तीन|चार|पाँच)\\b", RegexOption.IGNORE_CASE).containsMatchIn(sent)) {
                    val m = Regex("\\b(\\d+|one|two|three|four|five|एक|दो|तीन|चार|पाँच)\\b", RegexOption.IGNORE_CASE).find(sent)!!
                    numbers.add(EpisodeNumberEntity(m.value, sent, span))
                }
            }
        }

        val card = EpisodeCard(
            episodeId = episode.id,
            sourceId = source.id,
            revision = source.revision,
            startMs = episode.startMs,
            endMs = episode.endMs,
            startedAtWallMs = episode.startedAtWallMs,
            localStartDay = episode.localStartDay,
            producer = producerLabel,
            egressBadge = EgressBadges.OFFLINE,
            topics = topics,
            keyPoints = keyPoints,
            commitments = commitments,
            numbersAndDates = numbers,
            openQuestions = openQuestions
        )
        val validated = LayerValidation.validateEpisodeCard(card, episode, source) ?: card
        return ProviderOutcome.Success(validated, EgressBadges.OFFLINE, producerLabel)
    }

    fun buildDailyDigest(localDay: String, zoneId: ZoneId, sources: Collection<Source>): ProviderOutcome<DailyDigest> {
        if (!localModelReady(CapabilityKind.EPISODE_AND_DIGEST)) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.LOCAL_MODEL_UNAVAILABLE,
                    "Local model is not installed. Set up on-device models to build Daily Digests.",
                    canOfferExplicitLocalAction = false
                )
            )
        }
        val recaps = mutableListOf<EpisodeClaim>()
        val commitments = mutableListOf<EpisodeCommitment>()
        val unresolved = mutableListOf<EpisodeClaim>()

        for (src in sources.sortedBy { it.createdAt }) {
            for (seg in src.segments.sortedBy { it.order }) {
                if (LayerValidation.segmentLocalDay(src, seg, zoneId) != localDay) continue
                val wallMs = LayerValidation.segmentWallRangeMs(src, seg).first
                val baseKind = if (seg.provenance == Provenance.USER_CORRECTED) ClaimKind.USER_CORRECTION else ClaimKind.STATED_FACT
                for ((sent, span) in splitSentencesWithSpans(src, seg)) {
                    val lower = sent.lowercase(Locale.ROOT)
                    val isUndecided = undecidedCues.any { lower.contains(it) } || sent.endsWith("?")
                    val isCommitment = commitmentCues.any { lower.contains(it) }
                    when {
                        isUndecided -> unresolved.add(EpisodeClaim(ClaimKind.UNKNOWN, sent, listOf(span)))
                        isCommitment -> {
                            commitments.add(
                                EpisodeCommitment(
                                    task = sent,
                                    owner = null,
                                    statedDue = extractStatedDue(sent),
                                    capturedAtMs = wallMs,
                                    span = span
                                )
                            )
                            recaps.add(EpisodeClaim(baseKind, sent, listOf(span)))
                        }
                        else -> recaps.add(EpisodeClaim(baseKind, sent, listOf(span)))
                    }
                }
            }
        }

        val sig = LayerValidation.computeDaySignature(localDay, zoneId, sources)
        val digest = DailyDigest(
            localDay = localDay,
            zoneId = zoneId.id,
            sourceStateSignature = sig,
            producer = producerLabel,
            egressBadge = EgressBadges.OFFLINE,
            recapClaims = recaps,
            commitments = commitments,
            unresolvedItems = unresolved
        )
        return ProviderOutcome.Success(digest, EgressBadges.OFFLINE, producerLabel)
    }

    fun answerQuestion(
        question: String,
        route: QueryRoute,
        retrievedPassages: List<Pair<Source, Segment>>
    ): ProviderOutcome<List<CandidateClaim>> {
        if (!localModelReady(CapabilityKind.QUESTION_ANSWERING)) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.LOCAL_MODEL_UNAVAILABLE,
                    "Local language model is not installed. Set up on-device models in Settings.",
                    canOfferExplicitLocalAction = false
                )
            )
        }
        if (retrievedPassages.isEmpty()) {
            return ProviderOutcome.Success(emptyList(), EgressBadges.OFFLINE, producerLabel)
        }

        val lowerQ = question.lowercase(Locale.ROOT)
        val asksCommitmentOnly = lowerQ.contains("commit") || lowerQ.contains("वादा")
        val claims = mutableListOf<CandidateClaim>()

        if (route == QueryRoute.BROAD) {
            for ((src, seg) in retrievedPassages) {
                val baseKind = if (seg.provenance == Provenance.USER_CORRECTED) ClaimKind.USER_CORRECTION else ClaimKind.STATED_FACT
                for ((sent, span) in splitSentencesWithSpans(src, seg)) {
                    val lowerS = sent.lowercase(Locale.ROOT)
                    val isUndecided = undecidedCues.any { lowerS.contains(it) }
                    val isCommitment = commitmentCues.any { lowerS.contains(it) }
                    if (asksCommitmentOnly && !isCommitment) continue
                    val kind = if (isUndecided) ClaimKind.UNKNOWN else baseKind
                    claims.add(
                        CandidateClaim(
                            kind = kind,
                            text = sent,
                            spans = listOf(span),
                            owner = null,
                            statedDue = extractStatedDue(sent)
                        )
                    )
                }
            }
            return ProviderOutcome.Success(claims, EgressBadges.OFFLINE, producerLabel)
        }

        // SPECIFIC route: focus on top matching segments and preserve explicit undecided statements.
        val qKeys = HinglishNormalizer.searchKeyTokens(question)
            .filterNot { it in setOf("ka", "ki", "ke", "ko", "hai", "he", "ho", "aur", "is", "in", "the", "to", "kya", "kab", "kahan", "kaunsa", "kitne") }
            .toSet()

        val scored = retrievedPassages.map { (src, seg) ->
            val segKeys = HinglishNormalizer.searchKeyTokens(seg.text).toSet()
            val overlap = qKeys.count { it in segKeys }
            Triple(src, seg, overlap)
        }
        val bestOverlap = scored.maxOfOrNull { it.third } ?: 0
        if (bestOverlap == 0 && qKeys.isNotEmpty()) {
            return ProviderOutcome.Success(emptyList(), EgressBadges.OFFLINE, producerLabel)
        }

        val topMatches = scored.filter { it.third == bestOverlap }.take(2)
        for ((src, seg, _) in topMatches) {
            val baseKind = if (seg.provenance == Provenance.USER_CORRECTED) ClaimKind.USER_CORRECTION else ClaimKind.STATED_FACT
            for ((sent, span) in splitSentencesWithSpans(src, seg)) {
                val lowerS = sent.lowercase(Locale.ROOT)
                val isUndecided = undecidedCues.any { lowerS.contains(it) }
                claims.add(
                    CandidateClaim(
                        kind = if (isUndecided) ClaimKind.UNKNOWN else baseKind,
                        text = sent,
                        spans = listOf(span),
                        owner = null,
                        statedDue = if (isUndecided) null else extractStatedDue(sent)
                    )
                )
            }
        }
        return ProviderOutcome.Success(claims, EgressBadges.OFFLINE, producerLabel)
    }
}

/**
 * BYOK HTTPS cloud provider with strict payload minimization, Offline-Only kill switch,
 * locked/unlocked credential separation, and zero silent fallback.
 */
class CloudMemoryProvider(
    private val credentialStore: CloudCredentialStore,
    private val transport: CloudTransport = HttpsCloudTransport(),
    private val isOfflineOnly: () -> Boolean
) {
    fun cancelAllInFlight() {
        transport.cancelInFlight()
    }

    fun testConnection(config: CloudEndpointConfig, deviceUnlocked: Boolean = true): ProviderOutcome<String> {
        if (isOfflineOnly()) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY,
                    "Connection test blocked because Offline Only is enabled.",
                    canOfferExplicitLocalAction = false
                )
            )
        }
        if (!config.endpointUrl.trim().lowercase(Locale.ROOT).startsWith("https://")) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INSECURE_ENDPOINT, "Cloud endpoint must use HTTPS.")
            )
        }
        val key = credentialStore.getApiKey(config.credentialKeyId, CredentialClass.VAULT_CLOUD, deviceUnlocked)
            ?: return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CREDENTIAL, "API key is unavailable or vault is locked.")
            )
        return try {
            val probe = JSONObject()
                .put("requestKind", CloudRequestKind.QUESTION.name)
                .put("question", "connection-check")
                .put("snippets", JSONArray())
                .toString()
            transport.send(
                CloudHttpRequest(config.endpointUrl, config.modelId, CloudRequestKind.QUESTION, probe),
                key,
                shouldAbort = isOfflineOnly
            )
            ProviderOutcome.Success(
                "Connected to ${config.destinationLabel}",
                EgressBadges.cloudSnippets(0, config.destinationLabel),
                "cloud:${config.modelId}"
            )
        } catch (e: InterruptedException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, "Cancelled because Offline Only was enabled.")
            )
        } catch (e: Exception) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.NETWORK_OR_HTTP_ERROR, e.message ?: "Cloud connection failed.")
            )
        } finally {
            key.fill('\u0000')
        }
    }

    fun transcribeAudio(
        config: CloudEndpointConfig?,
        audioBytes: ByteArray,
        codec: String,
        durationSeconds: Long,
        deviceUnlocked: Boolean,
        allowLockedPendingAsr: Boolean,
        languageHint: String = "hi-en"
    ): ProviderOutcome<String> {
        if (isOfflineOnly()) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY,
                    "Cloud speech transcription blocked by Offline Only.",
                    canOfferExplicitLocalAction = true
                )
            )
        }
        if (config == null) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CLOUD_CONFIG, "Cloud speech endpoint is not configured.", true)
            )
        }
        if (!config.endpointUrl.trim().lowercase(Locale.ROOT).startsWith("https://")) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INSECURE_ENDPOINT, "Cloud speech endpoint must use HTTPS.", true)
            )
        }
        val credClass = if (deviceUnlocked) {
            CredentialClass.VAULT_CLOUD
        } else {
            if (!allowLockedPendingAsr) {
                return ProviderOutcome.Failure(
                    ProviderFailure(
                        ProviderErrorCode.LOCKED_VAULT_CREDENTIAL_FORBIDDEN,
                        "Locked Cloud ASR requires an explicit pending-class credential.",
                        canOfferExplicitLocalAction = false
                    )
                )
            }
            CredentialClass.PENDING_CLOUD_ASR
        }
        val key = credentialStore.getApiKey(config.credentialKeyId, credClass, deviceUnlocked)
            ?: return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CREDENTIAL, "Cloud ASR credential is missing.", true)
            )
        val metaJson = CloudPayloadBuilder.forCloudAsrMetadata(
            codec = codec,
            sampleRate = SAMPLE_RATE,
            durationSeconds = durationSeconds,
            languageHint = languageHint.ifBlank { "hi-en" }
        )
        val badge = EgressBadges.cloudAudio(durationSeconds, config.destinationLabel)
        return try {
            val rawResp = transport.send(
                CloudHttpRequest(config.endpointUrl, config.modelId, CloudRequestKind.CLOUD_ASR, metaJson, audioBytes),
                key,
                shouldAbort = isOfflineOnly
            )
            val parsed = JSONObject(rawResp)
            val text = parsed.optString("text", "").trim()
            if (text.isEmpty()) {
                ProviderOutcome.Failure(
                    ProviderFailure(ProviderErrorCode.INVALID_PROVIDER_OUTPUT, "Cloud ASR returned empty transcript.", true)
                )
            } else {
                ProviderOutcome.Success(text, badge, "cloud-asr:${config.modelId}")
            }
        } catch (_: InterruptedException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, "Upload cancelled by Offline Only.", true)
            )
        } catch (e: Exception) {
            ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.NETWORK_OR_HTTP_ERROR,
                    e.message ?: "Cloud ASR request failed.",
                    canOfferExplicitLocalAction = true
                )
            )
        } finally {
            key.fill('\u0000')
        }
    }

    fun answerQuestion(
        config: CloudEndpointConfig?,
        question: String,
        retrievedPassages: List<Pair<Source, Segment>>,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<List<CandidateClaim>> {
        if (isOfflineOnly()) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY,
                    "Cloud question answering blocked because Offline Only is enabled.",
                    canOfferExplicitLocalAction = true
                )
            )
        }
        if (config == null) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CLOUD_CONFIG, "Cloud Q&A endpoint is not configured.", true)
            )
        }
        if (!config.endpointUrl.trim().lowercase(Locale.ROOT).startsWith("https://")) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INSECURE_ENDPOINT, "Cloud endpoint must use HTTPS.", true)
            )
        }
        if (!deviceUnlocked) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.LOCKED_VAULT_CREDENTIAL_FORBIDDEN, "Vault is locked.", false)
            )
        }
        val key = credentialStore.getApiKey(config.credentialKeyId, CredentialClass.VAULT_CLOUD, deviceUnlocked = true)
            ?: return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CREDENTIAL, "Cloud API key is missing.", true)
            )

        val built = CloudPayloadBuilder.forQuestion(question, retrievedPassages)
        val badge = EgressBadges.cloudSnippets(built.snippetCount, config.destinationLabel)
        if (built.snippetCount == 0) {
            key.fill('\u0000')
            return ProviderOutcome.Success(emptyList(), badge, "cloud:${config.modelId}")
        }

        return try {
            val rawResp = transport.send(
                CloudHttpRequest(config.endpointUrl, config.modelId, CloudRequestKind.QUESTION, built.jsonBody),
                key,
                shouldAbort = isOfflineOnly
            )
            val claims = parseCloudClaimsResponse(rawResp, built.snippetLookup, retrievedPassages.associate { it.first.id to it.first })
            ProviderOutcome.Success(claims, badge, "cloud:${config.modelId}")
        } catch (_: InterruptedException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, "Cloud request cancelled by Offline Only.", true)
            )
        } catch (e: org.json.JSONException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INVALID_PROVIDER_OUTPUT, "Cloud returned malformed JSON.", true)
            )
        } catch (e: Exception) {
            ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.NETWORK_OR_HTTP_ERROR,
                    e.message ?: "Cloud request failed.",
                    canOfferExplicitLocalAction = true
                )
            )
        } finally {
            key.fill('\u0000')
        }
    }

    fun buildEpisodeCard(
        config: CloudEndpointConfig?,
        episode: Episode,
        source: Source,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<EpisodeCard> {
        if (isOfflineOnly()) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY,
                    "Cloud episode card blocked because Offline Only is enabled.",
                    canOfferExplicitLocalAction = true
                )
            )
        }
        if (config == null) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CLOUD_CONFIG, "Cloud summary endpoint is not configured.", true)
            )
        }
        if (!config.endpointUrl.trim().lowercase(Locale.ROOT).startsWith("https://")) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INSECURE_ENDPOINT, "Cloud endpoint must use HTTPS.", true)
            )
        }
        if (!deviceUnlocked) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.LOCKED_VAULT_CREDENTIAL_FORBIDDEN, "Vault is locked.", false)
            )
        }
        val key = credentialStore.getApiKey(config.credentialKeyId, CredentialClass.VAULT_CLOUD, deviceUnlocked = true)
            ?: return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CREDENTIAL, "Cloud API key is missing.", true)
            )
        val allowed = episode.segmentIds.toSet()
        val segs = source.segments.filter { it.id in allowed }.map { source to it }
        val built = CloudPayloadBuilder.forEpisodeCard(segs)
        val badge = EgressBadges.cloudSnippets(built.snippetCount, config.destinationLabel)
        val producer = "cloud:${config.modelId}"
        if (built.snippetCount == 0) {
            key.fill('\u0000')
            val emptyCard = EpisodeCard(
                episodeId = episode.id,
                sourceId = source.id,
                revision = source.revision,
                startMs = episode.startMs,
                endMs = episode.endMs,
                startedAtWallMs = episode.startedAtWallMs,
                localStartDay = episode.localStartDay,
                producer = producer,
                egressBadge = badge,
                topics = emptyList(),
                keyPoints = emptyList(),
                commitments = emptyList(),
                numbersAndDates = emptyList(),
                openQuestions = emptyList()
            )
            return ProviderOutcome.Success(emptyCard, badge, producer)
        }
        return try {
            val rawResp = transport.send(
                CloudHttpRequest(config.endpointUrl, config.modelId, CloudRequestKind.EPISODE_CARD, built.jsonBody),
                key,
                shouldAbort = isOfflineOnly
            )
            val claims = parseCloudClaimsResponse(rawResp, built.snippetLookup, mapOf(source.id to source))
            val keyPoints = claims.filter { it.kind != ClaimKind.UNKNOWN }.map {
                EpisodeClaim(it.kind, it.text, it.spans)
            }
            val openQuestions = claims.filter { it.kind == ClaimKind.UNKNOWN }.map {
                EpisodeClaim(ClaimKind.UNKNOWN, it.text, it.spans)
            }
            val commitments = claims.filter { it.statedDue != null || it.owner != null }.map {
                EpisodeCommitment(it.text, it.owner, it.statedDue, source.createdAt, it.spans.first())
            }
            val rawCard = EpisodeCard(
                episodeId = episode.id,
                sourceId = source.id,
                revision = source.revision,
                startMs = episode.startMs,
                endMs = episode.endMs,
                startedAtWallMs = episode.startedAtWallMs,
                localStartDay = episode.localStartDay,
                producer = producer,
                egressBadge = badge,
                topics = emptyList(),
                keyPoints = keyPoints,
                commitments = commitments,
                numbersAndDates = emptyList(),
                openQuestions = openQuestions
            )
            val sanitized = LayerValidation.validateEpisodeCard(rawCard, episode, source) ?: rawCard.copy(
                keyPoints = emptyList(),
                commitments = emptyList(),
                openQuestions = emptyList()
            )
            ProviderOutcome.Success(sanitized, badge, producer)
        } catch (_: InterruptedException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, "Cloud request cancelled by Offline Only.", true)
            )
        } catch (_: org.json.JSONException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INVALID_PROVIDER_OUTPUT, "Cloud returned malformed JSON.", true)
            )
        } catch (e: Exception) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.NETWORK_OR_HTTP_ERROR, e.message ?: "Cloud request failed.", true)
            )
        } finally {
            key.fill('\u0000')
        }
    }

    fun buildDailyDigest(
        config: CloudEndpointConfig?,
        localDay: String,
        zoneId: ZoneId,
        sources: Collection<Source>,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<DailyDigest> {
        if (isOfflineOnly()) {
            return ProviderOutcome.Failure(
                ProviderFailure(
                    ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY,
                    "Cloud daily digest blocked because Offline Only is enabled.",
                    canOfferExplicitLocalAction = true
                )
            )
        }
        if (config == null) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CLOUD_CONFIG, "Cloud summary endpoint is not configured.", true)
            )
        }
        if (!config.endpointUrl.trim().lowercase(Locale.ROOT).startsWith("https://")) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INSECURE_ENDPOINT, "Cloud endpoint must use HTTPS.", true)
            )
        }
        if (!deviceUnlocked) {
            return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.LOCKED_VAULT_CREDENTIAL_FORBIDDEN, "Vault is locked.", false)
            )
        }
        val key = credentialStore.getApiKey(config.credentialKeyId, CredentialClass.VAULT_CLOUD, deviceUnlocked = true)
            ?: return ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.MISSING_CREDENTIAL, "Cloud API key is missing.", true)
            )
        val dayPassages = mutableListOf<Pair<Source, Segment>>()
        for (src in sources.sortedBy { it.createdAt }) {
            for (seg in src.segments.sortedBy { it.order }) {
                if (LayerValidation.segmentLocalDay(src, seg, zoneId) == localDay) {
                    dayPassages.add(src to seg)
                }
            }
        }
        val built = CloudPayloadBuilder.forDailyDigest(localDay, dayPassages)
        val badge = EgressBadges.cloudSnippets(built.snippetCount, config.destinationLabel)
        val producer = "cloud:${config.modelId}"
        val sig = LayerValidation.computeDaySignature(localDay, zoneId, sources)
        if (built.snippetCount == 0) {
            key.fill('\u0000')
            return ProviderOutcome.Success(
                DailyDigest(localDay, zoneId.id, sig, producer, badge, emptyList(), emptyList(), emptyList()),
                badge,
                producer
            )
        }
        return try {
            val rawResp = transport.send(
                CloudHttpRequest(config.endpointUrl, config.modelId, CloudRequestKind.DAILY_DIGEST, built.jsonBody),
                key,
                shouldAbort = isOfflineOnly
            )
            val sourcesById = sources.associateBy { it.id }
            val claims = parseCloudClaimsResponse(rawResp, built.snippetLookup, sourcesById)
            val recaps = claims.filter { it.kind != ClaimKind.UNKNOWN }.map {
                EpisodeClaim(it.kind, it.text, it.spans)
            }
            val unresolved = claims.filter { it.kind == ClaimKind.UNKNOWN }.map {
                EpisodeClaim(ClaimKind.UNKNOWN, it.text, it.spans)
            }
            val commitments = claims.filter { it.statedDue != null || it.owner != null }.map {
                val src = sourcesById[it.spans.first().source]
                EpisodeCommitment(it.text, it.owner, it.statedDue, src?.createdAt ?: 0L, it.spans.first())
            }
            val rawDigest = DailyDigest(localDay, zoneId.id, sig, producer, badge, recaps, commitments, unresolved)
            val sanitized = LayerValidation.validateDailyDigest(rawDigest, sourcesById) ?: rawDigest.copy(
                recapClaims = emptyList(),
                commitments = emptyList(),
                unresolvedItems = emptyList()
            )
            ProviderOutcome.Success(sanitized, badge, producer)
        } catch (_: InterruptedException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, "Cloud request cancelled by Offline Only.", true)
            )
        } catch (_: org.json.JSONException) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.INVALID_PROVIDER_OUTPUT, "Cloud returned malformed JSON.", true)
            )
        } catch (e: Exception) {
            ProviderOutcome.Failure(
                ProviderFailure(ProviderErrorCode.NETWORK_OR_HTTP_ERROR, e.message ?: "Cloud request failed.", true)
            )
        } finally {
            key.fill('\u0000')
        }
    }

    private fun parseCloudClaimsResponse(
        rawResp: String,
        lookup: Map<String, MinimizedSnippetRef>,
        sourcesById: Map<UUID, Source>
    ): List<CandidateClaim> {
        val outer = JSONObject(rawResp)
        val contentObj = if (outer.has("claims")) {
            outer
        } else if (outer.has("choices")) {
            val msg = outer.getJSONArray("choices").getJSONObject(0).getJSONObject("message").getString("content")
            JSONObject(msg)
        } else {
            throw org.json.JSONException("Missing claims field")
        }
        val arr = contentObj.getJSONArray("claims")
        val out = mutableListOf<CandidateClaim>()
        for (i in 0 until arr.length()) {
            val c = arr.getJSONObject(i)
            val kindName = c.optString("kind", ClaimKind.STATED_FACT.name)
            val kind = runCatching { ClaimKind.valueOf(kindName) }.getOrDefault(ClaimKind.STATED_FACT)
            val text = c.optString("text", "").trim()
            val sids = c.optJSONArray("snippetIds") ?: continue
            val spans = mutableListOf<EvidenceSpan>()
            for (j in 0 until sids.length()) {
                val opaque = sids.getString(j)
                val ref = lookup[opaque] ?: continue
                val src = sourcesById[ref.sourceId] ?: continue
                val seg = src.segments.firstOrNull { it.id == ref.segmentId } ?: continue
                val cpLen = seg.text.codePointCount(0, seg.text.length)
                spans.add(EvidenceSpan(src.id, src.revision, seg.id, 0, cpLen))
            }
            if (text.isNotEmpty() && spans.isNotEmpty()) {
                out.add(
                    CandidateClaim(
                        kind = kind,
                        text = text,
                        spans = spans,
                        owner = if (c.isNull("owner")) null else c.optString("owner").takeIf { it.isNotBlank() },
                        statedDue = if (c.isNull("statedDue")) null else c.optString("statedDue").takeIf { it.isNotBlank() }
                    )
                )
            }
        }
        return out
    }
}

/**
 * Orchestrates Time-Window Recall, Episode Cards, and Daily Digests across [MemoryIndex],
 * [LocalMemoryProvider], and [CloudMemoryProvider] with zero silent fallback.
 */
class RecallCoordinator(
    private val index: MemoryIndex,
    private val localProvider: LocalMemoryProvider,
    private val cloudProvider: CloudMemoryProvider,
    private var settings: ProviderSettings = ProviderSettings()
) {
    fun currentSettings(): ProviderSettings = settings

    fun updateSettings(next: ProviderSettings) {
        val turnedOnOfflineOnly = !settings.offlineOnly && next.offlineOnly
        settings = next
        if (turnedOnOfflineOnly) {
            cloudProvider.cancelAllInFlight()
        }
    }

    fun ensureEpisodeCards(
        source: Source,
        zoneId: ZoneId,
        quietGapMs: Long = DEFAULT_EPISODE_GAP_MS
    ): List<EpisodeCard> {
        val episodes = deriveEpisodes(source, zoneId, quietGapMs)
        val cards = mutableListOf<EpisodeCard>()
        val selected = settings.providerFor(CapabilityKind.EPISODE_AND_DIGEST)
        for (ep in episodes) {
            val cached = index.validEpisodeCard(ep, source)
            if (cached != null) {
                cards.add(cached)
            } else if (selected == ProviderKind.LOCAL) {
                when (val built = localProvider.buildEpisodeCard(ep, source)) {
                    is ProviderOutcome.Success -> {
                        index.storeEpisodeCard(built.value)
                        cards.add(built.value)
                    }
                    is ProviderOutcome.Failure -> Unit
                }
            }
        }
        return cards
    }

    fun generateEpisodeCards(
        source: Source,
        zoneId: ZoneId,
        quietGapMs: Long = DEFAULT_EPISODE_GAP_MS,
        oneShotProviderOverride: ProviderKind? = null,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<List<EpisodeCard>> {
        val episodes = deriveEpisodes(source, zoneId, quietGapMs)
        val cards = mutableListOf<EpisodeCard>()
        val chosen = oneShotProviderOverride ?: settings.providerFor(CapabilityKind.EPISODE_AND_DIGEST)
        var lastBadge = EgressBadges.OFFLINE
        var lastProducer = "local-on-device"
        for (ep in episodes) {
            val cached = index.validEpisodeCard(ep, source)
            if (cached != null && oneShotProviderOverride == null) {
                cards.add(cached)
                lastBadge = cached.egressBadge
                lastProducer = cached.producer
            } else {
                val built = when (chosen) {
                    ProviderKind.LOCAL -> localProvider.buildEpisodeCard(ep, source)
                    ProviderKind.CLOUD -> cloudProvider.buildEpisodeCard(
                        config = settings.cloudConfigs[CapabilityKind.EPISODE_AND_DIGEST],
                        episode = ep,
                        source = source,
                        deviceUnlocked = deviceUnlocked
                    )
                }
                when (built) {
                    is ProviderOutcome.Success -> {
                        index.storeEpisodeCard(built.value)
                        cards.add(built.value)
                        lastBadge = built.egressBadge
                        lastProducer = built.producer
                    }
                    is ProviderOutcome.Failure -> return built
                }
            }
        }
        return ProviderOutcome.Success(cards, lastBadge, lastProducer)
    }

    fun ensureDailyDigest(
        localDay: String,
        zoneId: ZoneId,
        sources: Collection<Source>,
        oneShotProviderOverride: ProviderKind? = null,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<DailyDigest> {
        val byId = sources.associateBy { it.id }
        if (oneShotProviderOverride == null) {
            index.validDailyDigest(localDay, zoneId, byId)?.let {
                return ProviderOutcome.Success(it, it.egressBadge, it.producer)
            }
        }
        val chosen = oneShotProviderOverride ?: settings.providerFor(CapabilityKind.EPISODE_AND_DIGEST)
        val built = when (chosen) {
            ProviderKind.LOCAL -> localProvider.buildDailyDigest(localDay, zoneId, sources)
            ProviderKind.CLOUD -> cloudProvider.buildDailyDigest(
                config = settings.cloudConfigs[CapabilityKind.EPISODE_AND_DIGEST],
                localDay = localDay,
                zoneId = zoneId,
                sources = sources,
                deviceUnlocked = deviceUnlocked
            )
        }
        return when (built) {
            is ProviderOutcome.Success -> {
                index.storeDailyDigest(built.value)
                built
            }
            is ProviderOutcome.Failure -> built
        }
    }

    fun transcribeCloudChunk(
        audioBytes: ByteArray,
        codec: String,
        durationSeconds: Long,
        languageHint: String,
        deviceUnlocked: Boolean
    ): ProviderOutcome<String> = cloudProvider.transcribeAudio(
        config = settings.cloudConfigs[CapabilityKind.SPEECH_ASR],
        audioBytes = audioBytes,
        codec = codec,
        durationSeconds = durationSeconds,
        deviceUnlocked = deviceUnlocked,
        allowLockedPendingAsr = settings.allowLockedCloudAsr,
        languageHint = languageHint
    )

    fun testCloudConnection(
        capability: CapabilityKind,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<String> {
        val cfg = settings.cloudConfigs[capability] ?: return ProviderOutcome.Failure(
            ProviderFailure(ProviderErrorCode.MISSING_CLOUD_CONFIG, "Endpoint is not configured.")
        )
        return cloudProvider.testConnection(cfg, deviceUnlocked)
    }

    /**
     * Runs a time-window question using the user's configured provider for QUESTION_ANSWERING
     * (or an explicit one-shot override when the user taps "Use on device" after a cloud error,
     * without mutating [settings]).
     */
    fun ask(
        question: String,
        windowSpec: TimeWindowSpec,
        sources: Collection<Source>,
        queuedItems: Collection<Queued> = emptyList(),
        nowMs: Long = System.currentTimeMillis(),
        useEmbeddings: Boolean = true,
        oneShotProviderOverride: ProviderKind? = null,
        deviceUnlocked: Boolean = true
    ): ProviderOutcome<TimeWindowAnswer> {
        val resolvedWindow = windowSpec.resolve(nowMs)
        val coverage = CoverageCalculator.compute(resolvedWindow, sources, queuedItems)
        val sourcesById = sources.associateBy { it.id }
        val route = QuestionRouter.route(question)

        val passages = gatherCandidatePassages(question, route, resolvedWindow, sources, sourcesById, useEmbeddings)
        val chosenProvider = oneShotProviderOverride ?: settings.providerFor(CapabilityKind.QUESTION_ANSWERING)

        val candidateOutcome: ProviderOutcome<List<CandidateClaim>> = when (chosenProvider) {
            ProviderKind.LOCAL -> localProvider.answerQuestion(question, route, passages)
            ProviderKind.CLOUD -> cloudProvider.answerQuestion(
                config = settings.cloudConfigs[CapabilityKind.QUESTION_ANSWERING],
                question = question,
                retrievedPassages = passages,
                deviceUnlocked = deviceUnlocked
            )
        }

        return when (candidateOutcome) {
            is ProviderOutcome.Failure -> candidateOutcome
            is ProviderOutcome.Success -> {
                val verified = CitationVerifier.verifyClaims(candidateOutcome.value, resolvedWindow, sourcesById, nowMs)
                val abstained = verified.isEmpty()
                val reason = when {
                    !abstained -> null
                    coverage.transcribedSpeechMs == 0L && coverage.typedOrImportedCount == 0 -> AbstentionReason.EMPTY_WINDOW
                    else -> AbstentionReason.NO_MATCHING_EVIDENCE
                }
                ProviderOutcome.Success(
                    TimeWindowAnswer(
                        question = question,
                        route = route,
                        coverage = coverage,
                        egressBadge = candidateOutcome.egressBadge,
                        producer = candidateOutcome.producer,
                        claims = verified,
                        abstained = abstained,
                        abstentionReason = reason
                    ),
                    candidateOutcome.egressBadge,
                    candidateOutcome.producer
                )
            }
        }
    }

    private fun gatherCandidatePassages(
        question: String,
        route: QueryRoute,
        window: ResolvedTimeWindow,
        sources: Collection<Source>,
        sourcesById: Map<UUID, Source>,
        useEmbeddings: Boolean
    ): List<Pair<Source, Segment>> {
        if (route == QueryRoute.BROAD) {
            val result = mutableListOf<Pair<Source, Segment>>()
            for (src in sources.sortedBy { it.createdAt }) {
                if (!window.matchesSource(src)) continue
                for (seg in src.segments.sortedBy { it.order }) {
                    val range = LayerValidation.segmentWallRangeMs(src, seg)
                    if (window.overlaps(range.first, range.last)) {
                        result.add(src to seg)
                    }
                }
            }
            return result
        }

        val hits = index.search(
            query = question,
            sourcesById = sourcesById,
            options = RecallSearchOptions(
                useEmbeddings = useEmbeddings,
                limit = 8,
                windowStartMs = window.startMs,
                windowEndMs = window.endMs,
                selectedSourceIds = window.selectedSourceIds,
                captureModes = window.captureModes
            )
        )
        val seen = linkedSetOf<UUID>()
        val result = mutableListOf<Pair<Source, Segment>>()
        for (hit in hits) {
            val src = sourcesById[hit.sourceId] ?: continue
            val seg = src.segments.firstOrNull { it.id == hit.segmentId } ?: continue
            if (seen.add(seg.id)) {
                result.add(src to seg)
            }
        }
        return result
    }
}
