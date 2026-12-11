import AVFoundation
import Foundation
import XCTest
@testable import MemoryCore

/// Speak keeps each capture's compressed audio, encrypted on the device, for the user's Keep audio choice
/// (spec: Spoken capture).
@MainActor
final class QuickCaptureAudioTests: XCTestCase {
    private var directories: [URL] = []
    private let keys = InMemoryKeyMaterialStore()
    private let started = Date()
    private let day: Int64 = 24 * 3_600_000

    override func tearDown() async throws {
        keys.setDeviceLocked(false)
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        directories = []
        try await super.tearDown()
    }

    private func open() throws -> MemoryWorkspaceModel {
        if directories.isEmpty { directories.append(OrganizerFixture.scratchDirectory("capture-audio")) }
        return try MemoryWorkspaceModel(baseDirectoryURL: directories[0], keyStore: keys, credentialStore: InMemoryCredentialStore())
    }

    /// Synthetic tone, encoded as Speak encodes a capture.
    private func audio(seconds: Double = 1, pitch: Double = 440) throws -> Data {
        let writer = try InMemoryAacCaptureWriter()
        writer.appendMono16kSamples((0..<Int(seconds * Double(kSampleRate))).map {
            Float(sin(2 * .pi * pitch * Double($0) / Double(kSampleRate)) * 0.25)
        })
        return writer.flushAndReset()
    }

    /// A capture's words, started `days` ago; its checkpoints and finished copy share `id` and start time.
    private func capture(_ text: String, id: UUID = UUID(), startedDaysAgo days: Int64 = 0, durationMs: Int64 = 1000) -> Source {
        let start = started.addingTimeInterval(-Double(days * day) / 1000)
        return Source.quickCapture(id: id, createdAt: start, text: text, producer: "t", durationMs: durationMs)
    }

    private func saved(_ id: UUID, in ws: MemoryWorkspaceModel) throws -> Source {
        try XCTUnwrap(ws.sources.first { $0.id == id })
    }

    private func audioFile(_ id: UUID, in ws: MemoryWorkspaceModel) -> URL {
        ws.vault.directory.appendingPathComponent("retained-audio/\(id.uuidString)/chunk-1.m4a.enc")
    }

