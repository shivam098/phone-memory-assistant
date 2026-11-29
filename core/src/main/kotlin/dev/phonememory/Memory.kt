package dev.phonememory

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer
import java.text.Normalizer
import java.util.Locale
import java.util.UUID

enum class Origin(val label: String) {
    NOTE("Note"),
    IMPORT("Imported text"),
    TRANSCRIPT("Reviewed transcript"),
    LISTENING("Listening session"),
    DICTAPHONE("Dictaphone recording")
}

enum class Provenance { TYPED, IMPORTED, LEGACY_REVIEWED, LOCAL_ASR, CLOUD_ASR, USER_REVIEWED, USER_CORRECTED }

enum class AudioInputKind(val label: String) {
    LOSSLESS_FLAC("Lossless FLAC"),
    COMPRESSED_PLAYBACK("Compressed playback copy (re-transcribed)")
}

enum class AudioRetentionKind { DICTAPHONE_KEPT, COMPANION_ROLLING }

enum class AudioAvailability(val label: String) {
    NONE("No retained audio"),
    AVAILABLE("Audio available"),
    EXPIRED("audio expired"),
    DELETED("Audio deleted")
}

data class Bookmark(
    val id: UUID,
    val sourceId: UUID,
    val atMs: Long,
    val sample: Long,
    val createdAt: Long,
    val note: String = ""
) {
    /** Bookmark notes are user annotations, never spoken evidence. */
    val isSpokenEvidence: Boolean get() = false
    val noteLabel: String get() = "User note (not spoken evidence)"
}

data class RetainedAudioChunk(
    val sequence: Long,
    val startMs: Long,
    val endMs: Long,
    val samples: Int,
    val codec: String,
    val bitrateBps: Int,
    val capturedAtMs: Long,
    val retention: AudioRetentionKind,
    val expiresAtMs: Long?,
    val bytes: Long,
    val state: AudioAvailability = AudioAvailability.AVAILABLE
) {
    fun availabilityAt(nowMs: Long): AudioAvailability = when {
        state != AudioAvailability.AVAILABLE -> state
        expiresAtMs != null && nowMs >= expiresAtMs -> AudioAvailability.EXPIRED
        else -> AudioAvailability.AVAILABLE
    }
}

data class Segment(
    val id: UUID,
    val order: Long,
    val text: String,
    val provenance: Provenance,
    val producer: String = "",
    val startMs: Long? = null,
    val endMs: Long? = null,
    val pick: PassagePick? = null,
    val audioInput: AudioInputKind = AudioInputKind.LOSSLESS_FLAC
)

