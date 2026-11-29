package dev.phonememory

import android.text.InputFilter
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.widget.doAfterTextChanged
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.text.DateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

private fun formatOffsetMs(ms: Long): String {
    val totalSeconds = (ms.coerceAtLeast(0L)) / 1000L
    val mins = totalSeconds / 60L
    val secs = totalSeconds % 60L
    return String.format(Locale.US, "%02d:%02d", mins, secs)
}

private fun rollingBufferStorageEstimate(policy: RollingBufferPolicy): String = when (policy) {
    RollingBufferPolicy.OFF -> "0 MB retained after transcription."
    RollingBufferPolicy.HOURS_24 -> "~12–14 MB per speech hour (typically ~30–85 MB for 24 hours)."
    RollingBufferPolicy.DAYS_3 -> "~12–14 MB per speech hour (typically ~90–250 MB across 3 days)."
    RollingBufferPolicy.DAYS_7 -> "~12–14 MB per speech hour (typically ~210–600 MB across 7 days)."
}

@Composable
fun NotebookScreen(
    book: Notebook,
    pickText: () -> Unit,
    start: (UUID?, Boolean, CaptureMode) -> Unit,
    install: (Model) -> Unit
) {
    var models by remember { mutableStateOf(false) }
    var providers by remember { mutableStateOf(false) }
    var liveBookmarkNote by remember { mutableStateOf("") }
    val live by book.listening.collectAsStateWithLifecycle()
    val changes by book.changes.collectAsStateWithLifecycle()
    val playback by book.playback.collectAsStateWithLifecycle()
    val autoTranscribingId by book.autoTranscribing.collectAsStateWithLifecycle()
    LaunchedEffect(live.source, live.version, changes, autoTranscribingId) { book.refresh() }

    var confirmCapture by remember { mutableStateOf(false) }
    var resumeId by remember { mutableStateOf<UUID?>(null) }
    var baseline by remember { mutableStateOf(false) }
    var pendingCaptureMode by remember { mutableStateOf(book.startMode) }
    var pendingBufferChoice by remember { mutableStateOf<RollingBufferPolicy?>(null) }
    var diagnostics by remember { mutableStateOf(false) }

    val request: (UUID?, Boolean, CaptureMode) -> Unit = { id, measure, mode ->
        resumeId = id
        baseline = measure
        pendingCaptureMode = mode
        confirmCapture = true
    }
    val backlog = book.backlogForDisplay()
    val source = book.sources.find { it.id == book.selected }
    val idle = book.work == null && book.ready
    val leave: () -> Unit = { models = false; providers = false; book.view(null) }
    BackHandler(enabled = models || providers || source != null) { leave() }

    MaterialTheme(colorScheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme()) {
        Surface(Modifier.fillMaxSize()) {
            ForgottenReimportDialog(book)
            if (diagnostics) AlertDialog(
                onDismissRequest = { diagnostics = false },
                title = { Text("Local capture diagnostics") },
                text = {
                    val sessions = book.sources.mapNotNull { it.coverage }
                    val c = sessions.firstOrNull()
                    Text(buildString {
                        appendLine("Last refreshed session totals (including read/discard baselines):")
                        appendLine(String.format(Locale.US, "Listening: %.3f h", sessions.sumOf { it.sample } / 57600000.0))
                        appendLine(String.format(Locale.US, "Captured audio: %.2f min", sessions.sumOf { it.speechSamples } / 960000.0))
                        appendLine("Pending: ${backlog.samples / SAMPLE_RATE} s / ${backlog.bytes} bytes")
                        if (c != null && c.startBattery >= 0 && c.lastBattery >= 0)
                            appendLine("Latest interval: ${c.startBattery}% → ${c.lastBattery}%")
                        append(if (c != null && c.startCharge >= 0 && c.lastCharge >= 0)
                            "Charge change: ${c.lastCharge - c.startCharge} µAh" else "Charge counter unavailable.")
                    })
                },
                confirmButton = { TextButton(onClick = { diagnostics = false }) { Text("Close") } }
            )

            pendingBufferChoice?.let { candidate ->
                AlertDialog(
                    onDismissRequest = { pendingBufferChoice = null },
                    title = {
                        Text(
                            if (candidate == RollingBufferPolicy.OFF) "Turn rolling audio buffer off?"
                            else "Enable ${candidate.label} rolling audio buffer?"
                        )
                    },
                    text = {
                        Text(
                            if (candidate == RollingBufferPolicy.OFF) {
                                "Turning the rolling buffer off deletes all buffered Companion audio immediately. Saved transcripts and coverage remain untouched."
                            } else {
                                "Companion will keep an encrypted compressed AAC playback copy (~28 kbps) for ${candidate.label} before automatic expiry.\n\nEstimated storage: ${rollingBufferStorageEstimate(candidate)}\n\nExpired audio is never played and its key is deleted automatically."
                            }
                        )
                    },
                    confirmButton = {
                        TextButton(onClick = {
                            pendingBufferChoice = null
                            book.applyRollingBuffer(candidate)
                        }) {
                            Text(if (candidate == RollingBufferPolicy.OFF) "Delete buffered audio" else "Confirm ${candidate.label}")
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = { pendingBufferChoice = null }) { Text("Cancel") }
                    }
                )
            }

            if (confirmCapture) AlertDialog(
                onDismissRequest = { confirmCapture = false },
                title = {
                    Text(
                        when {
                            baseline -> "Mic-only battery baseline?"
                            pendingCaptureMode == CaptureMode.DICTAPHONE -> "Record in Dictaphone mode (including while locked)?"
                            else -> "Start Companion listening (including while locked)?"
                        }
                    )
                },
                text = {
                    Text(
                        when {
                            baseline -> "Mic-only battery test: confirm everyone's consent. Audio is read and discarded, never saved. Controls remain in the notification."
                            pendingCaptureMode == CaptureMode.DICTAPHONE ->
                                "Confirm everyone agrees to continuous recording, including while locked. Continuous audio is kept as encrypted playable audio after transcription (${book.dictaphonePolicy.label}). After first unlock, background processing can read pending chunks; saved memories still need unlock. Use Bookmark, Pause, or Stop in the app or notification."
                            else ->
                                "Confirm everyone agrees to recording, including while locked. Only detected speech is kept (${if (book.rollingBuffer == RollingBufferPolicy.OFF) "raw audio deleted once transcribed" else "rolling encrypted audio buffer: ${book.rollingBuffer.label}"}). After first unlock, background processing can read pending audio; saved memories still need unlock. Use Pause or Stop in the notification."
                        }
                    )
                },
                confirmButton = {
                    TextButton(onClick = {
                        confirmCapture = false
                        start(resumeId, baseline, pendingCaptureMode)
                    }) { Text("Everyone agrees • start") }
                },
                dismissButton = { TextButton(onClick = { confirmCapture = false }) { Text("Cancel") } }
            )

            LazyColumn(
                Modifier.safeDrawingPadding().imePadding(),
                contentPadding = PaddingValues(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                item {
                    Text(
                        if (book.providerSettings.offlineOnly) "OFFLINE ONLY • ON THIS PHONE"
                        else "BYOK CLOUD ENABLED • EGRESS AUDITED",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary
                    )
                    Text(
                        when {
                            models -> "Local models"
                            providers -> "Providers & Egress"
                            source != null -> "Source"
                            else -> "Phone Memory"
                        },
                        style = MaterialTheme.typography.headlineMedium
                    )
                }
                item {
                    if (live.token != null) {
                        val modeLabel = if (live.mode == CaptureMode.DICTAPHONE) "Dictaphone recording" else "Companion listening"
                        Text(
                            when {
                                live.stopping -> "Stopping and sealing audio…"
                                live.sample == null -> "Starting $modeLabel…"
                                else -> "$modeLabel • ${(live.sample ?: 0) / SAMPLE_RATE} s captured" +
                                    if (live.mode == CaptureMode.DICTAPHONE && live.bookmarks > 0) " • ${live.bookmarks} bookmark(s)" else ""
                            }
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Button(enabled = !live.stopping, onClick = { book.control(false) }) { Text("Pause") }
                            OutlinedButton(enabled = !live.stopping, onClick = { book.control(true) }) { Text("Stop") }
                        }
                        if (live.mode == CaptureMode.DICTAPHONE && !live.stopping && live.sample != null) {
                            Spacer(Modifier.height(6.dp))
                            PrivateInput(
                                value = liveBookmarkNote,
                                hint = "Optional bookmark note (your note, not spoken evidence)",
                                enabled = true,
                                singleLine = true
                            ) { liveBookmarkNote = it }
                            OutlinedButton(onClick = {
                                book.recordLiveBookmark(liveBookmarkNote)
                                liveBookmarkNote = ""
                            }) { Text("Bookmark current moment") }
                        }
                    } else {
                        live.reason?.let { Text("Microphone off • ${it.label}") }
                    }
                    if (autoTranscribingId != null) {
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                        Text("Transcribing finished Dictaphone recording on Stop…")
                    }
                    Text("Pending transcription: ${backlog.count} chunks • ${backlog.samples / SAMPLE_RATE} s • ${backlog.bytes / 1024} KiB")
                    if (book.awaitingUnlock > 0) {
                        Text("${book.awaitingUnlock} sealed passage(s) awaiting unlock and verification; not yet searchable.")
                    }
                    if (backlog.nearlyFull) {
                        Text("Audio queue nearly full. Process pending audio or forget a session before capture pauses.")
                    }
                }
                if (book.work != null) item {
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                    Text(book.work?.label.orEmpty())
                    if (book.work in setOf(Work.INSIGHT, Work.SPEECH, Work.RECALL, Work.DIGEST, Work.CARDS, Work.PROVIDER)) {
                        TextButton(onClick = book::cancelLocal) { Text("Cancel processing") }
                    }
                }
                if (book.message.isNotEmpty()) item { Text(book.message, color = MaterialTheme.colorScheme.primary) }
                if (!book.ready && book.work == null) item { Button(onClick = book::open) { Text("Retry opening") } }

                when {
                    providers -> {
                        item { ProviderSettingsItems(book = book, idle = idle, onBack = leave) }
                    }

                    models -> {
                        item {
                            Text("No downloads in this app. Copy the pinned model files to your phone, then choose them from Files. Models run on the CPU; device quality and speed are unverified.")
                        }
                        items(Model.entries) { m ->
                            val present = m in book.installed
                            Text(m.title, style = MaterialTheme.typography.titleMedium)
                            Text(
                                if (present) "Installed" else if (m == Model.SPEECH)
                                    "Not installed • 153 MiB • select encoder, decoder and tokens together"
                                else "Not installed • 521 MiB • select the Q8 .task file"
                            )
                            OutlinedButton(enabled = idle, onClick = { if (present) book.remove(m) else install(m) }) {
                                Text(if (present) "Remove model" else "Select model files")
                            }
                        }
                        item { TextButton(onClick = leave) { Text("Back to notebook") } }
                    }

                    source != null -> {
                        val nowMs = System.currentTimeMillis()
                        val episodes = deriveEpisodes(source)
                        val hasPlayableAudio = source.retainedAudio.any { it.availabilityAt(nowMs) == AudioAvailability.AVAILABLE }
                        val hasExpiredAudio = !hasPlayableAudio && source.retainedAudio.any { it.availabilityAt(nowMs) == AudioAvailability.EXPIRED }

                        item {
                            val modeTag = source.captureMode?.label ?: source.origin.label
                            Text("${source.reference} • $modeTag", style = MaterialTheme.typography.titleMedium)
                            Text(DateFormat.getDateTimeInstance().format(Date(source.createdAt)))
                            if (source.origin != Origin.NOTE && source.origin != Origin.IMPORT) {
                                Text("Machine-transcribed passages are unreviewed unless marked reviewed.")
                            }
                            when {
                                hasPlayableAudio -> Text(
                                    if (source.captureMode == CaptureMode.DICTAPHONE) "Encrypted playable audio kept"
                                    else "Encrypted rolling audio buffer available"
                                )
                                hasExpiredAudio -> Text("audio expired • transcript and coverage remain intact")
                                source.retainedAudio.any { it.state == AudioAvailability.DELETED } ->
                                    Text("Retained audio deleted • transcript kept")
                            }
                            if (playback.sourceId == source.id && (playback.playing || playback.errorOrNotice != null)) {
                                OutlinedCard(Modifier.fillMaxWidth()) {
                                    Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                        Text(
                                            if (playback.playing) "Playing encrypted audio • ${formatOffsetMs(playback.positionMs)}"
                                            else playback.errorOrNotice ?: "Playback stopped"
                                        )
                                        if (playback.playing) {
                                            TextButton(onClick = book::stopPlayback) { Text("Stop playback") }
                                        }
                                    }
                                }
                            }
                            if (hasPlayableAudio) {
                                var confirmDeleteAudio by remember(source.id) { mutableStateOf(false) }
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedButton(
                                        enabled = idle,
                                        onClick = { book.playFrom(source, 0L) }
                                    ) { Text("Play from start") }
                                    TextButton(
                                        enabled = idle,
                                        onClick = { confirmDeleteAudio = true }
                                    ) { Text("Delete audio (keep transcript)") }
                                }
                                if (confirmDeleteAudio) AlertDialog(
                                    onDismissRequest = { confirmDeleteAudio = false },
                                    title = { Text("Delete retained audio?") },
                                    text = { Text("Deletes the encrypted playable audio and its keys. Your transcript and bookmarks remain saved.") },
                                    confirmButton = {
                                        TextButton(onClick = {
                                            confirmDeleteAudio = false
                                            book.removeRetainedAudio(source)
                                        }) { Text("Delete audio") }
                                    },
                                    dismissButton = { TextButton(onClick = { confirmDeleteAudio = false }) { Text("Cancel") } }
                                )
                            }
                        }

                        source.coverage?.let { c ->
                            item {
                                Text("${c.phase} • ${c.mode.label} • last confirmed ${DateFormat.getDateTimeInstance().format(Date(c.lastAt))}")
                                c.waitReason?.let { why ->
                                    Text(why, color = MaterialTheme.colorScheme.primary)
                                }
                                for (gap in c.boundaries.takeLast(4)) {
                                    Text(
                                        "${gap.reason.label} at ${DateFormat.getTimeInstance().format(Date(gap.at))}" +
                                            (gap.resumedAt?.let { " → ${DateFormat.getTimeInstance().format(Date(it))}" } ?: "")
                                    )
                                }
                                if (c.phase == CapturePhase.PAUSED && live.token == null) Row {
                                    OutlinedButton(enabled = idle, onClick = { request(source.id, c.baseline, c.mode) }) { Text("Resume") }
                                    TextButton(enabled = idle, onClick = { book.finishPaused(source.id) }) { Text("End session") }
                                }
                                Text(
                                    String.format(
                                        Locale.US,
                                        "Session: %.2f h • captured audio: %.2f min",
                                        c.sample / 57600000.0,
                                        c.speechSamples / 960000.0
                                    )
                                )
                                if (c.baseline) Text("Diagnostics: microphone-only baseline. Audio was discarded.")
                                if (c.startBattery >= 0 && c.lastBattery >= 0)
                                    Text("Last capture interval battery: ${c.startBattery}% → ${c.lastBattery}%")
                                if (c.startCharge >= 0 && c.lastCharge >= 0)
                                    Text("Charge-counter change: ${c.lastCharge - c.startCharge} µAh")
                                val asrProvider = book.providerSettings.providerFor(CapabilityKind.SPEECH_ASR)
                                val canProcessSpeech = (asrProvider == ProviderKind.LOCAL && Model.SPEECH in book.installed) ||
                                    (asrProvider == ProviderKind.CLOUD && !book.providerSettings.offlineOnly)
                                if (!canProcessSpeech) {
                                    Text(
                                        if (asrProvider == ProviderKind.CLOUD)
                                            "Cloud speech transcription is blocked while Offline Only is enabled."
                                        else "Transcription unavailable until the local speech model is installed."
                                    )
                                    if (asrProvider == ProviderKind.CLOUD && Model.SPEECH in book.installed) {
                                        OutlinedButton(enabled = idle, onClick = { book.transcribe(source.id, null, oneShotLocal = true) }) {
                                            Text("Use on-device speech model (this run)")
                                        }
                                    }
                                } else if (c.mode == CaptureMode.DICTAPHONE) {
                                    OutlinedButton(enabled = idle, onClick = { book.transcribe(source.id, null) }) {
                                        Text("Process recording now (${asrProvider.label})")
                                    }
                                } else {
                                    var minutes by remember { mutableIntStateOf(15) }
                                    Text("Process now (${asrProvider.label}) • only pending chunks in the last:")
                                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                        for (m in listOf(5, 15, 60)) FilterChip(
                                            selected = minutes == m,
                                            enabled = idle,
                                            onClick = { minutes = m },
                                            label = { Text("$m min") }
                                        )
                                    }
                                    OutlinedButton(enabled = idle, onClick = { book.transcribe(source.id, minutes) }) { Text("Process now") }
                                }
                            }
                        }

                        if (source.captureMode == CaptureMode.DICTAPHONE || source.bookmarks.isNotEmpty()) {
                            item {
                                HorizontalDivider()
                                Text("Bookmarks", style = MaterialTheme.typography.titleMedium)
                                if (source.bookmarks.isEmpty()) {
                                    Text("No bookmarks recorded in this session.")
                                }
                            }
                            items(source.bookmarks, key = { "bm-${it.id}" }) { bm ->
                                var editingNote by remember { mutableStateOf(false) }
                                val nearest = source.nearestSegment(bm)
                                val bmAudio = source.audioAvailabilityAt(bm.atMs, nowMs)
                                OutlinedCard(Modifier.fillMaxWidth()) {
                                    Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                        Text("Bookmark at ${formatOffsetMs(bm.atMs)}", style = MaterialTheme.typography.labelLarge)
                                        if (bm.note.isNotEmpty()) {
                                            Text("User note (not spoken evidence): ${bm.note}")
                                        } else {
                                            Text("No user note attached.", style = MaterialTheme.typography.bodySmall)
                                        }
                                        nearest?.let { seg ->
                                            Text(
                                                "Nearest passage: ${seg.id.toString().take(8)} (${formatOffsetMs(seg.startMs ?: 0L)})",
                                                style = MaterialTheme.typography.labelSmall
                                            )
                                        }
                                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                            if (bmAudio == AudioAvailability.AVAILABLE) {
                                                OutlinedButton(
                                                    enabled = idle,
                                                    onClick = { book.playFrom(source, bm.atMs, nearest?.id) }
                                                ) { Text("Jump & play") }
                                            } else if (bmAudio == AudioAvailability.EXPIRED) {
                                                Text("audio expired", style = MaterialTheme.typography.labelMedium)
                                            }
                                            TextButton(enabled = idle, onClick = { editingNote = true }) {
                                                Text(if (bm.note.isEmpty()) "Add note" else "Edit note")
                                            }
                                        }
                                    }
                                }
                                if (editingNote) {
                                    var noteValue by remember { mutableStateOf(bm.note) }
                                    AlertDialog(
                                        onDismissRequest = { editingNote = false },
                                        title = { Text("Bookmark note (user note, not spoken evidence)") },
                                        text = {
                                            PrivateInput(
                                                value = noteValue,
                                                hint = "Type a short bookmark note",
                                                enabled = true,
                                                singleLine = true
                                            ) { noteValue = it }
                                        },
                                        confirmButton = {
                                            TextButton(onClick = {
                                                editingNote = false
                                                book.saveBookmarkNote(source, bm.id, noteValue)
                                            }) { Text("Save note") }
                                        },
                                        dismissButton = {
                                            TextButton(onClick = { editingNote = false }) { Text("Cancel") }
                                        }
                                    )
                                }
                            }
                        }

                        if (source.captureMode == CaptureMode.COMPANION && episodes.isNotEmpty()) {
                            item {
                                HorizontalDivider()
                                Text("Conversation episodes (${episodes.size})", style = MaterialTheme.typography.titleMedium)
                                for (ep in episodes) {
                                    Text(
                                        "Episode ${ep.index + 1} (${ep.localStartDay}) • ${formatOffsetMs(ep.startMs)}–${formatOffsetMs(ep.endMs)} • " +
                                            "${ep.startReason.label} → ${ep.endReason.label} • ${ep.segmentIds.size} passage(s)",
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                }
                            }
                        }

                        item { EpisodeCardsSection(book = book, source = source, idle = idle) }

                        items(source.segments, key = { it.id.toString() }) { seg ->
                            var editing by remember { mutableStateOf(false) }
                            val segAudio = source.audioAvailabilityFor(seg, nowMs)
                            val isFocused = book.focusedSegment == seg.id
                            val inputTag = " • ${seg.audioInput.label}"
                            val startOffset = seg.startMs
                            Text(
                                (if (isFocused) "▶ " else "") +
                                    "${seg.provenance.name.replace('_', ' ')} • r${source.revision} • passage ${seg.id.toString().take(8)}" +
                                    (startOffset?.let { " • ${formatOffsetMs(it)}–${formatOffsetMs(seg.endMs ?: it)}" } ?: "") +
                                    (if (startOffset != null) inputTag else "")
                            )
                            Text(seg.text)
                            seg.pick?.let { pick ->
                                pick.resolve(source, seg)?.let { h ->
                                    Text("Model-selected highlight: “${h.text}” · line ${h.line}", style = MaterialTheme.typography.bodyMedium)
                                    Text(pick.producer, style = MaterialTheme.typography.labelSmall)
                                }
                            }
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                if (startOffset != null && segAudio == AudioAvailability.AVAILABLE) {
                                    OutlinedButton(
                                        enabled = idle,
                                        onClick = { book.playFrom(source, startOffset, seg.id) }
                                    ) { Text("Play ${formatOffsetMs(startOffset)}") }
                                } else if (startOffset != null && segAudio == AudioAvailability.EXPIRED) {
                                    Text("audio expired", style = MaterialTheme.typography.labelSmall)
                                }
                                if (seg.producer.isNotEmpty()) {
                                    TextButton(enabled = idle, onClick = { editing = true }) { Text("Review passage") }
                                }
                            }
                            if (seg.producer.isNotEmpty()) {
                                Text(seg.producer, style = MaterialTheme.typography.labelSmall)
                            }
                            if (editing) {
                                var value by remember { mutableStateOf(seg.text) }
                                AlertDialog(
                                    onDismissRequest = { editing = false },
                                    title = { Text("Review passage") },
                                    text = { PrivateInput(value, "Correct or confirm the transcript", true, false) { value = it } },
                                    confirmButton = { TextButton(onClick = { editing = false; book.review(source, seg, value) }) { Text("Save revision") } },
                                    dismissButton = { TextButton(onClick = { editing = false }) { Text("Cancel") } }
                                )
                            }
                        }

                        item {
                            HorizontalDivider()
                            Text("Local highlight", style = MaterialTheme.typography.titleLarge)
                            Text("The model may select one of the first six passages, or return no evidence. A highlight is a quote, not a new fact.")
                            book.highlight?.takeIf { it.span.resolve(source) == it.text }?.let {
                                Text("“${it.text}”\n${source.reference} · r${it.span.revision} · ${it.span.segment.toString().take(8)} · line ${it.line}")
                            }
                            OutlinedButton(enabled = idle && source.segments.isNotEmpty(), onClick = {
                                if (Model.TEXT in book.installed) book.findHighlight(source) else models = true
                            }) { Text(if (Model.TEXT in book.installed) "Find a highlight" else "Set up text model") }
                        }

                        item {
                            var confirm by remember(source.id) { mutableStateOf(false) }
                            TextButton(
                                enabled = !(live.token != null && live.source == source.id) &&
                                    (idle || book.work == Work.INSIGHT || book.work == Work.SPEECH),
                                onClick = { confirm = true }
                            ) {
                                Text("Forget source", color = MaterialTheme.colorScheme.error)
                            }
                            if (confirm) AlertDialog(
                                onDismissRequest = { confirm = false },
                                title = { Text("Forget this source?") },
                                text = {
                                    Text(
                                        "Delete this phone's copy (${source.segments.size} passage(s), ${source.bookmarks.size} bookmark(s), retained audio, search matches, and highlight). Any original imported file stays where it was."
                                    )
                                },
                                confirmButton = { TextButton(onClick = { confirm = false; book.forget(source.id) }) { Text("Forget") } },
                                dismissButton = { TextButton(onClick = { confirm = false }) { Text("Keep") } }
                            )
                            TextButton(onClick = leave) { Text("Back to notebook") }
                        }
                    }

                    else -> {
                        item {
                            Text(
                                if (book.origin == Origin.TRANSCRIPT) "Review transcript" else "New memory",
                                style = MaterialTheme.typography.titleLarge
                            )
                            PrivateInput(book.draft, "Write or review a note", idle, singleLine = false, book::edit)
                            Row {
                                Button(enabled = idle && book.draft.isNotBlank(), onClick = { book.save() }) { Text("Save locally") }
                                TextButton(enabled = idle && book.draft.isNotEmpty(), onClick = book::discardDraft) { Text("Discard draft") }
                            }
                            OutlinedButton(enabled = idle && book.draft.isEmpty(), onClick = pickText) { Text("Import UTF-8 text") }
                        }

                        item {
                            HorizontalDivider()
                            Text("Capture modes", style = MaterialTheme.typography.titleMedium)
                            Text("Choose a mode for the next session (default: ${book.defaultMode.label}). A running session keeps its mode until Stop.")
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                CaptureMode.entries.forEach { mode ->
                                    FilterChip(
                                        selected = book.startMode == mode,
                                        enabled = idle && live.token == null,
                                        onClick = { book.chooseStartMode(mode) },
                                        label = { Text(mode.label) }
                                    )
                                }
                            }
                            if (book.startMode != book.defaultMode) {
                                TextButton(
                                    enabled = idle && live.token == null,
                                    onClick = { book.chooseDefaultMode(book.startMode) }
                                ) { Text("Make ${book.startMode.label} the default mode") }
                            }

                            if (book.startMode == CaptureMode.DICTAPHONE) {
                                Text("Dictaphone: continuous audio with Bookmark support and encrypted playable audio kept after Stop.")
                                Text("Default Dictaphone transcription:")
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    DictaphoneProcessPolicy.entries.forEach { policy ->
                                        FilterChip(
                                            selected = book.dictaphonePolicy == policy,
                                            enabled = idle && live.token == null,
                                            onClick = { book.chooseDictaphonePolicy(policy) },
                                            label = { Text(policy.label) }
                                        )
                                    }
                                }
                                Button(
                                    enabled = idle && live.token == null,
                                    onClick = { request(null, false, CaptureMode.DICTAPHONE) }
                                ) { Text("Record (Dictaphone)") }
                            } else {
                                Text("Companion: speech-gated all-day listening split into conversation episodes; transcribes on external power (including overnight while locked) or on request.")
                                Text("Rolling compressed audio buffer:")
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    RollingBufferPolicy.entries.forEach { policy ->
                                        FilterChip(
                                            selected = book.rollingBuffer == policy,
                                            enabled = idle && live.token == null,
                                            onClick = {
                                                if (policy != book.rollingBuffer) pendingBufferChoice = policy
                                            },
                                            label = { Text(policy.label) }
                                        )
                                    }
                                }
                                Button(
                                    enabled = idle && live.token == null,
                                    onClick = { request(null, false, CaptureMode.COMPANION) }
                                ) { Text("Start listening (Companion)") }
                            }

                            if (Model.SPEECH in book.installed) {
                                Text("Language hint • try हिन्दी if Auto misses Hindi or Hinglish.")
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    SpeechHint.entries.forEach {
                                        FilterChip(
                                            selected = book.speechHint == it,
                                            enabled = idle,
                                            onClick = { book.hint(it) },
                                            label = { Text(it.label) }
                                        )
                                    }
                                }
                            }
                            TextButton(enabled = idle && live.token == null, onClick = { request(null, true, CaptureMode.COMPANION) }) {
                                Text("Diagnostics: mic-only baseline")
                            }
                            TextButton(onClick = { diagnostics = true }) { Text("View local diagnostics") }
                            Text("Pause at ${book.lowLimit}% battery or when Battery Saver turns on.")
                            Row {
                                TextButton(enabled = book.lowLimit > 5 && live.token == null, onClick = { book.setLimit(book.lowLimit - 5) }) { Text("−5%") }
                                TextButton(enabled = book.lowLimit < 50 && live.token == null, onClick = { book.setLimit(book.lowLimit + 5) }) { Text("+5%") }
                            }
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                TextButton(enabled = idle, onClick = { models = true }) { Text("Manage local models") }
                                TextButton(enabled = idle, onClick = { providers = true }) {
                                    Text(
                                        if (book.providerSettings.offlineOnly) "Providers (Offline Only)"
                                        else "Providers (Cloud BYOK)"
                                    )
                                }
                            }
                        }

                        item {
                            HorizontalDivider()
                            Text("Recall", style = MaterialTheme.typography.titleLarge)
                            TimeWindowRecallSection(book = book, idle = idle)
                            Spacer(Modifier.height(8.dp))
                            Text("Hybrid cross-script search", style = MaterialTheme.typography.titleMedium)
                            PrivateInput(
                                value = book.recallQuery,
                                hint = "Search English, हिन्दी, or Hinglish (e.g. सेंसर / sensor / dawai)",
                                enabled = idle,
                                singleLine = true,
                                change = book::updateRecallQuery
                            )
                        }
                        val hits = if (book.recallQuery.isBlank()) book.sources.map { it to null } else book.recallHits
                        if (hits.isEmpty() && book.ready) item {
                            Text(if (book.recallQuery.isBlank()) "No memories yet." else "No matching transcribed source. Pending audio is not searched.")
                        }
                        items(hits, key = { it.first.id.toString() }) { (src, hit) ->
                            val modeTag = src.captureMode?.label ?: src.origin.label
                            val matchedSeg = hit?.let { h -> src.segments.firstOrNull { it.id == h.segmentId } }
                            val matchVia = hit?.let { h ->
                                when {
                                    h.matchedByFts && h.matchedByEmbedding -> " · FTS5+Embed"
                                    h.matchedByFts -> " · FTS5"
                                    h.matchedByEmbedding -> " · Embed"
                                    else -> ""
                                }
                            }.orEmpty()
                            OutlinedCard(
                                onClick = { book.view(src.id, focusSeg = matchedSeg?.id) },
                                enabled = idle,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Column(Modifier.padding(12.dp)) {
                                    Text(
                                        "$modeTag • ${src.reference}" +
                                            (hit?.let { " · r${it.revision} · ${it.segmentId.toString().take(8)}$matchVia" } ?: ""),
                                        style = MaterialTheme.typography.labelLarge
                                    )
                                    Text(
                                        matchedSeg?.text ?: src.segments.firstOrNull()?.text ?: src.coverage?.waitReason ?: "No transcript yet.",
                                        maxLines = 3,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/** Native field so that IMEs receive Android's no-learning request; the user's keyboard is trusted. */
@Composable
internal fun PrivateInput(value: String, hint: String, enabled: Boolean, singleLine: Boolean, change: (String) -> Unit) {
    val listener by rememberUpdatedState(change)
    val color = MaterialTheme.colorScheme.onSurface.toArgb()
    val hintColor = MaterialTheme.colorScheme.onSurfaceVariant.toArgb()
    AndroidView(modifier = Modifier.fillMaxWidth().semantics { contentDescription = hint },
        factory = { context -> EditText(context).apply {
            this.hint = hint
            setSingleLine(singleLine)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
                (if (singleLine) 0 else InputType.TYPE_TEXT_FLAG_MULTI_LINE)
            imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            isSaveEnabled = false
            filters = arrayOf(InputFilter.LengthFilter(if (singleLine) 512 else MAX_TEXT_BYTES))
            setMaxLines(if (singleLine) 1 else 6)
            doAfterTextChanged { listener(it.toString()) }
        } },
        update = { field ->
            field.isEnabled = enabled
            field.setTextColor(color)
            field.setHintTextColor(hintColor)
            if (field.text.toString() != value) { field.setText(value); field.setSelection(value.length) }
        })
}
