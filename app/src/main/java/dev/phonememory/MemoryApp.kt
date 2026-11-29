package dev.phonememory

import android.app.Application
import android.content.Intent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import java.io.File
import java.util.UUID

data class ListeningStatus(
    val token: UUID? = null,
    val source: UUID? = null,
    val stopping: Boolean = false,
    val backlog: Backlog = Backlog(),
    val sample: Long? = null,
    val reason: EndReason? = null,
    val version: Long = 0,
    val baseline: Boolean = false,
    val mode: CaptureMode = CaptureMode.COMPANION,
    val processPolicy: DictaphoneProcessPolicy = DictaphoneProcessPolicy.ON_STOP,
    val bufferPolicy: RollingBufferPolicy = RollingBufferPolicy.OFF,
    val bookmarks: Int = 0
)

class CapturePreferences(context: android.content.Context) {
    private val prefs = context.getSharedPreferences("capture-policy", android.content.Context.MODE_PRIVATE)

    var defaultMode: CaptureMode
        get() = prefs.getString("default-mode", null)
            ?.let { runCatching { CaptureMode.valueOf(it) }.getOrNull() } ?: CaptureMode.COMPANION
        set(value) = prefs.edit().putString("default-mode", value.name).apply()

    var dictaphoneProcessPolicy: DictaphoneProcessPolicy
        get() = prefs.getString("dictaphone-process", null)
            ?.let { runCatching { DictaphoneProcessPolicy.valueOf(it) }.getOrNull() } ?: DictaphoneProcessPolicy.ON_STOP
        set(value) = prefs.edit().putString("dictaphone-process", value.name).apply()

    var rollingBufferPolicy: RollingBufferPolicy
        get() = prefs.getString("rolling-buffer", null)
            ?.let { runCatching { RollingBufferPolicy.valueOf(it) }.getOrNull() } ?: RollingBufferPolicy.OFF
        set(value) = prefs.edit().putString("rolling-buffer", value.name).apply()

    var speechHint: SpeechHint
        get() = prefs.getString("speech-hint", null)
            ?.let { runCatching { SpeechHint.valueOf(it) }.getOrNull() } ?: SpeechHint.AUTO
        set(value) = prefs.edit().putString("speech-hint", value.name).apply()
}