data class Source(
    val id: UUID,
    val createdAt: Long,
    val origin: Origin,
    val revision: Long,
    val segments: List<Segment>,
    val coverage: Coverage? = null,
    val bookmarks: List<Bookmark> = emptyList(),
    val retainedAudio: List<RetainedAudioChunk> = emptyList()
) {
    constructor(id: UUID, createdAt: Long, origin: Origin, text: String) : this(
        id, createdAt, origin, 1, listOf(Segment(id, 0, text, when (origin) {
            Origin.NOTE -> Provenance.TYPED
            Origin.IMPORT -> Provenance.IMPORTED
            Origin.TRANSCRIPT -> Provenance.LEGACY_REVIEWED
            Origin.LISTENING, Origin.DICTAPHONE -> error("Microphone sources start without text")
        }))
    )
    val reference get() = "${origin.label} ${id.toString().take(8)}"
    val captureMode: CaptureMode?
        get() = when (origin) {
            Origin.DICTAPHONE -> CaptureMode.DICTAPHONE
            Origin.LISTENING -> coverage?.mode ?: CaptureMode.COMPANION
            else -> null
        }

    fun audioAvailabilityFor(segment: Segment, nowMs: Long): AudioAvailability {
        val sStart = segment.startMs ?: return AudioAvailability.NONE
        val sEnd = segment.endMs ?: sStart
        val matching = retainedAudio.filter { chunk ->
            chunk.sequence == segment.order || (chunk.startMs < maxOf(sEnd, sStart + 1) && chunk.endMs > sStart)
        }
        if (matching.isEmpty()) return AudioAvailability.NONE
        val states = matching.map { it.availabilityAt(nowMs) }
        return when {
            states.any { it == AudioAvailability.AVAILABLE } -> AudioAvailability.AVAILABLE
            states.any { it == AudioAvailability.EXPIRED } -> AudioAvailability.EXPIRED
            states.any { it == AudioAvailability.DELETED } -> AudioAvailability.DELETED
            else -> AudioAvailability.NONE
        }
    }

    fun audioAvailabilityAt(atMs: Long, nowMs: Long): AudioAvailability {
        if (retainedAudio.isEmpty()) return AudioAvailability.NONE
        val matching = retainedAudio.filter { atMs in it.startMs..it.endMs }
            .ifEmpty { retainedAudio }
        val states = matching.map { it.availabilityAt(nowMs) }
        return when {
            states.any { it == AudioAvailability.AVAILABLE } -> AudioAvailability.AVAILABLE
            states.any { it == AudioAvailability.EXPIRED } -> AudioAvailability.EXPIRED
            states.any { it == AudioAvailability.DELETED } -> AudioAvailability.DELETED
            else -> AudioAvailability.NONE
        }
    }

    fun playableChunksAt(nowMs: Long): List<RetainedAudioChunk> =
        retainedAudio.filter { it.availabilityAt(nowMs) == AudioAvailability.AVAILABLE }.sortedBy { it.sequence }

    fun nearestSegment(bookmark: Bookmark): Segment? {
        if (segments.isEmpty()) return null
        segments.firstOrNull { seg ->
            val s = seg.startMs ?: return@firstOrNull false
            val e = seg.endMs ?: s
            if (e > s) bookmark.atMs >= s && bookmark.atMs < e else bookmark.atMs == s
        }?.let { return it }
        return segments.minByOrNull { seg ->
            val s = seg.startMs ?: 0L
            val e = seg.endMs ?: s
            when {
                bookmark.atMs < s -> s - bookmark.atMs
                bookmark.atMs >= e && e > s -> bookmark.atMs - e + 1
                bookmark.atMs > e -> bookmark.atMs - e
                else -> 0L
            }
        }
    }

    /** Maps a session-timeline millisecond offset to wall-clock epoch ms, accounting for paused intervals. */
    fun wallTimeAtSessionMs(sessionMs: Long): Long {
        var pauseShiftMs = 0L
        for (b in coverage?.boundaries.orEmpty()) {
            val boundarySessionMs = b.sample * 1000L / SAMPLE_RATE
            val resumed = b.resumedAt
            if (resumed != null && resumed > b.at && boundarySessionMs <= sessionMs) {
                pauseShiftMs += (resumed - b.at)
            }
        }
        return createdAt + sessionMs + pauseShiftMs
    }
}

data class EvidenceSpan(val source: UUID, val revision: Long, val segment: UUID, val from: Int, val until: Int) {
    fun resolve(current: Source): String? {
        if (current.id != source || current.revision != revision) return null
        val s = current.segments.firstOrNull { it.id == segment }?.text ?: return null
        if (from < 0 || until < from || until > s.codePointCount(0, s.length)) return null
        return s.substring(s.offsetByCodePoints(0, from), s.offsetByCodePoints(0, until))
    }
}
data class Excerpt(val span: EvidenceSpan, val line: Int, val text: String) {
    val source get() = span.source
    fun audioAvailability(current: Source, nowMs: Long): AudioAvailability {
        if (span.resolve(current) == null) return AudioAvailability.NONE
        val seg = current.segments.firstOrNull { it.id == span.segment } ?: return AudioAvailability.NONE
        return current.audioAvailabilityFor(seg, nowMs)
    }
}
open class LocalProblem(val explanation: String) : Exception()

const val MAX_TEXT_BYTES = 16 * 1024
const val MAX_BOOKMARK_NOTE_BYTES = 1024

