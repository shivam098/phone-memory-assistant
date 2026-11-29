package dev.phonememory

import android.app.Application
import android.content.Context
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.time.Instant
import java.time.ZoneId
import java.util.UUID

enum class Work(val label: String) {
    OPEN("Opening notebook"), SAVE("Saving"), FORGET("Forgetting"), IMPORT("Reading selected text"),
    MODEL("Updating local model"), SPEECH("Transcribing pending audio"), REVIEW("Updating source"),
    REFRESH("Reading source status"), INSIGHT("Finding a highlight on this phone"),
    RECALL("Searching & verifying memory"), DIGEST("Building daily digest"),
    CARDS("Building episode cards"), PROVIDER("Testing provider connection")
}

class Notebook(private val app: Application) : AndroidViewModel(app) {
    private val host = app as MemoryApp
    private val journal get() = host.journal
    private val inference = host.inference
    private val modelLock = host.modelLock
    val changes = host.changed
    val playback = host.player.state
    val autoTranscribing = host.autoTranscribing
    private val power = PowerGuard(app)
    var lowLimit by mutableStateOf(power.threshold); private set
    fun setLimit(value: Int) { power.threshold = value; lowLimit = value }
    var defaultMode by mutableStateOf(host.capturePrefs.defaultMode); private set
    var startMode by mutableStateOf(host.capturePrefs.defaultMode); private set
    var dictaphonePolicy by mutableStateOf(host.capturePrefs.dictaphoneProcessPolicy); private set
    var rollingBuffer by mutableStateOf(host.capturePrefs.rollingBufferPolicy); private set
    private val prefs = app.getSharedPreferences("work-status", Context.MODE_PRIVATE)
    private val fence = ReadFence()
    private var job: Job? = null
    private var visible = false
    private var refreshPending = false
    private var lastProcessed: UUID? = null
    fun backlogForDisplay() = journal.backlog()
    val awaitingUnlock get() = journal.awaitingUnlock
    val listening = host.listening
    var ready by mutableStateOf(false); private set
    var sources by mutableStateOf(emptyList<Source>()); private set
    var installed by mutableStateOf(emptySet<Model>()); private set
    var work by mutableStateOf<Work?>(null); private set
    var pending by mutableStateOf(Backlog()); private set
    var speechHint by mutableStateOf(host.capturePrefs.speechHint); private set
    var message by mutableStateOf(""); private set
    var draft by mutableStateOf(""); private set
    var origin by mutableStateOf(Origin.NOTE); private set
    var selected by mutableStateOf<UUID?>(null); private set
    var focusedSegment by mutableStateOf<UUID?>(null); private set
    var highlight by mutableStateOf<Excerpt?>(null); private set