class MemoryApp : Application() {
    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onCreate() {
        super.onCreate()
        BufferExpiryWorker.ensureScheduled(this)
        // A live process can merge promptly on unlock. WorkManager covers a cold process;
        // the foreground reader also merges before presenting its first snapshot.
        androidx.core.content.ContextCompat.registerReceiver(this, object : android.content.BroadcastReceiver() {
            override fun onReceive(context: android.content.Context, intent: Intent) {
                if (journal.awaitingUnlock > 0) OvernightMerge.enqueue(this@MemoryApp, "user-present")
                BufferExpiryWorker.scheduleAt(this@MemoryApp, 0L)
            }
        }, android.content.IntentFilter(Intent.ACTION_USER_PRESENT), androidx.core.content.ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    internal val nightKeys by lazy { OvernightKeys(this) }
    val capturePrefs by lazy { CapturePreferences(this) }
    val credentialStore by lazy { AndroidKeystoreCredentialStore(this) }
    val providerPrefs by lazy { ProviderPreferences(this) }
    val isLocked get() = getSystemService(android.app.KeyguardManager::class.java).isDeviceLocked
    val sqlCipherBackend by lazy {
        val keyMgr = SqlCipherKeyManager(this, VaultKey("phone-memory-v2", true))
        SqlCipherIndexBackend(File(noBackupFilesDir, "index-v1/memory-index.db"), keyMgr::openRawKey)
    }
    private val embedder by lazy { CrossScriptFeatureEmbedder() }
    val memoryIndex by lazy { MemoryIndex(sqlCipherBackend) { embedder } }
    val localProvider by lazy { LocalMemoryProvider(localModelReady = { true }, producerLabel = "local-on-device-0.5") }
    val cloudProvider by lazy {
        CloudMemoryProvider(
            credentialStore = credentialStore,
            isOfflineOnly = { providerPrefs.loadSettings().offlineOnly }
        )
    }
    val recallCoordinator by lazy {
        RecallCoordinator(
            index = memoryIndex,
            localProvider = localProvider,
            cloudProvider = cloudProvider,
            settings = providerPrefs.loadSettings()
        )
    }
    val journal by lazy {
        val wrapper = VaultKey("phone-memory-v2", true)
        val guard = {
            val lock = getSystemService(android.app.KeyguardManager::class.java)
            if (lock.isDeviceLocked || !lock.isDeviceSecure)
                throw LocalProblem("Use a secure screen lock and unlock the phone to open the notebook.")
        }
        Journal(File(noBackupFilesDir, "journal-v2"), { create -> guard(); wrapper.get(create) },
            VaultKey("phone-memory-pending-v1", false)::get, ::syncDirectory, guardJournalRead = guard)
    }
    val player by lazy { EncryptedAudioPlayer({ journal }, { isLocked }) }
    val legacy by lazy {
        val legacyKey = VaultKey()
        Vault(File(noBackupFilesDir, "notebook")) { create ->
            if (getSystemService(android.app.KeyguardManager::class.java).isDeviceLocked)
                throw LocalProblem("Unlock the phone before migration.")
            legacyKey.get(create)
        }
    }
    val inference by lazy { LocalInference(this) }
    val modelLock = kotlinx.coroutines.sync.Mutex()
    private val _autoTranscribing = MutableStateFlow<UUID?>(null)
    val autoTranscribing = _autoTranscribing.asStateFlow()
    val changed = MutableStateFlow(0L)
    private val dirty = mutableSetOf<UUID>()
    @Synchronized fun changed(id: UUID) { dirty.add(id); changed.value++ }
    @Synchronized fun takeChanges() = dirty.toSet().also { dirty.clear() }
    fun processingFailure() {
        getSharedPreferences("work-status", MODE_PRIVATE).edit().putBoolean("charging-failed", true).apply()
        synchronized(this) { changed.value++ }
    }
    fun overnightNotice(flag: String, signal: Boolean = true) {
        getSharedPreferences("work-status", MODE_PRIVATE).edit().putBoolean("night-$flag", true).apply()
        if (signal) synchronized(this) { changed.value++ }
    }
    private val state = MutableStateFlow(ListeningStatus())
    val listening = state.asStateFlow()
    private var permit: UUID? = null

    /** Only reached from a visible, unlocked activity's explicit start/resume button. */
    @Synchronized fun startFromTap(
        resume: UUID?,
        baseline: Boolean,
        mode: CaptureMode = capturePrefs.defaultMode,
        processPolicy: DictaphoneProcessPolicy = capturePrefs.dictaphoneProcessPolicy,
        bufferPolicy: RollingBufferPolicy = capturePrefs.rollingBufferPolicy
    ) {
        if (state.value.token != null) throw LocalProblem("A listening session is already starting or active.")
        val token = UUID.randomUUID()
        permit = token
        state.value = state.value.copy(
            token = token,
            source = resume,
            stopping = false,
            reason = null,
            sample = null,
            baseline = baseline,
            mode = if (baseline) CaptureMode.COMPANION else mode,
            processPolicy = processPolicy,
            bufferPolicy = bufferPolicy,
            bookmarks = 0
        )
        try {
            startForegroundService(command(ListeningService.START, token))
        } catch (e: RuntimeException) {
            ended(token, EndReason.SERVICE)
            throw e
        }
    }
    @Synchronized fun consume(token: UUID): Boolean {
        if (permit != token) return false
        permit = null
        return true
    }
    fun command(action: String, token: UUID) = Intent(this, ListeningService::class.java)
        .setAction(action).setData(android.net.Uri.parse("phonememory:run/$token"))

    @Synchronized fun stopping(token: UUID) {
        if (state.value.token == token) state.value = state.value.copy(stopping = true)
    }
    @Synchronized fun progress(token: UUID, id: UUID, backlog: Backlog, sample: Long? = null) {
        if (state.value.token == token) state.value = state.value.copy(source = id, backlog = backlog, sample = sample)
    }
    @Synchronized fun bookmarkRecorded(token: UUID, id: UUID) {
        if (state.value.token == token) {
            state.value = state.value.copy(source = id, bookmarks = state.value.bookmarks + 1)
        }
        changed(id)
    }
    @Synchronized fun ended(token: UUID, reason: EndReason) {
        if (state.value.token != token) return
        permit = null
        state.value = state.value.copy(token = null, stopping = false, reason = reason, version = state.value.version + 1)
    }

    /**
     * Automatic Process-on-Stop scoped to a finished Dictaphone recording.
     * Battery saver, low battery, thermal, and unlock guards apply; if blocked,
     * queues the recording for external power and records why.
     */
    fun handleDictaphoneStop(sourceId: UUID) {
        appScope.launch {
            val power = PowerGuard(this@MemoryApp)
            val settings = recallCoordinator.currentSettings()
            val chosenAsr = settings.providerFor(CapabilityKind.SPEECH_ASR)
            if (chosenAsr == ProviderKind.LOCAL && !inference.models.getValue(Model.SPEECH).installed()) {
                runCatching {
                    journal.setWaitReason(
                        sourceId,
                        "Queued for external power: install the local speech model first."
                    )
                }
                changed(sourceId)
                return@launch
            }
            if (chosenAsr == ProviderKind.CLOUD && settings.offlineOnly) {
                runCatching {
                    journal.setWaitReason(
                        sourceId,
                        "Cloud speech transcription blocked by Offline Only — switch Speech transcription to On device or disable Offline Only."
                    )
                }
                changed(sourceId)
                return@launch
            }
            val blockReason = power.processBlockReason(chargingOnly = false)
            if (blockReason != null) {
                runCatching {
                    journal.setWaitReason(sourceId, "Queued for external power: $blockReason.")
                    journal.queueForSource(sourceId).forEach { ChargingTranscription.enqueue(this@MemoryApp, it) }
                }
                changed(sourceId)
                return@launch
            }
            _autoTranscribing.value = sourceId
            try {
                modelLock.withLock {
                    val recheck = power.processBlockReason(chargingOnly = false)
                    if (recheck != null) {
                        journal.setWaitReason(sourceId, "Queued for external power: $recheck.")
                        journal.queueForSource(sourceId).forEach { ChargingTranscription.enqueue(this@MemoryApp, it) }
                        changed(sourceId)
                        return@withLock
                    }
                    val items = journal.queueForSource(sourceId)
                    if (items.isEmpty()) {
                        journal.setWaitReason(sourceId, null)
                        changed(sourceId)
                        return@withLock
                    }
                    if (chosenAsr == ProviderKind.CLOUD) {
                        for (item in items) {
                            processCloudChunk(this@MemoryApp, item)
                        }
                    } else {
                        inference.openSpeech(capturePrefs.speechHint).use { engine ->
                            for (item in items) {
                                processChunk(this@MemoryApp, engine, item)
                            }
                        }
                    }
                    journal.setWaitReason(sourceId, null)
                    changed(sourceId)
                }
            } catch (_: PowerDeferred) {
                val why = power.processBlockReason(chargingOnly = false) ?: "device guard triggered"
                runCatching {
                    journal.setWaitReason(sourceId, "Queued for external power: $why.")
                    journal.queueForSource(sourceId).forEach { ChargingTranscription.enqueue(this@MemoryApp, it) }
                }
                changed(sourceId)
            } catch (e: CloudAsrProblem) {
                runCatching {
                    journal.setWaitReason(sourceId, e.failure.message)
                }
                changed(sourceId)
            } catch (_: Exception) {
                runCatching {
                    journal.setWaitReason(sourceId, "Immediate transcription interrupted — queued for external power or retry.")
                    journal.queueForSource(sourceId).forEach { ChargingTranscription.enqueue(this@MemoryApp, it) }
                }
                changed(sourceId)
            } finally {
                if (_autoTranscribing.value == sourceId) _autoTranscribing.value = null
            }
        }
    }
}
