package dev.phonememory

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID

const val SAMPLE_RATE = 16_000
const val CHUNK_SECONDS = 60
const val MAX_ENCODED = 2_100_000
const val QUEUE_CHUNKS = 256
const val QUEUE_BYTES = 64L * 1024 * 1024

enum class CaptureMode(val label: String) {
    COMPANION("Companion"),
    DICTAPHONE("Dictaphone")
}

enum class DictaphoneProcessPolicy(val label: String) {
    ON_STOP("On Stop"),
    ON_CHARGE("On charge")
}

enum class RollingBufferPolicy(val label: String, val durationMs: Long?, val storageEstimate: String) {
    OFF("Off", null, "Audio deleted once its transcript is sealed."),
    HOURS_24("24 hours", 24L * 3_600_000L, "~12.6 MB per hour of speech (~40–100 MB typical, ~300 MB continuous)"),
    DAYS_3("3 days", 3L * 24L * 3_600_000L, "~12.6 MB per hour of speech (~120–300 MB typical, ~900 MB continuous)"),
    DAYS_7("7 days", 7L * 24L * 3_600_000L, "~12.6 MB per hour of speech (~280–700 MB typical, ~2.1 GB continuous)")
}

data class PendingBookmark(
    val id: UUID,
    val sample: Long,
    val createdAt: Long,
    val note: String = ""
) {
    val atMs: Long get() = sample * 1000L / SAMPLE_RATE
}

enum class CapturePhase { ACTIVE, PAUSED, STOPPED }
enum class EndReason(val label: String) {
    PAUSE("Paused by you"), STOP("Stopped by you"), CALL("Call or communication audio active"),
    SILENCED("Microphone silenced or in use"), PERMISSION("Microphone permission lost"),
    MUTED("Microphone muted or privacy switch on"), ROUTE("Input route changed or lost"),
    NO_INPUT("No usable microphone data"), CONTROLS("Notification controls unavailable"),
    BACKLOG("Pending audio limit reached"), STORAGE("Storage unavailable or too low"),
    PROCESS("Process ended; exact cause and time unknown"), SERVICE("Service interrupted"),
    MIC("Microphone unavailable"), LOW_BATTERY("Battery threshold reached"), SAVER("Battery saver enabled"),
    GATE("Speech gate unavailable"), CODEC("Lossless audio encoding unavailable")
}
data class Boundary(val at: Long, val sample: Long, val reason: EndReason, val resumedAt: Long? = null)
data class Coverage(
    val phase: CapturePhase,
    val sample: Long,
    val lastAt: Long,
    val sequence: Long,
    val boundaries: List<Boundary> = emptyList(),
    val speechSamples: Long = 0,
    val startBattery: Int = -1,
    val lastBattery: Int = -1,
    val startCharge: Long = -1,
    val lastCharge: Long = -1,
    val baseline: Boolean = false,
    val mode: CaptureMode = CaptureMode.COMPANION,
    val processPolicy: DictaphoneProcessPolicy = DictaphoneProcessPolicy.ON_STOP,
    val bufferPolicy: RollingBufferPolicy = RollingBufferPolicy.OFF,
    val pendingBookmarks: List<PendingBookmark> = emptyList(),
    val waitReason: String? = null
)
data class Backlog(val count: Int = 0, val bytes: Long = 0, val samples: Long = 0) {
    val nearlyFull get() = count >= QUEUE_CHUNKS * 4 / 5 || bytes >= QUEUE_BYTES * 4 / 5
    fun canReserve(maxCount: Int, maxBytes: Long) =
        count < maxCount && bytes + MAX_ENCODED + 256 <= maxBytes
}
class CaptureHalt(val reason: EndReason) : Exception()

interface AudioCodec {
    fun encode(pcm: ShortArray): ByteArray
    fun decode(data: ByteArray, samples: Int): ShortArray
}

interface PlaybackAudioEncoder {
    val codec: String
    val bitrateBps: Int
    fun encode(pcm: ShortArray): ByteArray
    fun decode(data: ByteArray, samples: Int): ShortArray
}

/** Deterministic PCM16 fallback encoder for JVM tests where Android MediaCodec is absent. */
object PcmPlaybackEncoder : PlaybackAudioEncoder {
    override val codec: String = "pcm16-le"
    override val bitrateBps: Int = SAMPLE_RATE * 16
    override fun encode(pcm: ShortArray): ByteArray {
        val buf = ByteBuffer.allocate(pcm.size * 2).order(ByteOrder.LITTLE_ENDIAN)
        buf.asShortBuffer().put(pcm)
        return buf.array()
    }
    override fun decode(data: ByteArray, samples: Int): ShortArray {
        require(samples >= 0 && data.size == samples * 2) { "Invalid PCM playback payload" }
        val out = ShortArray(samples)
        ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(out)
        return out
    }
}

