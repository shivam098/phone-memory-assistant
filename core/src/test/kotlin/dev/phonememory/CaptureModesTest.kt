package dev.phonememory

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.KeyPairGenerator
import java.time.ZoneId
import javax.crypto.KeyGenerator

class CaptureModesTest {
    @get:Rule val tmp = TemporaryFolder()
    private val vaultKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val queueKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private var locked = false
    private val rsaPair by lazy { KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair() }
    private val envelope = OvernightEnvelope({ rsaPair.public }, { check(!locked); rsaPair.private })

    private fun store(root: File) = Journal(
        root = root,
        master = { check(!locked); vaultKey },
        captureMaster = { queueKey },
        syncDir = {},
        guardJournalRead = { check(!locked) }
    )

    @Test fun dictaphoneContinuousCapturePreservesQuietStretchesBookmarksAndRetainedAudio() {
        val dir = tmp.newFolder()
        val j = store(dir).apply { open() }

        val emitted = mutableListOf<SpeechBlock>()
        val pack = MinutePack { emitted.add(it.copy(pcm = it.pcm.copyOf())) }
        val continuous = ContinuousCapture(0, pack::add)

        // Feed 3s speech + 4s complete silence + 6s speech: Dictaphone must keep all 13s continuously.
        val speech3s = ShortArray(3 * SAMPLE_RATE) { 1200 }
        val quiet4s = ShortArray(4 * SAMPLE_RATE) { 0 }
        val speech6s = ShortArray(6 * SAMPLE_RATE) { 950 }
        continuous.feed(speech3s, speech3s.size)
        continuous.feed(quiet4s, quiet4s.size)
        val bmSample = continuous.position // 7.000s from real frames
        continuous.feed(speech6s, speech6s.size)
        continuous.finish()
        pack.flush()

        val block = emitted.single()
        assertEquals(0L, block.start)
        assertEquals(13L * SAMPLE_RATE, block.end)
        assertEquals(13 * SAMPLE_RATE, block.pcm.size)

        val w = j.begin(
            resume = null,
            now = 10_000L,
            mode = CaptureMode.DICTAPHONE,
            processPolicy = DictaphoneProcessPolicy.ON_STOP
        )
        // Lock the phone mid-recording and record a lock-screen notification bookmark from real frames.
        locked = true
        val bm = w.bookmark(bmSample, now = 17_000L, note = "Friday item")
        assertEquals(7_000L, bm.atMs)
        assertFalse(bm.isSpokenEvidence)
        w.append(block.start, block.end, block.pcm.size, "lossless-flac-fixture".toByteArray(), 23_000L)
        w.end(EndReason.STOP, 23_000L, block.end)

        // Unlock, cannot resume a stopped recording or switch mode on paused session.
        locked = false
        j.setWaitReason(w.id, "Low battery guard active — queued for external power")
        assertEquals("Low battery guard active — queued for external power", j.source(w.id).coverage!!.waitReason)

        val compressedBytes = PcmPlaybackEncoder.encode(ShortArray(320) { (it * 7).toShort() })
        j.input(w.id, 1)!!.use { input ->
            j.publish(
                input = input,
                value = "सेंसर का डिब्बा नीला है।\nFriday को blue box लाना है।",
                producer = "local-whisper-test",
                playbackAudio = EncodedPlaybackAudio(compressedBytes, "aac-adts", 28_000),
                nowMs = 25_000L
            )
        }

        // Ciphertext on disk must not contain plaintext audio marker or note text.
        val retainedDisk = File(dir, "${w.id}/1.retained").readBytes()
        assertFalse(retainedDisk.contentEquals(compressedBytes))

        val saved = store(dir).apply { open(nowMs = 26_000L) }.source(w.id)
        assertEquals(CaptureMode.DICTAPHONE, saved.captureMode)
        assertNull(saved.coverage!!.waitReason)
        assertEquals(1, saved.bookmarks.size)
        assertEquals("Friday item", saved.bookmarks.single().note)
        assertEquals(7_000L, saved.bookmarks.single().atMs)
        assertEquals(saved.segments.single().id, saved.nearestSegment(saved.bookmarks.single())?.id)
        assertEquals(AudioAvailability.AVAILABLE, saved.audioAvailabilityFor(saved.segments.single(), 26_000L))
        assertEquals(listOf(0), deriveEpisodes(saved).map { it.index })

        val (_, readBack) = j.readRetainedAudio(w.id, 1, nowMs = 26_000L)!!
        assertArrayEquals(compressedBytes, readBack)

        // While locked, retained audio cannot be decrypted.
        locked = true
        assertThrows(IllegalStateException::class.java) { j.readRetainedAudio(w.id, 1, nowMs = 26_000L) }
        locked = false

        // Deleting audio keeps transcript + bookmarks and removes playback links.
        val withoutAudio = j.deleteRetainedAudio(w.id)
        assertEquals(1, withoutAudio.segments.size)
        assertEquals(1, withoutAudio.bookmarks.size)
        assertEquals(AudioAvailability.DELETED, withoutAudio.audioAvailabilityFor(withoutAudio.segments.single(), 27_000L))
        assertNull(j.readRetainedAudio(w.id, 1, nowMs = 27_000L))
        assertFalse(File(dir, "${w.id}/1.retained").exists())

        // Forget removes source, bookmarks, and everything derived.
        j.forget(w.id)
        assertNull(j.sourceIfPresent(w.id))
    }

