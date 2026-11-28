package dev.phonememory

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

/**
 * Deletes expired rolling-buffer audio chunks even while the phone is locked.
 * Ciphertext + per-chunk wrapped keys are removed immediately; if locked,
 * saved-memory metadata updates complete at the next unlock before UI display.
 */
class BufferExpiryWorker(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val app = applicationContext as MemoryApp
        val now = System.currentTimeMillis()
        try {
            if (app.isLocked) {
                app.journal.expireAudioWhileLocked(now)
            } else {
                try {
                    val touched = app.journal.expireAudio(now)
                    touched.forEach(app::changed)
                } catch (_: Exception) {
                    app.journal.expireAudioWhileLocked(now)
                }
            }
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Result.retry()
        }
    }

    companion object {
        private const val PERIODIC_WORK = "rolling-buffer-expiry-periodic"
        private const val IMMEDIATE_WORK = "rolling-buffer-expiry-next"

        fun ensureScheduled(context: Context) {
            val periodic = PeriodicWorkRequestBuilder<BufferExpiryWorker>(6, TimeUnit.HOURS).build()
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                PERIODIC_WORK,
                ExistingPeriodicWorkPolicy.KEEP,
                periodic
            )
        }

        fun scheduleAt(context: Context, delayMs: Long) {
            val safeDelay = delayMs.coerceAtLeast(0L)
            val req = OneTimeWorkRequestBuilder<BufferExpiryWorker>()
                .setInitialDelay(safeDelay, TimeUnit.MILLISECONDS)
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(
                IMMEDIATE_WORK,
                ExistingWorkPolicy.REPLACE,
                req
            )
        }
    }
}