fun cleanBookmarkNote(value: String): String {
    val text = value.removePrefix("\uFEFF").replace("\r\n", "\n").replace('\r', '\n').trim()
    if (text.isEmpty()) return ""
    if (text.toByteArray().size > MAX_BOOKMARK_NOTE_BYTES) {
        throw LocalProblem("Bookmark note must fit in 1 KiB.")
    }
    if (text.any { it.isISOControl() && it != '\n' && it != '\t' }) {
        throw LocalProblem("Bookmark note must be plain UTF-8 text.")
    }
    return text
}

fun cleanText(value: String): String {
    val text = value.removePrefix("\uFEFF").replace("\r\n", "\n").replace('\r', '\n').trim()
    if (text.isBlank()) throw LocalProblem("There is no text to save.")
    if (text.toByteArray().size > MAX_TEXT_BYTES) throw LocalProblem("Text must fit in 16 KiB.")
    if (text.any { it.isISOControl() && it != '\n' && it != '\t' }) {
        throw LocalProblem("Choose plain UTF-8 text, not a binary document.")
    }
    return text
}

fun readTextImport(input: InputStream): String {
    val out = ByteArrayOutputStream()
    val buf = ByteArray(4096)
    while (true) {
        val n = input.read(buf)
        if (n == -1) break
        if (out.size() + n > MAX_TEXT_BYTES) throw LocalProblem("Import is larger than 16 KiB.")
        out.write(buf, 0, n)
    }
    val decoded = try {
        Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(out.toByteArray())).toString()
    } catch (_: java.nio.charset.CharacterCodingException) {
        throw LocalProblem("The selected file is not valid UTF-8 text.")
    }
    return cleanText(decoded)
}

private fun normalized(s: String) = Normalizer.normalize(s, Normalizer.Form.NFC).lowercase(Locale.ROOT)
private val spaces = Regex("\\s+")

private data class Passage(val segment: Segment, val line: Int, val offset: Int, val text: String)
private fun passages(source: Source) = source.segments.asSequence().flatMap { seg ->
    var offset = 0
    seg.text.lineSequence().mapIndexed { i, line ->
        Passage(seg, i + 1, offset, line).also { offset += line.length + 1 }
    }
}
private fun Passage.excerpt(source: Source, start: Int = 0, end: Int = text.length): Excerpt {
    val s = segment.text
    val from = s.codePointCount(0, offset + start)
    return Excerpt(EvidenceSpan(source.id, source.revision, segment.id, from,
        from + text.codePointCount(start, end)), line, text.substring(start, end))
}

fun recall(sources: List<Source>, query: String): List<Excerpt> {
    val words = normalized(query.trim()).split(spaces).filter { it.isNotEmpty() }
    if (words.isEmpty()) return emptyList()
    return sources.mapNotNull { source ->
        passages(source).firstOrNull { passage ->
            val haystack = normalized(passage.text)
            words.all { it in haystack }
        }?.excerpt(source)
    }
}

private val sentence = Regex("\\S.*?(?:[.!?।](?=\\s)|$)")

fun candidates(source: Source): List<Excerpt> =
    passages(source).flatMap { p ->
        sentence.findAll(p.text).map {
            val str = it.value.trimEnd()
            val end = str.offsetByCodePoints(0, minOf(str.codePointCount(0, str.length), 180))
            p.excerpt(source, it.range.first, it.range.first + end)
        }
    }.take(6).toList()

/** The model can select evidence or abstain. Its prose is never shown as a fact or an action. */
fun groundedChoice(output: String, options: List<Excerpt>): Excerpt? {
    val token = output.trim()
    if (token.length != 1 || token[0] !in '1'..'6') return null
    return options.getOrNull(token[0] - '1')
}

/** Main-thread publication barrier. Native work can finish after the source/screen is gone. */
class ReadFence {
    private var revision = 0L
    fun advance() = ++revision
    fun current(ticket: Long) = ticket == revision
    fun permits(ticket: Long, id: UUID, selected: UUID?, sources: List<Source>) =
        current(ticket) && selected == id && sources.any { it.id == id }
}
