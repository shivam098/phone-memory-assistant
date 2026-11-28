package dev.phonememory

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

data class AudioPlaybackState(
    val playing: Boolean = false,
    val sourceId: UUID? = null,
    val positionMs: Long = 0L,
    val errorOrNotice: String? = null
)

/**
 * Streams encrypted retained/buffered audio strictly in memory:
 * decrypts one chunk at a time, decodes to PCM in RAM, writes to AudioTrack,
 * and zeroes buffers immediately on stop, completion, or screen lock.
 */
class EncryptedAudioPlayer(
    private val journal: () -> Journal,
    private val isLocked: () -> Boolean
) {
    private val _state = MutableStateFlow(AudioPlaybackState())
    val state = _state.asStateFlow()

    @Volatile private var stopSignal: AtomicBoolean? = null
    @Volatile private var activeTrack: AudioTrack? = null
    private val lock = Any()

    fun playFrom(source: Source, sessionOffsetMs: Long) {
        stop()
        val nowMs = System.currentTimeMillis()
        if (isLocked()) {
            _state.value = AudioPlaybackState(errorOrNotice = "Unlock the phone to play retained audio.")
            return
        }
        when (source.audioAvailabilityAt(sessionOffsetMs, nowMs)) {
            AudioAvailability.EXPIRED -> {
                _state.value = AudioPlaybackState(sourceId = source.id, positionMs = sessionOffsetMs, errorOrNotice = "audio expired")
                return
            }
            AudioAvailability.DELETED -> {
                _state.value = AudioPlaybackState(sourceId = source.id, positionMs = sessionOffsetMs, errorOrNotice = "Audio was deleted for this source.")
                return
            }
            AudioAvailability.NONE -> {
                _state.value = AudioPlaybackState(sourceId = source.id, positionMs = sessionOffsetMs, errorOrNotice = "No retained audio for this source.")
                return
            }
            AudioAvailability.AVAILABLE -> Unit
        }
        val allPlayable = source.playableChunksAt(nowMs)
        val chunks = allPlayable.filter { it.endMs > sessionOffsetMs }.ifEmpty { allPlayable.takeLast(1) }
        if (chunks.isEmpty()) {
            _state.value = AudioPlaybackState(sourceId = source.id, positionMs = sessionOffsetMs, errorOrNotice = "No playable audio at this timestamp.")
            return
        }

        val halt = AtomicBoolean(false)
        synchronized(lock) {
            stopSignal = halt
            _state.value = AudioPlaybackState(playing = true, sourceId = source.id, positionMs = sessionOffsetMs)
        }
        Thread({ runPlayback(source.id, chunks, sessionOffsetMs, halt) }, "memory-audio-play").start()
    }

    fun stop(clearNotice: Boolean = false) {
        val prev: AtomicBoolean?
        val track: AudioTrack?
        synchronized(lock) {
            prev = stopSignal
            stopSignal = null
            track = activeTrack
            activeTrack = null
            _state.value = if (clearNotice) AudioPlaybackState() else _state.value.copy(playing = false)
        }
        prev?.set(true)
        if (track != null) {
            runCatching { track.pause(); track.flush(); track.stop() }
        }
    }

    private fun runPlayback(sourceId: UUID, chunks: List<RetainedAudioChunk>, requestedStartMs: Long, halt: AtomicBoolean) {
        val minBuffer = maxOf(
            AudioTrack.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            ),
            SAMPLE_RATE * 2 // at least 1s buffer
        )
        var track: AudioTrack? = null
        var finishNotice: String? = null
        var lastPositionMs = requestedStartMs
        try {
            val built = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build()
                )
                .setBufferSizeInBytes(minBuffer)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
            track = built
            synchronized(lock) {
                if (halt.get()) return
                activeTrack = built
            }
            built.play()

            for ((idx, chunkMeta) in chunks.withIndex()) {
                if (halt.get() || isLocked()) break
                val now = System.currentTimeMillis()
                if (chunkMeta.availabilityAt(now) != AudioAvailability.AVAILABLE) {
                    finishNotice = "audio expired"
                    break
                }
                val pair = journal().readRetainedAudio(sourceId, chunkMeta.sequence, now)
                if (pair == null) {
                    val exp = chunkMeta.expiresAtMs
                    finishNotice = if (exp != null && now >= exp) "audio expired" else "Audio unavailable."
                    break
                }
                val (meta, encryptedPayload) = pair
                var pcm: ShortArray? = null
                try {
                    pcm = AacPlaybackCodec.decode(encryptedPayload, meta.codec, meta.samples)
                } finally {
                    encryptedPayload.fill(0)
                }
                try {
                    val samples = pcm ?: break
                    val startSample = if (idx == 0 && requestedStartMs > meta.startMs) {
                        (((requestedStartMs - meta.startMs) * SAMPLE_RATE) / 1000L).toInt().coerceIn(0, samples.size)
                    } else 0
                    var cursor = startSample
                    while (cursor < samples.size && !halt.get() && !isLocked()) {
                        val step = minOf(1600, samples.size - cursor) // 100 ms slices for responsive stop/progress
                        val wrote = built.write(samples, cursor, step)
                        if (wrote <= 0) break
                        cursor += wrote
                        lastPositionMs = meta.startMs + (cursor * 1000L / SAMPLE_RATE)
                        if (!halt.get()) {
                            _state.value = AudioPlaybackState(
                                playing = true,
                                sourceId = sourceId,
                                positionMs = lastPositionMs
                            )
                        }
                    }
                } finally {
                    pcm?.fill(0)
                }
            }
        } catch (_: LocalProblem) {
            finishNotice = "Unlock the phone to play retained audio."
        } catch (_: Exception) {
            if (!halt.get()) finishNotice = "Could not decode retained audio."
        } finally {
            synchronized(lock) {
                if (activeTrack === track) activeTrack = null
                if (stopSignal === halt) stopSignal = null
            }
            if (track != null) {
                runCatching { track.stop() }
                runCatching { track.release() }
            }
            if (!halt.get()) {
                _state.value = AudioPlaybackState(
                    playing = false,
                    sourceId = sourceId,
                    positionMs = lastPositionMs,
                    errorOrNotice = finishNotice
                )
            }
        }
    }
}
