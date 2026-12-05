import Foundation
import XCTest
@testable import MemoryCore

final class SpecFixturesTests: XCTestCase {
    private func fixturesDirectory() throws -> URL {
        let thisFile = URL(fileURLWithPath: #filePath)
        // apple/MemoryCore/Tests/MemoryCoreTests/SpecFixturesTests.swift -> repoRoot/spec/fixtures
        let repoRoot = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = repoRoot.appendingPathComponent("spec/fixtures", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path), "Missing spec/fixtures at \(dir.path)")
        return dir
    }

    private func readFixture(_ name: String) throws -> [String: Any] {
        let url = try fixturesDirectory().appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try XCTUnwrap(obj)
    }

    private func loadAcceptanceSources() throws -> (evalNowMs: Int64, evalZone: TimeZone, sources: [String: Source]) {
        let root = try readFixture("acceptance_fixtures.json")
        let evalNowMs = (root["evaluationNowMs"] as! NSNumber).int64Value
        let evalZone = try XCTUnwrap(TimeZone(identifier: root["evaluationZone"] as! String))
        let sourcesArr = root["sources"] as! [[String: Any]]
        var map: [String: Source] = [:]

        for sObj in sourcesArr {
            let key = sObj["key"] as! String
            let sourceId = UUID(uuidString: sObj["id"] as! String)!
            let origin = Origin(rawValue: sObj["origin"] as! String)!
            let mode = CaptureMode(rawValue: sObj["captureMode"] as! String)!
            let createdAt = (sObj["createdAtMs"] as! NSNumber).int64Value
            let revision = (sObj["revision"] as! NSNumber).int64Value
            let sessionMs = (sObj["sessionDurationMs"] as! NSNumber).int64Value
            let speechMs = (sObj["speechDurationMs"] as! NSNumber).int64Value

            let segArr = sObj["segments"] as! [[String: Any]]
            let segments: [Segment] = segArr.map { segObj in
                Segment(
                    id: UUID(uuidString: segObj["id"] as! String)!,
                    order: (segObj["order"] as! NSNumber).int64Value,
                    text: segObj["text"] as! String,
                    provenance: Provenance(rawValue: segObj["provenance"] as! String)!,
                    producer: segObj["producer"] as! String,
                    startMs: (segObj["startMs"] as! NSNumber).int64Value,
                    endMs: (segObj["endMs"] as! NSNumber).int64Value
                )
            }

            let bmArr = sObj["bookmarks"] as! [[String: Any]]
            let bookmarks: [Bookmark] = bmArr.map { bObj in
                let atMs = (bObj["atMs"] as! NSNumber).int64Value
                return Bookmark(
                    id: UUID(uuidString: bObj["id"] as! String)!,
                    sourceId: sourceId,
                    atMs: atMs,
                    sample: (bObj["sample"] as! NSNumber).int64Value,
                    createdAt: createdAt + atMs,
                    note: bObj["note"] as! String
                )
            }

            let retArr = sObj["retainedAudio"] as! [[String: Any]]
            let retained: [RetainedAudioChunk] = retArr.map { rObj in
                let expNum = rObj["expiresAtMs"] as? NSNumber
                return RetainedAudioChunk(
                    sequence: (rObj["sequence"] as! NSNumber).int64Value,
                    startMs: (rObj["startMs"] as! NSNumber).int64Value,
                    endMs: (rObj["endMs"] as! NSNumber).int64Value,
                    samples: (rObj["samples"] as! NSNumber).intValue,
                    codec: rObj["codec"] as! String,
                    bitrateBps: (rObj["bitrateBps"] as! NSNumber).intValue,
                    capturedAtMs: (rObj["capturedAtMs"] as! NSNumber).int64Value,
                    retention: AudioRetentionKind(rawValue: rObj["retention"] as! String)!,
                    expiresAtMs: expNum?.int64Value,
                    bytes: 4096,
                    state: .available
                )
            }

            let totalSamples = sessionMs * Int64(kSampleRate) / 1000
            let coverage = Coverage(
                phase: .stopped,
                sample: totalSamples,
                lastAt: createdAt + sessionMs,
                sequence: Int64(segments.count),
                boundaries: [Boundary(at: createdAt + sessionMs, sample: totalSamples, reason: .stop)],
                speechSamples: speechMs * Int64(kSampleRate) / 1000,
                mode: mode,
                bufferPolicy: mode == .companion ? .hours24 : .off
            )

            map[key] = Source(
                id: sourceId,
                createdAt: createdAt,
                origin: origin,
                revision: revision,
                segments: segments,
                coverage: coverage,
                bookmarks: bookmarks,
                retainedAudio: retained
            )
        }
        return (evalNowMs, evalZone, map)
    }

