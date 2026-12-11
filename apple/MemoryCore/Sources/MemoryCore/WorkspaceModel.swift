import AudioToolbox
import AVFoundation
import CryptoKit
import Foundation
import Speech

public let kMaxTextBytes: Int = 16 * 1024

/// Pending audio recording sealed under Class C (`AfterFirstUnlockThisDeviceOnly`) awaiting ASR.
public struct PendingAudioRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var createdAtMs: Int64
    public var mode: CaptureMode
    public var processPolicy: DictaphoneProcessPolicy
    public var bufferPolicy: RollingBufferPolicy
    public var coverage: Coverage
    public var bookmarks: [Bookmark]
    public var encryptedAudioFilename: String
    public var audioCodec: String
    public var bitrateBps: Int
    public var durationMs: Int64
    public var samplesCount: Int
    public var bytesCount: Int64
    public var sha256Hex: String
    public var checkpointedSegmentCount: Int
    // Missing in legacy manifests. Never infer permission from a mode, the file type or current settings.
    public var processingRoute: AudioProcessingRoute?
    public var importedAudio: Bool?
    public var inputSampleRate: Int?

    public init(
        id: UUID = UUID(),
        createdAtMs: Int64,
        mode: CaptureMode,
        processPolicy: DictaphoneProcessPolicy,
        bufferPolicy: RollingBufferPolicy,
        coverage: Coverage,
        bookmarks: [Bookmark],
        encryptedAudioFilename: String,
        audioCodec: String = "audio/aac",
        bitrateBps: Int = 28_000,
        durationMs: Int64,
        samplesCount: Int,
        bytesCount: Int64,
        sha256Hex: String,
        checkpointedSegmentCount: Int = 0
    ) {
        self.id = id
        self.createdAtMs = createdAtMs
        self.mode = mode
        self.processPolicy = processPolicy
        self.bufferPolicy = bufferPolicy
        self.coverage = coverage
        self.bookmarks = bookmarks
        self.encryptedAudioFilename = encryptedAudioFilename
        self.audioCodec = audioCodec
        self.bitrateBps = bitrateBps
        self.durationMs = durationMs
        self.samplesCount = samplesCount
        self.bytesCount = bytesCount
        self.sha256Hex = sha256Hex
        self.checkpointedSegmentCount = checkpointedSegmentCount
    }

    public func asPendingAudioItem() -> PendingAudioItem {
        PendingAudioItem(
            source: id,
            sequence: 1,
            startSample: 0,
            endSample: Int64(samplesCount),
            samples: samplesCount,
            capturedAtMs: createdAtMs + max(durationMs, 1_000),
            bytes: bytesCount
        )
    }
}

/// Manages Class C sealed pending captures so a restarted worker can reopen pending files even while the vault is locked.
public final class PendingCaptureStore: @unchecked Sendable {
    private let lock = NSLock()
    private let directoryURL: URL
    private let keyStore: KeyMaterialStore
    private let fm = FileManager.default
    private let pendingKeyAccount = "pending.queue.master.key"

    public init(directoryURL: URL, keyStore: KeyMaterialStore) throws {
        self.directoryURL = directoryURL
        self.keyStore = keyStore
        try ProtectedFileSystem.prepareDirectory(directoryURL)
    }

    public func loadOrCreatePendingKeyData() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        return try loadOrCreatePendingKeyLocked()
    }

    private func loadOrCreatePendingKeyLocked() throws -> Data {
        if let raw = try keyStore.loadKey(account: pendingKeyAccount, tier: .pendingAfterFirstUnlock) {
            return raw
        }
        let created = AesGcmBox.generateKeyData()
        try keyStore.saveKey(created, account: pendingKeyAccount, tier: .pendingAfterFirstUnlock)
        return created
    }

    private var manifestURL: URL {
        directoryURL.appendingPathComponent("pending.manifest.enc")
    }

    public func listRecords() throws -> [PendingAudioRecord] {
        lock.lock()
        defer { lock.unlock() }
        return try readManifestLocked()
    }

    func checkWritable() throws {
        lock.lock()
        defer { lock.unlock() }
        try writeManifestLocked(readManifestLocked(), keyData: loadOrCreatePendingKeyLocked())
    }

    public func enqueueAudio(
        aacData: Data,
        createdAtMs: Int64,
        mode: CaptureMode,
        processPolicy: DictaphoneProcessPolicy,
        bufferPolicy: RollingBufferPolicy,
        coverage: Coverage,
        bookmarks: [Bookmark],
        durationMs: Int64,
        samplesCount: Int,
        route: AudioProcessingRoute = .local,
        importFormat: (mime: String, sampleRate: Int)? = nil
    ) throws -> PendingAudioRecord {
        lock.lock()
        defer { lock.unlock() }
        let keyData = try loadOrCreatePendingKeyLocked()
        var all = try readManifestLocked()
        let recordId = route.recordingID ?? UUID()
        guard !all.contains(where: { $0.id == recordId }) else { throw VaultError.corruptedRecord("Recording already queued.") }
        let audioFile = "pending_\(recordId.uuidString).aac.enc"
        let audioURL = directoryURL.appendingPathComponent(audioFile)
        let sealedAudio = try AesGcmBox.seal(aacData, keyData: keyData)
        try ProtectedFileSystem.writeProtected(sealedAudio, to: audioURL, protection: .classCUntilFirstUserAuth)

        let digestHex = ForgetMarkerStore.sha256Hex(aacData)
        var rec = PendingAudioRecord(
            id: recordId,
            createdAtMs: createdAtMs,
            mode: mode,
            processPolicy: processPolicy,
            bufferPolicy: bufferPolicy,
            coverage: coverage,
            bookmarks: bookmarks,
            encryptedAudioFilename: audioFile,
            durationMs: durationMs,
            samplesCount: samplesCount,
            bytesCount: Int64(aacData.count),
            sha256Hex: digestHex
        )
        rec.processingRoute = route
        if let importFormat {
            rec.importedAudio = true
            rec.audioCodec = importFormat.mime
            rec.inputSampleRate = importFormat.sampleRate
        }
        all.append(rec)
        try writeManifestLocked(all, keyData: keyData)
        return rec
    }

    public func decryptPendingAudio(for record: PendingAudioRecord) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let keyData = try loadOrCreatePendingKeyLocked()
        let url = directoryURL.appendingPathComponent(record.encryptedAudioFilename)
        let sealed = try Data(contentsOf: url)
        return try AesGcmBox.open(sealed, keyData: keyData)
    }

    func setRoute(_ route: AudioProcessingRoute, id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var all = try readManifestLocked()
        guard let idx = all.firstIndex(where: { $0.id == id }) else {
            throw VaultError.corruptedRecord("This item is no longer pending.")
        }
        all[idx].processingRoute = route
        try writeManifestLocked(all, keyData: loadOrCreatePendingKeyLocked())
    }

    public func updateCheckpoint(id: UUID, checkpointedSegmentCount: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        let keyData = try loadOrCreatePendingKeyLocked()
        var all = try readManifestLocked()
        if let idx = all.firstIndex(where: { $0.id == id }) {
            all[idx].checkpointedSegmentCount = checkpointedSegmentCount
            try writeManifestLocked(all, keyData: keyData)
        }
    }

    public func removeRecord(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        let keyData = try loadOrCreatePendingKeyLocked()
        var all = try readManifestLocked()
        if let idx = all.firstIndex(where: { $0.id == id }) {
            let rec = all.remove(at: idx)
            let audio = directoryURL.appendingPathComponent(rec.encryptedAudioFilename)
            if fm.fileExists(atPath: audio.path) { try fm.removeItem(at: audio) }
            try writeManifestLocked(all, keyData: keyData)
        }
    }

    private func readManifestLocked() throws -> [PendingAudioRecord] {
        guard fm.fileExists(atPath: manifestURL.path) else { return [] }
        let keyData = try loadOrCreatePendingKeyLocked()
        let sealed = try Data(contentsOf: manifestURL)
        let plain = try AesGcmBox.open(sealed, keyData: keyData)
        return try JSONDecoder().decode([PendingAudioRecord].self, from: plain)
    }

    private func writeManifestLocked(_ records: [PendingAudioRecord], keyData: Data) throws {
        let encoded = try JSONEncoder().encode(records)
        let sealed = try AesGcmBox.seal(encoded, keyData: keyData)
        try ProtectedFileSystem.writeProtected(sealed, to: manifestURL, protection: .classCUntilFirstUserAuth)
    }
}

