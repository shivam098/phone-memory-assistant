package dev.phonememory

import android.content.Context
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.UUID

internal class PowerDeferred : Exception()
internal class CloudAsrProblem(val failure: ProviderFailure) : LocalProblem(failure.message)

private suspend fun PowerGuard.checkPower(chargingOnly: Boolean) {
    currentCoroutineContext().ensureActive()
    if (!canProcess(chargingOnly)) throw PowerDeferred()
}

private data class DecodedChunkResult(val segment: Segment, val playbackAudio: EncodedPlaybackAudio?)

private suspend fun decodeCloud(
    app: MemoryApp,
    input: AudioInput,
    power: PowerGuard,
    chargingOnly: Boolean,
    retainPlaybackAudio: Boolean
): DecodedChunkResult {
    power.checkPower(chargingOnly)
    val durationSec = maxOf(1L, input.item.samples.toLong() / SAMPLE_RATE)
    val outcome = app.recallCoordinator.transcribeCloudChunk(
        audioBytes = input.encoded,
        codec = "audio/flac",
        durationSeconds = durationSec,
        languageHint = app.capturePrefs.speechHint.code,
        deviceUnlocked = !app.isLocked
    )
    val success = when (outcome) {
        is ProviderOutcome.Success -> outcome
        is ProviderOutcome.Failure -> throw CloudAsrProblem(outcome.error)
    }
    var playback: EncodedPlaybackAudio? = null
    var ok = false
    try {
        if (retainPlaybackAudio) {
            power.checkPower(chargingOnly)
            val pcm = FlacCodec.decode(input.encoded, input.item.samples)
            try {
                val compressed = AacPlaybackCodec.encode(pcm)
                playback = EncodedPlaybackAudio(compressed, AacPlaybackCodec.CODEC_NAME, AacPlaybackCodec.BITRATE_BPS)
            } finally {
                pcm.fill(0)
            }
        }
        val segment = input.passage(
            text = success.value,
            producer = "${success.producer} • ${success.egressBadge}",
            provenance = Provenance.CLOUD_ASR,
            audioInput = AudioInputKind.LOSSLESS_FLAC
        )
        ok = true
        return DecodedChunkResult(segment, playback)
    } finally {
        if (!ok) playback?.bytes?.fill(0)
    }
}

private suspend fun decode(
    input: AudioInput,
    engine: LocalInference.ChunkDecoder,
    power: PowerGuard,
    chargingOnly: Boolean,
    retainPlaybackAudio: Boolean
): DecodedChunkResult {
    val pcm = FlacCodec.decode(input.encoded, input.item.samples)
    var playback: EncodedPlaybackAudio? = null
    var ok = false
    try {
        val texts = ArrayList<String>()
        var start = 0
        while (start < pcm.size) {
            power.checkPower(chargingOnly)
            // The current candidate truncates at 30 s. Split only inside this chunk.
            val n = minOf(SAMPLE_RATE * 20, pcm.size - start)
            val slice = FloatArray(n) { i -> pcm[start + i] / 32768f }
            try { texts.add(engine.decode(slice)) } finally { slice.fill(0f) }
            start += n
        }
        if (retainPlaybackAudio) {
            power.checkPower(chargingOnly)
            val compressed = AacPlaybackCodec.encode(pcm)
            playback = EncodedPlaybackAudio(compressed, AacPlaybackCodec.CODEC_NAME, AacPlaybackCodec.BITRATE_BPS)
        }
        val segment = input.passage(
            text = texts.joinToString(" "),
            producer = engine.producer,
            provenance = Provenance.LOCAL_ASR,
            audioInput = AudioInputKind.LOSSLESS_FLAC
        )
        ok = true
        return DecodedChunkResult(segment, playback)
    } finally {
        pcm.fill(0)
        if (!ok) playback?.bytes?.fill(0)
    }
}

internal suspend fun processChunk(app: MemoryApp, engine: LocalInference.ChunkDecoder, item: Queued): Boolean {
    val power = PowerGuard(app)
    power.checkPower(false)
    val retain = app.journal.needsRetainedAudio(item.source)
    val input = app.journal.input(item.source, item.sequence) ?: return false
    input.use {
        val decoded = decode(it, engine, power, false, retain)
        try {
            power.checkPower(false)
            app.journal.publish(
                input = it,
                value = decoded.segment.text,
                producer = decoded.segment.producer,
                playbackAudio = decoded.playbackAudio,
                provenance = decoded.segment.provenance,
                audioInput = decoded.segment.audioInput
            )
            if (retain) BufferExpiryWorker.ensureScheduled(app)
            app.changed(item.source)
            return true
        } finally {
            decoded.playbackAudio?.bytes?.fill(0)
        }
    }
}