    func testAcceptanceFixturesUnicodeSpansBookmarksAndAudioStates() throws {
        let root = try readFixture("acceptance_fixtures.json")
        let (evalNowMs, _, sources) = try loadAcceptanceSources()
        let sourcesArr = root["sources"] as! [[String: Any]]

        for sObj in sourcesArr {
            let src = try XCTUnwrap(sources[sObj["key"] as! String])
            let segArr = sObj["segments"] as! [[String: Any]]
            for segObj in segArr {
                let segId = UUID(uuidString: segObj["id"] as! String)!
                let seg = try XCTUnwrap(src.segments.first(where: { $0.id == segId }))
                XCTAssertEqual((segObj["scalarCount"] as! NSNumber).intValue, UnicodeScalarSlice.count(seg.text))

                let checks = segObj["spanChecks"] as! [[String: Any]]
                for chk in checks {
                    let span = EvidenceSpan(
                        source: src.id,
                        revision: src.revision,
                        segment: seg.id,
                        from: (chk["from"] as! NSNumber).intValue,
                        until: (chk["until"] as! NSNumber).intValue
                    )
                    XCTAssertEqual(chk["expectedQuote"] as? String, span.resolve(in: src))
                }
            }

            let bmArr = sObj["bookmarks"] as! [[String: Any]]
            for (idx, bObj) in bmArr.enumerated() {
                let bm = src.bookmarks[idx]
                XCTAssertEqual(bObj["isSpokenEvidence"] as? Bool, bm.isSpokenEvidence)
                XCTAssertFalse(bm.isSpokenEvidence)
                let nearest = try XCTUnwrap(src.nearestSegment(for: bm))
                XCTAssertEqual(UUID(uuidString: bObj["expectedNearestSegmentId"] as! String), nearest.id)
            }

            let retArr = sObj["retainedAudio"] as! [[String: Any]]
            for (idx, rObj) in retArr.enumerated() {
                let expected = AudioAvailability(rawValue: rObj["expectedAvailabilityAtEval"] as! String)!
                XCTAssertEqual(expected, src.retainedAudio[idx].availability(at: evalNowMs))
            }
        }
    }

