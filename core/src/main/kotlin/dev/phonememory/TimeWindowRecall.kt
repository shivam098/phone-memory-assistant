package dev.phonememory

import java.time.Instant
import java.time.ZoneId
import java.util.Locale
import java.util.UUID

enum class TimeWindowKind(val label: String) {
    TODAY("Today"),
    YESTERDAY("Yesterday"),
    LAST_24_HOURS("Last 24 hours"),
    LAST_7_DAYS("Last 7 days"),
    CUSTOM("Custom range")
}

data class TimeWindowSpec(
    val kind: TimeWindowKind,
    val zoneId: ZoneId,
    val customStartMs: Long? = null,
    val customEndMs: Long? = null,
    val selectedSourceIds: Set<UUID>? = null,
    val captureModes: Set<CaptureMode>? = null
) {
    fun resolve(nowMs: Long): ResolvedTimeWindow {
        val (start, end) = when (kind) {
            TimeWindowKind.LAST_24_HOURS -> (nowMs - 24L * 3600_000L) to nowMs
            TimeWindowKind.LAST_7_DAYS -> (nowMs - 7L * 24L * 3600_000L) to nowMs
            TimeWindowKind.TODAY -> {
                val today = Instant.ofEpochMilli(nowMs).atZone(zoneId).toLocalDate()
                val s = today.atStartOfDay(zoneId).toInstant().toEpochMilli()
                val e = today.plusDays(1).atStartOfDay(zoneId).toInstant().toEpochMilli()
                s to e
            }
            TimeWindowKind.YESTERDAY -> {
                val yesterday = Instant.ofEpochMilli(nowMs).atZone(zoneId).toLocalDate().minusDays(1)
                val s = yesterday.atStartOfDay(zoneId).toInstant().toEpochMilli()
                val e = yesterday.plusDays(1).atStartOfDay(zoneId).toInstant().toEpochMilli()
                s to e
            }
            TimeWindowKind.CUSTOM -> {
                val s = requireNotNull(customStartMs) { "Custom window requires startMs" }
                val e = requireNotNull(customEndMs) { "Custom window requires endMs" }
                require(e >= s) { "Custom window endMs must be >= startMs" }
                s to e
            }
        }
        return ResolvedTimeWindow(
            kind = kind,
            startMs = start,
            endMs = end,
            zoneId = zoneId.id,
            selectedSourceIds = selectedSourceIds,
            captureModes = captureModes
        )
    }
}

data class ResolvedTimeWindow(
    val kind: TimeWindowKind,
    val startMs: Long,
    val endMs: Long,
    val zoneId: String,
    val selectedSourceIds: Set<UUID>? = null,
    val captureModes: Set<CaptureMode>? = null
) {
    fun overlaps(rangeStartMs: Long, rangeEndMs: Long): Boolean {
        val effectiveEnd = maxOf(rangeStartMs, rangeEndMs)
        return effectiveEnd >= startMs && rangeStartMs < endMs ||
            (rangeStartMs == endMs && kind in setOf(TimeWindowKind.LAST_24_HOURS, TimeWindowKind.LAST_7_DAYS, TimeWindowKind.CUSTOM))
    }

    fun matchesSource(source: Source): Boolean {
        if (selectedSourceIds != null && source.id !in selectedSourceIds) return false
        if (captureModes != null) {
            val mode = source.captureMode ?: return false
            if (mode !in captureModes) return false
        }
        return true
    }
}

data class CoverageSummary(
    val window: ResolvedTimeWindow,
    val transcribedSpeechMs: Long,
    val typedOrImportedCount: Int,
    val pendingSpeechMs: Long,
    val pendingChunkCount: Int,
    val gatedSilenceMs: Long,
    val interruptedGapMs: Long,
    val interruptionReasons: List<EndReason>
) {
    fun bannerText(): String {
        val parts = mutableListOf<String>()
        parts.add("${window.kind.label} (${window.zoneId})")
        parts.add("Transcribed: ${transcribedSpeechMs / 1000}s")
        if (typedOrImportedCount > 0) parts.add("Notes/imports: $typedOrImportedCount")
        if (pendingSpeechMs > 0 || pendingChunkCount > 0) {
            parts.add("Pending ASR: ${maxOf(1L, pendingSpeechMs / 1000)}s ($pendingChunkCount chunks waiting)")
        }
        if (gatedSilenceMs > 0) parts.add("Quiet gated: ${gatedSilenceMs / 1000}s")
        if (interruptedGapMs > 0) parts.add("Paused/interrupted: ${interruptedGapMs / 1000}s")
        return parts.joinToString(" · ")
    }
}