    @Test fun modeCannotChangeAcrossResume() {
        val j = store(tmp.newFolder()).apply { open() }
        val w = j.begin(null, 1_000L, mode = CaptureMode.DICTAPHONE)
        w.end(EndReason.PAUSE, 2_000L, SAMPLE_RATE.toLong())
        assertThrows(LocalProblem::class.java) {
            j.begin(w.id, 3_000L, mode = CaptureMode.COMPANION)
        }
        val resumed = j.begin(w.id, 3_000L, mode = CaptureMode.DICTAPHONE)
        resumed.end(EndReason.STOP, 4_000L, 2L * SAMPLE_RATE)
    }

    @Test fun companionEpisodeSplittingFollowsQuietGapPauseAndRecomputesOnCorrection() {
        val j = store(tmp.newFolder()).apply { open() }
        val dayStart = 1_764_000_000_000L
        val w = j.begin(null, dayStart, mode = CaptureMode.COMPANION)
        // Demo week pattern: 00:00-00:04 speech, then 6-minute quiet gap (> 5 min), then 06:04-06:08 speech.
        w.append(0L, 4L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(1, 2, 3), dayStart + 4_000L)
        w.append(364L * SAMPLE_RATE, 368L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(4, 5, 6), dayStart + 368_000L)
        w.end(EndReason.PAUSE, dayStart + 370_000L, 370L * SAMPLE_RATE)

        val w2 = j.begin(w.id, dayStart + 400_000L, mode = CaptureMode.COMPANION)
        // Only 10 seconds of session time later, but separated by a Pause boundary -> must start episode 3!
        w2.append(380L * SAMPLE_RATE, 384L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(7, 8, 9), dayStart + 414_000L)
        w2.end(EndReason.STOP, dayStart + 415_000L, 384L * SAMPLE_RATE)

        j.input(w.id, 1)!!.use { j.publish(it, "Monday को demo होगा।", "asr/1") }
        j.input(w.id, 2)!!.use { j.publish(it, "I will send the slides tonight.", "asr/1") }
        j.input(w.id, 3)!!.use { j.publish(it, "After pause note.", "asr/1") }

        val src = j.source(w.id)
        val zone = ZoneId.of("Asia/Kolkata")
        val episodes = deriveEpisodes(src, zone, DEFAULT_EPISODE_GAP_MS)
        assertEquals(3, episodes.size)
        assertEquals(EpisodeBoundaryReason.SESSION_START, episodes[0].startReason)
        assertEquals(EpisodeBoundaryReason.QUIET_GAP, episodes[0].endReason)
        assertEquals(EpisodeBoundaryReason.QUIET_GAP, episodes[1].startReason)
        assertEquals(EpisodeBoundaryReason.PAUSE, episodes[1].endReason)
        assertEquals(EpisodeBoundaryReason.PAUSE, episodes[2].startReason)
        assertEquals(EpisodeBoundaryReason.STOP, episodes[2].endReason)

        // Correction advances source revision and recomputes episode IDs so stale episode references fail.
        val corrected = j.review(src.id, src.revision, src.segments[1].id, "I will send the deck tonight.")
        val updatedEpisodes = deriveEpisodes(corrected, zone, DEFAULT_EPISODE_GAP_MS)
        assertNotEquals(episodes[1].id, updatedEpisodes[1].id)
        assertEquals(corrected.revision, updatedEpisodes[1].revision)
    }