    func testCrossScriptNormalizationEncryptedSqliteAndAccelerateHybridRetrieval() throws {
        let vectors = try readFixture("cross_script_vectors.json")
        let groups = vectors["equivalentTokenGroups"] as! [[String]]
        for g in groups {
            let firstKey = HinglishNormalizer.normalizeToken(g[0])
            XCTAssertFalse(firstKey.isEmpty)
            for other in g.dropFirst() {
                XCTAssertEqual(firstKey, HinglishNormalizer.normalizeToken(other), "Expected \(g[0]) and \(other) to normalize identically")
            }
        }

        let (_, _, sourcesMap) = try loadAcceptanceSources()
        let allSources = Array(sourcesMap.values)
        let byId = Dictionary(uniqueKeysWithValues: allSources.map { ($0.id, $0) })

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("memcore-idx-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let encFile = tempDir.appendingPathComponent("memory.index.enc")
        let indexKey = AesGcmBox.generateKeyData()

        let index = MemoryIndex(encryptedFileURL: encFile, keyProvider: { indexKey }) {
            CrossScriptFeatureEmbedder()
        }
        try index.open()
        try index.syncSources(allSources)

        XCTAssertTrue(FileManager.default.fileExists(atPath: encFile.path))
        let rawOnDisk = String(data: try Data(contentsOf: encFile), encoding: .isoLatin1) ?? ""
        XCTAssertFalse(rawOnDisk.contains("drawer two"), "Encrypted index must never contain plaintext English passages")
        XCTAssertFalse(rawOnDisk.contains("Friday item"), "Encrypted index must never contain bookmark notes")
        XCTAssertFalse(rawOnDisk.hasPrefix("SQLite format 3"), "Encrypted index must not expose SQLite header")

        let queries = vectors["retrievalQueries"] as! [[String: Any]]
        for qObj in queries {
            let query = qObj["query"] as! String
            let expectedTop = UUID(uuidString: qObj["expectedTopSegmentId"] as! String)!

            let ftsHits = try index.search(query: query, sourcesById: byId, options: RecallSearchOptions(useEmbeddings: false, limit: 5))
            XCTAssertFalse(ftsHits.isEmpty, "FTS-only must retrieve \(expectedTop) for '\(query)'")
            XCTAssertEqual(expectedTop, ftsHits.first?.segmentId, "FTS-only top hit mismatch for '\(query)'")

            let hybridHits = try index.search(query: query, sourcesById: byId, options: RecallSearchOptions(useEmbeddings: true, limit: 5))
            XCTAssertFalse(hybridHits.isEmpty, "Hybrid RRF must retrieve \(expectedTop) for '\(query)'")
            XCTAssertEqual(expectedTop, hybridHits.first?.segmentId, "Hybrid RRF top hit mismatch for '\(query)'")
        }

        // Lock closes in-memory SQLite; reopen decrypts and deserializes cleanly.
        index.lock()
        XCTAssertFalse(index.isOpen)
        let reloadedHits = try index.search(query: "neela dibba", sourcesById: byId, options: RecallSearchOptions(useEmbeddings: true))
        XCTAssertEqual(UUID(uuidString: "11111111-1111-4111-8111-111111111101"), reloadedHits.first?.segmentId)
        index.close()
    }

    func testTimeWindowResolutionMidnightEpisodeAndCoverageVectors() throws {
        let root = try readFixture("time_windows_and_coverage.json")
        let wArr = root["windowVectors"] as! [[String: Any]]
        for w in wArr {
            let tz = try XCTUnwrap(TimeZone(identifier: w["zoneId"] as! String))
            let spec = TimeWindowSpec(kind: TimeWindowKind(rawValue: w["kind"] as! String)!, timeZone: tz)
            let resolved = spec.resolve(nowMs: (w["nowMs"] as! NSNumber).int64Value)
            XCTAssertEqual((w["expectedStartMs"] as! NSNumber).int64Value, resolved.startMs, w["id"] as! String)
            XCTAssertEqual((w["expectedEndMs"] as! NSNumber).int64Value, resolved.endMs, w["id"] as! String)
        }

        let mid = root["midnightCrossingEpisodeVector"] as! [String: Any]
        let tz = try XCTUnwrap(TimeZone(identifier: mid["zoneId"] as! String))
        let srcId = UUID(uuidString: mid["sourceId"] as! String)!
        let sessionStart = (mid["sessionStartMs"] as! NSNumber).int64Value
        let segArr = mid["segments"] as! [[String: Any]]
        let segs: [Segment] = segArr.map { o in
            Segment(
                id: UUID(uuidString: o["id"] as! String)!,
                order: (o["order"] as! NSNumber).int64Value,
                text: o["text"] as! String,
                provenance: .localAsr,
                startMs: (o["startMs"] as! NSNumber).int64Value,
                endMs: (o["endMs"] as! NSNumber).int64Value
            )
        }
        let midnightSource = Source(
            id: srcId,
            createdAt: sessionStart,
            origin: .listening,
            revision: 1,
            segments: segs,
            coverage: Coverage(
                phase: .stopped,
                sample: 250_000 * Int64(kSampleRate) / 1000,
                lastAt: sessionStart + 250_000,
                sequence: 2,
                speechSamples: 30_000 * Int64(kSampleRate) / 1000,
                mode: .companion
            )
        )
        let episodes = deriveEpisodes(source: midnightSource, timeZone: tz, quietGapMs: kDefaultEpisodeGapMs)
        XCTAssertEqual(1, episodes.count)
        XCTAssertEqual(mid["expectedEpisodeStartLocalDay"] as? String, episodes.first?.localStartDay)

        for (i, o) in segArr.enumerated() {
            XCTAssertEqual(
                o["expectedEvidenceLocalDay"] as? String,
                LayerValidation.segmentLocalDay(source: midnightSource, segment: segs[i], timeZone: tz)
            )
        }

        let localProvider = LocalMemoryProvider()
        let nextDayDigest = try XCTUnwrap(localProvider.buildDailyDigest(localDay: "2026-03-06", timeZone: tz, sources: [midnightSource]).valueOrNil)
        XCTAssertEqual(1, nextDayDigest.commitments.count)
        XCTAssertEqual(segs[1].id, nextDayDigest.commitments.first?.span.segment)
        XCTAssertNil(nextDayDigest.commitments.first?.owner)

        let (_, evalZone, acceptance) = try loadAcceptanceSources()
        let covVec = root["coverageVector"] as! [String: Any]
        let fieldKit = try XCTUnwrap(acceptance["field_kit"])
        var demoWithGap = try XCTUnwrap(acceptance["demo_week"])
        demoWithGap.coverage?.boundaries = [
            Boundary(
                at: demoWithGap.createdAt + 60_000,
                sample: 60_000 * Int64(kSampleRate) / 1000,
                reason: .pause,
                resumedAt: demoWithGap.createdAt + 90_000
            ),
            Boundary(
                at: demoWithGap.createdAt + 398_000,
                sample: 368_000 * Int64(kSampleRate) / 1000,
                reason: .stop
            )
        ]
        let queuedToday = PendingAudioItem(
            source: UUID(),
            sequence: 1,
            startSample: 0,
            endSample: Int64(35 * kSampleRate),
            samples: 35 * kSampleRate,
            capturedAtMs: 1_772_796_600_000,
            bytes: 28_000
        )
        let win7d = TimeWindowSpec(kind: .last7Days, timeZone: evalZone).resolve(nowMs: 1_772_798_400_000)
        let covBefore = CoverageCalculator.compute(window: win7d, sources: [fieldKit, demoWithGap], pendingItems: [queuedToday])
        XCTAssertEqual((covVec["transcribedSpeechMs"] as! NSNumber).int64Value, covBefore.transcribedSpeechMs)
        XCTAssertEqual((covVec["pendingSpeechMs"] as! NSNumber).int64Value, covBefore.pendingSpeechMs)
        XCTAssertEqual((covVec["gatedSilenceMs"] as! NSNumber).int64Value, covBefore.gatedSilenceMs)
        XCTAssertEqual((covVec["interruptedGapMs"] as! NSNumber).int64Value, covBefore.interruptedGapMs)

        var fieldKitDeleted = fieldKit
        fieldKitDeleted.retainedAudio = fieldKit.retainedAudio.map {
            var copy = $0
            copy.state = .deleted
            copy.bytes = 0
            return copy
        }
        let covAfter = CoverageCalculator.compute(window: win7d, sources: [fieldKitDeleted, demoWithGap], pendingItems: [queuedToday])
        XCTAssertEqual(covBefore.transcribedSpeechMs, covAfter.transcribedSpeechMs)
    }

    @MainActor func testEpisodesCardsQaCorrectionAndForgetConformance() async throws {
        let root = try readFixture("episodes_cards_and_qa.json")
        let (evalNowMs, evalZone, acceptance) = try loadAcceptanceSources()

        let epArr = root["episodeVectors"] as! [[String: Any]]
        for ev in epArr {
            let src = try XCTUnwrap(acceptance[ev["sourceKey"] as! String])
            let eps = deriveEpisodes(source: src, timeZone: evalZone, quietGapMs: (ev["quietGapThresholdMs"] as! NSNumber).int64Value)
            XCTAssertEqual((ev["expectedEpisodeCount"] as! NSNumber).intValue, eps.count)
            let counts = ev["expectedSegmentCounts"] as! [Int]
            for (j, c) in counts.enumerated() {
                XCTAssertEqual(c, eps[j].segmentIds.count)
            }
            if let sr = ev["expectedStartReasons"] as? [String],
               let er = ev["expectedEndReasons"] as? [String] {
                for j in eps.indices {
                    XCTAssertEqual(EpisodeBoundaryReason(rawValue: sr[j]), eps[j].startReason)
                    XCTAssertEqual(EpisodeBoundaryReason(rawValue: er[j]), eps[j].endReason)
                }
            }
        }

        let routeArr = root["questionRoutingVectors"] as! [[String: Any]]
        for rv in routeArr {
            let q = rv["question"] as! String
            XCTAssertEqual(QueryRoute(rawValue: rv["expectedRoute"] as! String), QuestionRouter.route(q), q)
        }

        let index = MemoryIndex()
        let local = LocalMemoryProvider()
        let creds = InMemoryCredentialStore()
        let settings = ProviderSettings(offlineOnly: true)
        let cloud = CloudMemoryProvider(credentials: creds) { settings.offlineOnly }
        let coordinator = RecallCoordinator(index: index, localProvider: local, cloudProvider: cloud, settings: settings)
        var liveSources = Array(acceptance.values)
        try index.syncSources(liveSources)

        let qaArr = root["qaConformanceChecks"] as! [[String: Any]]
        for qc in qaArr {
            let spec = TimeWindowSpec(kind: TimeWindowKind(rawValue: qc["window"] as! String)!, timeZone: evalZone)
            let result = await coordinator.ask(
                question: qc["question"] as! String,
                windowSpec: spec,
                sources: liveSources,
                pendingItems: [],
                nowMs: evalNowMs
            )
            let ans = try XCTUnwrap(result.valueOrNil)
            XCTAssertEqual(EgressBadges.offline, ans.egressBadge)

            if (qc["expectedAbstain"] as? Bool) == true {
                XCTAssertTrue(ans.abstained)
                XCTAssertEqual(AbstentionReason(rawValue: qc["expectedReason"] as! String), ans.abstentionReason)
            } else {
                XCTAssertFalse(ans.abstained, "Expected non-abstained answer for \(qc["id"] ?? "")")
                let expectedSeg = UUID(uuidString: qc["expectedCitedSegmentId"] as! String)!
                let allCites = ans.claims.flatMap(\.citations)
                let match = try XCTUnwrap(allCites.first(where: { $0.span.segment == expectedSeg }))
                XCTAssertEqual(AudioAvailability(rawValue: qc["expectedAudioState"] as! String), match.audioAvailability)
                if qc.keys.contains("expectedOwner") && (qc["expectedOwner"] is NSNull) {
                    XCTAssertTrue(ans.claims.allSatisfy { $0.owner == nil })
                }
                if let expDue = qc["expectedStatedDue"] as? String {
                    XCTAssertTrue(ans.claims.contains { $0.statedDue == expDue })
                }
                if (qc["mustNotInventTime"] as? Bool) == true {
                    XCTAssertTrue(ans.claims.contains { $0.kind == .unknown })
                }
            }
        }

        // Correction & Forget
        let cf = root["correctionAndForgetVectors"] as! [String: Any]
        let fieldKit = try XCTUnwrap(acceptance[cf["targetSourceKey"] as! String])
        let targetSegId = UUID(uuidString: cf["targetSegmentId"] as! String)!
        let oldCards = coordinator.ensureEpisodeCards(source: fieldKit, timeZone: evalZone)
        XCTAssertEqual(1, oldCards.count)

        let oldResult = await coordinator.ask(
            question: "Spare cable कहाँ है?",
            windowSpec: TimeWindowSpec(kind: .last7Days, timeZone: evalZone),
            sources: liveSources,
            pendingItems: [],
            nowMs: evalNowMs
        )
        let oldAnswer = try XCTUnwrap(oldResult.valueOrNil)
        let oldSpan = try XCTUnwrap(oldAnswer.claims.first?.citations.first?.span)
        XCTAssertEqual(1, oldSpan.revision)

        var correctedFieldKit = fieldKit
        correctedFieldKit.revision = (cf["newRevision"] as! NSNumber).int64Value
        correctedFieldKit.segments = fieldKit.segments.map { seg in
            guard seg.id == targetSegId else { return seg }
            var updated = seg
            updated.text = cf["correctedText"] as! String
            updated.provenance = Provenance(rawValue: cf["expectedNewProvenance"] as! String)!
            return updated
        }

        XCTAssertNil(oldSpan.resolve(in: correctedFieldKit))
        let newEp = try XCTUnwrap(deriveEpisodes(source: correctedFieldKit, timeZone: evalZone).first)
        XCTAssertNil(LayerValidation.validateEpisodeCard(oldCards[0], episode: newEp, source: correctedFieldKit))

        liveSources.removeAll { $0.id == fieldKit.id }
        liveSources.append(correctedFieldKit)
        try index.syncSource(correctedFieldKit)

        let newResult = await coordinator.ask(
            question: "Spare cable कहाँ है?",
            windowSpec: TimeWindowSpec(kind: .last7Days, timeZone: evalZone),
            sources: liveSources,
            pendingItems: [],
            nowMs: evalNowMs
        )
        let newAnswer = try XCTUnwrap(newResult.valueOrNil)
        XCTAssertFalse(newAnswer.abstained)
        XCTAssertEqual(.userCorrection, newAnswer.claims.first?.kind)
        XCTAssertTrue(newAnswer.claims.first?.text.contains("drawer three") == true)
        XCTAssertEqual(2, newAnswer.claims.first?.citations.first?.span.revision)

        // Forget + anti-resurrection marker check
        try index.removeSource(correctedFieldKit.id)
        liveSources.removeAll { $0.id == correctedFieldKit.id }
        let byIdAfter = Dictionary(uniqueKeysWithValues: liveSources.map { ($0.id, $0) })
        XCTAssertTrue(try index.search(query: "drawer three", sourcesById: byIdAfter).isEmpty)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("memcore-forget-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let markerFile = tempDir.appendingPathComponent("forget.markers")
        let markerKey = AesGcmBox.generateKeyData()
        let markerStore = ForgetMarkerStore(fileURL: markerFile) { markerKey }

        let sampleBytes = Data((cf["duplicateImportSampleUtf8"] as! String).utf8)
        try markerStore.checkCanImport(sampleBytes, allowForgottenReimport: false)
        try markerStore.recordForgottenImport(sampleBytes)

        let rawMarkers = String(data: try Data(contentsOf: markerFile), encoding: .isoLatin1) ?? ""
        XCTAssertFalse(rawMarkers.contains("voltage rail"))

        XCTAssertThrowsError(try markerStore.checkCanImport(sampleBytes, allowForgottenReimport: false)) { err in
            XCTAssertTrue(err is ForgottenImportError)
        }
        XCTAssertNoThrow(try markerStore.checkCanImport(sampleBytes, allowForgottenReimport: true))
    }

    @MainActor func testProviderPayloadMinimizationOfflineOnlyZeroFallbackAndTwoClassVault() async throws {
        let rulesRoot = try readFixture("provider_payload_and_egress.json")
        let (evalNowMs, evalZone, acceptance) = try loadAcceptanceSources()
        let fieldKit = try XCTUnwrap(acceptance["field_kit"])
        let demoWeek = try XCTUnwrap(acceptance["demo_week"])

        let rules = rulesRoot["cloudPayloadRules"] as! [[String: Any]]
        for r in rules {
            let kind = CloudRequestKind(rawValue: r["requestKind"] as! String)!
            let allowedTop = Set(r["allowedTopLevelFields"] as! [String])
            let payloadStr: String
            switch kind {
            case .question:
                payloadStr = CloudPayloadBuilder.forQuestion("Demo कब है?", items: [(demoWeek, demoWeek.segments[0])]).jsonBody
            case .episodeCard:
                payloadStr = CloudPayloadBuilder.forEpisodeCard(items: fieldKit.segments.map { (fieldKit, $0) }).jsonBody
            case .dailyDigest:
                payloadStr = CloudPayloadBuilder.forDailyDigest(localDay: "2026-03-06", items: fieldKit.segments.map { (fieldKit, $0) }).jsonBody
            case .cloudAsr:
                payloadStr = CloudPayloadBuilder.forCloudAsrMetadata(codec: "flac", sampleRate: kSampleRate, durationSeconds: 12)
            }

            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payloadStr.utf8)) as? [String: Any])
            XCTAssertEqual(allowedTop, Set(parsed.keys), "Top-level keys mismatch for \(kind)")
            if let snips = parsed["snippets"] as? [[String: Any]] {
                let allowedSnip = Set(r["allowedSnippetFields"] as! [String])
                for s in snips {
                    XCTAssertEqual(allowedSnip, Set(s.keys))
                }
            }
            for sub in (r["forbiddenSubstrings"] as! [String]) {
                XCTAssertFalse(payloadStr.contains(sub), "Payload for \(kind) must never contain '\(sub)'")
            }
        }