    // Step 3: Recall, Time-Window Q&A, Episode Cards, Daily Digest, and Pluggable Providers
    val cloudBuildEnabled: Boolean = BuildConfig.CLOUD_ENABLED
    var providerSettings by mutableStateOf(host.providerPrefs.loadSettings()); private set
    var useEmbeddings by mutableStateOf(host.providerPrefs.useEmbeddings); private set
    var hasVaultCloudKey by mutableStateOf(
        host.credentialStore.hasApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.VAULT_CLOUD)
    ); private set
    var hasPendingCloudAsrKey by mutableStateOf(
        host.credentialStore.hasApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.PENDING_CLOUD_ASR)
    ); private set
    var recallQuery by mutableStateOf(""); private set
    var recallHits by mutableStateOf(emptyList<Pair<Source, RecallSearchHit?>>()); private set
    var windowKind by mutableStateOf(TimeWindowKind.TODAY); private set
    var windowModeFilter by mutableStateOf<CaptureMode?>(null); private set
    var lastQuestion by mutableStateOf(""); private set
    var lastAnswer by mutableStateOf<TimeWindowAnswer?>(null); private set
    var lastRecallFailure by mutableStateOf<ProviderFailure?>(null); private set
    var dailyDigest by mutableStateOf<DailyDigest?>(null); private set
    var lastDigestFailure by mutableStateOf<ProviderFailure?>(null); private set
    var episodeCards by mutableStateOf(emptyList<EpisodeCard>()); private set
    var lastCardFailure by mutableStateOf<ProviderFailure?>(null); private set
    var pendingForgottenReimport by mutableStateOf(false); private set
    private var searchJob: Job? = null

    fun open() = launch(Work.OPEN, "Could not unlock or migrate local storage. Nothing was reset.") {
        sources = withContext(Dispatchers.IO) {
            val now = System.currentTimeMillis()
            val initial = journal.open(host.legacy, nowMs = now)
            try { host.nightKeys.prepare(allowNewKey = journal.awaitingUnlock == 0) }
            catch (_: java.security.GeneralSecurityException) { host.overnightNotice("key-failed", false) }
            catch (_: java.security.ProviderException) { host.overnightNotice("key-failed", false) }
            catch (_: LocalProblem) { host.overnightNotice("key-failed", false) }
            val loaded = if (journal.awaitingUnlock > 0) { mergeForDisplay(); journal.open(nowMs = System.currentTimeMillis()) } else initial
            host.memoryIndex.open()
            host.memoryIndex.syncSources(loaded)
            loaded
        }
        pending = withContext(Dispatchers.IO) { journal.backlog() }
        installed = modelLock.withLock {
            withContext(Dispatchers.IO) {
                inference.models.values.forEach { it.clearInterruptedInstall() }
                installedModels()
            }
        }
        refreshCredentialFlags()
        ready = true
        refreshRecallResults(recallQuery)
        if (Model.SPEECH in installed || providerSettings.providerFor(CapabilityKind.SPEECH_ASR) == ProviderKind.CLOUD) {
            schedulePending()
        }
        if (prefs.getBoolean("local-work", false)) {
            notice("Previous local processing was interrupted. Check the source and pending audio.")
            markProcessing(false)
        }
        readNightNotices()
    }

    fun activate() {
        if (host.isLocked) { hideLockedNotebook(); return }
        visible = true
        if (!ready) open() else refresh()
    }

    fun background() {
        visible = false
        host.player.stop()
        cancelLocal()
    }

    fun hideLockedNotebook() {
        visible = false
        host.player.stop(clearNotice = true)
        host.cloudProvider.cancelAllInFlight()
        runCatching { host.memoryIndex.lock() }
        fence.advance(); job?.cancel(); searchJob?.cancel(); work = null
        sources = emptyList(); recallHits = emptyList()
        highlight = null; selected = null; focusedSegment = null
        lastAnswer = null; lastRecallFailure = null
        dailyDigest = null; lastDigestFailure = null
        episodeCards = emptyList(); lastCardFailure = null
        pendingForgottenReimport = false
        ready = false
        discardDraft()
    }
    private fun mergeForDisplay(): MergeResult = try { OvernightMerge.mergeReady(host) }
    catch (_: java.security.GeneralSecurityException) { host.overnightNotice("merge-failed", false); MergeResult() }
    catch (_: java.io.IOException) { host.overnightNotice("merge-failed", false); MergeResult() }
    catch (_: LocalProblem) { host.overnightNotice("merge-failed", false); MergeResult() }

    private fun readNightNotices() {
        val notices = mapOf("merged" to "Sealed passages have been verified and are now available.", "stale" to "Discarded a sealed result because its source changed.",
            "no-highlight" to "The optional overnight highlight was unavailable.",
            "key-failed" to "Overnight keys unavailable. Unlock with a secure credential; no keys were replaced.",
            "merge-failed" to "Sealed passages could not be opened. Existing memories were not reset.")
        val flags = notices.keys.filter { prefs.getBoolean("night-$it", false) }
        if (flags.isNotEmpty()) {
            notice(flags.joinToString(" ") { notices.getValue(it) })
            prefs.edit().apply { flags.forEach { remove("night-$it") } }.apply()
        }
    }

    fun refresh() {
        if (!ready || !visible) return
        if (work != null) { refreshPending = true; return }
        launch(Work.REFRESH, "Could not refresh the source or pending audio.") {
            val expired = withContext(Dispatchers.IO) { journal.expireAudio(System.currentTimeMillis()) }
            val merged = withContext(Dispatchers.IO) { mergeForDisplay() }
            for (id in host.takeChanges() + expired + merged.sources + setOfNotNull(listening.value.source, lastProcessed)) {
                withContext(Dispatchers.IO) { journal.sourceIfPresent(id) }?.let(::replace)
            }
            pending = withContext(Dispatchers.IO) { journal.backlog() }
            lastProcessed = null
            if (prefs.getBoolean("charging-failed", false)) {
                notice("Charging transcription failed or returned no text. Pending audio can be retried or forgotten.")
                prefs.edit().remove("charging-failed").apply()
            }
            readNightNotices()
        }
    }
    private fun replace(src: Source) {
        sources = (sources.filterNot { it.id == src.id } + src).sortedByDescending { it.createdAt }
        if (highlight?.source == src.id && highlight?.span?.revision != src.revision) highlight = null
        viewModelScope.launch(Dispatchers.IO) {
            if (!host.isLocked) {
                runCatching {
                    host.memoryIndex.syncSource(src)
                    if (selected == src.id) {
                        val cards = host.recallCoordinator.ensureEpisodeCards(src, ZoneId.systemDefault())
                        withContext(Dispatchers.Main) {
                            if (selected == src.id) episodeCards = cards
                        }
                    }
                }
            }
        }
        refreshRecallResults(recallQuery)
    }
    fun notice(text: String) { message = text }
    fun hint(value: SpeechHint) {
        if (work == null) {
            speechHint = value
            host.capturePrefs.speechHint = value
        }
    }
    fun chooseDefaultMode(mode: CaptureMode) {
        defaultMode = mode
        startMode = mode
        host.capturePrefs.defaultMode = mode
    }
    fun chooseStartMode(mode: CaptureMode) {
        startMode = mode
    }
    fun chooseDictaphonePolicy(policy: DictaphoneProcessPolicy) {
        dictaphonePolicy = policy
        host.capturePrefs.dictaphoneProcessPolicy = policy
    }
    fun applyRollingBuffer(policy: RollingBufferPolicy) = launch(Work.REVIEW, "Could not update rolling audio buffer.") {
        host.capturePrefs.rollingBufferPolicy = policy
        rollingBuffer = policy
        if (policy == RollingBufferPolicy.OFF) host.player.stop(clearNotice = true)
        val updated = withContext(Dispatchers.IO) {
            val touched = journal.applyRollingBufferPolicy(policy, System.currentTimeMillis())
            touched.mapNotNull { journal.sourceIfPresent(it) }
        }
        updated.forEach(::replace)
        BufferExpiryWorker.ensureScheduled(app)
        notice(
            if (policy == RollingBufferPolicy.OFF) {
                "Rolling buffer turned off. Buffered audio was deleted; transcripts were kept."
            } else {
                "Rolling audio buffer set to ${policy.label}. Older buffered clips beyond this window were expired."
            }
        )
    }
    fun edit(value: String) {
        if (value.length <= MAX_TEXT_BYTES) draft = value else notice("Draft limit reached (16 KiB when saved).")
    }
    fun discardDraft() { draft = ""; origin = Origin.NOTE; pendingForgottenReimport = false }
    fun view(id: UUID?, focusSeg: UUID? = null) {
        if (work == Work.INSIGHT) cancelLocal()
        if (id == null || playback.value.sourceId != id) host.player.stop(clearNotice = true)
        selected = id
        focusedSegment = focusSeg
        highlight = null
        lastCardFailure = null
        episodeCards = emptyList()
        message = ""
        if (id != null) {
            val target = sources.firstOrNull { it.id == id }
            if (target != null) {
                viewModelScope.launch(Dispatchers.IO) {
                    val cards = runCatching {
                        host.recallCoordinator.ensureEpisodeCards(target, ZoneId.systemDefault())
                    }.getOrDefault(emptyList())
                    withContext(Dispatchers.Main) {
                        if (selected == id) episodeCards = cards
                    }
                }
            }
        }
    }

    fun playFrom(src: Source, offsetMs: Long, focusSeg: UUID? = null) {
        focusedSegment = focusSeg
        host.player.playFrom(src, offsetMs)
    }

    fun stopPlayback() {
        host.player.stop(clearNotice = true)
    }

    fun recordLiveBookmark(note: String = "") {
        val token = listening.value.token ?: return
        if (listening.value.mode != CaptureMode.DICTAPHONE) {
            notice("Bookmarks are available during Dictaphone recording.")
            return
        }
        try {
            val cmd = host.command(ListeningService.BOOKMARK, token)
                .putExtra(ListeningService.EXTRA_BOOKMARK_NOTE, cleanBookmarkNote(note))
            app.startService(cmd)
            notice("Bookmark recorded at current frame offset.")
        } catch (_: IllegalStateException) {
            notice("Use the Bookmark action in the recording notification.")
        }
    }

    fun saveBookmarkNote(src: Source, bookmarkId: UUID, note: String) =
        launch(Work.REVIEW, "Could not update bookmark note.") {
            replace(withContext(Dispatchers.IO) { journal.updateBookmarkNote(src.id, bookmarkId, note) })
            notice("Bookmark note saved (labeled as your note, not spoken evidence).")
        }

    fun removeRetainedAudio(src: Source) =
        launch(Work.REVIEW, "Could not delete retained audio.") {
            if (playback.value.sourceId == src.id) host.player.stop(clearNotice = true)
            replace(withContext(Dispatchers.IO) { journal.deleteRetainedAudio(src.id) })
            notice("Retained audio deleted. Transcript and bookmarks were kept.")
        }

    fun save(allowForgottenReimport: Boolean = false) = launch(Work.SAVE, "Could not encrypt or save this source. Your draft is still here.") {
        val text = draft
        val kind = origin
        val source = try {
            withContext(Dispatchers.IO) {
                val created = journal.add(kind, text, allowForgottenReimport = allowForgottenReimport)
                host.memoryIndex.syncSource(created)
                created
            }
        } catch (e: ForgottenImportException) {
            pendingForgottenReimport = true
            throw e
        }
        pendingForgottenReimport = false
        sources = listOf(source) + sources
        dailyDigest = null
        refreshRecallResults(recallQuery)
        discardDraft()
        view(source.id)
        notice("Saved on this phone.")
    }

    fun dismissForgottenReimportPrompt() {
        pendingForgottenReimport = false
    }

    fun forget(id: UUID) {
        if (work == Work.INSIGHT || work == Work.SPEECH) cancelLocal()
        if (playback.value.sourceId == id) host.player.stop(clearNotice = true)
        launch(Work.FORGET, "Could not delete the source. It has not been marked forgotten.") {
            withContext(Dispatchers.IO) {
                journal.forget(id)
                host.memoryIndex.removeSource(id)
            }
            androidx.work.WorkManager.getInstance(app).cancelAllWorkByTag("asr:$id")
            pending = withContext(Dispatchers.IO) { journal.backlog() }
            sources = sources.filterNot { it.id == id }
            if (lastAnswer?.claims?.any { cl -> cl.citations.any { it.span.source == id } } == true) {
                lastAnswer = null
            }
            dailyDigest = null
            refreshRecallResults(recallQuery)
            view(null)
            notice("Source forgotten. Its audio, bookmarks, search matches, cards, and digest entries are gone.")
        }
    }

    fun importText(uri: Uri) = launch(Work.IMPORT, "Could not read the selected text file.") {
        requireEmptyDraft()
        val text = withContext(Dispatchers.IO) { stream(uri).use(::readTextImport) }
        draft = text
        origin = Origin.IMPORT
        pendingForgottenReimport = false
        notice("Review the imported text, then save. The original file is untouched.")
    }

    fun install(model: Model, uris: List<Uri>) = launch(Work.MODEL, "Model install failed. Check free space and reselect local files.") {
        installed = modelLock.withLock {
            withContext(Dispatchers.IO) {
                val ctx = currentCoroutineContext()
                inference.models.getValue(model).install(uris.map { uri -> { stream(uri) } }) { ctx.ensureActive() }
                installedModels()
            }
        }
        notice("Verified and installed ${model.title}.")
        if (model == Model.SPEECH) schedulePending()
    }

    fun remove(model: Model) = launch(Work.MODEL, "Could not remove all model files.") {
        installed = modelLock.withLock {
            withContext(Dispatchers.IO) { inference.models.getValue(model).uninstall(); installedModels() }
        }
        notice("Removed ${model.title}. Your sources were not changed.")
    }

    private suspend fun schedulePending() = withContext(Dispatchers.IO) {
        journal.queue().forEach { ChargingTranscription.enqueue(app, it) }
    }

    fun transcribe(id: UUID, minutes: Int?, oneShotLocal: Boolean = false) =
        launch(Work.SPEECH, "Transcription failed. Untranscribed audio remains queued.") {
            require(minutes == null || minutes in setOf(5, 15, 60))
            if (!visible) throw LocalProblem("Open the notebook to process audio.")
            val chosen = if (oneShotLocal) ProviderKind.LOCAL else providerSettings.providerFor(CapabilityKind.SPEECH_ASR)
            if (chosen == ProviderKind.LOCAL && Model.SPEECH !in installed) {
                throw LocalProblem("Install the multilingual speech model first.")
            }
            val hint = speechHint
            markProcessing(true)
            lastProcessed = id
            val count = modelLock.withLock {
                withContext(Dispatchers.IO) {
                    if (!power.canProcess(false)) throw PowerDeferred()
                    val eligible = if (minutes == null) {
                        journal.queueForSource(id)
                    } else {
                        recentWindow(journal.queue(), id, minutes, System.currentTimeMillis())
                    }
                    if (eligible.isEmpty()) return@withContext 0
                    var completed = 0
                    if (chosen == ProviderKind.CLOUD) {
                        for (item in eligible) {
                            if (processCloudChunk(host, item)) completed++
                            val backlog = journal.backlog()
                            withContext(Dispatchers.Main) { pending = backlog; notice("$completed passage(s) transcribed via cloud ASR.") }
                        }
                    } else {
                        inference.openSpeech(hint).use { engine ->
                            for (item in eligible) {
                                if (processChunk(host, engine, item)) completed++
                                val backlog = journal.backlog()
                                withContext(Dispatchers.Main) { pending = backlog; notice("$completed passage(s) transcribed locally.") }
                            }
                        }
                    }
                    journal.setWaitReason(id, null)
                    completed
                }
            }
            val retained = withContext(Dispatchers.IO) { journal.needsRetainedAudio(id) }
            val provLabel = if (chosen == ProviderKind.CLOUD) "cloud ASR" else "local ASR"
            notice(
                when {
                    count == 0 -> "No pending chunks wholly inside this selection."
                    retained -> "$count passage(s) saved as unreviewed $provLabel. Encrypted playable audio retained."
                    else -> "$count passage(s) saved as unreviewed $provLabel. Raw pending audio deleted."
                }
            )
        }

    fun updateRecallQuery(query: String) {
        if (query.length > 160) return
        recallQuery = query
        refreshRecallResults(query)
    }

    private fun refreshRecallResults(query: String) {
        searchJob?.cancel()
        val snapshot = sources
        val embed = useEmbeddings
        if (query.isBlank()) {
            recallHits = snapshot.map { it to null }
            return
        }
        searchJob = viewModelScope.launch {
            val mapped = withContext(Dispatchers.IO) {
                if (host.isLocked || !ready) return@withContext emptyList<Pair<Source, RecallSearchHit?>>()
                val byId = snapshot.associateBy { it.id }
                val hits = runCatching {
                    host.memoryIndex.search(
                        query = query,
                        sourcesById = byId,
                        options = RecallSearchOptions(useEmbeddings = embed, limit = 20)
                    )
                }.getOrDefault(emptyList())
                val seenSources = linkedSetOf<UUID>()
                val pairs = mutableListOf<Pair<Source, RecallSearchHit?>>()
                for (hit in hits) {
                    val src = byId[hit.sourceId] ?: continue
                    if (seenSources.add(src.id)) {
                        pairs += src to hit
                    }
                }
                pairs
            }
            if (recallQuery == query) {
                recallHits = mapped
            }
        }
    }

    fun chooseWindowKind(kind: TimeWindowKind) {
        windowKind = kind
        lastRecallFailure = null
    }

    fun chooseWindowModeFilter(mode: CaptureMode?) {
        windowModeFilter = mode
        lastRecallFailure = null
    }

    fun askTimeWindow(question: String, oneShotLocal: Boolean = false) =
        launch(Work.RECALL, "Could not complete time-window recall.") {
            val trimmed = question.trim()
            if (trimmed.isEmpty()) throw LocalProblem("Enter a question for the selected time window.")
            lastQuestion = trimmed
            lastRecallFailure = null
            val spec = TimeWindowSpec(
                kind = windowKind,
                zoneId = ZoneId.systemDefault(),
                captureModes = windowModeFilter?.let { setOf(it) }
            )
            val outcome = withContext(Dispatchers.IO) {
                val queued = journal.queue()
                host.recallCoordinator.ask(
                    question = trimmed,
                    windowSpec = spec,
                    sources = sources,
                    queuedItems = queued,
                    nowMs = System.currentTimeMillis(),
                    useEmbeddings = useEmbeddings,
                    oneShotProviderOverride = if (oneShotLocal) ProviderKind.LOCAL else null,
                    deviceUnlocked = !host.isLocked
                )
            }
            when (outcome) {
                is ProviderOutcome.Success -> {
                    lastAnswer = outcome.value
                    lastRecallFailure = null
                    notice("Verified ${outcome.value.claims.size} grounded item(s) • ${outcome.egressBadge}")
                }
                is ProviderOutcome.Failure -> {
                    lastRecallFailure = outcome.error
                    notice(outcome.error.message)
                }
            }
        }

    fun transcribeWindowPending(oneShotLocal: Boolean = false) =
        launch(Work.SPEECH, "Could not transcribe pending window audio.") {
            if (!visible) throw LocalProblem("Open the notebook to process audio.")
            val chosen = if (oneShotLocal) ProviderKind.LOCAL else providerSettings.providerFor(CapabilityKind.SPEECH_ASR)
            if (chosen == ProviderKind.LOCAL && Model.SPEECH !in installed) {
                throw LocalProblem("Install the multilingual speech model first.")
            }
            val nowMs = System.currentTimeMillis()
            val resolved = TimeWindowSpec(
                kind = windowKind,
                zoneId = ZoneId.systemDefault(),
                captureModes = windowModeFilter?.let { setOf(it) }
            ).resolve(nowMs)
            markProcessing(true)
            val touched = mutableSetOf<UUID>()
            val completed = modelLock.withLock {
                withContext(Dispatchers.IO) {
                    if (!power.canProcess(false)) throw PowerDeferred()
                    val byId = sources.associateBy { it.id }
                    val eligible = journal.queue().filter { q ->
                        val src = byId[q.source]
                        val startWall = src?.wallTimeAtSessionMs(q.start * 1000L / SAMPLE_RATE) ?: q.at
                        val endWall = src?.wallTimeAtSessionMs(q.end * 1000L / SAMPLE_RATE) ?: q.at
                        resolved.overlaps(startWall, endWall) && (src == null || resolved.matchesSource(src))
                    }
                    if (eligible.isEmpty()) return@withContext 0
                    var count = 0
                    if (chosen == ProviderKind.CLOUD) {
                        for (item in eligible) {
                            if (processCloudChunk(host, item)) {
                                count++
                                touched += item.source
                            }
                        }
                    } else {
                        inference.openSpeech(speechHint).use { engine ->
                            for (item in eligible) {
                                if (processChunk(host, engine, item)) {
                                    count++
                                    touched += item.source
                                }
                            }
                        }
                    }
                    touched.forEach { journal.setWaitReason(it, null) }
                    count
                }
            }
            for (srcId in touched) {
                withContext(Dispatchers.IO) { journal.sourceIfPresent(srcId) }?.let(::replace)
            }
            pending = withContext(Dispatchers.IO) { journal.backlog() }
            notice("Processed $completed pending chunk(s) in ${windowKind.label}.")
            if (lastQuestion.isNotBlank()) {
                refreshPending = true
            }
        }

    fun buildDailyDigest(localDay: String? = null, oneShotLocal: Boolean = false) =
        launch(Work.DIGEST, "Could not build daily digest.") {
            val zone = ZoneId.systemDefault()
            val targetDay = localDay ?: when (windowKind) {
                TimeWindowKind.YESTERDAY -> Instant.now().atZone(zone).toLocalDate().minusDays(1).toString()
                else -> Instant.now().atZone(zone).toLocalDate().toString()
            }
            lastDigestFailure = null
            val outcome = withContext(Dispatchers.IO) {
                host.recallCoordinator.ensureDailyDigest(
                    localDay = targetDay,
                    zoneId = zone,
                    sources = sources,
                    oneShotProviderOverride = if (oneShotLocal) ProviderKind.LOCAL else null,
                    deviceUnlocked = !host.isLocked
                )
            }
            when (outcome) {
                is ProviderOutcome.Success -> {
                    dailyDigest = outcome.value
                    lastDigestFailure = null
                    notice("Daily digest ready for $targetDay • ${outcome.egressBadge}")
                }
                is ProviderOutcome.Failure -> {
                    lastDigestFailure = outcome.error
                    notice(outcome.error.message)
                }
            }
        }

    fun clearDailyDigest() {
        dailyDigest = null
        lastDigestFailure = null
    }

    fun generateCardsForSelected(oneShotLocal: Boolean = false) {
        val id = selected ?: return
        val src = sources.firstOrNull { it.id == id } ?: return
        launch(Work.CARDS, "Could not generate episode cards.") {
            lastCardFailure = null
            val outcome = withContext(Dispatchers.IO) {
                host.recallCoordinator.generateEpisodeCards(
                    source = src,
                    zoneId = ZoneId.systemDefault(),
                    oneShotProviderOverride = if (oneShotLocal) ProviderKind.LOCAL else null,
                    deviceUnlocked = !host.isLocked
                )
            }
            when (outcome) {
                is ProviderOutcome.Success -> {
                    if (selected == id) episodeCards = outcome.value
                    notice("Built ${outcome.value.size} episode card(s) • ${outcome.egressBadge}")
                }
                is ProviderOutcome.Failure -> {
                    lastCardFailure = outcome.error
                    notice(outcome.error.message)
                }
            }
        }
    }

    fun openCitation(citation: VerifiedCitation, playAudio: Boolean = false) {
        val src = sources.firstOrNull { it.id == citation.span.source } ?: return
        view(src.id, focusSeg = citation.span.segment)
        val startMs = citation.playFromMs
        if (playAudio && citation.audioAvailability == AudioAvailability.AVAILABLE && startMs != null) {
            playFrom(src, startMs, citation.span.segment)
        }
    }

    fun openSpan(span: EvidenceSpan) {
        val src = sources.firstOrNull { it.id == span.source } ?: return
        view(src.id, focusSeg = span.segment)
    }

    fun setOfflineOnly(enabled: Boolean) {
        val next = host.providerPrefs.saveSettings(providerSettings.copy(offlineOnly = enabled), useEmbeddings)
        providerSettings = next
        host.recallCoordinator.updateSettings(next)
        notice(
            if (next.offlineOnly) "Offline Only enabled. Cloud egress is blocked and any in-flight cloud call was cancelled."
            else "Offline Only turned off. Selected BYOK cloud capabilities can send minimized payloads."
        )
    }

    fun setUseEmbeddingsSetting(enabled: Boolean) {
        val next = host.providerPrefs.saveSettings(providerSettings, embeddingsEnabled = enabled)
        providerSettings = next
        useEmbeddings = host.providerPrefs.useEmbeddings
        refreshRecallResults(recallQuery)
        notice(if (useEmbeddings) "Hybrid retrieval: FTS5 + cross-script embeddings enabled." else "Lexical retrieval: FTS5 + Hinglish normalizer only.")
    }

    fun setCapabilityProvider(capability: CapabilityKind, kind: ProviderKind) {
        val updatedSelections = providerSettings.selections.toMutableMap().apply { put(capability, kind) }
        val next = host.providerPrefs.saveSettings(providerSettings.copy(selections = updatedSelections), useEmbeddings)
        providerSettings = next
        host.recallCoordinator.updateSettings(next)
        notice("${capability.label} set to ${next.providerFor(capability).label}.")
    }

    fun saveCloudEndpoint(capability: CapabilityKind, endpointUrl: String, modelId: String) {
        val updatedConfigs = providerSettings.cloudConfigs.toMutableMap().apply {
            put(
                capability,
                CloudEndpointConfig(
                    endpointUrl = endpointUrl.trim(),
                    modelId = modelId.trim().ifBlank { "default" },
                    credentialKeyId = ProviderPreferences.DEFAULT_CREDENTIAL_ID
                )
            )
        }
        val next = host.providerPrefs.saveSettings(providerSettings.copy(cloudConfigs = updatedConfigs), useEmbeddings)
        providerSettings = next
        host.recallCoordinator.updateSettings(next)
        notice("Saved endpoint for ${capability.label}.")
    }

    fun setAllowLockedCloudAsr(enabled: Boolean) {
        if (!enabled) {
            host.credentialStore.removeApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.PENDING_CLOUD_ASR)
        }
        val next = host.providerPrefs.saveSettings(providerSettings.copy(allowLockedCloudAsr = enabled), useEmbeddings)
        providerSettings = next
        host.recallCoordinator.updateSettings(next)
        refreshCredentialFlags()
        notice(
            if (next.allowLockedCloudAsr) "Locked background Cloud ASR enabled (save API key with locked-ASR option to populate pending key)."
            else "Locked background Cloud ASR disabled and pending credential cleared."
        )
    }

    fun saveByokApiKey(rawKeyText: String, includeLockedPendingAsr: Boolean) {
        val trimmed = rawKeyText.trim()
        if (trimmed.isEmpty()) {
            notice("Enter a non-empty API key to store in Android Keystore.")
            return
        }
        val chars = trimmed.toCharArray()
        try {
            host.credentialStore.putApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.VAULT_CLOUD, chars)
            if (includeLockedPendingAsr && providerSettings.allowLockedCloudAsr) {
                host.credentialStore.putApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.PENDING_CLOUD_ASR, chars)
            }
            refreshCredentialFlags()
            notice(
                if (includeLockedPendingAsr && providerSettings.allowLockedCloudAsr)
                    "API key sealed in Android Keystore (unlocked vault + locked Cloud ASR pending class)."
                else
                    "API key sealed in Android Keystore (unlocked-only vault class)."
            )
        } catch (e: LocalProblem) {
            notice(e.explanation)
        } finally {
            chars.fill('\u0000')
        }
    }

    fun clearByokApiKeys() {
        host.credentialStore.removeApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.VAULT_CLOUD)
        host.credentialStore.removeApiKey(ProviderPreferences.DEFAULT_CREDENTIAL_ID, CredentialClass.PENDING_CLOUD_ASR)
        refreshCredentialFlags()
        notice("Removed BYOK API keys from Android Keystore.")
    }

    fun testProviderConnection(capability: CapabilityKind) =
        launch(Work.PROVIDER, "Cloud connection test failed.") {
            val outcome = withContext(Dispatchers.IO) {
                host.recallCoordinator.testCloudConnection(capability, deviceUnlocked = !host.isLocked)
            }
            when (outcome) {
                is ProviderOutcome.Success -> notice("${outcome.value} • ${outcome.egressBadge}")
                is ProviderOutcome.Failure -> notice(outcome.error.message)
            }
        }

    private fun refreshCredentialFlags() {
        hasVaultCloudKey = host.credentialStore.hasApiKey(
            ProviderPreferences.DEFAULT_CREDENTIAL_ID,
            CredentialClass.VAULT_CLOUD
        )
        hasPendingCloudAsrKey = host.credentialStore.hasApiKey(
            ProviderPreferences.DEFAULT_CREDENTIAL_ID,
            CredentialClass.PENDING_CLOUD_ASR
        )
    }

    fun review(src: Source, segment: Segment, text: String) = launch(Work.REVIEW, "Could not update the passage.") {
        replace(withContext(Dispatchers.IO) { journal.review(src.id, src.revision, segment.id, text) })
        notice("New source revision saved. Old citations are no longer valid.")
    }

    fun finishPaused(id: UUID) = launch(Work.REVIEW, "Could not end the paused session.") {
        replace(withContext(Dispatchers.IO) { journal.finishPaused(id, System.currentTimeMillis()); journal.source(id) })
    }

    fun control(stop: Boolean) {
        val token = listening.value.token ?: return
        try { app.startService(host.command(if (stop) ListeningService.STOP else ListeningService.PAUSE, token)) }
        catch (_: IllegalStateException) { notice("Controls unavailable here. Use the listening notification.") }
    }

    fun findHighlight(source: Source) = launch(Work.INSIGHT, "Local text inference failed. No highlight was saved.") { token ->
        highlight = null
        if (!power.canProcess(false)) throw PowerDeferred()
        markProcessing(true)
        val result = modelLock.withLock { withContext(Dispatchers.Default) { inference.highlight(source) } }
        val live = withContext(Dispatchers.IO) { journal.currentRevision(source.id) }
        if (!power.canProcess(false)) throw PowerDeferred()
        if (fence.permits(token, source.id, selected, sources) && live == source.revision) {
            highlight = result
            notice(if (result == null) "No grounded highlight returned." else "Model-selected excerpt, not a verified fact.")
        }
    }

    fun cancelLocal() {
        val active = work
        if (active !in setOf(Work.SPEECH, Work.INSIGHT, Work.RECALL, Work.DIGEST, Work.CARDS, Work.PROVIDER)) return
        host.cloudProvider.cancelAllInFlight()
        fence.advance()
        job?.cancel()
        work = null
        markProcessing(false)
        notice("Processing interrupted. Completed passages are kept; remaining audio is queued.")
        if (visible && lastProcessed != null) refreshPending = true
    }

    override fun onCleared() { host.player.stop(clearNotice = true); cancelLocal(); super.onCleared() }

    private fun launch(kind: Work, failure: String, run: suspend (Long) -> Unit) {
        if (work != null || (kind != Work.OPEN && !ready)) return
        val token = fence.advance()
        work = kind
        if (kind != Work.REFRESH) message = ""
        job = viewModelScope.launch {
            try { run(token) }
            catch (e: CancellationException) { throw e }
            catch (_: PowerDeferred) { if (fence.current(token)) notice("Processing paused: unlock, cool down, or check battery. Audio is still queued.") }
            catch (e: LocalProblem) { if (fence.current(token)) notice(e.explanation) }
            // Provider/engine exceptions can contain personal input. Never log or render their messages.
            catch (_: Exception) { if (fence.current(token)) notice(failure) }
            catch (_: LinkageError) { if (fence.current(token)) notice("Local runtime unavailable on this device.") }
            finally {
                if (fence.current(token)) {
                    if (kind == Work.INSIGHT || kind == Work.SPEECH) markProcessing(false)
                    work = null
                    if (visible && (refreshPending || kind == Work.SPEECH)) {
                        refreshPending = false
                        refresh()
                    }
                }
            }
        }
    }

    private fun markProcessing(active: Boolean) { prefs.edit().putBoolean("local-work", active).apply() }
    private fun installedModels() = inference.models.filterValues { it.installed() }.keys.toSet()
    private fun stream(uri: Uri) = app.contentResolver.openInputStream(uri)
        ?: throw LocalProblem("The selected document is unavailable.")
    private fun requireEmptyDraft() {
        if (draft.isNotEmpty()) throw LocalProblem("Save or discard the current draft first.")
    }

}