interface SpeechGate : AutoCloseable {
    fun speech(frame: ShortArray, size: Int): Boolean
    fun quiet()
}

/** Dictaphone mode: continuous capture without gating, trimming or dropping quiet stretches. */
class ContinuousCapture(startSample: Long, private val emit: (Long, ShortArray) -> Unit) {
    private val buf = ShortArray(4096)
    private var bufN = 0
    private var bufStart = startSample
    var position = startSample; private set
    val durablePosition get() = if (bufN > 0) bufStart else position

    fun feed(data: ShortArray, count: Int) {
        require(count in 0..data.size)
        var off = 0
        while (off < count) {
            if (bufN == 0) bufStart = position
            val n = minOf(buf.size - bufN, count - off)
            data.copyInto(buf, bufN, off, off + n)
            bufN += n
            off += n
            position += n
            if (bufN == buf.size) flush()
        }
    }

    private fun flush() {
        if (bufN == 0) return
        val slice = buf.copyOf(bufN)
        val start = bufStart
        bufN = 0
        try { emit(start, slice) } finally { slice.fill(0) }
    }

    fun finish() {
        try { flush() } finally { buf.fill(0) }
    }
}

/** Loudness rejects cheap negatives first. Only the second-stage classifier can admit speech. */
class VoiceGate(startSample: Long, private val detector: SpeechGate, private val emit: (Long, ShortArray) -> Unit) {
    private val frame = ShortArray(512)
    private val pre = ShortArray(frame.size * 5)
    private val chunk = ShortArray(frame.size * 64)
    private var frameN = 0
    private var preN = 0
    private var preAt = 0
    private var chunkN = 0
    private var quiet = 0
    private var chunkStart = startSample
    var position = startSample; private set
    val durablePosition get() = if (chunkN > 0) chunkStart else position - preN - frameN

    fun feed(data: ShortArray, count: Int) {
        require(count in 0..data.size)
        var off = 0
        while (off < count) {
            val n = minOf(frame.size - frameN, count - off)
            data.copyInto(frame, frameN, off, off + n)
            frameN += n; off += n; position += n
            if (frameN == frame.size) { frameN = 0; consume(frame.size) }
        }
    }
    private fun consume(n: Int) {
        var energy = 0L
        for (i in 0 until n) energy += frame[i].toLong() * frame[i]
        val voiced = if (energy >= 120L * 120 * n) detector.speech(frame, n) else { detector.quiet(); false }
        if (!voiced && chunkN == 0) {
            for (i in 0 until n) {
                pre[preAt] = frame[i]
                preAt = (preAt + 1) % pre.size
                preN = minOf(preN + 1, pre.size)
            }
            return
        }
        if (chunkN == 0) {
            chunkStart = position - n - preN
            for (i in 0 until preN) chunk[chunkN++] = pre[(preAt - preN + i + pre.size) % pre.size]
            preN = 0
        }
        frame.copyInto(chunk, chunkN, 0, n)
        chunkN += n
        quiet = if (voiced) 0 else quiet + n
        if (quiet >= SAMPLE_RATE * 3 / 10 || chunkN == chunk.size) flush()
    }
    private fun flush() {
        if (chunkN == 0) return
        val accepted = chunk.copyOf(chunkN)
        chunkN = 0; quiet = 0
        try { emit(chunkStart, accepted) } finally { accepted.fill(0) }
    }
    fun finish() {
        try {
            if (frameN > 0) { val n = frameN; frameN = 0; consume(n) }
            flush()
        } finally { frame.fill(0); pre.fill(0); chunk.fill(0); detector.close() }
    }
}

data class SpeechBlock(val start: Long, val end: Long, val pcm: ShortArray)
/** Pack retained samples only. Chunk timestamps are coarse capture bounds, never word timings. */
class MinutePack(private val emit: (SpeechBlock) -> Unit) {
    private val samples = ShortArray(CHUNK_SECONDS * SAMPLE_RATE)
    private var size = 0
    private var start = 0L
    private var end = 0L
    val pendingStart: Long? get() = start.takeIf { size > 0 }
    fun add(at: Long, pcm: ShortArray) {
        if (size > 0 && (at + pcm.size - start > samples.size || size + pcm.size > samples.size)) flush()
        if (size == 0) start = at
        pcm.copyInto(samples, size); size += pcm.size; end = at + pcm.size
    }
    fun tick(at: Long) { if (size > 0 && at - start >= samples.size) flush() }
    fun flush() {
        if (size == 0) return
        val block = SpeechBlock(start, end, samples.copyOf(size))
        samples.fill(0, 0, size); size = 0
        try { emit(block) } finally { block.pcm.fill(0) }
    }
}