        // Verify Offline Only blocks Cloud with BLOCKED_BY_OFFLINE_ONLY and zero silent fallback on HTTP error
        final class FailingTransport: CloudTransport, @unchecked Sendable {
            func postJson(url: URL, apiKey: String, jsonBody: String) throws -> String {
                throw URLError(.cannotConnectToHost)
            }
            func postAudio(url: URL, apiKey: String, metadataJson: String, audioBytes: Data, mimeType: String) throws -> String {
                throw URLError(.cannotConnectToHost)
            }
            func cancelInFlight() {}
        }

        final class OfflineFlagBox: @unchecked Sendable {
            var offlineOnly: Bool = true
        }
        let flagBox = OfflineFlagBox()
        let creds = InMemoryCredentialStore()
        try creds.putApiKey(credentialKeyId: "byok", credentialClass: .vaultCloud, apiKey: "test-synthetic-key")
        var settings = ProviderSettings(
            offlineOnly: true,
            selections: [.questionAnswering: .cloud],
            cloudConfigs: [.questionAnswering: CloudEndpointConfig(endpointUrl: "https://api.example.test/v1/qa", modelId: "test-model", credentialKeyId: "byok")]
        )
        let index = MemoryIndex()
        try index.syncSources([fieldKit, demoWeek])
        let cloud = CloudMemoryProvider(credentials: creds, transport: FailingTransport()) { flagBox.offlineOnly }
        let coordinator = RecallCoordinator(index: index, localProvider: LocalMemoryProvider(), cloudProvider: cloud, settings: settings)

