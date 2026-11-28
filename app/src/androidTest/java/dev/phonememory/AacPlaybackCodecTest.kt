package dev.phonememory

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import kotlin.math.sin

@RunWith(AndroidJUnit4::class)
class AacPlaybackCodecTest {
    @Test fun encodesCompressedAdtsAndDecodesSpeechBandSignal() {
        val samples = 5 * SAMPLE_RATE // 5 seconds at 16 kHz mono
        val signal = ShortArray(samples) { i ->
            (sin(2.0 * Math.PI * 440.0 * i / SAMPLE_RATE) * 14_000).toInt().toShort()
        }
        val adts = AacPlaybackCodec.encode(signal)
        assertEquals(0xFF, adts[0].toInt() and 0xFF)
        assertEquals(0xF0, adts[1].toInt() and 0xF6)
        // Compressed stream must be substantially smaller than raw 16-bit PCM (160,000 bytes).
        assertTrue("Expected compressed AAC < 40 KB for 5s, got ${adts.size}", adts.size in 1_000..40_000)

        val decoded = AacPlaybackCodec.decode(adts)
        // AAC-LC adds at most ~2 frames of priming/padding around original sample count.
        assertTrue("Unexpected decoded length: ${decoded.size}", kotlin.math.abs(decoded.size - samples) <= 4096)
    }

    @Test fun rejectsTruncatedOrMalformedAdts() {
        assertThrows(IllegalArgumentException::class.java) {
            AacPlaybackCodec.decode(byteArrayOf(0, 1, 2, 3, 4, 5, 6, 7))
        }
        val valid = AacPlaybackCodec.encode(ShortArray(SAMPLE_RATE) { 500 })
        assertThrows(IllegalArgumentException::class.java) {
            AacPlaybackCodec.decode(valid.copyOf(valid.size - 3))
        }
    }
}