internal suspend fun processCloudChunk(app: MemoryApp, item: Queued): Boolean {
    val power = PowerGuard(app)
    power.checkPower(false)
    val retain = app.journal.needsRetainedAudio(item.source)
    val input = app.journal.input(item.source, item.sequence) ?: return false
    input.use {
        val decoded = decodeCloud(app, it, power, false, retain)
        try {
            power.checkPower(false)
            app.journal.publish(
                input = it,
                value = decoded.segment.text,
                producer = decoded.segment.producer,
                playbackAudio = decoded.playbackAudio,
                provenance = decoded.segment.provenance,
                audioInput = decoded.segment.audioInput
            )
            if (retain) BufferExpiryWorker.ensureScheduled(app)
            app.changed(item.source)
            return true
        } finally {
            decoded.playbackAudio?.bytes?.fill(0)
        }
    }
}

class ChargingTranscription(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val app = applicationContext as MemoryApp
        val id = inputData.getString("source")?.let(UUID::fromString) ?: return@withContext Result.failure()
        val sequence = inputData.getLong("sequence", -1)
        if (!PowerGuard(app).canProcess(true)) return@withContext Result.retry()
        try {
            app.modelLock.withLock {
                if (!PowerGuard(app).canProcess(true)) return@withContext Result.retry()
                val settings = app.recallCoordinator.currentSettings()
                val chosenAsr = settings.providerFor(CapabilityKind.SPEECH_ASR)
                if (chosenAsr == ProviderKind.LOCAL && !app.inference.models.getValue(Model.SPEECH).installed()) {
                    return@withContext Result.success()
                }
                if (chosenAsr == ProviderKind.CLOUD) {
                    if (settings.offlineOnly) return@withContext Result.success()
                    if (app.isLocked && !settings.allowLockedCloudAsr) return@withContext Result.success()
                }
                val retain = app.journal.needsRetainedAudio(id)
                val input = app.journal.input(id, sequence)
                if (input == null) {
                    if (app.journal.hasSealed(id, sequence)) OvernightMerge.afterSeal(app, id, sequence, false)
                    return@withContext Result.success()
                }
                val power = PowerGuard(app)
                var sealedLocked: Boolean
                input.use {
                    val decoded = if (chosenAsr == ProviderKind.CLOUD) {
                        decodeCloud(app, it, power, true, retain)
                    } else {
                        app.inference.openSpeech(app.capturePrefs.speechHint).use { engine ->
                            decode(it, engine, power, true, retain)
                        }
                    }
                    try {
                        val seg = decoded.segment
                        power.checkPower(true)
                        // Use only *this newly decoded chunk*, never an existing source or previous result.
                        val fresh = Source(id, it.item.at, Origin.LISTENING, it.revision, listOf(seg))
                        val pick = if (app.inference.models.getValue(Model.TEXT).installed()) {
                            try {
                                app.inference.highlight(fresh)?.let { h ->
                                    PassagePick(h.span.from, h.span.until, h.line, app.inference.highlightProducer)
                                }
                            } catch (e: CancellationException) { throw e }
                            catch (_: Exception) { app.overnightNotice("no-highlight"); null }
                            catch (_: LinkageError) { app.overnightNotice("no-highlight"); null }
                        } else null
                        power.checkPower(true)
                        sealedLocked = app.isLocked
                        app.journal.sealResult(
                            input = it,
                            segment = seg.copy(pick = pick),
                            envelope = app.nightKeys.envelope,
                            playbackAudio = decoded.playbackAudio
                        )
                    } finally {
                        decoded.playbackAudio?.bytes?.fill(0)
                    }
                }
                if (retain) BufferExpiryWorker.ensureScheduled(app)
                OvernightMerge.afterSeal(app, id, sequence, sealedLocked)
            }
            Result.success()
        } catch (e: CancellationException) { throw e }
        catch (_: PowerDeferred) { Result.retry() }
        catch (_: RevisionAdvanced) { Result.retry() } // The old answer was not sealed; read the input anew.
        catch (_: Exception) { app.processingFailure(); Result.failure() }
        catch (_: LinkageError) { app.processingFailure(); Result.failure() }
    }
    companion object {
        fun enqueue(ctx: Context, item: Queued) {
            val req = OneTimeWorkRequestBuilder<ChargingTranscription>()
                .setConstraints(Constraints.Builder().setRequiresCharging(true).setRequiresBatteryNotLow(true).build())
                .setInputData(workDataOf("source" to item.source.toString(), "sequence" to item.sequence))
                .addTag("asr:${item.source}").build()
            WorkManager.getInstance(ctx).enqueueUniqueWork("asr:${item.source}:${item.sequence}", ExistingWorkPolicy.KEEP, req)
        }
    }
}