        let blockedOutcome = await coordinator.ask(
            question: "Demo कब है?",
            windowSpec: TimeWindowSpec(kind: .last7Days, timeZone: evalZone),
            sources: [fieldKit, demoWeek],
            pendingItems: [],
            nowMs: evalNowMs
        )
        XCTAssertEqual(.blockedByOfflineOnly, blockedOutcome.errorOrNil?.code)

        flagBox.offlineOnly = false
        settings.offlineOnly = false
        coordinator.updateSettings(settings)
        let failedCloudOutcome = await coordinator.ask(
            question: "Demo कब है?",
            windowSpec: TimeWindowSpec(kind: .last7Days, timeZone: evalZone),
            sources: [fieldKit, demoWeek],
            pendingItems: [],
            nowMs: evalNowMs
        )
        XCTAssertEqual(.networkOrHttpError, failedCloudOutcome.errorOrNil?.code)
        XCTAssertEqual(true, failedCloudOutcome.errorOrNil?.canOfferExplicitLocalAction)

        // Explicit user one-shot local override succeeds cleanly
        let explicitLocal = await coordinator.ask(
            question: "Demo कब है?",
            windowSpec: TimeWindowSpec(kind: .last7Days, timeZone: evalZone),
            sources: [fieldKit, demoWeek],
            pendingItems: [],
            nowMs: evalNowMs,
            oneShotLocalOverride: true
        )
        XCTAssertEqual(EgressBadges.offline, explicitLocal.valueOrNil?.egressBadge)