object CoverageCalculator {
    private fun overlapMs(aStart: Long, aEnd: Long, bStart: Long, bEnd: Long): Long {
        val start = maxOf(aStart, bStart)
        val end = minOf(maxOf(aStart, aEnd), maxOf(bStart, bEnd))
        return maxOf(0L, end - start)
    }

    fun compute(
        window: ResolvedTimeWindow,
        sources: Collection<Source>,
        queuedItems: Collection<Queued>
    ): CoverageSummary {
        val sourcesById = sources.associateBy { it.id }
        var transcribedMs = 0L
        var textCount = 0
        var silenceMs = 0L
        var interruptedMs = 0L
        val reasons = linkedSetOf<EndReason>()

        for (src in sources) {
            if (!window.matchesSource(src)) continue
            if (src.captureMode == null) {
                if (window.overlaps(src.createdAt, src.createdAt)) {
                    textCount++
                }
                continue
            }
            for (seg in src.segments) {
                val range = LayerValidation.segmentWallRangeMs(src, seg)
                if (window.overlaps(range.first, range.last)) {
                    transcribedMs += overlapMs(range.first, range.last, window.startMs, window.endMs)
                }
            }
            val cov = src.coverage
            if (cov != null) {
                val totalSessionMs = cov.sample * 1000L / SAMPLE_RATE
                val sessionEndWall = src.wallTimeAtSessionMs(totalSessionMs)
                val activeOverlap = overlapMs(src.createdAt, sessionEndWall, window.startMs, window.endMs)
                var sourceInterruptedInWindow = 0L
                for (b in cov.boundaries) {
                    if (b.reason == EndReason.STOP) continue
                    val gapEnd = b.resumedAt ?: cov.lastAt
                    val gapOverlap = overlapMs(b.at, gapEnd, window.startMs, window.endMs)
                    if (gapOverlap > 0) {
                        sourceInterruptedInWindow += gapOverlap
                        reasons.add(b.reason)
                    }
                }
                interruptedMs += sourceInterruptedInWindow
                if (src.captureMode == CaptureMode.COMPANION && activeOverlap > 0) {
                    val totalSpeechMs = cov.speechSamples * 1000L / SAMPLE_RATE
                    val totalSilenceMs = maxOf(0L, totalSessionMs - totalSpeechMs)
                    if (totalSessionMs > 0 && totalSilenceMs > 0) {
                        val activeWindowExcludingGaps = maxOf(0L, activeOverlap - sourceInterruptedInWindow)
                        val scaledSilence = (totalSilenceMs.toDouble() * (activeWindowExcludingGaps.toDouble() / totalSessionMs.toDouble())).toLong()
                        silenceMs += scaledSilence
                    }
                }
            }
        }

        var pendingMs = 0L
        var pendingCount = 0
        for (item in queuedItems) {
            val owner = sourcesById[item.source]
            if (owner != null && !window.matchesSource(owner)) continue
            if (owner == null && window.selectedSourceIds != null && item.source !in window.selectedSourceIds) continue
            val speechDurMs = item.samples * 1000L / SAMPLE_RATE
            val itemStartWall = item.at - (item.end - item.start) * 1000L / SAMPLE_RATE
            if (window.overlaps(itemStartWall, item.at)) {
                pendingMs += speechDurMs
                pendingCount++
            }
        }

        return CoverageSummary(
            window = window,
            transcribedSpeechMs = transcribedMs,
            typedOrImportedCount = textCount,
            pendingSpeechMs = pendingMs,
            pendingChunkCount = pendingCount,
            gatedSilenceMs = silenceMs,
            interruptedGapMs = interruptedMs,
            interruptionReasons = reasons.toList()
        )
    }
}