public protocol OnDeviceSpeechTranscriber: Sendable {
    var producerId: String { get }
    var isReady: Bool { get }
    /// Return recognized words only. Throw if the recording couldn't be transcribed so it stays pending.
    func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment]
}

/// Streaming sibling of `OnDeviceSpeechTranscriber` for speak-to-organize (spec: Speech and organizers): audio is
/// appended while the user speaks and the transcript is final when they stop. Implementations are
/// LocalProvider only: audio and text never leave the device. `producerId` is recorded on the saved
/// segment, like the batch transcriber's.
public protocol LiveOnDeviceSpeechTranscriber: AnyObject, Sendable {
    var producerId: String { get }
    /// Short engine name shown on the capture card.
    var engineLabel: String { get }
    /// Called from the audio thread, in order.
    func append(_ buffer: AVAudioPCMBuffer)
    /// Ends the audio and returns the final transcript.
    func finish() async throws -> String
    func cancel()
}

/// Uses Apple on-device Speech recognition (`requiresOnDeviceRecognition = true`) when authorized and installed,
/// never transmitting audio off-device.
public final class AppleOnDeviceSpeechTranscriber: OnDeviceSpeechTranscriber {
    public let producerId = "apple-speech-ondevice"
    public var isReady: Bool { availableRecognition() != nil }
    typealias Recognize = (SFSpeechAudioBufferRecognitionRequest, @escaping (SFSpeechRecognitionResult?, Error?) -> Void) -> Void
    private let availableRecognition: @Sendable () -> Recognize?

    public convenience init() {
        self.init(availableRecognition: {
            guard SFSpeechRecognizer.authorizationStatus() == .authorized,
                  let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-IN")) ?? SFSpeechRecognizer(),
                  recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return nil }
            return { request, handler in
                recognizer.recognitionTask(with: request, resultHandler: handler)
            }
        })
    }

    init(availableRecognition: @escaping @Sendable () -> Recognize?) {
        self.availableRecognition = availableRecognition
    }

    private enum TranscriptionError: LocalizedError {
        case unavailable, unreadableAudio, noWords

        var errorDescription: String? {
            switch self {
            case .unavailable: return "On-device speech is unavailable. Check speech permission and on-device language support, then retry."
            case .unreadableAudio: return "The recording could not be decoded."
            case .noWords: return "On-device speech returned no words."
            }
        }
    }

    public func transcribe(aacData: Data, durationMs: Int64) async throws -> [Segment] {
        guard let recognize = availableRecognition() else {
            throw TranscriptionError.unavailable
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let pcm = Self.decodeAACInMemoryToPCM(aacData: aacData, outputFormat: format) else {
            throw TranscriptionError.unreadableAudio
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.append(pcm)
        request.endAudio()

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let prod = self.producerId
            recognize(request) { result, error in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    continuation.resume(throwing: error)
                    return
                }
                guard let result else {
                    resumed = true
                    continuation.resume(throwing: TranscriptionError.noWords)
                    return
                }
                if result.isFinal {
                    resumed = true
                    let segs: [Segment] = result.bestTranscription.segments.enumerated().compactMap { idx, s in
                        guard !s.substring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                        let start = Int64(s.timestamp * 1000.0)
                        let end = Int64((s.timestamp + s.duration) * 1000.0)
                        return Segment(
                            order: Int64(idx + 1),
                            text: s.substring,
                            provenance: .localAsr,
                            producer: prod,
                            startMs: start,
                            endMs: max(end, start + 100)
                        )
                    }
                    if segs.isEmpty {
                        let fallback = result.bestTranscription.formattedString
                        guard !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            continuation.resume(throwing: TranscriptionError.noWords)
                            return
                        }
                        continuation.resume(returning: [
                            Segment(order: 1, text: fallback, provenance: .localAsr, producer: prod, startMs: 0, endMs: max(durationMs, 1_000))
                        ])
                    } else {
                        continuation.resume(returning: segs)
                    }
                }
            }
        }
    }

    private final class InMemoryAudioBlob {
        let data: Data
        init(_ data: Data) { self.data = data }
    }

    private static func decodeAACInMemoryToPCM(aacData: Data, outputFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !aacData.isEmpty else { return nil }
        let unmanaged = Unmanaged.passRetained(InMemoryAudioBlob(aacData))
        defer { unmanaged.release() }

        let readProc: AudioFile_ReadProc = { clientData, position, requestCount, buffer, actualCount in
            let b = Unmanaged<InMemoryAudioBlob>.fromOpaque(clientData).takeUnretainedValue()
            let pos = Int(position)
            guard pos >= 0, pos < b.data.count else {
                actualCount.pointee = 0
                return noErr
            }
            let available = min(Int(requestCount), b.data.count - pos)
            b.data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), from: pos..<(pos + available))
            actualCount.pointee = UInt32(available)
            return noErr
        }
        let getSizeProc: AudioFile_GetSizeProc = { clientData in
            let b = Unmanaged<InMemoryAudioBlob>.fromOpaque(clientData).takeUnretainedValue()
            return Int64(b.data.count)
        }

        var audioFileID: AudioFileID?
        let openStatus = AudioFileOpenWithCallbacks(
            unmanaged.toOpaque(),
            readProc,
            nil,
            getSizeProc,
            nil,
            0,
            &audioFileID
        )
        guard openStatus == noErr, let fileID = audioFileID else { return nil }
        defer { AudioFileClose(fileID) }

        var extFile: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(fileID, false, &extFile) == noErr, let ext = extFile else { return nil }
        defer { ExtAudioFileDispose(ext) }

        var clientDesc = outputFormat.streamDescription.pointee
        guard ExtAudioFileSetProperty(
            ext,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientDesc
        ) == noErr else { return nil }

        let chunkFrames: AVAudioFrameCount = 8_192
        var collectedSamples: [Float] = []
        while true {
            guard let chunkBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: chunkFrames) else { return nil }
            // ExtAudioFileRead uses the buffer list's byte size, initially zero even with capacity.
            chunkBuf.frameLength = chunkFrames
            var numFrames = chunkFrames
            let status = ExtAudioFileRead(ext, &numFrames, chunkBuf.mutableAudioBufferList)
            guard status == noErr else { return nil }
            if numFrames == 0 { break }
            chunkBuf.frameLength = numFrames
            guard let ptr = chunkBuf.floatChannelData?[0] else { return nil }
            collectedSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(numFrames)))
        }
        guard !collectedSamples.isEmpty,
              let finalBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(collectedSamples.count)),
              let dst = finalBuf.floatChannelData?[0] else { return nil }
        collectedSamples.withUnsafeBufferPointer { src in
            dst.update(from: src.baseAddress!, count: src.count)
        }
        finalBuf.frameLength = AVAudioFrameCount(collectedSamples.count)
        return finalBuf
    }
}