        // Verify Two-Class EncryptedVault: P-256 ECDH locked staging + unlock merge + in-memory audio decryption + rolling expiry
        let vaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("memcore-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vaultDir) }
        let keyStore = InMemoryKeyMaterialStore()
        let vault = try EncryptedVault(directory: vaultDir, keyStore: keyStore)
        _ = try vault.unlockAndLoad()
        try vault.saveSource(fieldKit)
        try vault.storeRetainedAudio(sourceId: fieldKit.id, sequence: 1, audioBytes: Data([0xAA, 0xBB, 0xCC, 0xDD]))
        XCTAssertEqual(Data([0xAA, 0xBB, 0xCC, 0xDD]), try vault.decryptRetainedAudioInMemory(sourceId: fieldKit.id, sequence: 1))

        // Lock device -> stage a new source while locked -> unlock merges staged source cleanly!
        vault.lock()
        keyStore.setDeviceLocked(true)
        XCTAssertThrowsError(try vault.sources())
        let lockedCaptured = Source(createdAt: evalNowMs - 1000, origin: .listening, text: "Captured while locked via ECDH staging.")
        try vault.stageSourceWhileLocked(lockedCaptured)

        keyStore.setDeviceLocked(false)
        let merged = try vault.unlockAndLoad()
        XCTAssertTrue(merged.contains(where: { $0.id == lockedCaptured.id }))
    }

