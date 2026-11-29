package dev.phonememory

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import java.text.DateFormat
import java.util.Date
import java.util.Locale

private fun formatOffsetShort(ms: Long): String {
    val totalSec = (ms.coerceAtLeast(0L)) / 1000L
    return String.format(Locale.US, "%02d:%02d", totalSec / 60L, totalSec % 60L)
}

@Composable
internal fun EgressBadgePill(badge: String) {
    val isOffline = badge == EgressBadges.OFFLINE
    AssistChip(
        onClick = {},
        enabled = false,
        label = { Text(badge, style = MaterialTheme.typography.labelSmall) },
        colors = AssistChipDefaults.assistChipColors(
            disabledContainerColor = if (isOffline) MaterialTheme.colorScheme.secondaryContainer
            else MaterialTheme.colorScheme.tertiaryContainer,
            disabledLabelColor = if (isOffline) MaterialTheme.colorScheme.onSecondaryContainer
            else MaterialTheme.colorScheme.onTertiaryContainer
        )
    )
}

@Composable
internal fun ForgottenReimportDialog(book: Notebook) {
    if (!book.pendingForgottenReimport) return
    AlertDialog(
        onDismissRequest = book::dismissForgottenReimportPrompt,
        title = { Text("Previously forgotten import") },
        text = {
            Text(
                "A content-free forget marker matches this imported file. Automatic re-import was blocked so forgotten text does not reappear unintentionally.\n\nDo you want to explicitly re-import this copy?"
            )
        },
        confirmButton = {
            TextButton(onClick = { book.save(allowForgottenReimport = true) }) {
                Text("Re-import anyway")
            }
        },
        dismissButton = {
            TextButton(onClick = book::dismissForgottenReimportPrompt) {
                Text("Cancel")
            }
        }
    )
}