public struct PowerThermalEligibility: Equatable, Sendable {
    public var isOnExternalPower: Bool
    public var isLowPowerModeEnabled: Bool
    public var isBatteryLow: Bool
    public var thermalState: ProcessInfo.ThermalState

    public init(isOnExternalPower: Bool, isLowPowerModeEnabled: Bool, thermalState: ProcessInfo.ThermalState, isBatteryLow: Bool = false) {
        self.isOnExternalPower = isOnExternalPower
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.thermalState = thermalState
        self.isBatteryLow = isBatteryLow
    }

    public var canRunAutomaticInference: Bool {
        isOnExternalPower && canRunOnBattery
    }

    public var canRunOnBattery: Bool {
        guard !isBatteryLow, !isLowPowerModeEnabled else { return false }
        switch thermalState {
        case .nominal, .fair:
            return true
        case .serious, .critical:
            return false
        @unknown default:
            return false
        }
    }
}

/// Shared observable workspace coordinator for `PhoneMemoryMac` and `PhoneMemoryiOS`.
@MainActor
public final class MemoryWorkspaceModel: ObservableObject {
    @Published public private(set) var sources: [Source] = []
    @Published public private(set) var pendingRecords: [PendingAudioRecord] = [] {
        didSet {
            if oldValue != pendingRecords {
                if !pendingFailures.isEmpty {
                    let ids = Set(pendingRecords.map(\.id))
                    pendingFailures = pendingFailures.filter { ids.contains($0.key) }
                }
                onPendingRoutingChange?()
            }
        }
    }
    public var onPendingRoutingChange: (() -> Void)?
    /// Fired after loading the unlocked journal, including foreground ASR and overnight merge.
    public var onSourcesLoaded: (() -> Void)?
    @Published public private(set) var episodes: [Episode] = []
    @Published public private(set) var episodeCards: [EpisodeCard] = []
    @Published public private(set) var todayDigest: DailyDigest?
    @Published public private(set) var isVaultLocked: Bool = false
    @Published public private(set) var isProcessingNow: Bool = false
    @Published public private(set) var pendingFailures: [UUID: String] = [:]
    @Published public var statusBanner: String?
    @Published public var lastProviderError: ProviderFailure?
    @Published public var lastAnswer: TimeWindowAnswer?
    @Published public var searchHits: [RecallHit] = []

    // Capture configuration
    @Published public var captureMode: CaptureMode = .dictaphone
    @Published public var dictaphonePolicy: DictaphoneProcessPolicy = .onStop
    @Published public var rollingBufferPolicy: RollingBufferPolicy = .hours24
    /// Speak's Keep audio choice, applied to every spoken capture's audio at each load. Nil unless the app
    /// gives it (at init or with `applyQuickCaptureAudioRetention`); audio is then kept or expired only by
    /// the dates it already has.
    public private(set) var quickCaptureAudioRetention: QuickCaptureAudioRetention?

    /// The source whose kept audio is playing.
    @Published public private(set) var playingSourceId: UUID?
    /// Why audio can't play right now (for example while the microphone is in use), or nil.
    public var audioPlaybackBlocked: (@MainActor () -> String?)?

    // Provider configuration
    @Published public private(set) var providerSettings: ProviderSettings = ProviderSettings(offlineOnly: true)
    @Published public private(set) var questionEgress: String?

    public let vault: EncryptedVault
    public let pendingStore: PendingCaptureStore
    public let forgetStore: ForgetMarkerStore
    public let index: MemoryIndex
    public let credentialStore: CloudCredentialStore
    public let audioPlayer = DecryptingAudioPlayer()
    private let coordinator: RecallCoordinator
    private let transcriber: OnDeviceSpeechTranscriber
    private var foregroundProcessTask: Task<Void, Never>?
    private var foregroundRun: UUID?
    private var processingIDs = Set<UUID>()
    private var questionRequest: UUID?
    private var importedPayloadHashesBySource: [UUID: Data] = [:]

    private final class OfflineBox: @unchecked Sendable {
        var value: Bool
        init(value: Bool) { self.value = value }
    }
    private let offlineBox: OfflineBox
    private let settingsFileURL: URL