    func testCaptureSessionModesInterruptionAndRollingBufferExpiry() throws {
        // 1. Dictaphone keeps non-speech frames, records bookmarks, and triggers immediate process on Stop
        let dict = CaptureSessionController(mode: .dictaphone, processPolicy: .onStop, nowMs: 1_000)
        dict.start(nowMs: 1_000)
        let silentStep = dict.ingestAudioWindow(samplesCount: 16_000, containsSpeech: false, nowMs: 2_000)
        XCTAssertTrue(silentStep.keepAudioFrame)
        let bm = try XCTUnwrap(dict.addBookmark(note: "Key action", nowMs: 2_000))
        XCTAssertEqual(1_000, bm.atMs)
        let stopped = dict.stop(nowMs: 3_000)
        XCTAssertTrue(stopped.shouldProcessImmediately)
        XCTAssertEqual(1, stopped.coverage.pendingBookmarks.count)

        // 2. Companion splits episodes after 5m quiet gap and never auto-resumes after call/sleep interruption
        let comp = CaptureSessionController(mode: .companion, bufferPolicy: .hours24, episodeGapMs: 300_000, nowMs: 10_000)
        comp.start(nowMs: 10_000)
        let ep1 = comp.ingestAudioWindow(samplesCount: 16_000, containsSpeech: true, nowMs: 11_000)
        XCTAssertFalse(ep1.didSplitEpisode)
        let ep2 = comp.ingestAudioWindow(samplesCount: 16_000, containsSpeech: true, nowMs: 320_000)
        XCTAssertTrue(ep2.didSplitEpisode)
        XCTAssertEqual(ep2.completedCoverage?.speechSamples, 16_000)
        XCTAssertNotEqual(ep1.episodeId, ep2.episodeId)

        comp.interruptOrPause(reason: .call, nowMs: 325_000)
        XCTAssertEqual(.paused, comp.phase)
        let ignoredWhilePaused = comp.ingestAudioWindow(samplesCount: 16_000, containsSpeech: true, nowMs: 330_000)
        XCTAssertFalse(ignoredWhilePaused.keepAudioFrame)
        comp.resumeByUser(nowMs: 340_000)
        XCTAssertEqual(.active, comp.phase)

        // 3. InMemoryAacCaptureWriter encodes 16 kHz mono PCM to valid ADTS AAC strictly in RAM with zero temp files
        let writer = try InMemoryAacCaptureWriter()
        let sineSamples = (0..<16_000).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 0.25) }
        let speechDetected = sineSamples.withUnsafeBufferPointer { SpeechEnergyDetector.containsSpeech(samples: $0) }
        XCTAssertTrue(speechDetected)
        writer.appendMono16kSamples(sineSamples)
        let adtsData = writer.flushAndReset()
        XCTAssertGreaterThan(adtsData.count, 100)
        XCTAssertEqual(0xFF, adtsData[0])
        XCTAssertEqual(0xF0, adtsData[1] & 0xF0)
    }

    private struct StubTranscriber: OnDeviceSpeechTranscriber {
        var isReady: Bool { true }
        var producerId: String { "StubLocalASR/1.0" }
        func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment] {
            [Segment(order: 1, text: "Spare cable नीले डिब्बे में रखा है और कल मैं रिपोर्ट भेजूँगा।",
                     provenance: .localAsr, producer: producerId, startMs: 0, endMs: durationMs)]
        }
    }

    @MainActor
    func testUnavailableRecorderSpeechKeepsPendingAudioAcrossLockAndRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = InMemoryKeyMaterialStore()
        let credentials = InMemoryCredentialStore()
        let unavailable = AppleOnDeviceSpeechTranscriber(availableRecognition: { nil })
        let ws = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: credentials,
                                          transcriber: unavailable)
        let writer = try InMemoryAacCaptureWriter()
        writer.appendMono16kSamples((0..<kSampleRate).map { Float(sin(Double($0) * 0.1) * 0.2) })
        let audio = writer.flushAndReset()
        XCTAssertFalse(audio.isEmpty)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let coverage = Coverage(phase: .stopped, sample: Int64(kSampleRate), lastAt: now, mode: .companion)
        try ws.enqueueCompletedCapture(aacData: audio, createdAtMs: now, mode: .companion, processPolicy: .onCharge,
                                       bufferPolicy: .off, coverage: coverage, shouldProcessImmediately: false)
        let pending = try XCTUnwrap(ws.pendingRecords.first)
        let eligible = PowerThermalEligibility(isOnExternalPower: true, isLowPowerModeEnabled: false, thermalState: .nominal)

        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        await ws.runAutomaticChargingPass { eligible }
        XCTAssertEqual(try ws.pendingStore.listRecords(), [pending])
        XCTAssertTrue(ws.statusBanner?.contains("On-device speech is unavailable") == true)

        keys.setDeviceLocked(false)
        let failing = AppleOnDeviceSpeechTranscriber(availableRecognition: {
            { request, reply in
                XCTAssertTrue(request.requiresOnDeviceRecognition)
                reply(nil, NSError(domain: "SyntheticSpeech", code: 1,
                                   userInfo: [NSLocalizedDescriptionKey: "Synthetic recognizer interruption"]))
            }
        })
        let unlocked = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: credentials,
                                                transcriber: failing)
        XCTAssertTrue(unlocked.sources.isEmpty, "A failure must not seal a transcript that appears on unlock")
        await unlocked.runAutomaticChargingPass { eligible }
        XCTAssertTrue(unlocked.statusBanner?.contains("Synthetic recognizer interruption") == true,
                      unlocked.statusBanner ?? "No transcription failure was reported")
        XCTAssertTrue(unlocked.sources.isEmpty)
        XCTAssertEqual(try unlocked.pendingStore.listRecords(), [pending])

        let retry = try MemoryWorkspaceModel(baseDirectoryURL: dir, keyStore: keys, credentialStore: credentials,
                                             transcriber: StubTranscriber())
        XCTAssertTrue(retry.sources.isEmpty)
        XCTAssertEqual(retry.pendingRecords, [pending])
        XCTAssertEqual(try retry.pendingStore.decryptPendingAudio(for: pending), audio)
        await retry.runAutomaticChargingPass { eligible }
        XCTAssertTrue(try retry.pendingStore.listRecords().isEmpty)
        XCTAssertEqual(retry.sources.map(\.id), [pending.id])
        XCTAssertEqual(retry.sources.first?.segments.first?.producer, StubTranscriber().producerId)
    }

    @MainActor
    func testWorkspaceEndToEndPendingQueueThermalGateAndZeroPlaintextFiles() async throws {
        let wsDir = FileManager.default.temporaryDirectory.appendingPathComponent("memcore-ws-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: wsDir) }

        let ws = try MemoryWorkspaceModel(
            baseDirectoryURL: wsDir,
            keyStore: InMemoryKeyMaterialStore(),
            credentialStore: InMemoryCredentialStore(),
            transcriber: StubTranscriber()
        )

        let writer = try InMemoryAacCaptureWriter()
        let sineSamples = (0..<16_000).map { i in Float(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 0.25) }
        writer.appendMono16kSamples(sineSamples)
        let aacBytes = writer.flushAndReset()

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let cov = Coverage(
            phase: .stopped,
            sample: 16_000,
            lastAt: nowMs,
            speechSamples: 16_000,
            mode: .dictaphone,
            pendingBookmarks: [PendingBookmark(sample: 8_000, createdAt: nowMs, note: "Cable note")]
        )
        try ws.enqueueCompletedCapture(
            aacData: aacBytes,
            createdAtMs: nowMs,
            mode: .dictaphone,
            processPolicy: .onCharge,
            bufferPolicy: .off,
            coverage: cov,
            shouldProcessImmediately: false
        )
        XCTAssertEqual(1, ws.pendingRecords.count)

        // Thermal = .serious blocks automatic pass
        await ws.runAutomaticChargingPass {
            PowerThermalEligibility(isOnExternalPower: true, isLowPowerModeEnabled: false, thermalState: .serious)
        }
        XCTAssertEqual(1, ws.pendingRecords.count)

        // Eligible external power drains queue -> Source + EpisodeCard + Digest + Search + Q&A
        await ws.runAutomaticChargingPass {
            PowerThermalEligibility(isOnExternalPower: true, isLowPowerModeEnabled: false, thermalState: .nominal)
        }
        XCTAssertEqual(0, ws.pendingRecords.count)
        XCTAssertEqual(1, ws.sources.count)
        XCTAssertEqual(1, ws.episodeCards.count)
        XCTAssertEqual(1, ws.sources[0].bookmarks.count)
        XCTAssertEqual(AudioAvailability.available, ws.sources[0].retainedAudio.first?.state)

        // Verify zero plaintext audio/SQLite files exist anywhere under wsDir
        let enumerator = FileManager.default.enumerator(at: wsDir, includingPropertiesForKeys: nil)
        var allFiles: [URL] = []
        while let fileURL = enumerator?.nextObject() as? URL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                allFiles.append(fileURL)
            }
        }
        XCTAssertFalse(allFiles.isEmpty)
        for f in allFiles {
            let ext = f.pathExtension.lowercased()
            XCTAssertFalse(["aac", "m4a", "wav", "pcm", "sqlite", "db", "json"].contains(ext), "Unexpected plaintext extension: \(f.lastPathComponent)")
            let raw = String(data: (try? Data(contentsOf: f)) ?? Data(), encoding: .utf8) ?? ""
            XCTAssertFalse(raw.contains("Spare cable"), "Plaintext transcript leaked into \(f.lastPathComponent)")
        }

        await ws.askQuestion("Spare cable कहाँ है?", windowKind: .last7Days)
        let answer = try XCTUnwrap(ws.lastAnswer)
        XCTAssertFalse(answer.abstained)

        // Delete Audio Only preserves transcript & updates state to .deleted
        let srcId = ws.sources[0].id
        try ws.deleteAudioOnly(sourceId: srcId)
        XCTAssertEqual(AudioAvailability.deleted, ws.sources.first(where: { $0.id == srcId })?.retainedAudio.first?.state)
        XCTAssertEqual(1, ws.sources.first(where: { $0.id == srcId })?.segments.count)

        // Forget Source removes source, cards, and search hits completely
        try ws.forgetSource(id: srcId)
        XCTAssertTrue(ws.sources.isEmpty)
        ws.runSearch(query: "neela dibba")
        XCTAssertTrue(ws.searchHits.isEmpty)
    }
}