    @Test fun companionRollingBufferRetainsExpiresWhileLockedAndPreservesCoverage() {
        val dir = tmp.newFolder()
        val t0 = 1_764_000_000_000L
        val j = store(dir).apply { open(nowMs = t0) }

        val w = j.begin(null, t0, mode = CaptureMode.COMPANION, bufferPolicy = RollingBufferPolicy.HOURS_24)
        w.append(0L, 4L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(11, 22, 33), t0 + 4_000L)
        w.end(EndReason.STOP, t0 + 4_000L, 4L * SAMPLE_RATE)

        // Transcribe while locked overnight -> seals both transcript and rolling-buffer audio.
        locked = true
        val worker = store(dir)
        val audioBytes = byteArrayOf(90, 91, 92, 93)
        worker.input(w.id, 1)!!.use { input ->
            val seg = input.passage("Monday को demo होगा।", "asr/1")
            worker.sealResult(input, seg, envelope, EncodedPlaybackAudio(audioBytes, "aac-adts", 28_000))
        }
        assertFalse(File(dir, "${w.id}/1.chunk").exists())
        assertTrue(File(dir, "${w.id}/1.retained.sealed").isFile)

        // Unlock 1 hour later: audio is merged and playable.
        locked = false
        val t1h = t0 + 3_600_000L
        val merged = store(dir).apply { open(nowMs = t1h) }
        assertEquals(1, merged.mergeSealed(envelope, nowMs = t1h) { check(!locked) }.merged)
        val beforeExpiry = merged.source(w.id)
        val seg = beforeExpiry.segments.single()
        assertEquals(AudioAvailability.AVAILABLE, beforeExpiry.audioAvailabilityFor(seg, t1h))
        assertArrayEquals(audioBytes, merged.readRetainedAudio(w.id, 1, nowMs = t1h)!!.second)

        // At +25 hours (> 24h buffer): even BEFORE cleanup runs, expired audio never plays!
        val t25h = t0 + 25L * 3_600_000L
        assertEquals(AudioAvailability.EXPIRED, beforeExpiry.audioAvailabilityFor(seg, t25h))

        // While locked at +25 hours, locked expiry removes ciphertext + wrapped key without touching vault key.
        locked = true
        assertEquals(1, store(dir).expireAudioWhileLocked(nowMs = t25h))
        assertFalse(File(dir, "${w.id}/1.retained").exists())

        // On next unlock, open() marks audio expired before showing results; transcript & coverage are unchanged!
        locked = false
        val reopened = store(dir)
        val afterExpiry = reopened.open(nowMs = t25h).single()
        assertEquals("Monday को demo होगा।", afterExpiry.segments.single().text)
        assertEquals(beforeExpiry.coverage, afterExpiry.coverage)
        assertEquals(AudioAvailability.EXPIRED, afterExpiry.audioAvailabilityFor(afterExpiry.segments.single(), t25h))
        assertEquals("audio expired", afterExpiry.audioAvailabilityFor(afterExpiry.segments.single(), t25h).label)
        assertNull(reopened.readRetainedAudio(w.id, 1, nowMs = t25h))
    }

    @Test fun shorteningBufferPolicyExpiresOlderAudioAndOffDeletesBuffer() {
        val dir = tmp.newFolder()
        val t0 = 1_764_000_000_000L
        val j = store(dir).apply { open(nowMs = t0) }
        val w = j.begin(null, t0, mode = CaptureMode.COMPANION, bufferPolicy = RollingBufferPolicy.DAYS_7)
        w.append(0L, 4L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(1, 2), t0 + 4_000L)
        w.append(4L * SAMPLE_RATE, 8L * SAMPLE_RATE, 4 * SAMPLE_RATE, byteArrayOf(3, 4), t0 + 2L * 24 * 3_600_000L)
        w.end(EndReason.STOP, t0 + 2L * 24 * 3_600_000L, 8L * SAMPLE_RATE)

        val nowAt2DaysPlus = t0 + 2L * 24 * 3_600_000L + 10_000L
        j.input(w.id, 1)!!.use {
            j.publish(it, "Two days ago clip", "asr", EncodedPlaybackAudio(byteArrayOf(10, 11), "aac", 28_000), nowMs = nowAt2DaysPlus)
        }
        j.input(w.id, 2)!!.use {
            j.publish(it, "Recent clip", "asr", EncodedPlaybackAudio(byteArrayOf(12, 13), "aac", 28_000), nowMs = nowAt2DaysPlus)
        }

        // Shortening 7d -> 24h at t0 + 2d expires chunk 1 (48h old) while keeping chunk 2 (10s old)!
        j.applyRollingBufferPolicy(RollingBufferPolicy.HOURS_24, nowMs = nowAt2DaysPlus)
        val afterShorten = j.source(w.id)
        assertEquals(AudioAvailability.EXPIRED, afterShorten.audioAvailabilityFor(afterShorten.segments[0], nowAt2DaysPlus))
        assertEquals(AudioAvailability.AVAILABLE, afterShorten.audioAvailabilityFor(afterShorten.segments[1], nowAt2DaysPlus))
        assertFalse(File(dir, "${w.id}/1.retained").exists())
        assertTrue(File(dir, "${w.id}/2.retained").isFile)

        // Turning buffer OFF deletes remaining buffered audio while keeping both transcripts!
        j.applyRollingBufferPolicy(RollingBufferPolicy.OFF, nowMs = nowAt2DaysPlus)
        val afterOff = j.source(w.id)
        assertEquals(2, afterOff.segments.size)
        assertEquals(AudioAvailability.DELETED, afterOff.audioAvailabilityFor(afterOff.segments[1], nowAt2DaysPlus))
        assertFalse(File(dir, "${w.id}/2.retained").exists())
    }
}