    public init(
        baseDirectoryURL: URL,
        keyStore: KeyMaterialStore,
        credentialStore: CloudCredentialStore,
        transcriber: OnDeviceSpeechTranscriber = AppleOnDeviceSpeechTranscriber(),
        transport: CloudTransport = URLSessionCloudTransport(),
        quickCaptureAudioRetention: QuickCaptureAudioRetention? = nil
    ) throws {
        self.quickCaptureAudioRetention = quickCaptureAudioRetention
        let vaultDir = baseDirectoryURL.appendingPathComponent("vault", isDirectory: true)
        let pendingDir = baseDirectoryURL.appendingPathComponent("pending", isDirectory: true)
        let indexDir = baseDirectoryURL.appendingPathComponent("index", isDirectory: true)
        try ProtectedFileSystem.prepareDirectory(baseDirectoryURL)
        try ProtectedFileSystem.prepareDirectory(indexDir)

        let vaultIndexKeyProvider: @Sendable () throws -> Data = {
            if let existing = try keyStore.loadKey(account: "index.master.key", tier: .vaultUnlockedOnly) {
                return existing
            }
            let created = AesGcmBox.generateKeyData()
            try keyStore.saveKey(created, account: "index.master.key", tier: .vaultUnlockedOnly)
            return created
        }

        let forget = ForgetMarkerStore(
            fileURL: vaultDir.appendingPathComponent("forget.markers.enc"),
            keyProvider: vaultIndexKeyProvider
        )
        self.forgetStore = forget
        self.vault = try EncryptedVault(directory: vaultDir, keyStore: keyStore)
        self.pendingStore = try PendingCaptureStore(directoryURL: pendingDir, keyStore: keyStore)
        self.index = MemoryIndex(
            encryptedFileURL: indexDir.appendingPathComponent("memory.index.enc"),
            keyProvider: vaultIndexKeyProvider
        )
        self.credentialStore = credentialStore
        self.transcriber = transcriber

        let settingsURL = baseDirectoryURL.appendingPathComponent("provider.settings.json")
        let loadedSettings: ProviderSettings
        if let data = try? Data(contentsOf: settingsURL),
           var decoded = try? JSONDecoder().decode(ProviderSettings.self, from: data) {
            if decoded.consentVersion != 1 {
                // Retain setup, not grants inferred from pre-disclosure global switches.
                let configs = decoded.cloudConfigs
                decoded = ProviderSettings(cloudConfigs: configs)
            }
            loadedSettings = decoded
        } else {
            loadedSettings = ProviderSettings(offlineOnly: true)
        }
        self.providerSettings = loadedSettings

        let offlineBox = OfflineBox(value: loadedSettings.offlineOnly)
        self.offlineBox = offlineBox
        let cloud = CloudMemoryProvider(credentials: credentialStore, transport: transport) { offlineBox.value }
        self.coordinator = RecallCoordinator(
            index: index,
            localProvider: LocalMemoryProvider(),
            cloudProvider: cloud,
            settings: loadedSettings
        )
        self.settingsFileURL = settingsURL
        audioPlayer.onFinish = { [weak self] finished in
            MainActor.assumeIsolated {
                if let self, self.playingSourceId == finished { self.playingSourceId = nil }
            }
        }
        refreshAll()
    }

    public func refreshAll(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        pendingRecords = (try? pendingStore.listRecords()) ?? []
        do {
            _ = try vault.unlockAndLoad()
            _ = try vault.enforceAudioRetention(nowMs: nowMs, quickCapture: quickCaptureAudioRetention)
            let loaded = try vault.sources()
            isVaultLocked = false
            sources = loaded
            if let playing = playingSourceId,
               loaded.first(where: { $0.id == playing })?.retainedAudio.contains(where: { $0.availability(at: nowMs) == .available }) != true {
                stopSourceAudio()
            }
            lastReadRevisions = Dictionary(loaded.map { ($0.id, $0.revision) }, uniquingKeysWith: { max($0, $1) })
            onSourcesLoaded?()
            try index.open()
            try index.syncSources(loaded)
            rebuildDerivedLayers(nowMs: nowMs)
        } catch VaultError.locked, VaultError.keyUnavailable {
            isVaultLocked = true
        } catch {
            statusBanner = error.localizedDescription
        }
    }

    public func handleVaultLockTransition(locked: Bool) {
        if locked {
            invalidateQuestion()
            if !providerSettings.allowLockedCloudAsr { coordinator.cloudProvider.cancelAllInFlight() }
            stopSourceAudio()
            vault.lock()
            index.lock()
            isVaultLocked = true
            sources = []
            episodes = []
            episodeCards = []
            todayDigest = nil
            searchHits = []
            pendingFailures = [:]
        } else {
            refreshAll()
        }
    }

