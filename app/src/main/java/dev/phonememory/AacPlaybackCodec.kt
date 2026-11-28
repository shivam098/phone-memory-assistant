package dev.phonememory

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * In-memory AAC-LC ADTS playback codec (16 kHz mono, 28 kbps, ~12.6 MB/hour).
 * Never touches disk; transcription input remains lossless FLAC.
 */
object AacPlaybackCodec : PlaybackAudioEncoder {
    const val CODEC_NAME = "aac-lc-adts"
    const val BITRATE_BPS = 28_000

    private const val MAX_SAMPLES = 65 * SAMPLE_RATE
    private const val MAX_ADTS_BYTES = 512_000
    private const val FREQ_INDEX_16KHZ = 8
    private const val CHANNELS = 1
    private const val PCM_BATCH = 1024
    private const val POLL_US = 10_000L
    private const val STALL_MS = 5_000L
    private const val DEADLINE_MS = 30_000L

    override val codec: String = CODEC_NAME
    override val bitrateBps: Int = BITRATE_BPS

    override fun decode(data: ByteArray, samples: Int): ShortArray =
        decode(data, CODEC_NAME, samples)

    override fun encode(pcm: ShortArray): ByteArray {
        require(pcm.size in 1..(60 * SAMPLE_RATE)) { "Invalid PCM sample count for AAC playback" }
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, CHANNELS).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, BITRATE_BPS)
            setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
        }
        val out = ZeroingByteOutput(minOf(MAX_ADTS_BYTES, pcm.size / 4 + 4096))
        val header = ByteArray(7)
        val scratch = ByteArray(8192)
        var fed = 0
        try {
            val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            try {
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                val info = MediaCodec.BufferInfo()
                var inputEnded = false
                val deadline = SystemClock.elapsedRealtime() + DEADLINE_MS
                var lastProgress = SystemClock.elapsedRealtime()
                while (true) {
                    val now = SystemClock.elapsedRealtime()
                    check(now < deadline && now - lastProgress < STALL_MS) { "AAC encoder timed out" }
                    var progressed = false
                    if (!inputEnded) {
                        val inIdx = codec.dequeueInputBuffer(0)
                        if (inIdx >= 0) {
                            val buf = checkNotNull(codec.getInputBuffer(inIdx))
                            buf.clear()
                            val n = minOf(pcm.size - fed, buf.remaining() / 2, PCM_BATCH)
                            check(n > 0) { "AAC encoder input buffer too small" }
                            buf.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(pcm, fed, n)
                            buf.limit(n * 2)
                            val ptsUs = fed * 1_000_000L / SAMPLE_RATE
                            fed += n
                            val eos = fed == pcm.size
                            codec.queueInputBuffer(
                                inIdx, 0, n * 2, ptsUs,
                                if (eos) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
                            )
                            inputEnded = eos
                            progressed = true
                        }
                    }
                    val outIdx = codec.dequeueOutputBuffer(info, if (progressed) 0L else POLL_US)
                    if (outIdx >= 0) {
                        try {
                            val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                            if (!isConfig && info.size > 0) {
                                val buf = checkNotNull(codec.getOutputBuffer(outIdx))
                                buf.limit(info.offset + info.size)
                                buf.position(info.offset)
                                val payloadSize = info.size
                                require(payloadSize <= scratch.size) { "AAC frame too large" }
                                buf.get(scratch, 0, payloadSize)
                                val alreadyAdts = payloadSize >= 7 &&
                                    (scratch[0].toInt() and 0xFF) == 0xFF &&
                                    (scratch[1].toInt() and 0xF6) == 0xF0
                                val addBytes = if (alreadyAdts) payloadSize else payloadSize + 7
                                require(out.size() + addBytes <= MAX_ADTS_BYTES) { "AAC output exceeds limit" }
                                if (!alreadyAdts) {
                                    writeAdtsHeader(header, payloadSize + 7)
                                    out.write(header, 0, 7)
                                }
                                out.write(scratch, 0, payloadSize)
                                scratch.fill(0, 0, payloadSize)
                                progressed = true
                            }
                            if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                check(inputEnded && out.size() >= 8) { "Incomplete AAC output" }
                                return out.toCopy()
                            }
                        } finally {
                            codec.releaseOutputBuffer(outIdx, false)
                        }
                    } else if (outIdx != MediaCodec.INFO_TRY_AGAIN_LATER &&
                        outIdx != MediaCodec.INFO_OUTPUT_FORMAT_CHANGED
                    ) {
                        @Suppress("DEPRECATION")
                        if (outIdx != MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                            error("Unexpected AAC encoder status: $outIdx")
                        }
                    }
                    if (progressed) lastProgress = SystemClock.elapsedRealtime()
                }
            } finally {
                codec.release()
            }
        } finally {
            header.fill(0)
            scratch.fill(0)
            out.wipe()
        }
    }

    fun decode(data: ByteArray, codecLabel: String = CODEC_NAME, expectedSamples: Int = 0): ShortArray {
        if (codecLabel == PcmPlaybackEncoder.codec) {
            val count = if (expectedSamples > 0) expectedSamples else data.size / 2
            return PcmPlaybackEncoder.decode(data, count)
        }
        require(data.size in 8..MAX_ADTS_BYTES) { "Invalid ADTS byte size" }
        val frames = parseAdtsFrames(data)
        require(frames.isNotEmpty()) { "No ADTS frames found" }

        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, CHANNELS).apply {
            setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            // AAC-LC (objectType=2), 16 kHz (freqIdx=8), mono (chanCfg=1) -> 0x14, 0x08
            setByteBuffer("csd-0", ByteBuffer.wrap(byteArrayOf(0x14, 0x08)))
        }
        var pcm = ShortArray(minOf(MAX_SAMPLES, frames.size * 1024 + 2048))
        var written = 0
        var complete = false
        try {
            val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            try {
                codec.configure(format, null, null, 0)
                codec.start()
                val info = MediaCodec.BufferInfo()
                var frameIndex = 0
                var inputEnded = false
                val deadline = SystemClock.elapsedRealtime() + DEADLINE_MS
                var lastProgress = SystemClock.elapsedRealtime()
                while (true) {
                    val now = SystemClock.elapsedRealtime()
                    check(now < deadline && now - lastProgress < STALL_MS) { "AAC decoder timed out" }
                    var progressed = false
                    if (!inputEnded) {
                        val inIdx = codec.dequeueInputBuffer(0)
                        if (inIdx >= 0) {
                            val buf = checkNotNull(codec.getInputBuffer(inIdx))
                            buf.clear()
                            if (frameIndex < frames.size) {
                                val (offset, length) = frames[frameIndex]
                                require(length <= buf.remaining()) { "AAC access unit too large" }
                                buf.put(data, offset, length)
                                val ptsUs = frameIndex * 1_024_000_000L / SAMPLE_RATE
                                frameIndex++
                                val eos = frameIndex == frames.size
                                codec.queueInputBuffer(
                                    inIdx, 0, length, ptsUs,
                                    if (eos) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0
                                )
                                inputEnded = eos
                            } else {
                                codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputEnded = true
                            }
                            progressed = true
                        }
                    }
                    val outIdx = codec.dequeueOutputBuffer(info, if (progressed) 0L else POLL_US)
                    if (outIdx >= 0) {
                        try {
                            val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                            if (!isConfig && info.size > 0) {
                                require(info.size % 2 == 0) { "Odd PCM byte count from AAC decoder" }
                                val samples = info.size / 2
                                require(written + samples <= MAX_SAMPLES) { "Decoded AAC exceeds max samples" }
                                if (written + samples > pcm.size) {
                                    val grown = ShortArray(minOf(MAX_SAMPLES, maxOf(pcm.size * 2, written + samples)))
                                    pcm.copyInto(grown, 0, 0, written)
                                    pcm.fill(0)
                                    pcm = grown
                                }
                                val buf = checkNotNull(codec.getOutputBuffer(outIdx))
                                buf.limit(info.offset + info.size)
                                buf.position(info.offset)
                                buf.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(pcm, written, samples)
                                written += samples
                                progressed = true
                            }
                            if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                require(written > 0) { "AAC stream decoded zero samples" }
                                val exact = pcm.copyOf(written)
                                pcm.fill(0)
                                complete = true
                                return exact
                            }
                        } finally {
                            codec.releaseOutputBuffer(outIdx, false)
                        }
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val outFmt = codec.outputFormat
                        require(
                            outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE) == SAMPLE_RATE &&
                                outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == CHANNELS
                        ) { "Unexpected decoded AAC audio format" }
                    } else if (outIdx != MediaCodec.INFO_TRY_AGAIN_LATER) {
                        @Suppress("DEPRECATION")
                        if (outIdx != MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                            error("Unexpected AAC decoder status: $outIdx")
                        }
                    }
                    if (progressed) lastProgress = SystemClock.elapsedRealtime()
                }
            } finally {
                codec.release()
            }
        } finally {
            if (!complete) pcm.fill(0)
        }
    }

    private fun writeAdtsHeader(dst: ByteArray, frameLength: Int) {
        val profile = 1 // AAC-LC (objectType 2 - 1)
        dst[0] = 0xFF.toByte()
        dst[1] = 0xF1.toByte() // MPEG-4, Layer 0, no CRC
        dst[2] = ((profile shl 6) or (FREQ_INDEX_16KHZ shl 2) or (CHANNELS ushr 2)).toByte()
        dst[3] = (((CHANNELS and 3) shl 6) or (frameLength ushr 11)).toByte()
        dst[4] = ((frameLength and 0x7FF) ushr 3).toByte()
        dst[5] = (((frameLength and 7) shl 5) or 0x1F).toByte()
        dst[6] = 0xFC.toByte()
    }

    private fun parseAdtsFrames(data: ByteArray): List<Pair<Int, Int>> {
        val frames = ArrayList<Pair<Int, Int>>()
        var pos = 0
        while (pos < data.size) {
            require(data.size - pos >= 7) { "Truncated ADTS header" }
            val b0 = data[pos].toInt() and 0xFF
            val b1 = data[pos + 1].toInt() and 0xFF
            require(b0 == 0xFF && (b1 and 0xF6) == 0xF0) { "Invalid ADTS syncword" }
            val hasCrc = (b1 and 0x01) == 0
            val headerLen = if (hasCrc) 9 else 7
            val b2 = data[pos + 2].toInt() and 0xFF
            val b3 = data[pos + 3].toInt() and 0xFF
            val b4 = data[pos + 4].toInt() and 0xFF
            val b5 = data[pos + 5].toInt() and 0xFF
            val freqIdx = (b2 ushr 2) and 0x0F
            val chanCfg = ((b2 and 0x01) shl 2) or ((b3 ushr 6) and 0x03)
            require(freqIdx == FREQ_INDEX_16KHZ && chanCfg == CHANNELS) { "Unsupported ADTS frequency or channels" }
            val frameLen = ((b3 and 0x03) shl 11) or (b4 shl 3) or ((b5 ushr 5) and 0x07)
            require(frameLen > headerLen && pos + frameLen <= data.size) { "Invalid ADTS frame length" }
            frames.add((pos + headerLen) to (frameLen - headerLen))
            pos += frameLen
        }
        return frames
    }

    private class ZeroingByteOutput(initialSize: Int) : ByteArrayOutputStream(initialSize) {
        fun toCopy(): ByteArray = buf.copyOf(count)
        fun wipe() {
            buf.fill(0, 0, buf.size)
            reset()
        }
    }
}
