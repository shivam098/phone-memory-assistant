package dev.phonememory

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.security.SecureRandom
import java.time.ZoneId
import java.util.UUID
import javax.crypto.spec.SecretKeySpec

class SpecFixturesTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private fun fixtureDir(): File {
        val candidates = listOf(
            File("../spec/fixtures"),
            File("spec/fixtures")
        )
        return candidates.firstOrNull { it.isDirectory }
            ?: error("Could not locate spec/fixtures directory from ${File(".").absolutePath}")
    }

    private fun readFixtureJson(name: String): JSONObject =
        JSONObject(File(fixtureDir(), name).readText(Charsets.UTF_8))

    private fun loadAcceptanceSources(): Triple<Long, ZoneId, Map<String, Source>> {
        val root = readFixtureJson("acceptance_fixtures.json")
        val evalNowMs = root.getLong("evaluationNowMs")
        val evalZone = ZoneId.of(root.getString("evaluationZone"))
        val sourcesArr = root.getJSONArray("sources")
        val map = linkedMapOf<String, Source>()

        for (i in 0 until sourcesArr.length()) {
            val sObj = sourcesArr.getJSONObject(i)
            val key = sObj.getString("key")
            val sourceId = UUID.fromString(sObj.getString("id"))
            val origin = Origin.valueOf(sObj.getString("origin"))
            val mode = CaptureMode.valueOf(sObj.getString("captureMode"))
            val createdAt = sObj.getLong("createdAtMs")
            val revision = sObj.getLong("revision")
            val sessionMs = sObj.getLong("sessionDurationMs")
            val speechMs = sObj.getLong("speechDurationMs")

            val segArr = sObj.getJSONArray("segments")
            val segments = List(segArr.length()) { idx ->
                val segObj = segArr.getJSONObject(idx)
                Segment(
                    id = UUID.fromString(segObj.getString("id")),
                    order = segObj.getLong("order"),
                    text = segObj.getString("text"),
                    provenance = Provenance.valueOf(segObj.getString("provenance")),
                    producer = segObj.getString("producer"),
                    startMs = segObj.getLong("startMs"),
                    endMs = segObj.getLong("endMs")
                )
            }

            val bmArr = sObj.getJSONArray("bookmarks")
            val bookmarks = List(bmArr.length()) { idx ->
                val bObj = bmArr.getJSONObject(idx)
                Bookmark(
                    id = UUID.fromString(bObj.getString("id")),
                    sourceId = sourceId,
                    atMs = bObj.getLong("atMs"),
                    sample = bObj.getLong("sample"),
                    createdAt = createdAt + bObj.getLong("atMs"),
                    note = bObj.getString("note")
                )
            }

            val retArr = sObj.getJSONArray("retainedAudio")
            val retained = List(retArr.length()) { idx ->
                val rObj = retArr.getJSONObject(idx)
                RetainedAudioChunk(
                    sequence = rObj.getLong("sequence"),
                    startMs = rObj.getLong("startMs"),
                    endMs = rObj.getLong("endMs"),
                    samples = rObj.getInt("samples"),
                    codec = rObj.getString("codec"),
                    bitrateBps = rObj.getInt("bitrateBps"),
                    capturedAtMs = rObj.getLong("capturedAtMs"),
                    retention = AudioRetentionKind.valueOf(rObj.getString("retention")),
                    expiresAtMs = if (rObj.isNull("expiresAtMs")) null else rObj.getLong("expiresAtMs"),
                    bytes = 4096L,
                    state = AudioAvailability.AVAILABLE
                )
            }

            val coverage = Coverage(
                phase = CapturePhase.STOPPED,
                sample = sessionMs * SAMPLE_RATE / 1000L,
                lastAt = createdAt + sessionMs,
                sequence = segments.size.toLong(),
                boundaries = listOf(Boundary(createdAt + sessionMs, sessionMs * SAMPLE_RATE / 1000L, EndReason.STOP)),
                speechSamples = speechMs * SAMPLE_RATE / 1000L,
                mode = mode,
                bufferPolicy = if (mode == CaptureMode.COMPANION) RollingBufferPolicy.HOURS_24 else RollingBufferPolicy.OFF
            )

            map[key] = Source(
                id = sourceId,
                createdAt = createdAt,
                origin = origin,
                revision = revision,
                segments = segments,
                coverage = coverage,
                bookmarks = bookmarks,
                retainedAudio = retained
            )
        }
        return Triple(evalNowMs, evalZone, map)
    }

    @Test
    fun acceptanceFixturesUnicodeSpansBookmarksAndAudioStates() {
        val root = readFixtureJson("acceptance_fixtures.json")
        val (evalNowMs, _, sources) = loadAcceptanceSources()
        val sourcesArr = root.getJSONArray("sources")

        for (i in 0 until sourcesArr.length()) {
            val sObj = sourcesArr.getJSONObject(i)
            val src = sources.getValue(sObj.getString("key"))

            val segArr = sObj.getJSONArray("segments")
            for (j in 0 until segArr.length()) {
                val segObj = segArr.getJSONObject(j)
                val segId = UUID.fromString(segObj.getString("id"))
                val seg = src.segments.single { it.id == segId }
                assertEquals(segObj.getInt("scalarCount"), seg.text.codePointCount(0, seg.text.length))

                val checks = segObj.getJSONArray("spanChecks")
                for (k in 0 until checks.length()) {
                    val chk = checks.getJSONObject(k)
                    val span = EvidenceSpan(src.id, src.revision, seg.id, chk.getInt("from"), chk.getInt("until"))
                    assertEquals(chk.getString("expectedQuote"), span.resolve(src))
                }
            }

            val bmArr = sObj.getJSONArray("bookmarks")
            for (j in 0 until bmArr.length()) {
                val bObj = bmArr.getJSONObject(j)
                val bm = src.bookmarks[j]
                assertEquals(bObj.getBoolean("isSpokenEvidence"), bm.isSpokenEvidence)
                assertFalse(bm.isSpokenEvidence)
                val nearest = src.nearestSegment(bm)
                assertNotNull(nearest)
                assertEquals(UUID.fromString(bObj.getString("expectedNearestSegmentId")), nearest!!.id)
            }

            val retArr = sObj.getJSONArray("retainedAudio")
            for (j in 0 until retArr.length()) {
                val rObj = retArr.getJSONObject(j)
                val expected = AudioAvailability.valueOf(rObj.getString("expectedAvailabilityAtEval"))
                assertEquals(expected, src.retainedAudio[j].availabilityAt(evalNowMs))
            }
        }
    }

    @Test
    fun crossScriptNormalizationEncryptedSqliteAndHybridRetrieval() {
        val vectors = readFixtureJson("cross_script_vectors.json")
        val groups = vectors.getJSONArray("equivalentTokenGroups")
        for (i in 0 until groups.length()) {
            val g = groups.getJSONArray(i)
            val firstKey = HinglishNormalizer.normalizeToken(g.getString(0))
            assertTrue(firstKey.isNotEmpty())
            for (j in 1 until g.length()) {
                val other = g.getString(j)
                assertEquals(
                    "Expected ${g.getString(0)} and $other to normalize identically",
                    firstKey,
                    HinglishNormalizer.normalizeToken(other)
                )
            }
        }

        val (_, _, sourcesMap) = loadAcceptanceSources()
        val allSources = sourcesMap.values.toList()
        val byId = allSources.associateBy { it.id }

        val vaultKeyBytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val vaultKey = SecretKeySpec(vaultKeyBytes, "AES")
        val encIndexFile = File(tmp.newFolder("idx"), "memory.index.enc")

        val backend = JdbcEncryptedSqliteBackend(encIndexFile) { vaultKey }
        val index = MemoryIndex(backend) { CrossScriptFeatureEmbedder() }
        index.open()
        index.syncSources(allSources)

        assertTrue(encIndexFile.isFile)
        val cipherDiskText = encIndexFile.readBytes().toString(Charsets.ISO_8859_1)
        assertFalse("Index file must never contain plaintext Hindi or English passages", cipherDiskText.contains("drawer two"))
        assertFalse("Index file must never contain bookmark notes", cipherDiskText.contains("Friday item"))

        val queries = vectors.getJSONArray("retrievalQueries")
        for (i in 0 until queries.length()) {
            val qObj = queries.getJSONObject(i)
            val query = qObj.getString("query")
            val expectedTop = UUID.fromString(qObj.getString("expectedTopSegmentId"))

            val ftsHits = index.search(query, byId, RecallSearchOptions(useEmbeddings = false, limit = 5))
            assertTrue("FTS-only must retrieve $expectedTop for '$query'", ftsHits.isNotEmpty())
            assertEquals("FTS-only top hit mismatch for '$query'", expectedTop, ftsHits.first().segmentId)

            val hybridHits = index.search(query, byId, RecallSearchOptions(useEmbeddings = true, limit = 5))
            assertTrue("Hybrid RRF must retrieve $expectedTop for '$query'", hybridHits.isNotEmpty())
            assertEquals("Hybrid RRF top hit mismatch for '$query'", expectedTop, hybridHits.first().segmentId)
        }

        // Verify bookmark note ("Friday item") is never indexed as spoken Layer 0 evidence.
        val bmHits = index.search("Friday item", byId, RecallSearchOptions(useEmbeddings = false))
        assertFalse(bmHits.any { it.segmentId.toString().endsWith("1199") })

        // Lock closes in-memory SQLite; reopen reloads from encrypted snapshot.
        index.lock()
        assertFalse(index.isOpen)
        val reloadedHits = index.search("neela dibba", byId, RecallSearchOptions(useEmbeddings = true))
        assertEquals(UUID.fromString("11111111-1111-4111-8111-111111111101"), reloadedHits.first().segmentId)
        index.close()
    }

    @Test
    fun timeWindowResolutionMidnightEpisodeAndCoverageVectors() {
        val root = readFixtureJson("time_windows_and_coverage.json")
        val wArr = root.getJSONArray("windowVectors")
        for (i in 0 until wArr.length()) {
            val w = wArr.getJSONObject(i)
            val spec = TimeWindowSpec(
                kind = TimeWindowKind.valueOf(w.getString("kind")),
                zoneId = ZoneId.of(w.getString("zoneId"))
            )
            val resolved = spec.resolve(w.getLong("nowMs"))
            assertEquals(w.getString("id"), w.getLong("expectedStartMs"), resolved.startMs)
            assertEquals(w.getString("id"), w.getLong("expectedEndMs"), resolved.endMs)
        }

        // Midnight-crossing Companion episode check
        val mid = root.getJSONObject("midnightCrossingEpisodeVector")
        val zone = ZoneId.of(mid.getString("zoneId"))
        val srcId = UUID.fromString(mid.getString("sourceId"))
        val sessionStart = mid.getLong("sessionStartMs")
        val segArr = mid.getJSONArray("segments")
        val segs = List(segArr.length()) { i ->
            val o = segArr.getJSONObject(i)
            Segment(
                id = UUID.fromString(o.getString("id")),
                order = o.getLong("order"),
                text = o.getString("text"),
                provenance = Provenance.LOCAL_ASR,
                startMs = o.getLong("startMs"),
                endMs = o.getLong("endMs")
            )
        }
        val midnightSource = Source(
            id = srcId,
            createdAt = sessionStart,
            origin = Origin.LISTENING,
            revision = 1L,
            segments = segs,
            coverage = Coverage(
                phase = CapturePhase.STOPPED,
                sample = 250_000L * SAMPLE_RATE / 1000L,
                lastAt = sessionStart + 250_000L,
                sequence = 2L,
                speechSamples = 30_000L * SAMPLE_RATE / 1000L,
                mode = CaptureMode.COMPANION
            )
        )
        val episodes = deriveEpisodes(midnightSource, zone, DEFAULT_EPISODE_GAP_MS)
        assertEquals("Less than 5m gap stays one Companion episode across midnight", 1, episodes.size)
        assertEquals(mid.getString("expectedEpisodeStartLocalDay"), episodes.single().localStartDay)

        for (i in 0 until segArr.length()) {
            val expectedDay = segArr.getJSONObject(i).getString("expectedEvidenceLocalDay")
            assertEquals(expectedDay, LayerValidation.segmentLocalDay(midnightSource, segs[i], zone))
        }

        val localProvider = LocalMemoryProvider()
        val nextDayDigest = (localProvider.buildDailyDigest("2026-03-06", zone, listOf(midnightSource)) as ProviderOutcome.Success).value
        assertEquals(1, nextDayDigest.commitments.size)
        assertEquals(segs[1].id, nextDayDigest.commitments.single().span.segment)
        assertNull(nextDayDigest.commitments.single().owner)

        // Coverage ledger arithmetic check + invariance under audio expiry
        val (_, evalZone, acceptance) = loadAcceptanceSources()
        val covVec = root.getJSONObject("coverageVector")
        val fieldKit = acceptance.getValue("field_kit")
        val demoWeek = acceptance.getValue("demo_week")
        val demoWithGap = demoWeek.copy(
            coverage = demoWeek.coverage!!.copy(
                boundaries = listOf(
                    Boundary(
                        at = demoWeek.createdAt + 60_000L,
                        sample = 60_000L * SAMPLE_RATE / 1000L,
                        reason = EndReason.PAUSE,
                        resumedAt = demoWeek.createdAt + 90_000L
                    ),
                    Boundary(
                        at = demoWeek.createdAt + 398_000L,
                        sample = 368_000L * SAMPLE_RATE / 1000L,
                        reason = EndReason.STOP
                    )
                )
            )
        )
        val queuedToday = Queued(
            source = UUID.randomUUID(),
            sequence = 1L,
            start = 0L,
            end = 35L * SAMPLE_RATE,
            samples = 35 * SAMPLE_RATE,
            at = 1772796600000L,
            bytes = 28_000L
        )
        val win7d = TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone).resolve(1772798400000L)
        val covBeforeDelete = CoverageCalculator.compute(win7d, listOf(fieldKit, demoWithGap), listOf(queuedToday))
        assertEquals(covVec.getLong("transcribedSpeechMs"), covBeforeDelete.transcribedSpeechMs)
        assertEquals(covVec.getLong("pendingSpeechMs"), covBeforeDelete.pendingSpeechMs)
        assertEquals(covVec.getLong("gatedSilenceMs"), covBeforeDelete.gatedSilenceMs)
        assertEquals(covVec.getLong("interruptedGapMs"), covBeforeDelete.interruptedGapMs)

        val fieldKitAudioDeleted = fieldKit.copy(
            retainedAudio = fieldKit.retainedAudio.map { it.copy(state = AudioAvailability.DELETED, bytes = 0L) }
        )
        val covAfterDelete = CoverageCalculator.compute(win7d, listOf(fieldKitAudioDeleted, demoWithGap), listOf(queuedToday))
        assertEquals(covBeforeDelete.transcribedSpeechMs, covAfterDelete.transcribedSpeechMs)
    }

    @Test
    fun episodesCardsQaCorrectionAndForgetConformance() {
        val root = readFixtureJson("episodes_cards_and_qa.json")
        val (evalNowMs, evalZone, acceptance) = loadAcceptanceSources()

        // 1. Episode vectors
        val epArr = root.getJSONArray("episodeVectors")
        for (i in 0 until epArr.length()) {
            val ev = epArr.getJSONObject(i)
            val src = acceptance.getValue(ev.getString("sourceKey"))
            val eps = deriveEpisodes(src, evalZone, ev.getLong("quietGapThresholdMs"))
            assertEquals(ev.getInt("expectedEpisodeCount"), eps.size)
            val counts = ev.getJSONArray("expectedSegmentCounts")
            for (j in 0 until counts.length()) {
                assertEquals(counts.getInt(j), eps[j].segmentIds.size)
            }
            if (ev.has("expectedStartReasons")) {
                val sr = ev.getJSONArray("expectedStartReasons")
                val er = ev.getJSONArray("expectedEndReasons")
                for (j in 0 until eps.size) {
                    assertEquals(EpisodeBoundaryReason.valueOf(sr.getString(j)), eps[j].startReason)
                    assertEquals(EpisodeBoundaryReason.valueOf(er.getString(j)), eps[j].endReason)
                }
            }
        }

        // 2. Question routing vectors
        val routeArr = root.getJSONArray("questionRoutingVectors")
        for (i in 0 until routeArr.length()) {
            val rv = routeArr.getJSONObject(i)
            assertEquals(
                rv.getString("question"),
                QueryRoute.valueOf(rv.getString("expectedRoute")),
                QuestionRouter.route(rv.getString("question"))
            )
        }

        // 3. Q&A conformance checks
        val index = MemoryIndex(JdbcEncryptedSqliteBackend()) { CrossScriptFeatureEmbedder() }
        val local = LocalMemoryProvider()
        val creds = InMemoryCredentialStore()
        var settings = ProviderSettings(offlineOnly = true)
        val cloud = CloudMemoryProvider(creds, HttpsCloudTransport()) { settings.offlineOnly }
        val coordinator = RecallCoordinator(index, local, cloud, settings)
        val liveSources = acceptance.values.toMutableList()
        index.syncSources(liveSources)

        val qaArr = root.getJSONArray("qaConformanceChecks")
        for (i in 0 until qaArr.length()) {
            val qc = qaArr.getJSONObject(i)
            val spec = TimeWindowSpec(TimeWindowKind.valueOf(qc.getString("window")), evalZone)
            val outcome = coordinator.ask(qc.getString("question"), spec, liveSources, emptyList(), evalNowMs)
            assertTrue(outcome is ProviderOutcome.Success)
            val ans = (outcome as ProviderOutcome.Success).value
            assertEquals(EgressBadges.OFFLINE, ans.egressBadge)

            if (qc.optBoolean("expectedAbstain", false)) {
                assertTrue(ans.abstained)
                assertEquals(AbstentionReason.valueOf(qc.getString("expectedReason")), ans.abstentionReason)
            } else {
                assertFalse("Expected non-abstained answer for ${qc.getString("id")}", ans.abstained)
                val expectedSeg = UUID.fromString(qc.getString("expectedCitedSegmentId"))
                val allCitations = ans.claims.flatMap { it.citations }
                val matchingCit = allCitations.firstOrNull { it.span.segment == expectedSeg }
                assertNotNull("Expected citation to $expectedSeg", matchingCit)
                assertEquals(
                    AudioAvailability.valueOf(qc.getString("expectedAudioState")),
                    matchingCit!!.audioAvailability
                )
                if (qc.has("expectedOwner") && qc.isNull("expectedOwner")) {
                    assertTrue(ans.claims.all { it.owner == null })
                }
                if (qc.has("expectedStatedDue")) {
                    assertTrue(ans.claims.any { it.statedDue == qc.getString("expectedStatedDue") })
                }
                if (qc.optBoolean("mustNotInventTime", false)) {
                    assertTrue("Must surface undecided time claim", ans.claims.any { it.kind == ClaimKind.UNKNOWN })
                }
            }
        }

        // 4. Correction invalidates r1 citation/card/digest and surfaces USER_CORRECTED at r2
        val cf = root.getJSONObject("correctionAndForgetVectors")
        val fieldKit = acceptance.getValue(cf.getString("targetSourceKey"))
        val targetSegId = UUID.fromString(cf.getString("targetSegmentId"))
        val oldCards = coordinator.ensureEpisodeCards(fieldKit, evalZone)
        assertEquals(1, oldCards.size)
        val oldAnswer = (coordinator.ask(
            "Spare cable कहाँ है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            liveSources,
            emptyList(),
            evalNowMs
        ) as ProviderOutcome.Success).value
        val oldSpan = oldAnswer.claims.first().citations.first().span
        assertEquals(1L, oldSpan.revision)

        val correctedFieldKit = fieldKit.copy(
            revision = cf.getLong("newRevision"),
            segments = fieldKit.segments.map { seg ->
                if (seg.id == targetSegId) {
                    seg.copy(
                        text = cf.getString("correctedText"),
                        provenance = Provenance.valueOf(cf.getString("expectedNewProvenance"))
                    )
                } else seg
            }
        )
        assertNull("Old r1 citation must no longer resolve against r2", oldSpan.resolve(correctedFieldKit))
        assertNull("Old r1 EpisodeCard must invalidate against r2", LayerValidation.validateEpisodeCard(oldCards.single(), deriveEpisodes(correctedFieldKit, evalZone).single(), correctedFieldKit))

        liveSources.removeIf { it.id == fieldKit.id }
        liveSources.add(correctedFieldKit)
        index.syncSource(correctedFieldKit)

        val newAnswer = (coordinator.ask(
            "Spare cable कहाँ है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            liveSources,
            emptyList(),
            evalNowMs
        ) as ProviderOutcome.Success).value
        assertFalse(newAnswer.abstained)
        assertEquals(ClaimKind.USER_CORRECTION, newAnswer.claims.first().kind)
        assertTrue(newAnswer.claims.first().text.contains("drawer three"))
        assertEquals(2L, newAnswer.claims.first().citations.first().span.revision)

        // 5. Forget removes all Field kit traces and Journal ForgetMarker blocks duplicate re-import
        index.removeSource(correctedFieldKit.id)
        liveSources.removeIf { it.id == correctedFieldKit.id }
        val afterForgetSearch = index.search("drawer three", liveSources.associateBy { it.id })
        assertTrue(afterForgetSearch.isEmpty())

        val recapAfterForget = (coordinator.ask(
            "Summarize my last 7 days",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            liveSources,
            emptyList(),
            evalNowMs
        ) as ProviderOutcome.Success).value
        assertFalse(recapAfterForget.claims.any { c -> c.citations.any { it.span.source == fieldKit.id } })

        // Typed notes & imports alone also support weekly recap
        val typedNote = Source(UUID.randomUUID(), evalNowMs - 3600_000L, Origin.NOTE, "Check battery harness voltage.")
        index.syncSource(typedNote)
        val noteOnlyRecap = (coordinator.ask(
            "Summarize my last 7 days",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            listOf(typedNote),
            emptyList(),
            evalNowMs
        ) as ProviderOutcome.Success).value
        assertFalse(noteOnlyRecap.abstained)
        assertEquals(typedNote.id, noteOnlyRecap.claims.single().citations.single().span.source)

        // Journal ForgetMarker anti-resurrection check
        val mKey = SecretKeySpec(ByteArray(32).also { SecureRandom().nextBytes(it) }, "AES")
        val cKey = SecretKeySpec(ByteArray(32).also { SecureRandom().nextBytes(it) }, "AES")
        val journalDir = tmp.newFolder("journal-forget")
        val journal = Journal(journalDir, { mKey }, { cKey }, {})
        journal.open(nowMs = evalNowMs)
        val sampleImportBytes = cf.getString("duplicateImportSampleUtf8").toByteArray(Charsets.UTF_8)
        val imported = journal.importBytes(sampleImportBytes, allowForgottenReimport = false, nowMs = evalNowMs)
        journal.forget(imported.id, nowMs = evalNowMs + 1000L)

        // Verify forget.markers on disk contains no plaintext from the imported file
        val markerFileBytes = File(journalDir, "forget.markers").readBytes().toString(Charsets.ISO_8859_1)
        assertFalse(markerFileBytes.contains("voltage rail"))

        try {
            journal.importBytes(sampleImportBytes, allowForgottenReimport = false, nowMs = evalNowMs + 2000L)
            fail("Re-importing identical bytes of a forgotten file must be blocked by default")
        } catch (expected: ForgottenImportException) {
            assertTrue(expected.explanation.contains("forgotten import"))
        }
        val overridden = journal.importBytes(sampleImportBytes, allowForgottenReimport = true, nowMs = evalNowMs + 3000L)
        assertEquals(Origin.IMPORT, overridden.origin)
        index.close()
    }

    @Test
    fun providerPayloadMinimizationOfflineOnlyAndZeroSilentFallback() {
        val rulesRoot = readFixtureJson("provider_payload_and_egress.json")
        val (_, evalZone, acceptance) = loadAcceptanceSources()
        val fieldKit = acceptance.getValue("field_kit")
        val demoWeek = acceptance.getValue("demo_week")
        val allSources = listOf(fieldKit, demoWeek)
        val evalNowMs = 1772798400000L

        // 1. Verify strict payload allowlists & forbidden substrings across all 4 cloud request kinds
        val rules = rulesRoot.getJSONArray("cloudPayloadRules")
        for (i in 0 until rules.length()) {
            val r = rules.getJSONObject(i)
            val kind = CloudRequestKind.valueOf(r.getString("requestKind"))
            val allowedTop = (0 until r.getJSONArray("allowedTopLevelFields").length())
                .map { r.getJSONArray("allowedTopLevelFields").getString(it) }.toSet()

            val payloadStr = when (kind) {
                CloudRequestKind.QUESTION ->
                    CloudPayloadBuilder.forQuestion("Demo कब है?", listOf(demoWeek to demoWeek.segments.first())).jsonBody
                CloudRequestKind.EPISODE_CARD ->
                    CloudPayloadBuilder.forEpisodeCard(fieldKit.segments.map { fieldKit to it }).jsonBody
                CloudRequestKind.DAILY_DIGEST ->
                    CloudPayloadBuilder.forDailyDigest("2026-03-06", fieldKit.segments.map { fieldKit to it }).jsonBody
                CloudRequestKind.CLOUD_ASR ->
                    CloudPayloadBuilder.forCloudAsrMetadata("flac", SAMPLE_RATE, 12L)
            }

            val parsed = JSONObject(payloadStr)
            assertEquals("Top-level keys mismatch for $kind", allowedTop, parsed.keySet())
            if (parsed.has("snippets")) {
                val allowedSnip = (0 until r.getJSONArray("allowedSnippetFields").length())
                    .map { r.getJSONArray("allowedSnippetFields").getString(it) }.toSet()
                val snips = parsed.getJSONArray("snippets")
                for (j in 0 until snips.length()) {
                    assertEquals(allowedSnip, snips.getJSONObject(j).keySet())
                }
            }
            val forbidden = r.getJSONArray("forbiddenSubstrings")
            for (j in 0 until forbidden.length()) {
                val sub = forbidden.getString(j)
                assertFalse("Cloud payload for $kind must never contain '$sub'", payloadStr.contains(sub))
            }
        }

        // 2. Verify Offline Only blocks Cloud Q&A, Cloud ASR, and connection tests with zero network requests
        val loggedRequests = mutableListOf<CloudHttpRequest>()
        var failNetwork = false
        var toggleOfflineDuringSend: (() -> Unit)? = null
        val fakeTransport = object : CloudTransport {
            override fun send(request: CloudHttpRequest, apiKey: CharArray, shouldAbort: () -> Boolean): String {
                toggleOfflineDuringSend?.invoke()
                if (shouldAbort()) throw InterruptedException("Offline Only toggled mid-flight")
                loggedRequests.add(request)
                if (failNetwork) throw IOException("Simulated network disconnect")
                return JSONObject()
                    .put(
                        "claims",
                        org.json.JSONArray().put(
                            JSONObject()
                                .put("kind", "STATED_FACT")
                                .put("text", "Demo is on Monday.")
                                .put("snippetIds", org.json.JSONArray().put("S1"))
                                .put("owner", JSONObject.NULL)
                                .put("statedDue", "Monday")
                        )
                    )
                    .toString()
            }

            override fun cancelInFlight() {}
        }

        val creds = InMemoryCredentialStore()
        val endpoint = CloudEndpointConfig("https://api.example.test/v1/chat", "test-model-1", "cred-1")
        creds.putApiKey("cred-1", CredentialClass.VAULT_CLOUD, "sk-test-secret".toCharArray())

        val index = MemoryIndex(JdbcEncryptedSqliteBackend()) { CrossScriptFeatureEmbedder() }
        index.syncSources(allSources)

        var localCalls = 0
        val local = LocalMemoryProvider(localModelReady = {
            localCalls++
            true
        })
        var settings = ProviderSettings(
            offlineOnly = true,
            selections = mapOf(
                CapabilityKind.SPEECH_ASR to ProviderKind.CLOUD,
                CapabilityKind.EPISODE_AND_DIGEST to ProviderKind.CLOUD,
                CapabilityKind.QUESTION_ANSWERING to ProviderKind.CLOUD
            ),
            cloudConfigs = mapOf(
                CapabilityKind.SPEECH_ASR to endpoint,
                CapabilityKind.QUESTION_ANSWERING to endpoint
            )
        )
        val cloud = CloudMemoryProvider(creds, fakeTransport) { settings.offlineOnly }
        val coordinator = RecallCoordinator(index, local, cloud, settings)

        val blockedOutcome = coordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs
        )
        assertTrue(blockedOutcome is ProviderOutcome.Failure)
        assertEquals(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, (blockedOutcome as ProviderOutcome.Failure).error.code)
        assertEquals("Offline Only must send zero network requests", 0, loggedRequests.size)
        assertEquals("Blocked cloud call must not silently run LocalProvider", 0, localCalls)

        val blockedConn = cloud.testConnection(endpoint)
        assertEquals(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, (blockedConn as ProviderOutcome.Failure).error.code)

        // 3. Switch Offline Only off -> verify cloud call logs exact snippet count matching badge & verifies citations
        settings = settings.copy(offlineOnly = false)
        coordinator.updateSettings(settings)
        val cloudSuccess = coordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs
        )
        assertTrue(cloudSuccess is ProviderOutcome.Success)
        val cloudAns = (cloudSuccess as ProviderOutcome.Success).value
        assertEquals(1, loggedRequests.size)
        val loggedSnippets = JSONObject(loggedRequests.single().jsonPayload).getJSONArray("snippets").length()
        assertEquals(EgressBadges.cloudSnippets(loggedSnippets, endpoint.destinationLabel), cloudAns.egressBadge)
        assertEquals(demoWeek.segments.first().id, cloudAns.claims.single().citations.single().span.segment)

        // 4. Disconnect network -> expect error + explicit "Use on device" offer, zero automatic local execution, setting unchanged
        failNetwork = true
        localCalls = 0
        val netFail = coordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs
        )
        assertTrue(netFail is ProviderOutcome.Failure)
        val err = (netFail as ProviderOutcome.Failure).error
        assertEquals(ProviderErrorCode.NETWORK_OR_HTTP_ERROR, err.code)
        assertTrue(err.canOfferExplicitLocalAction)
        assertEquals("Cloud failure must never auto-run LocalProvider", 0, localCalls)
        assertEquals(ProviderKind.CLOUD, coordinator.currentSettings().providerFor(CapabilityKind.QUESTION_ANSWERING))

        // Explicit user tap on "Use on device" runs one-shot local without changing saved provider setting
        val explicitLocal = coordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs,
            oneShotProviderOverride = ProviderKind.LOCAL
        )
        assertTrue(explicitLocal is ProviderOutcome.Success)
        assertEquals(EgressBadges.OFFLINE, (explicitLocal as ProviderOutcome.Success).value.egressBadge)
        assertEquals(ProviderKind.CLOUD, coordinator.currentSettings().providerFor(CapabilityKind.QUESTION_ANSWERING))

        // 5. Locked Cloud ASR refuses vault credentials and requires explicit pending-class credential
        failNetwork = false
        val lockedDenied = cloud.transcribeAudio(
            config = endpoint,
            audioBytes = ByteArray(320),
            codec = "flac",
            durationSeconds = 5L,
            deviceUnlocked = false,
            allowLockedPendingAsr = false
        )
        assertEquals(ProviderErrorCode.LOCKED_VAULT_CREDENTIAL_FORBIDDEN, (lockedDenied as ProviderOutcome.Failure).error.code)

        val lockedMissingPendingKey = cloud.transcribeAudio(
            config = endpoint,
            audioBytes = ByteArray(320),
            codec = "flac",
            durationSeconds = 5L,
            deviceUnlocked = false,
            allowLockedPendingAsr = true
        )
        assertEquals(ProviderErrorCode.MISSING_CREDENTIAL, (lockedMissingPendingKey as ProviderOutcome.Failure).error.code)

        // 6. Mid-flight Offline Only toggle aborts in-progress upload
        toggleOfflineDuringSend = {
            settings = settings.copy(offlineOnly = true)
            coordinator.updateSettings(settings)
        }
        val abortedMidFlight = coordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs
        )
        assertEquals(ProviderErrorCode.BLOCKED_BY_OFFLINE_ONLY, (abortedMidFlight as ProviderOutcome.Failure).error.code)

        // 7. Missing local model fails with setup message and makes zero network requests
        val countBeforeLocalMissing = loggedRequests.size
        val missingLocal = LocalMemoryProvider(localModelReady = { false })
        val missingCoordinator = RecallCoordinator(
            index,
            missingLocal,
            cloud,
            ProviderSettings(offlineOnly = false)
        )
        val localMissingRes = missingCoordinator.ask(
            "Demo कब है?",
            TimeWindowSpec(TimeWindowKind.LAST_7_DAYS, evalZone),
            allSources,
            emptyList(),
            evalNowMs
        )
        assertEquals(ProviderErrorCode.LOCAL_MODEL_UNAVAILABLE, (localMissingRes as ProviderOutcome.Failure).error.code)
        assertEquals(countBeforeLocalMissing, loggedRequests.size)
        index.close()
    }
}