    public func saveTypedNote(_ rawText: String) throws {
        let trimmed = rawText.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VaultError.corruptedRecord("There is no text to save.") }
        guard trimmed.utf8.count <= kMaxTextBytes else { throw VaultError.corruptedRecord("Text must fit in 16 KiB.") }
        let src = Source(
            createdAt: Int64(Date().timeIntervalSince1970 * 1000),
            origin: .note,
            text: trimmed
        )
        try vault.saveSource(src)
        refreshAll()
    }

    /// Called after a source is forgotten (the organizer drops or un-cites what came from it).
    public var onSourceForgotten: ((UUID) -> Void)?
    /// Called with the source before and after a transcript correction (citations are re-anchored).
    public var onSourceCorrected: ((Source, Source) -> Void)?
    /// Sources corrected in Notebook since launch: only their ids, kept while the vault is locked, so a
    /// capture finished on a locked iPhone knows its vault copy holds a correction it can't read yet.
    public private(set) var correctedSourceIds = Set<UUID>()
    /// Each source's revision when the vault was last read, or a correction to it was saved, kept while
    /// it is locked, so work begun on a transcript can tell whether it changed in Notebook before the
    /// iPhone locked.
    public private(set) var lastReadRevisions: [UUID: Int64] = [:]

    public enum QuickCaptureSaveResult: Equatable, Sendable {
        case saved
        /// Sealed to the vault's public key while protected data was unavailable; merged after unlock.
        case stagedWhileLocked
        /// Forgotten from the Notebook (where its checkpoint showed) before it was finished: not saved.
        case forgotten
    }

    /// Saves the transcript of a spoken thought (`docs/product-spec.md`, Spoken capture). A correction made
    /// to its checkpoint in the Notebook while it was being spoken is kept, so the copy in `sources` may
    /// differ from `source`. While the iPhone is locked the source is sealed with the vault's public key and
    /// merged on the next unlock. `playback` is the compressed audio `source.retainedAudio` describes
    /// (`Source.withCaptureAudio`); it is sealed with the copy, and without it no audio is kept.
    @discardableResult
    public func saveQuickCapture(_ source: Source, playback: Data? = nil) throws -> QuickCaptureSaveResult {
        let text = source.segments.map(\.text).joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VaultError.corruptedRecord("There is no text to save.")
        }
        guard text.utf8.count <= kMaxTextBytes else { throw VaultError.corruptedRecord("Text must fit in 16 KiB.") }
        let (source, playback) = Self.audioIfCarried(source, playback: playback)
        if vault.isUnlocked {
            guard !vault.wasForgotten(source.id) else {
                vault.discardStagedCopy(of: source)
                return .forgotten
            }
            do {
                try vault.saveFinishedCapture(source, playback: playback)
                // A checkpoint sealed while it was being spoken is older than this copy (the merge would
                // skip it anyway).
                vault.discardStagedCopy(of: source)
                refreshAll()
                return .saved
            } catch VaultError.locked, VaultError.keyUnavailable {
                // Protected data went away mid-save: fall through to sealed staging.
            }
        }
        try vault.stageSourceWhileLocked(source, playback: playback)
        refreshAll()
        return sources.contains(where: { $0.id == source.id }) ? .saved : .stagedWhileLocked
    }

    /// Seals the transcript of a thought that is still being spoken, without reloading the vault, so it
    /// survives the app being closed (merged like any sealed capture at the next load). The finished
    /// capture's `saveQuickCapture` replaces it. `playback` is the audio heard so far, as in `saveQuickCapture`.
    public func checkpointQuickCapture(_ source: Source, playback: Data? = nil) throws {
        let text = source.segments.map(\.text).joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= kMaxTextBytes else { return }
        let (source, playback) = Self.audioIfCarried(source, playback: playback)
        try vault.stageSourceWhileLocked(source, isCheckpoint: true, playback: playback)
    }

    /// A spoken capture describes audio only when its bytes come with it.
    private static func audioIfCarried(_ source: Source, playback: Data?) -> (Source, Data?) {
        if let playback, !playback.isEmpty, !source.retainedAudio.isEmpty { return (source, playback) }
        var copy = source
        copy.retainedAudio = []
        return (copy, nil)
    }

    /// Applies Speak's Keep audio choice to the audio of every capture saved so far, and to later loads
    /// (spec: Spoken capture): a shorter period expires older audio, "Don't keep" deletes it, and a longer
    /// one keeps audio that hasn't expired yet for longer. While the vault is locked it applies at unlock.
    public func applyQuickCaptureAudioRetention(_ retention: QuickCaptureAudioRetention, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        quickCaptureAudioRetention = retention
        guard vault.isUnlocked else { return }
        refreshAll(nowMs: nowMs)
    }

    /// For an app left open: deletes kept audio whose date has passed, as each load does.
    public func expireAudioIfDue(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        let due = sources.contains { source in
            source.retainedAudio.contains { $0.state == .available && $0.availability(at: nowMs) == .expired }
        }
        guard due, vault.isUnlocked else { return }
        refreshAll(nowMs: nowMs)
    }

    /// How many saved captures would lose their audio now if `retention` were chosen.
    public func capturesLosingAudio(under retention: QuickCaptureAudioRetention, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int {
        sources.filter { source in
            source.retainedAudio.contains { chunk in
                guard chunk.retention == .quickCaptureKept, chunk.availability(at: nowMs) == .available else { return false }
                guard retention.keepsAudio else { return true }
                return retention.expiresAtMs(capturedAtMs: chunk.capturedAtMs).map { nowMs >= $0 } ?? false
            }
        }.count
    }

    public func importFile(from url: URL, allowForgottenReimport: Bool = false) throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let ext = url.pathExtension.lowercased()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        try forgetStore.checkCanImport(data, allowForgottenReimport: allowForgottenReimport)

        if let mime = ["m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav", "mp3": "audio/mpeg", "caf": "audio/x-caf"][ext] {
            let file = try AVAudioFile(forReading: url)
            let rate = file.fileFormat.sampleRate
            guard rate > 0, file.length > 0 else { throw VaultError.corruptedRecord("Unreadable audio format.") }
            let seconds = Double(file.length) / rate
            let samples = Int64(seconds * Double(kSampleRate))
            let cov = Coverage(phase: .stopped, sample: samples, lastAt: nowMs, speechSamples: samples, mode: .dictaphone)
            let rec = try pendingStore.enqueueAudio(
                aacData: data,
                createdAtMs: nowMs,
                mode: .dictaphone,
                processPolicy: .onStop,
                bufferPolicy: .off,
                coverage: cov,
                bookmarks: [],
                durationMs: max(1, Int64(seconds * 1000)),
                samplesCount: Int(samples),
                route: .held,
                importFormat: (mime, Int(rate))
            )
            importedPayloadHashesBySource[rec.id] = data
            pendingRecords = (try? pendingStore.listRecords()) ?? []
            statusBanner = "Imported audio is encrypted and queued. Choose on-device transcription or authorize this item in Notebook."
            return
        }

        guard data.count <= kMaxTextBytes else {
            throw VaultError.corruptedRecord("Import is larger than 16 KiB.")
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw VaultError.corruptedRecord("Choose plain UTF-8 text, not a binary document.")
        }
        let cleaned = decoded.replacingOccurrences(of: "\u{FEFF}", with: "").replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw VaultError.corruptedRecord("Selected text file is empty.")
        }
        let src = Source(
            createdAt: nowMs,
            origin: .import,
            text: cleaned
        )
        importedPayloadHashesBySource[src.id] = data
        try vault.saveSource(src)
        refreshAll()
    }

    public func enqueueCompletedCapture(
        aacData: Data,
        createdAtMs: Int64,
        mode: CaptureMode,
        processPolicy: DictaphoneProcessPolicy,
        bufferPolicy: RollingBufferPolicy,
        coverage: Coverage,
        shouldProcessImmediately: Bool,
        route: AudioProcessingRoute = .local
    ) throws {
        let keptSamples = mode == .companion ? coverage.speechSamples : coverage.sample
        let durationMs = max(keptSamples * 1000 / Int64(kSampleRate), 1)
        let sourceId = UUID()
        let finalizedBookmarks = coverage.pendingBookmarks.map { pb in
            Bookmark(
                id: pb.id,
                sourceId: sourceId,
                atMs: pb.atMs,
                sample: pb.sample,
                createdAt: pb.createdAt,
                note: pb.note
            )
        }
        let rec = try pendingStore.enqueueAudio(
            aacData: aacData,
            createdAtMs: createdAtMs,
            mode: mode,
            processPolicy: processPolicy,
            bufferPolicy: bufferPolicy,
            coverage: coverage,
            bookmarks: finalizedBookmarks,
            durationMs: durationMs,
            samplesCount: Int(keptSamples),
            route: route
        )
        pendingRecords = (try? pendingStore.listRecords()) ?? []
        if shouldProcessImmediately {
            startForegroundProcessNow(only: rec.id)
        }
    }

    public func startForegroundProcessNow(forceLocalForThisRun: Bool = false, only id: UUID? = nil) {
        foregroundProcessTask?.cancel()
        let run = UUID()
        foregroundRun = run
        isProcessingNow = true
        lastProviderError = nil
        let pending = pendingStore
        let transcriber = self.transcriber
        foregroundProcessTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.foregroundRun == run { self.isProcessingNow = false } }
            await self.drainPendingQueue(
                pendingStore: pending,
                transcriber: transcriber,
                forceLocalOverride: forceLocalForThisRun,
                only: id,
                eligibilityCheck: { true }
            )
        }
    }

    public func cancelForegroundProcessNow() {
        foregroundProcessTask?.cancel()
        foregroundProcessTask = nil
        isProcessingNow = false
        statusBanner = "Foreground processing cancelled; remaining audio stays queued."
    }

    public func runAutomaticChargingPass(allowCloud: Bool = true, eligibility: @MainActor () -> PowerThermalEligibility) async {
        guard eligibility().canRunAutomaticInference else { return }
        await drainPendingQueue(
            pendingStore: pendingStore,
            transcriber: transcriber,
            forceLocalOverride: false,
            allowCloud: allowCloud,
            eligibilityCheck: { eligibility().canRunAutomaticInference }
        )
    }

    private func drainPendingQueue(
        pendingStore: PendingCaptureStore,
        transcriber: OnDeviceSpeechTranscriber,
        forceLocalOverride: Bool,
        only id: UUID? = nil,
        allowCloud: Bool = true,
        eligibilityCheck: @MainActor () -> Bool
    ) async {
        let records = (try? pendingStore.listRecords()) ?? []
        for item in records where id == nil || id == item.id {
            if Task.isCancelled || !eligibilityCheck() {
                statusBanner = "Processing checkpointed; remaining pending audio preserved."
                break
            }
            guard processingIDs.insert(item.id).inserted else { continue }
            defer { processingIDs.remove(item.id) }
            do {
                // Re-read after each suspension: a grant may have changed since we listed the queue.
                guard let rec = try pendingStore.listRecords().first(where: { $0.id == item.id }) else { continue }
                if vault.alreadyHandledRecording(rec.id) {
                    try pendingStore.removeRecord(id: rec.id)
                    refreshAll()
                    continue
                }
                if isVaultLocked && vault.hasStagedCopy(of: rec.id) { continue }
                pendingFailures.removeValue(forKey: rec.id)
                let route = forceLocalOverride ? .local : rec.processingRoute ?? .held
                let cloud = route != .local
                if cloud && !allowCloud { continue }
                if cloud, let failure = audioRouteFailure(route, mode: rec.mode, id: rec.id) {
                    lastProviderError = failure
                    statusBanner = failure.message
                    if !isVaultLocked { pendingFailures[rec.id] = failure.message }
                    continue
                }
                let aacData = try pendingStore.decryptPendingAudio(for: rec)
                let segs: [Segment]
                let transcriptionBadge: String
                if cloud {
                    let config = providerSettings.cloudConfigs[.speechAsr]
                    let duration = max(rec.durationMs / 1000, 1)
                    statusBanner = EgressBadges.cloudAudio(durationSeconds: duration, destination: config?.destinationLabel ?? "")
                    let cloudOutcome = await coordinator.cloudProvider.transcribeAudio(
                        audioBytes: aacData,
                        codec: String(rec.audioCodec.dropFirst("audio/".count)),
                        sampleRate: rec.inputSampleRate ?? kSampleRate,
                        durationSeconds: duration,
                        config: config,
                        deviceUnlocked: !isVaultLocked,
                        allowLockedCloudAsr: providerSettings.allowLockedCloudAsr
                    )
                    switch cloudOutcome {
                    case .success(let cloudSegs, let badge, _):
                        segs = cloudSegs
                        transcriptionBadge = badge
                    case .failure(let err):
                        // Zero silent fallback: keep pending audio queued and surface explicit error
                        lastProviderError = err
                        statusBanner = err.message
                        if !isVaultLocked { pendingFailures[rec.id] = err.message }
                        continue
                    }
                } else {
                    transcriptionBadge = EgressBadges.offline
                    segs = try await transcriber.transcribe(aacData: aacData, durationMs: rec.durationMs)
                }
                guard let current = try pendingStore.listRecords().first(where: { $0.id == rec.id }),
                      current.processingRoute == rec.processingRoute,
                      !cloud || audioRouteFailure(route, mode: rec.mode, id: rec.id) == nil else { continue }
                if Task.isCancelled || !eligibilityCheck() {
                    try? pendingStore.updateCheckpoint(id: rec.id, checkpointedSegmentCount: segs.count)
                    break
                }

                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let origin: Origin = (rec.mode == .dictaphone) ? .dictaphone : .listening
                var retainedChunks: [RetainedAudioChunk] = []
                let sourceId = rec.id
                let mappedBookmarks = rec.bookmarks.map { b in
                    Bookmark(id: b.id, sourceId: sourceId, atMs: b.atMs, sample: b.sample, createdAt: b.createdAt, note: b.note)
                }

                if rec.mode == .dictaphone {
                    let chunk = RetainedAudioChunk(
                        sequence: 1,
                        startMs: 0,
                        endMs: rec.durationMs,
                        samples: rec.samplesCount,
                        codec: rec.audioCodec,
                        bitrateBps: rec.bitrateBps,
                        capturedAtMs: rec.createdAtMs + rec.durationMs,
                        retention: .dictaphoneKept,
                        expiresAtMs: nil,
                        bytes: Int64(aacData.count),
                        state: .available
                    )
                    retainedChunks = [chunk]
                } else if let retentionWindowMs = rec.bufferPolicy.durationMs {
                    let capturedEnd = rec.createdAtMs + rec.durationMs
                    let chunk = RetainedAudioChunk(
                        sequence: 1,
                        startMs: 0,
                        endMs: rec.durationMs,
                        samples: rec.samplesCount,
                        codec: rec.audioCodec,
                        bitrateBps: rec.bitrateBps,
                        capturedAtMs: capturedEnd,
                        retention: .companionRolling,
                        expiresAtMs: capturedEnd + retentionWindowMs,
                        bytes: Int64(aacData.count),
                        state: .available
                    )
                    retainedChunks = [chunk]
                }

                var cov = rec.coverage
                cov.pendingBookmarks = []
                var builtSource = Source(
                    id: sourceId,
                    createdAt: rec.createdAtMs,
                    origin: origin,
                    revision: 1,
                    segments: segs,
                    coverage: cov,
                    bookmarks: mappedBookmarks,
                    retainedAudio: retainedChunks
                )
                builtSource.transcriptionBadge = transcriptionBadge
                builtSource.importedAudio = rec.importedAudio

                let keepPlayback = retainedChunks.first?.availability(at: nowMs) == .available
                if isVaultLocked {
                    try vault.stageSourceWhileLocked(builtSource, playback: keepPlayback ? aacData : nil)
                } else if !vault.alreadyHandledRecording(sourceId) {
                    if keepPlayback { try vault.storeRetainedAudio(sourceId: sourceId, sequence: 1, audioBytes: aacData) }
                    try vault.saveSource(builtSource)
                }
                try pendingStore.removeRecord(id: rec.id)
                statusBanner = transcriptionBadge
                refreshAll(nowMs: nowMs)
            } catch {
                let message = "Pending transcription deferred: \(error.localizedDescription)"
                statusBanner = message
                if !isVaultLocked { pendingFailures[item.id] = message }
                continue
            }
        }
    }

    public func correctSegment(sourceId: UUID, segmentId: UUID, newText: String) throws {
        invalidateQuestion()
        let before = sources.first(where: { $0.id == sourceId })
        let corrected = try vault.correctSegment(sourceId: sourceId, segmentId: segmentId, newText: newText)
        // The saved correction is the transcript from now on, even if reading the vault back fails
        // (protected data can go away right after the write): work begun on the older words must see it.
        correctedSourceIds.insert(sourceId)
        lastReadRevisions[sourceId] = max(lastReadRevisions[sourceId] ?? corrected.revision, corrected.revision)
        if let i = sources.firstIndex(where: { $0.id == sourceId }) { sources[i] = corrected }
        coordinator.clearDerivedCaches()
        refreshAll()
        if let before { onSourceCorrected?(before, corrected) }
        if let prev = lastAnswer {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let map = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
            let allCitations = prev.claims.flatMap(\.citations)
            let anyInvalid = allCitations.contains { c in
                CitationVerifier.verify(span: c.span, sourcesById: map, window: prev.coverage.window, nowMs: nowMs) == nil
            }
            if anyInvalid {
                lastAnswer = nil
                statusBanner = "Source corrected; stale answer citations invalidated."
            }
        }
    }

    public func deleteAudioOnly(sourceId: UUID) throws {
        stopSourceAudio()
        _ = try vault.deleteRetainedAudioOnly(sourceId)
        refreshAll()
    }

    public func forgetSource(id: UUID) throws {
        invalidateQuestion()
        stopSourceAudio()
        if let rawImported = importedPayloadHashesBySource.removeValue(forKey: id) {
            try? forgetStore.recordForgottenImport(rawImported)
        }
        try vault.forgetSource(id)
        try index.removeSource(id)
        coordinator.clearDerivedCaches()
        lastAnswer = nil
        refreshAll()
        onSourceForgotten?(id)
    }

    public func fileRecording(_ filing: RecordingFiling, id: UUID, revision: Int64) throws {
        if let source = try vault.fileRecording(filing, id: id, revision: revision),
           let i = sources.firstIndex(where: { $0.id == id }) {
            sources[i] = source
        }
    }

    public func runSearch(query: String, section: NotebookSection? = nil) {
        guard !isVaultLocked else { return }
        let scoped = sources.filter { section == nil || $0.notebookSection == section }
        let byId = Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, $0) })
        searchHits = (try? index.search(query: query, sourcesById: byId, options: RecallSearchOptions(useEmbeddings: true, limit: 10))) ?? []
    }

    public func askQuestion(_ question: String, windowKind: TimeWindowKind, forceLocalThisRequest: Bool = false) async {
        guard !isVaultLocked else { return }
        let request = UUID()
        questionRequest = request
        questionEgress = nil
        lastProviderError = nil
        let pendingItems = pendingRecords.map { $0.asPendingAudioItem() }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let spec = TimeWindowSpec(kind: windowKind, timeZone: .current)
        let outcome = await coordinator.ask(
            question: question,
            windowSpec: spec,
            sources: sources,
            pendingItems: pendingItems,
            nowMs: nowMs,
            deviceUnlocked: !isVaultLocked,
            useEmbeddings: true,
            oneShotLocalOverride: forceLocalThisRequest,
            onEgress: { self.questionEgress = $0 }
        )
        guard request == questionRequest, !isVaultLocked else { return }
        questionEgress = nil
        switch outcome {
        case .success(let ans, _, _):
            lastAnswer = ans
        case .failure(let err):
            lastAnswer = nil
            lastProviderError = err
        }
    }

    private func invalidateQuestion() {
        questionRequest = nil
        questionEgress = nil
        lastAnswer = nil
    }

    private func audioRouteFailure(_ route: AudioProcessingRoute, mode: CaptureMode, id: UUID?) -> ProviderFailure? {
        if route == .local {
            return transcriber.isReady ? nil : ProviderFailure(code: .localModelUnavailable,
                message: "On-device speech is unavailable. Allow Speech Recognition and check on-device language support.")
        }
        guard providerSettings.permits(route, mode: mode, recordingID: id) else {
            return ProviderFailure(code: .consentRequired,
                message: "Audio stays queued. Choose on-device processing or authorize this recording for the configured provider.",
                canOfferExplicitLocalAction: true)
        }
        return coordinator.cloudProvider.audioSetupFailure(config: providerSettings.cloudConfigs[.speechAsr],
            deviceUnlocked: !isVaultLocked, allowLockedCloudAsr: providerSettings.allowLockedCloudAsr)
    }

    public func recorderPreflight(mode: CaptureMode, route: AudioProcessingRoute) -> String? {
        if let failure = audioRouteFailure(route, mode: mode, id: route.recordingID) { return failure.message }
        do { try pendingStore.checkWritable(); return nil }
        catch { return "Protected recording storage is not writable. Unlock and check free space." }
    }

    public func mayUpload(_ rec: PendingAudioRecord) -> Bool {
        providerSettings.permits(rec.processingRoute ?? .held, mode: rec.mode, recordingID: rec.id)
    }

    private func checkDestination(_ config: CloudEndpointConfig?) throws {
        guard !isVaultLocked, let config, config == providerSettings.cloudConfigs[.speechAsr] else {
            throw VaultError.corruptedRecord("Unlock and review the current speech destination before authorizing.")
        }
        if let err = coordinator.cloudProvider.audioSetupFailure(config: config, deviceUnlocked: true, allowLockedCloudAsr: false) {
            throw VaultError.corruptedRecord(err.message)
        }
    }

    public func setModeCloud(_ mode: CaptureMode, destination: CloudEndpointConfig?) throws {
        var copy = providerSettings
        var grants = copy.modeGrants ?? [:]
        if let destination {
            try checkDestination(destination)
            grants[mode] = UUID()
        } else {
            grants.removeValue(forKey: mode)
        }
        copy.modeGrants = grants
        try persistSettings(copy)
    }

    public func approveOneRecording(id: UUID, destination: CloudEndpointConfig) throws -> AudioProcessingRoute {
        try checkDestination(destination)
        let generation = providerSettings.recordingGeneration ?? UUID()
        if providerSettings.recordingGeneration == nil {
            var copy = providerSettings
            copy.recordingGeneration = generation
            try persistSettings(copy)
        }
        return .recording(id: id, generation: generation, approval: UUID())
    }

    public func setPendingCloud(id: UUID, destination: CloudEndpointConfig?) throws {
        guard !isVaultLocked else { throw VaultError.locked }
        let route = try destination.map { try approveOneRecording(id: id, destination: $0) } ?? .held
        try pendingStore.setRoute(route, id: id)
        if processingIDs.contains(id) { coordinator.cloudProvider.cancelAllInFlight() }
        pendingRecords = try pendingStore.listRecords()
    }

    public func clearProviderKey() throws {
        var copy = providerSettings
        copy.offlineOnly = true
        try persistSettings(copy)
        try credentialStore.removeApiKey(credentialKeyId: "default-byok", credentialClass: .vaultCloud)
        try credentialStore.removeApiKey(credentialKeyId: "default-byok", credentialClass: .pendingCloudAsr)
    }

    public func discardPending(id: UUID) throws {
        guard !isVaultLocked else { throw VaultError.locked }
        if processingIDs.contains(id) { coordinator.cloudProvider.cancelAllInFlight() }
        try pendingStore.removeRecord(id: id)
        importedPayloadHashesBySource.removeValue(forKey: id)
        pendingRecords = try pendingStore.listRecords()
    }

    public func updateProviderSettings(_ updated: ProviderSettings) {
        var copy = updated
        copy.modeGrants = providerSettings.modeGrants
        copy.recordingGeneration = providerSettings.recordingGeneration
        do { try persistSettings(copy) }
        catch { statusBanner = error.localizedDescription }
    }

    func persistSettings(_ requested: ProviderSettings) throws {
        var updated = requested
        for (cap, config) in updated.cloudConfigs where config != providerSettings.cloudConfigs[cap] {
            guard config.requestURL != nil else {
                throw VaultError.corruptedRecord("Use an HTTPS provider URL without embedded credentials or a fragment.")
            }
        }
        if updated.offlineOnly || updated.cloudConfigs[.speechAsr] != providerSettings.cloudConfigs[.speechAsr] {
            updated.modeGrants = nil
            updated.recordingGeneration = nil
            updated.allowLockedCloudAsr = false
        }
        if updated.offlineOnly || updated.cloudConfigs[.questionAnswering] != providerSettings.cloudConfigs[.questionAnswering] {
            updated.selections[.questionAnswering] = .local
        }
        do {
            try ProtectedFileSystem.writeProtected(JSONEncoder().encode(updated), to: settingsFileURL, protection: .classCUntilFirstUserAuth)
        } catch {
            // Don't leave network calls enabled in memory after a failed revocation.
            applySettings(ProviderSettings())
            if FileManager.default.fileExists(atPath: settingsFileURL.path) { try FileManager.default.removeItem(at: settingsFileURL) }
            throw error
        }
        let dropLockedKey = !updated.allowLockedCloudAsr && providerSettings.allowLockedCloudAsr
        applySettings(updated)
        if dropLockedKey {
            try credentialStore.removeApiKey(credentialKeyId: "default-byok", credentialClass: .pendingCloudAsr)
        }
    }

    private func applySettings(_ updated: ProviderSettings) {
        if providerSettings != updated { invalidateQuestion() }
        providerSettings = updated
        offlineBox.value = updated.offlineOnly
        coordinator.updateSettings(updated)
        onPendingRoutingChange?()
    }

    /// Plays a source's kept audio from `offsetMs`, decrypted in memory. Expired or deleted audio never
    /// plays, even before cleanup has removed it.
    public func playSourceAudio(source: Source, offsetMs: Int64) {
        if let reason = audioPlaybackBlocked?() {
            statusBanner = reason
            return
        }
        let current = sources.first(where: { $0.id == source.id }) ?? source
        do {
            try audioPlayer.play(source: current, vault: vault, offsetMs: offsetMs)
            playingSourceId = current.id
            statusBanner = nil
        } catch {
            playingSourceId = nil
            statusBanner = error.localizedDescription
        }
    }

    public func stopSourceAudio() {
        audioPlayer.stop()
        playingSourceId = nil
    }

    private func rebuildDerivedLayers(nowMs: Int64) {
        let zone = TimeZone.current
        self.episodes = sources.flatMap { deriveEpisodes(source: $0, timeZone: zone) }
        self.episodeCards = sources.flatMap { coordinator.ensureEpisodeCards(source: $0, timeZone: zone) }
        let todayKey = LocalDateFormatting.localDayString(epochMs: nowMs, timeZone: zone)
        if case .success(let digest, _, _) = coordinator.localProvider.buildDailyDigest(localDay: todayKey, timeZone: zone, sources: sources) {
            self.todayDigest = digest
        } else {
            self.todayDigest = nil
        }
    }
}