    private func audioFiles(_ id: UUID, in ws: MemoryWorkspaceModel) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: audioFile(id, in: ws).deletingLastPathComponent().path)) ?? []
    }

    func testKeptAudioPlaysUntilItsChoiceExpiresThenIsDeletedAndNeverPlayed() throws {
        let ws = try open()
        let bytes = try audio()
        let source = capture("Buy milk").withCaptureAudio(bytes: bytes.count, durationMs: 1000, retention: .days7)
        XCTAssertEqual(try ws.saveQuickCapture(source, playback: bytes), .saved)

        let kept = try saved(source.id, in: ws)
        let chunk = try XCTUnwrap(kept.retainedAudio.first)
        XCTAssertEqual(chunk.retention, .quickCaptureKept)
        XCTAssertEqual(chunk.expiresAtMs, chunk.capturedAtMs + 7 * day)
        XCTAssertEqual(try ws.vault.decryptRetainedAudioInMemory(sourceId: source.id, sequence: chunk.sequence), bytes)
        XCTAssertNil(try Data(contentsOf: audioFile(source.id, in: ws)).range(of: bytes.prefix(64)), "encrypted at rest")
        XCTAssertGreaterThan(try AVAudioPlayer(data: bytes).duration, 0.9, "the kept copy decodes as the AAC it was")

        // Past its date it is never played, even before cleanup has run.
        let afterExpiry = chunk.capturedAtMs + 7 * day + 1
        XCTAssertEqual(kept.audioAvailability(for: 0, nowMs: afterExpiry), .expired)
        XCTAssertThrowsError(try DecryptingAudioPlayer().play(source: kept, vault: ws.vault, offsetMs: 0, nowMs: afterExpiry))

        ws.refreshAll(nowMs: chunk.capturedAtMs + 6 * day)
        XCTAssertEqual(try saved(source.id, in: ws).retainedAudio.first?.state, .available)
        ws.refreshAll(nowMs: afterExpiry)
        let expired = try saved(source.id, in: ws)
        XCTAssertEqual(expired.retainedAudio.first?.state, .expired)
        XCTAssertEqual(audioFiles(source.id, in: ws), [], "the ciphertext is deleted")
        XCTAssertThrowsError(try ws.vault.decryptRetainedAudioInMemory(sourceId: source.id, sequence: 1))
        XCTAssertEqual(expired.segments, kept.segments, "the transcript stays")
        XCTAssertEqual(expired.revision, kept.revision, "so do its citations")
    }

    func testChangingKeepAudioRedatesDeletesAndStopsKeepingAudio() throws {
        let ws = try open()
        let bytes = try audio()
        let old = capture("Call the bank", startedDaysAgo: 10).withCaptureAudio(bytes: bytes.count, durationMs: 1000, retention: .days30)
        let recent = capture("Water the plants").withCaptureAudio(bytes: bytes.count, durationMs: 1000, retention: .days30)
        for source in [old, recent] { try ws.saveQuickCapture(source, playback: bytes) }
        ws.applyQuickCaptureAudioRetention(.days30)

        XCTAssertEqual(ws.capturesLosingAudio(under: .days7), 1, "only the 10-day-old audio")
        XCTAssertEqual(ws.capturesLosingAudio(under: .untilDeleted), 0)
        XCTAssertEqual(ws.capturesLosingAudio(under: .off), 2)

        // Until I delete: nothing expires, however long it is kept.
        ws.applyQuickCaptureAudioRetention(.untilDeleted)
        XCTAssertNil(try saved(old.id, in: ws).retainedAudio.first?.expiresAtMs)
        ws.refreshAll(nowMs: Int64(Date().timeIntervalSince1970 * 1000) + 400 * day)
        XCTAssertEqual(try saved(old.id, in: ws).retainedAudio.first?.state, .available)

        // A shorter period expires older audio at once, and re-dates the rest from when it was said.
        ws.applyQuickCaptureAudioRetention(.days7)
        XCTAssertEqual(try saved(old.id, in: ws).retainedAudio.first?.state, .expired)
        XCTAssertEqual(audioFiles(old.id, in: ws), [])
        let stillKept = try XCTUnwrap(try saved(recent.id, in: ws).retainedAudio.first)
        XCTAssertEqual(stillKept.state, .available)
        XCTAssertEqual(stillKept.expiresAtMs, stillKept.capturedAtMs + 7 * day)

        // Don't keep: the rest is deleted, transcripts stay, and a later load keeps the choice.
        ws.applyQuickCaptureAudioRetention(.off)
        XCTAssertEqual(try saved(recent.id, in: ws).retainedAudio.first?.state, .deleted)
        XCTAssertEqual(audioFiles(recent.id, in: ws), [])
        XCTAssertEqual(try saved(recent.id, in: ws).segments.map(\.text), ["Water the plants"])
        let reopened = try open()
        XCTAssertEqual(reopened.sources.first { $0.id == recent.id }?.retainedAudio.first?.state, .deleted)

        // Nor is a new capture's audio kept.
        let unkept = capture("Buy eggs").withCaptureAudio(bytes: bytes.count, durationMs: 1000, retention: .off)
        XCTAssertEqual(try ws.saveQuickCapture(unkept, playback: bytes), .saved)
        XCTAssertEqual(try saved(unkept.id, in: ws).retainedAudio, [])
        XCTAssertEqual(audioFiles(unkept.id, in: ws), [])
    }

    func testDeleteAudioKeepsTheTranscriptAndALaterCopyDoesntBringItBack() throws {
        let ws = try open()
        let id = UUID()
        let heard = try audio(seconds: 0.5)
        try ws.checkpointQuickCapture(
            capture("remind me to", id: id, durationMs: 500).withCaptureAudio(bytes: heard.count, durationMs: 500, retention: .days30),
            playback: heard
        )
        ws.refreshAll()
        let before = try saved(id, in: ws)
        XCTAssertEqual(before.retainedAudio.first?.state, .available)

        // Deleted in Notebook while the thought is still being spoken.
        try ws.deleteAudioOnly(sourceId: id)
        let deleted = try saved(id, in: ws)
        XCTAssertEqual(deleted.retainedAudio.first?.state, .deleted)
        XCTAssertEqual(deleted.segments, before.segments)
        XCTAssertEqual(deleted.revision, before.revision)
        XCTAssertEqual(audioFiles(id, in: ws), [])

        let all = try audio(seconds: 1)
        let finished = capture("remind me to call mom at 6", id: id).withCaptureAudio(bytes: all.count, durationMs: 1000, retention: .days30)
        XCTAssertEqual(try ws.saveQuickCapture(finished, playback: all), .saved)
        let final = try saved(id, in: ws)
        XCTAssertEqual(final.segments.map(\.text), ["remind me to call mom at 6"])
        XCTAssertEqual(final.retainedAudio.first?.state, .deleted, "deleted audio never comes back")
        XCTAssertEqual(audioFiles(id, in: ws), [])
        XCTAssertThrowsError(try ws.vault.decryptRetainedAudioInMemory(sourceId: id, sequence: 1))
    }

    func testFinishedCaptureReplacesCheckpointAudioOrDropsItWhenNotKept() throws {
        let ws = try open()
        let partial = try audio(seconds: 0.5, pitch: 330)
        let all = try audio(seconds: 1)

        // Its finished audio replaces what a checkpoint had heard, and a correction made meanwhile stays.
        let id = UUID()
        try ws.checkpointQuickCapture(
            capture("call Dan", id: id, durationMs: 500).withCaptureAudio(bytes: partial.count, durationMs: 500, retention: .days30),
            playback: partial
        )
        ws.refreshAll()
        let segment = try XCTUnwrap(try saved(id, in: ws).segments.first)
        try ws.correctSegment(sourceId: id, segmentId: segment.id, newText: "call Jan")
        let finished = capture("call Dan at six", id: id).withCaptureAudio(bytes: all.count, durationMs: 1000, retention: .days30)
        XCTAssertEqual(try ws.saveQuickCapture(finished, playback: all), .saved)
        let kept = try saved(id, in: ws)
        XCTAssertEqual(kept.segments.map(\.text), ["call Jan at six"])
        XCTAssertEqual(kept.retainedAudio.first?.endMs, 1000)
        XCTAssertEqual(try ws.vault.decryptRetainedAudioInMemory(sourceId: id, sequence: 1), all)

        // Don't keep was chosen while it was spoken: the finished capture keeps no audio at all.
        let other = UUID()
        try ws.checkpointQuickCapture(
            capture("buy milk", id: other, durationMs: 500).withCaptureAudio(bytes: partial.count, durationMs: 500, retention: .days30),
            playback: partial
        )
        ws.refreshAll()
        XCTAssertEqual(audioFiles(other, in: ws).count, 1)
        XCTAssertEqual(try ws.saveQuickCapture(capture("buy milk and eggs", id: other)), .saved)
        XCTAssertEqual(try saved(other, in: ws).retainedAudio, [])
        XCTAssertEqual(audioFiles(other, in: ws), [])
    }

    func testAudioOfACaptureFinishedWhileLockedIsSealedUntilUnlock() throws {
        let ws = try open()
        let partial = try audio(seconds: 0.5, pitch: 330)
        let all = try audio(seconds: 1)
        let id = UUID()
        try ws.checkpointQuickCapture(
            capture("call the", id: id, durationMs: 500).withCaptureAudio(bytes: partial.count, durationMs: 500, retention: .days30),
            playback: partial
        )
        ws.refreshAll()
        let checkpointAudio = try Data(contentsOf: audioFile(id, in: ws))

        keys.setDeviceLocked(true)
        ws.handleVaultLockTransition(locked: true)
        let finished = capture("call the bank", id: id).withCaptureAudio(bytes: all.count, durationMs: 1000, retention: .days30)
        XCTAssertEqual(try ws.saveQuickCapture(finished, playback: all), .stagedWhileLocked)
        XCTAssertEqual(try Data(contentsOf: audioFile(id, in: ws)), checkpointAudio, "the vault's audio isn't touched while locked")
        let staged = ws.vault.directory.appendingPathComponent("staged-sealed", isDirectory: true)
        let stagedFiles = try FileManager.default.contentsOfDirectory(at: staged, includingPropertiesForKeys: nil)
        XCTAssertEqual(stagedFiles.count, 1)
        for file in stagedFiles {
            let raw = try Data(contentsOf: file)
            XCTAssertNil(raw.range(of: all.prefix(64)), "the audio is sealed, not stored as it is")
            XCTAssertNil(raw.range(of: all.prefix(64).base64EncodedData()))
        }

        keys.setDeviceLocked(false)
        ws.handleVaultLockTransition(locked: false)
        let merged = try saved(id, in: ws)
        XCTAssertEqual(merged.segments.map(\.text), ["call the bank"])
        XCTAssertEqual(merged.retainedAudio.first?.state, .available)
        XCTAssertEqual(try ws.vault.decryptRetainedAudioInMemory(sourceId: id, sequence: 1), all, "the finished audio, not the checkpoint's")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staged.path), [])
    }
}
