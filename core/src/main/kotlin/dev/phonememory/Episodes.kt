package dev.phonememory

import java.time.Instant
import java.time.ZoneId
import java.util.UUID

const val DEFAULT_EPISODE_GAP_MS = 5 * 60_000L

enum class EpisodeBoundaryReason(val label: String) {
    SESSION_START("Session started"),
    QUIET_GAP("Quiet gap"),
    PAUSE("Paused"),
    INTERRUPTION("Interrupted"),
    STOP("Stopped"),
    ACTIVE("Recording active"),
    SINGLE_SOURCE("Single source")
}

data class Episode(
    val id: UUID,
    val sourceId: UUID,
    val revision: Long,
    val index: Int,
    val startMs: Long,
    val endMs: Long,
    val startedAtWallMs: Long,
    val localStartDay: String,
    val startReason: EpisodeBoundaryReason,
    val endReason: EpisodeBoundaryReason,
    val segmentIds: List<UUID>
)

/**
 * Derives conversation episodes from a [Source].
 * - Dictaphone recordings, notes and imports produce a single episode.
 * - Companion sessions split after a quiet gap strictly longer than [quietGapMs],
 *   at Pause or interruption boundaries, and at Stop.
 * - Episode IDs bind to [Source.revision] so corrections or Forget invalidate prior episodes.
 */
fun deriveEpisodes(
    source: Source,
    zoneId: ZoneId = ZoneId.systemDefault(),
    quietGapMs: Long = DEFAULT_EPISODE_GAP_MS
): List<Episode> {
    require(quietGapMs > 0) { "Episode quiet-gap threshold must be positive" }
    fun dayOf(wallMs: Long) = Instant.ofEpochMilli(wallMs).atZone(zoneId).toLocalDate().toString()
    fun episodeId(index: Int) =
        UUID.nameUUIDFromBytes("episode:${source.id}:${source.revision}:$index".toByteArray())

    val mode = source.captureMode
    if (mode == null) {
        if (source.segments.isEmpty()) return emptyList()
        return listOf(
            Episode(
                id = episodeId(0),
                sourceId = source.id,
                revision = source.revision,
                index = 0,
                startMs = 0L,
                endMs = 0L,
                startedAtWallMs = source.createdAt,
                localStartDay = dayOf(source.createdAt),
                startReason = EpisodeBoundaryReason.SINGLE_SOURCE,
                endReason = EpisodeBoundaryReason.SINGLE_SOURCE,
                segmentIds = source.segments.map { it.id }
            )
        )
    }

    val totalSessionMs = (source.coverage?.sample ?: 0L) * 1000L / SAMPLE_RATE
    val terminalReason = when (source.coverage?.phase) {
        CapturePhase.ACTIVE -> EpisodeBoundaryReason.ACTIVE
        CapturePhase.PAUSED -> {
            val last = source.coverage.boundaries.lastOrNull()?.reason
            if (last == EndReason.PAUSE) EpisodeBoundaryReason.PAUSE else EpisodeBoundaryReason.INTERRUPTION
        }
        CapturePhase.STOPPED, null -> EpisodeBoundaryReason.STOP
    }

    if (mode == CaptureMode.DICTAPHONE) {
        val startMs = source.segments.mapNotNull { it.startMs }.minOrNull() ?: 0L
        val endMs = maxOf(totalSessionMs, source.segments.mapNotNull { it.endMs }.maxOrNull() ?: 0L)
        val wallStart = source.wallTimeAtSessionMs(startMs)
        return listOf(
            Episode(
                id = episodeId(0),
                sourceId = source.id,
                revision = source.revision,
                index = 0,
                startMs = startMs,
                endMs = endMs,
                startedAtWallMs = wallStart,
                localStartDay = dayOf(wallStart),
                startReason = EpisodeBoundaryReason.SESSION_START,
                endReason = terminalReason,
                segmentIds = source.segments.sortedBy { it.order }.map { it.id }
            )
        )
    }

    // Companion mode: split on pause/interruption boundaries and quiet gaps > quietGapMs.
    val ordered = source.segments.sortedWith(compareBy({ it.startMs ?: 0L }, { it.order }))
    if (ordered.isEmpty()) return emptyList()

    data class CutPoint(val sessionMs: Long, val reason: EpisodeBoundaryReason)
    val cuts = source.coverage?.boundaries.orEmpty()
        .filter { it.reason != EndReason.STOP }
        .map { b ->
            CutPoint(
                sessionMs = b.sample * 1000L / SAMPLE_RATE,
                reason = if (b.reason == EndReason.PAUSE) EpisodeBoundaryReason.PAUSE else EpisodeBoundaryReason.INTERRUPTION
            )
        }
        .sortedBy { it.sessionMs }

    val result = mutableListOf<Episode>()
    var group = mutableListOf(ordered.first())
    var groupStartReason = EpisodeBoundaryReason.SESSION_START

    for (i in 1 until ordered.size) {
        val prev = ordered[i - 1]
        val curr = ordered[i]
        val prevEnd = prev.endMs ?: prev.startMs ?: 0L
        val currStart = curr.startMs ?: prevEnd
        val prevStart = prev.startMs ?: 0L

        val cutBetween = cuts.lastOrNull { it.sessionMs > prevStart && it.sessionMs <= currStart }
        val splitReason = when {
            cutBetween != null -> cutBetween.reason
            currStart - prevEnd > quietGapMs -> EpisodeBoundaryReason.QUIET_GAP
            else -> null
        }

        if (splitReason != null) {
            val epIndex = result.size
            val sMs = group.first().startMs ?: 0L
            val eMs = group.last().let { it.endMs ?: it.startMs ?: sMs }
            val wallStart = source.wallTimeAtSessionMs(sMs)
            result.add(
                Episode(
                    id = episodeId(epIndex),
                    sourceId = source.id,
                    revision = source.revision,
                    index = epIndex,
                    startMs = sMs,
                    endMs = eMs,
                    startedAtWallMs = wallStart,
                    localStartDay = dayOf(wallStart),
                    startReason = groupStartReason,
                    endReason = splitReason,
                    segmentIds = group.map { it.id }
                )
            )
            group = mutableListOf(curr)
            groupStartReason = splitReason
        } else {
            group.add(curr)
        }
    }

    val epIndex = result.size
    val sMs = group.first().startMs ?: 0L
    val eMs = group.last().let { it.endMs ?: it.startMs ?: sMs }
    val wallStart = source.wallTimeAtSessionMs(sMs)
    result.add(
        Episode(
            id = episodeId(epIndex),
            sourceId = source.id,
            revision = source.revision,
            index = epIndex,
            startMs = sMs,
            endMs = eMs,
            startedAtWallMs = wallStart,
            localStartDay = dayOf(wallStart),
            startReason = groupStartReason,
            endReason = terminalReason,
            segmentIds = group.map { it.id }
        )
    )
    return result
}