enum class QueryRoute { SPECIFIC, BROAD }

object QuestionRouter {
    private val broadKeywords = listOf(
        "summarize", "summary", "recap", "digest", "overview",
        "commit", "committed", "commitment", "commitments",
        "action item", "action items", "open question", "open questions",
        "this week", "last 7 days", "last seven days", "my day", "my week",
        "सारांश", "हफ्ते", "सप्ताह", "वादा"
    )

    fun route(question: String): QueryRoute {
        val lower = question.trim().lowercase(Locale.ROOT)
        if (broadKeywords.any { it in lower }) return QueryRoute.BROAD
        return QueryRoute.SPECIFIC
    }
}

data class CandidateClaim(
    val kind: ClaimKind,
    val text: String,
    val spans: List<EvidenceSpan>,
    val owner: String? = null,
    val statedDue: String? = null
)

data class VerifiedCitation(
    val span: EvidenceSpan,
    val resolvedQuote: String,
    val provenance: Provenance,
    val capturedAtMs: Long,
    val audioAvailability: AudioAvailability,
    val playFromMs: Long?
)

data class AnswerClaim(
    val kind: ClaimKind,
    val text: String,
    val citations: List<VerifiedCitation>,
    val owner: String? = null,
    val statedDue: String? = null
)

enum class AbstentionReason(val explanation: String) {
    NO_MATCHING_EVIDENCE("No matching evidence in the searched coverage."),
    EMPTY_WINDOW("Nothing was captured or saved in this time window.")
}

data class TimeWindowAnswer(
    val question: String,
    val route: QueryRoute,
    val coverage: CoverageSummary,
    val egressBadge: String,
    val producer: String,
    val claims: List<AnswerClaim>,
    val abstained: Boolean,
    val abstentionReason: AbstentionReason?
)

object CitationVerifier {
    /**
     * Verifies candidate claims against live Layer 0 sources and the resolved time window.
     * Drops any claim whose spans are missing, stale, out of window, or unresolved.
     */
    fun verifyClaims(
        candidates: List<CandidateClaim>,
        window: ResolvedTimeWindow,
        sourcesById: Map<UUID, Source>,
        nowMs: Long
    ): List<AnswerClaim> {
        val verified = mutableListOf<AnswerClaim>()
        for (cand in candidates) {
            if (cand.text.isBlank() || cand.spans.isEmpty()) continue
            val citations = mutableListOf<VerifiedCitation>()
            var allValid = true
            for (span in cand.spans) {
                val src = sourcesById[span.source]
                if (src == null || !window.matchesSource(src) || src.revision != span.revision) {
                    allValid = false
                    break
                }
                val seg = src.segments.firstOrNull { it.id == span.segment }
                if (seg == null) {
                    allValid = false
                    break
                }
                val wallRange = LayerValidation.segmentWallRangeMs(src, seg)
                if (!window.overlaps(wallRange.first, wallRange.last)) {
                    allValid = false
                    break
                }
                val quote = span.resolve(src)
                if (quote.isNullOrBlank()) {
                    allValid = false
                    break
                }
                val audioState = src.audioAvailabilityFor(seg, nowMs)
                val playMs = if (audioState == AudioAvailability.AVAILABLE) seg.startMs else null
                citations.add(
                    VerifiedCitation(
                        span = span,
                        resolvedQuote = quote,
                        provenance = seg.provenance,
                        capturedAtMs = wallRange.first,
                        audioAvailability = audioState,
                        playFromMs = playMs
                    )
                )
            }
            if (!allValid || citations.isEmpty()) continue
            val effectiveKind = if (
                cand.kind == ClaimKind.STATED_FACT &&
                citations.any { it.provenance == Provenance.USER_CORRECTED }
            ) {
                ClaimKind.USER_CORRECTION
            } else {
                cand.kind
            }
            verified.add(
                AnswerClaim(
                    kind = effectiveKind,
                    text = cand.text.trim(),
                    citations = citations,
                    owner = cand.owner?.takeIf { it.isNotBlank() },
                    statedDue = cand.statedDue?.takeIf { it.isNotBlank() }
                )
            )
        }
        return verified
    }
}