@Composable
internal fun TimeWindowRecallSection(book: Notebook, idle: Boolean) {
    var questionText by remember { mutableStateOf(book.lastQuestion) }

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text("Time-window Q&A & Digest", style = MaterialTheme.typography.titleMedium)
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            for (kind in listOf(
                TimeWindowKind.TODAY,
                TimeWindowKind.YESTERDAY,
                TimeWindowKind.LAST_24_HOURS,
                TimeWindowKind.LAST_7_DAYS
            )) {
                FilterChip(
                    selected = book.windowKind == kind,
                    enabled = idle,
                    onClick = { book.chooseWindowKind(kind) },
                    label = { Text(kind.label) }
                )
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            FilterChip(
                selected = book.windowModeFilter == null,
                enabled = idle,
                onClick = { book.chooseWindowModeFilter(null) },
                label = { Text("All sources") }
            )
            FilterChip(
                selected = book.windowModeFilter == CaptureMode.DICTAPHONE,
                enabled = idle,
                onClick = { book.chooseWindowModeFilter(CaptureMode.DICTAPHONE) },
                label = { Text("Dictaphone") }
            )
            FilterChip(
                selected = book.windowModeFilter == CaptureMode.COMPANION,
                enabled = idle,
                onClick = { book.chooseWindowModeFilter(CaptureMode.COMPANION) },
                label = { Text("Companion") }
            )
        }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            FilterChip(
                selected = book.useEmbeddings,
                enabled = idle,
                onClick = { book.setUseEmbeddingsSetting(true) },
                label = { Text("FTS5 + Embeddings") }
            )
            FilterChip(
                selected = !book.useEmbeddings,
                enabled = idle,
                onClick = { book.setUseEmbeddingsSetting(false) },
                label = { Text("FTS5 only") }
            )
        }

        PrivateInput(
            value = questionText,
            hint = "Ask about this window (English, हिन्दी, or Hinglish)",
            enabled = idle,
            singleLine = true
        ) { questionText = it }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(
                enabled = idle && questionText.isNotBlank(),
                onClick = { book.askTimeWindow(questionText, oneShotLocal = false) }
            ) { Text("Ask window") }
            OutlinedButton(
                enabled = idle,
                onClick = { book.buildDailyDigest(oneShotLocal = false) }
            ) { Text("Daily digest") }
        }

        book.lastRecallFailure?.let { err ->
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(err.message, color = MaterialTheme.colorScheme.error)
                    Text(
                        "No silent fallback occurred. Your provider configuration was not changed.",
                        style = MaterialTheme.typography.bodySmall
                    )
                    if (err.canOfferExplicitLocalAction) {
                        OutlinedButton(
                            enabled = idle,
                            onClick = { book.askTimeWindow(book.lastQuestion.ifBlank { questionText }, oneShotLocal = true) }
                        ) { Text("Use on device (this question)") }
                    }
                }
            }
        }

        book.lastAnswer?.let { answer ->
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    EgressBadgePill(answer.egressBadge)
                    Text(
                        "Coverage: ${answer.coverage.bannerText()}",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary
                    )
                    if (answer.coverage.pendingChunkCount > 0) {
                        OutlinedButton(
                            enabled = idle,
                            onClick = { book.transcribeWindowPending(oneShotLocal = false) }
                        ) {
                            Text("Process ${answer.coverage.pendingChunkCount} pending chunk(s) now")
                        }
                    }
                    HorizontalDivider()
                    if (answer.abstained) {
                        Text(
                            answer.abstentionReason?.explanation
                                ?: "No matching evidence in the searched coverage.",
                            style = MaterialTheme.typography.bodyMedium
                        )
                    } else {
                        for ((idx, claim) in answer.claims.withIndex()) {
                            if (idx > 0) HorizontalDivider()
                            val kindTag = when (claim.kind) {
                                ClaimKind.USER_CORRECTION -> "Reviewed correction"
                                ClaimKind.UNKNOWN -> "Undecided / unknown"
                                ClaimKind.INFERENCE -> "Inference"
                                ClaimKind.CONFLICT -> "Conflicting passages"
                                ClaimKind.STATED_FACT -> "Stated"
                            }
                            Text("$kindTag • ${claim.text}", style = MaterialTheme.typography.bodyMedium)
                            val metaParts = buildList {
                                if (claim.statedDue != null) {
                                    val capDate = claim.citations.firstOrNull()?.capturedAtMs
                                        ?.let { DateFormat.getDateInstance().format(Date(it)) }
                                    add("Due wording: “${claim.statedDue}”" + (capDate?.let { " (captured $it)" } ?: ""))
                                }
                                add("Owner: ${claim.owner ?: "unstated"}")
                            }
                            Text(metaParts.joinToString(" • "), style = MaterialTheme.typography.labelSmall)
                            for (cit in claim.citations) {
                                Text(
                                    "“${cit.resolvedQuote}” · ${cit.provenance.name.replace('_', ' ')} · r${cit.span.revision}",
                                    style = MaterialTheme.typography.bodySmall
                                )
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    TextButton(
                                        enabled = idle,
                                        onClick = { book.openCitation(cit, playAudio = false) }
                                    ) { Text("Open passage") }
                                    val playMs = cit.playFromMs
                                    if (cit.audioAvailability == AudioAvailability.AVAILABLE && playMs != null) {
                                        OutlinedButton(
                                            enabled = idle,
                                            onClick = { book.openCitation(cit, playAudio = true) }
                                        ) { Text("Play ${formatOffsetShort(playMs)}") }
                                    } else if (cit.audioAvailability == AudioAvailability.EXPIRED) {
                                        Text("audio expired", style = MaterialTheme.typography.labelSmall)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        book.lastDigestFailure?.let { err ->
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(err.message, color = MaterialTheme.colorScheme.error)
                    if (err.canOfferExplicitLocalAction) {
                        OutlinedButton(
                            enabled = idle,
                            onClick = { book.buildDailyDigest(oneShotLocal = true) }
                        ) { Text("Build digest on device") }
                    }
                }
            }
        }

        book.dailyDigest?.let { digest ->
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text("Daily Digest • ${digest.localDay}", style = MaterialTheme.typography.titleMedium)
                        TextButton(onClick = book::clearDailyDigest) { Text("Close") }
                    }
                    EgressBadgePill(digest.egressBadge)
                    if (digest.isEmpty) {
                        Text("No grounded items captured on ${digest.localDay} (${digest.zoneId}).")
                    } else {
                        if (digest.recapClaims.isNotEmpty()) {
                            Text("Recap", style = MaterialTheme.typography.labelLarge)
                            for (item in digest.recapClaims) {
                                Text("• ${item.statement}", style = MaterialTheme.typography.bodySmall)
                                item.spans.firstOrNull()?.let { span ->
                                    TextButton(enabled = idle, onClick = { book.openSpan(span) }) {
                                        Text("Open cited passage (r${span.revision})")
                                    }
                                }
                            }
                        }
                        if (digest.commitments.isNotEmpty()) {
                            Text("Commitments", style = MaterialTheme.typography.labelLarge)
                            for (c in digest.commitments) {
                                val dueInfo = c.statedDue?.let { " • due “$it”" } ?: ""
                                Text(
                                    "• ${c.task} (owner: ${c.owner ?: "unstated"}$dueInfo)",
                                    style = MaterialTheme.typography.bodySmall
                                )
                                TextButton(enabled = idle, onClick = { book.openSpan(c.span) }) {
                                    Text("Open cited passage")
                                }
                            }
                        }
                        if (digest.unresolvedItems.isNotEmpty()) {
                            Text("Open / undecided", style = MaterialTheme.typography.labelLarge)
                            for (u in digest.unresolvedItems) {
                                Text("• ${u.statement}", style = MaterialTheme.typography.bodySmall)
                                u.spans.firstOrNull()?.let { span ->
                                    TextButton(enabled = idle, onClick = { book.openSpan(span) }) {
                                        Text("Open cited passage")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun EpisodeCardsSection(book: Notebook, source: Source, idle: Boolean) {
    if (source.segments.isEmpty()) return
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        HorizontalDivider()
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("Episode cards (${book.episodeCards.size})", style = MaterialTheme.typography.titleMedium)
            OutlinedButton(
                enabled = idle,
                onClick = { book.generateCardsForSelected(oneShotLocal = false) }
            ) { Text(if (book.episodeCards.isEmpty()) "Generate cards" else "Refresh cards") }
        }
        book.lastCardFailure?.let { err ->
            Text(err.message, color = MaterialTheme.colorScheme.error)
            if (err.canOfferExplicitLocalAction) {
                OutlinedButton(
                    enabled = idle,
                    onClick = { book.generateCardsForSelected(oneShotLocal = true) }
                ) { Text("Build cards on device") }
            }
        }
        for (card in book.episodeCards) {
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        "${card.localStartDay} • ${formatOffsetShort(card.startMs)}–${formatOffsetShort(card.endMs)} • r${card.revision}",
                        style = MaterialTheme.typography.labelLarge
                    )
                    EgressBadgePill(card.egressBadge)
                    if (card.topics.isNotEmpty()) {
                        Text("Topics: " + card.topics.joinToString(", ") { it.label }, style = MaterialTheme.typography.bodySmall)
                    }
                    for (kp in card.keyPoints.take(4)) {
                        Text("• ${kp.statement}", style = MaterialTheme.typography.bodySmall)
                        kp.spans.firstOrNull()?.let { sp ->
                            TextButton(
                                enabled = idle,
                                onClick = { book.openSpan(sp) }
                            ) { Text("Focus passage ${sp.segment.toString().take(8)}") }
                        }
                    }
                    for (comm in card.commitments) {
                        val due = comm.statedDue?.let { " • due “$it”" } ?: ""
                        Text(
                            "Commitment: ${comm.task} (owner: ${comm.owner ?: "unstated"}$due)",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                    for (num in card.numbersAndDates) {
                        Text("Number/date: ${num.expression}", style = MaterialTheme.typography.labelSmall)
                    }
                    for (oq in card.openQuestions) {
                        Text("Undecided: ${oq.statement}", style = MaterialTheme.typography.bodySmall)
                    }
                }
            }
        }
    }
}

@Composable
internal fun ProviderSettingsItems(
    book: Notebook,
    idle: Boolean,
    onBack: () -> Unit
) {
    val settings = book.providerSettings
    var apiKeyDraft by remember { mutableStateOf("") }
    var includeLockedAsrKey by remember(settings.allowLockedCloudAsr) {
        mutableStateOf(settings.allowLockedCloudAsr)
    }

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (!book.cloudBuildEnabled) {
            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("No-Egress Offline APK", style = MaterialTheme.typography.titleMedium)
                    Text(
                        "This build removes android.permission.INTERNET at manifest merge time. Offline Only is permanently locked ON; install the Cloud flavor APK if you want BYOK HTTPS cloud providers."
                    )
                }
            }
        }

        OutlinedCard(Modifier.fillMaxWidth()) {
            Row(
                Modifier.fillMaxWidth().padding(12.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(Modifier.weight(1f)) {
                    Text("Offline Only", style = MaterialTheme.typography.titleMedium)
                    Text(
                        "Blocks all network egress and cancels any in-flight cloud request immediately.",
                        style = MaterialTheme.typography.bodySmall
                    )
                }
                Switch(
                    checked = settings.offlineOnly,
                    enabled = idle && book.cloudBuildEnabled,
                    onCheckedChange = book::setOfflineOnly
                )
            }
        }

        OutlinedCard(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Android Keystore BYOK credential", style = MaterialTheme.typography.titleMedium)
                Text(
                    "Vault credential: ${if (book.hasVaultCloudKey) "Stored (unlocked-only Keystore)" else "Not set"}\n" +
                        "Locked Cloud ASR pending credential: ${if (book.hasPendingCloudAsrKey) "Stored (pending-class Keystore)" else "Not set"}",
                    style = MaterialTheme.typography.bodySmall
                )
                if (book.cloudBuildEnabled) {
                    PrivateInput(
                        value = apiKeyDraft,
                        hint = "Paste BYOK API key (never written to logs or backups)",
                        enabled = idle,
                        singleLine = true
                    ) { apiKeyDraft = it }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = settings.allowLockedCloudAsr,
                            enabled = idle,
                            onCheckedChange = { enabled ->
                                book.setAllowLockedCloudAsr(enabled)
                                includeLockedAsrKey = enabled
                            }
                        )
                        Text(
                            "Allow background Cloud ASR while phone is locked (uses dedicated pending-class key)",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(
                            enabled = idle && apiKeyDraft.isNotBlank(),
                            onClick = {
                                book.saveByokApiKey(apiKeyDraft, includeLockedPendingAsr = includeLockedAsrKey)
                                apiKeyDraft = ""
                            }
                        ) { Text("Seal key in Keystore") }
                        if (book.hasVaultCloudKey || book.hasPendingCloudAsrKey) {
                            TextButton(enabled = idle, onClick = book::clearByokApiKeys) {
                                Text("Remove keys", color = MaterialTheme.colorScheme.error)
                            }
                        }
                    }
                }
            }
        }

        for (cap in CapabilityKind.entries) {
            val selectedKind = settings.providerFor(cap)
            val cfg = settings.cloudConfigs[cap] ?: CloudEndpointConfig("", "", ProviderPreferences.DEFAULT_CREDENTIAL_ID)
            var endpointDraft by remember(cap, cfg.endpointUrl) { mutableStateOf(cfg.endpointUrl) }
            var modelDraft by remember(cap, cfg.modelId) { mutableStateOf(cfg.modelId) }

            OutlinedCard(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(cap.label, style = MaterialTheme.typography.titleMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        ProviderKind.entries.forEach { kind ->
                            FilterChip(
                                selected = selectedKind == kind,
                                enabled = idle && (kind == ProviderKind.LOCAL || book.cloudBuildEnabled),
                                onClick = { book.setCapabilityProvider(cap, kind) },
                                label = { Text(kind.label) }
                            )
                        }
                    }
                    if (selectedKind == ProviderKind.CLOUD && book.cloudBuildEnabled) {
                        PrivateInput(
                            value = endpointDraft,
                            hint = "HTTPS endpoint URL (https://...)",
                            enabled = idle,
                            singleLine = true
                        ) { endpointDraft = it }
                        PrivateInput(
                            value = modelDraft,
                            hint = "Model identifier (e.g. gpt-4o-mini or whisper-1)",
                            enabled = idle,
                            singleLine = true
                        ) { modelDraft = it }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(
                                enabled = idle,
                                onClick = { book.saveCloudEndpoint(cap, endpointDraft, modelDraft) }
                            ) { Text("Save endpoint") }
                            TextButton(
                                enabled = idle,
                                onClick = {
                                    book.saveCloudEndpoint(cap, endpointDraft, modelDraft)
                                    book.testProviderConnection(cap)
                                }
                            ) { Text("Test connection") }
                        }
                    }
                }
            }
        }

        TextButton(onClick = onBack) { Text("Back to notebook") }
    }
}
