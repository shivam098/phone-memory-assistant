import CryptoKit
import Foundation
import Security

public enum VaultError: Error, LocalizedError, Sendable {
    case locked
    case keyUnavailable(String)
    case corruptedRecord(String)
    case forgottenImportBlocked(String)
    case missingAudioChunk(String)

    public var errorDescription: String? {
        switch self {
        case .locked: return "Memory vault is locked."
        case .keyUnavailable(let detail): return "Cryptographic key unavailable: \(detail)"
        case .corruptedRecord(let detail): return "Encrypted record failed authentication: \(detail)"
        case .forgottenImportBlocked(let msg): return msg
        case .missingAudioChunk(let msg): return msg
        }
    }
}

/// Two-class protection tiers across iOS and macOS (`docs/product-spec.md`).
public enum KeyProtectionTier: String, Sendable {
    /// Vault & unlocked cloud keys: WhenUnlockedThisDeviceOnly (Class A).
    case vaultUnlockedOnly = "VAULT_UNLOCKED_ONLY"
    /// Pending capture & opted-in locked Cloud ASR keys: AfterFirstUnlockThisDeviceOnly (Class C).
    case pendingAfterFirstUnlock = "PENDING_AFTER_FIRST_UNLOCK"
}

public protocol KeyMaterialStore: Sendable {
    func saveKey(_ data: Data, account: String, tier: KeyProtectionTier) throws
    func loadKey(account: String, tier: KeyProtectionTier) throws -> Data?
    func deleteKey(account: String, tier: KeyProtectionTier) throws
}

/// Thread-safe in-memory key store supporting deterministic lock/unlock testing.
public final class InMemoryKeyMaterialStore: KeyMaterialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var deviceLocked: Bool = false

    public init() {}

    public func setDeviceLocked(_ locked: Bool) {
        lock.lock()
        defer { lock.unlock() }
        deviceLocked = locked
    }

    public var isDeviceLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return deviceLocked
    }

    private func compositeKey(_ account: String, _ tier: KeyProtectionTier) -> String {
        "\(tier.rawValue)::\(account)"
    }

    public func saveKey(_ data: Data, account: String, tier: KeyProtectionTier) throws {
        lock.lock()
        defer { lock.unlock() }
        if tier == .vaultUnlockedOnly && deviceLocked {
            throw VaultError.locked
        }
        storage[compositeKey(account, tier)] = data
    }

    public func loadKey(account: String, tier: KeyProtectionTier) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if tier == .vaultUnlockedOnly && deviceLocked {
            throw VaultError.locked
        }
        return storage[compositeKey(account, tier)]
    }

    public func deleteKey(account: String, tier: KeyProtectionTier) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: compositeKey(account, tier))
    }
}

/// Apple Data Protection Keychain adapter (`kSecUseDataProtectionKeychain`, non-synchronizing, `ThisDeviceOnly`).
public final class AppleKeychainStore: KeyMaterialStore, Sendable {
    public let service: String

    public init(service: String = "dev.phonememory.apple.keys") {
        self.service = service
    }

    private func accessibilityAttr(for tier: KeyProtectionTier) -> CFString {
        switch tier {
        case .vaultUnlockedOnly:
            return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .pendingAfterFirstUnlock:
            return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    public func saveKey(_ data: Data, account: String, tier: KeyProtectionTier) throws {
        try deleteKey(account: account, tier: tier)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(service).\(tier.rawValue)",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessible as String: accessibilityAttr(for: tier),
            kSecValueData as String: data
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw VaultError.keyUnavailable("Keychain SecItemAdd status \(status)")
        }
    }

    public func loadKey(account: String, tier: KeyProtectionTier) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(service).\(tier.rawValue)",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecInteractionNotAllowed { throw VaultError.locked }
        guard status == errSecSuccess, let data = item as? Data else {
            throw VaultError.keyUnavailable("Keychain SecItemCopyMatching status \(status)")
        }
        return data
    }

    public func deleteKey(account: String, tier: KeyProtectionTier) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(service).\(tier.rawValue)",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw VaultError.keyUnavailable("Keychain SecItemDelete status \(status)")
        }
    }
}

/// AES-256-GCM authenticated envelope helper (`nonce(12) || ciphertext || tag(16)`).
public enum AesGcmBox {
    public static func generateKeyData() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func seal(_ plaintext: Data, keyData: Data, aad: Data = Data()) throws -> Data {
        let key = SymmetricKey(data: keyData)
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw VaultError.corruptedRecord("Failed to assemble AES-GCM combined envelope")
        }
        return combined
    }

    public static func open(_ combined: Data, keyData: Data, aad: Data = Data()) throws -> Data {
        let key = SymmetricKey(data: keyData)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw VaultError.corruptedRecord("AES-GCM authentication failed: \(error.localizedDescription)")
        }
    }
}

/// Hybrid P-256 ECDH + HKDF-SHA256 + AES-256-GCM sealer so locked background capture/ASR
/// can encrypt outputs to the vault's public key without holding the vault private key.
public enum HybridVaultSealer {
    private struct Envelope: Codable {
        var ephemeralPublicKeyRaw: Data
        var ciphertext: Data
    }

    public static func generateKeyPair() -> (privateKeyRaw: Data, publicKeyRaw: Data) {
        let priv = P256.KeyAgreement.PrivateKey()
        return (priv.rawRepresentation, priv.publicKey.rawRepresentation)
    }

    public static func sealToPublicKey(_ plaintext: Data, recipientPublicKeyRaw: Data, info: Data = Data("phone-memory-vault-v1".utf8)) throws -> Data {
        let recipientPub = try P256.KeyAgreement.PublicKey(rawRepresentation: recipientPublicKeyRaw)
        let ephemeralPriv = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeralPriv.sharedSecretFromKeyAgreement(with: recipientPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: ephemeralPriv.publicKey.rawRepresentation,
            sharedInfo: info,
            outputByteCount: 32
        )
        let symData = symKey.withUnsafeBytes { Data($0) }
        let ct = try AesGcmBox.seal(plaintext, keyData: symData, aad: info)
        let env = Envelope(ephemeralPublicKeyRaw: ephemeralPriv.publicKey.rawRepresentation, ciphertext: ct)
        return try JSONEncoder().encode(env)
    }

    public static func openWithPrivateKey(_ sealedEnvelope: Data, recipientPrivateKeyRaw: Data, info: Data = Data("phone-memory-vault-v1".utf8)) throws -> Data {
        let env = try JSONDecoder().decode(Envelope.self, from: sealedEnvelope)
        let recipientPriv = try P256.KeyAgreement.PrivateKey(rawRepresentation: recipientPrivateKeyRaw)
        let ephemeralPub = try P256.KeyAgreement.PublicKey(rawRepresentation: env.ephemeralPublicKeyRaw)
        let shared = try recipientPriv.sharedSecretFromKeyAgreement(with: ephemeralPub)
        let symKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: env.ephemeralPublicKeyRaw,
            sharedInfo: info,
            outputByteCount: 32
        )
        let symData = symKey.withUnsafeBytes { Data($0) }
        return try AesGcmBox.open(env.ciphertext, keyData: symData, aad: info)
    }
}

/// Applies backup exclusion (`isExcludedFromBackup = true`) and iOS file protection classes where supported.
public enum ProtectedFileSystem {
    public enum ProtectionLevel: Sendable {
        case classAComplete
        case classBCompleteUnlessOpen
        case classCUntilFirstUserAuth
    }

    public static func prepareDirectory(_ url: URL, excludeSpotlight: Bool = true) throws {
        let fm = FileManager.default
        let targetDir: URL
        if excludeSpotlight && !url.lastPathComponent.hasSuffix(".noindex") {
            targetDir = url
        } else {
            targetDir = url
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        excludeFromBackup(targetDir)
    }

    public static func excludeFromBackup(_ url: URL) {
        var mutableUrl = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableUrl.setResourceValues(values)
    }

    public static func writeProtected(_ data: Data, to url: URL, protection: ProtectionLevel) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        switch protection {
        case .classAComplete:
            options.insert(.completeFileProtection)
        case .classBCompleteUnlessOpen:
            options.insert(.completeFileProtectionUnlessOpen)
        case .classCUntilFirstUserAuth:
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        }
        #endif
        try data.write(to: url, options: options)
        excludeFromBackup(url)
    }
}

/// Encrypted append-only / atomic source journal + decrypting retained audio vault.
public final class EncryptedVault: @unchecked Sendable {
    private enum JournalEntry: Codable {
        case upsertSource(Source)
        /// A forgotten source; staged copies of it are never merged back.
        case deleteSource(UUID)
        /// The source's copy is a checkpoint of a capture that was still being spoken, so a later
        /// checkpoint or the finished transcript may replace it.
        case checkpointCopy(UUID, sequence: Int64)
    }

    /// A staged copy: a finished source (`checkpoint == nil`) or a checkpoint taken while it was spoken.
    private struct StagedSource: Codable {
        var source: Source
        var checkpoint: Int64?
    }

    private let lockQueue = NSLock()
    public let directory: URL
    private let keyStore: KeyMaterialStore
    private let vaultKeyAccount = "vault-master-aes256"
    private let hybridPrivAccount = "vault-hybrid-p256-priv"
    private let hybridPubFile: URL
    private let journalFile: URL
    private let stagedDir: URL
    private let audioDir: URL

    private var sourcesMap: [UUID: Source] = [:]
    private var checkpointCopies: [UUID: Int64] = [:]
    private var forgottenIds: Set<UUID> = []
    private var lastCheckpointSequence: Int64 = 0
    private var isOpenState: Bool = false

    public init(directory: URL, keyStore: KeyMaterialStore) throws {
        self.directory = directory
        self.keyStore = keyStore
        self.hybridPubFile = directory.appendingPathComponent("vault-pub.bin")
        self.journalFile = directory.appendingPathComponent("journal.enc")
        self.stagedDir = directory.appendingPathComponent("staged-sealed", isDirectory: true)
        self.audioDir = directory.appendingPathComponent("retained-audio", isDirectory: true)
        try ProtectedFileSystem.prepareDirectory(directory)
        try ProtectedFileSystem.prepareDirectory(stagedDir)
        try ProtectedFileSystem.prepareDirectory(audioDir)
    }

    public var isUnlocked: Bool {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        return isOpenState
    }

    private func ensureVaultKeyUnlocked() throws -> Data {
        let vaultKey: Data
        if let existing = try keyStore.loadKey(account: vaultKeyAccount, tier: .vaultUnlockedOnly) {
            vaultKey = existing
        } else {
            vaultKey = AesGcmBox.generateKeyData()
            try keyStore.saveKey(vaultKey, account: vaultKeyAccount, tier: .vaultUnlockedOnly)
        }
        try ensureSealingPublicKeyLocked()
        return vaultKey
    }

    /// Keychain items outlive a deleted app on iOS but `vault-pub.bin` doesn't, so after a reinstall the
    /// public key is rebuilt from the kept private key; without it nothing could be sealed while locked.
    private func ensureSealingPublicKeyLocked() throws {
        if let privRaw = try keyStore.loadKey(account: hybridPrivAccount, tier: .vaultUnlockedOnly),
           let priv = try? P256.KeyAgreement.PrivateKey(rawRepresentation: privRaw) {
            let pub = priv.publicKey.rawRepresentation
            if (try? Data(contentsOf: hybridPubFile)) != pub {
                try ProtectedFileSystem.writeProtected(pub, to: hybridPubFile, protection: .classCUntilFirstUserAuth)
            }
            return
        }
        let (priv, pub) = HybridVaultSealer.generateKeyPair()
        try keyStore.saveKey(priv, account: hybridPrivAccount, tier: .vaultUnlockedOnly)
        try ProtectedFileSystem.writeProtected(pub, to: hybridPubFile, protection: .classCUntilFirstUserAuth)
    }

    public func unlockAndLoad() throws -> [Source] {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        let keyData = try ensureVaultKeyUnlocked()
        if FileManager.default.fileExists(atPath: journalFile.path) {
            let raw = try Data(contentsOf: journalFile)
            let plain = try AesGcmBox.open(raw, keyData: keyData, aad: Data("journal-v1".utf8))
            let entries = try JSONDecoder().decode([JournalEntry].self, from: plain)
            var rebuilt: [UUID: Source] = [:]
            var checkpoints: [UUID: Int64] = [:]
            var forgotten = Set<UUID>()
            for e in entries {
                switch e {
                case .upsertSource(let src): rebuilt[src.id] = src
                case .deleteSource(let id):
                    rebuilt.removeValue(forKey: id)
                    forgotten.insert(id)
                case .checkpointCopy(let id, let sequence): checkpoints[id] = sequence
                }
            }
            sourcesMap = rebuilt
            checkpointCopies = checkpoints.filter { rebuilt[$0.key] != nil }
            forgottenIds = forgotten
        } else {
            sourcesMap = [:]
            checkpointCopies = [:]
            forgottenIds = []
        }
        isOpenState = true
        try mergeStagedLockedOutputsLocked(vaultKey: keyData)
        return sortedSourcesLocked()
    }

    public func lock() {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        sourcesMap.removeAll()
        checkpointCopies.removeAll()
        forgottenIds.removeAll()
        isOpenState = false
    }

    /// Seals a Source generated while locked (Class B staging) using only the vault's P-256 public key.
    /// Staging the same source again replaces its earlier sealed copy. A checkpoint (`isCheckpoint`) is a
    /// thought still being spoken: it never replaces a finished or corrected copy at the merge.
    public func stageSourceWhileLocked(_ source: Source, isCheckpoint: Bool = false) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        var sequence: Int64?
        if isCheckpoint {
            lastCheckpointSequence = max(Int64(Date().timeIntervalSince1970 * 1000), lastCheckpointSequence + 1)
            sequence = lastCheckpointSequence
        }
        let sealed = try sealForUnlock(try JSONEncoder().encode(StagedSource(source: source, checkpoint: sequence)))
        try ProtectedFileSystem.writeProtected(sealed, to: stagedFile(for: source), protection: .classBCompleteUnlessOpen)
    }

    /// Drops the sealed staged copy of a source that has since been saved directly.
    public func discardStagedCopy(of source: Source) {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        deleteStagedFilesLocked(for: source.id)
    }

    private func stagedFile(for source: Source) -> URL {
        stagedDir.appendingPathComponent("\(source.createdAt)-\(source.id.uuidString).stage")
    }

    private func deleteStagedFilesLocked(for id: UUID) {
        let files = (try? FileManager.default.contentsOfDirectory(at: stagedDir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasSuffix("-\(id.uuidString).stage") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Seals bytes to the vault's P-256 public key. Works while the iPhone is locked (after the first
    /// unlock); only `openSealedAfterUnlock` can read the result.
    public func sealForUnlock(_ plain: Data) throws -> Data {
        guard FileManager.default.fileExists(atPath: hybridPubFile.path) else {
            throw VaultError.keyUnavailable("Vault public key not initialized yet; unlock once first.")
        }
        let pubKey = try Data(contentsOf: hybridPubFile)
        return try HybridVaultSealer.sealToPublicKey(plain, recipientPublicKeyRaw: pubKey)
    }

    /// Opens bytes sealed by `sealForUnlock`. Needs the vault's private key, so only after unlock.
    public func openSealedAfterUnlock(_ sealed: Data) throws -> Data {
        guard let privKey = try keyStore.loadKey(account: hybridPrivAccount, tier: .vaultUnlockedOnly) else {
            throw VaultError.keyUnavailable("The vault's private key isn't available.")
        }
        return try HybridVaultSealer.openWithPrivateKey(sealed, recipientPrivateKeyRaw: privKey)
    }

    /// Moves copies staged while locked into the journal. A staged copy replaces the vault's copy only when
    /// it is newer: a finished transcript replaces a checkpoint and a later checkpoint an earlier one, but
    /// nothing replaces a finished or corrected source or brings back a forgotten one. Staged files are
    /// deleted only after the journal is written, and an unreadable one is left for a later attempt.
    private func mergeStagedLockedOutputsLocked(vaultKey: Data) throws {
        guard let privKey = try keyStore.loadKey(account: hybridPrivAccount, tier: .vaultUnlockedOnly) else { return }
        let files = ((try? FileManager.default.contentsOfDirectory(at: stagedDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "stage" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return }
        var merged: [URL] = []
        var changed = false
        for file in files {
            guard let raw = try? Data(contentsOf: file),
                  let plain = try? HybridVaultSealer.openWithPrivateKey(raw, recipientPrivateKeyRaw: privKey),
                  let staged = Self.decodeStaged(plain) else { continue }
            merged.append(file)
            let id = staged.source.id
            guard !forgottenIds.contains(id) else { continue }
            let isNewer: Bool
            if sourcesMap[id] == nil {
                isNewer = true
            } else if let current = checkpointCopies[id] {
                isNewer = staged.checkpoint.map { $0 > current } ?? true
            } else {
                isNewer = false
            }
            guard isNewer else { continue }
            sourcesMap[id] = staged.source
            checkpointCopies[id] = staged.checkpoint
            changed = true
        }
        if changed {
            try persistJournalLocked(vaultKey: vaultKey)
        }
        for file in merged {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func decodeStaged(_ plain: Data) -> StagedSource? {
        if let staged = try? JSONDecoder().decode(StagedSource.self, from: plain) { return staged }
        // Copies staged before versions were recorded count as the earliest checkpoint.
        return (try? JSONDecoder().decode(Source.self, from: plain)).map { StagedSource(source: $0, checkpoint: 0) }
    }

    public func sources() throws -> [Source] {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        return sortedSourcesLocked()
    }

    /// Whether the source was forgotten (known while the vault is open).
    public func wasForgotten(_ id: UUID) -> Bool {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        return forgottenIds.contains(id)
    }

    private func sortedSourcesLocked() -> [Source] {
        sourcesMap.values.sorted { a, b in
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id.uuidString < b.id.uuidString
        }
    }

    public func saveSource(_ source: Source) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        let vaultKey = try ensureVaultKeyUnlocked()
        sourcesMap[source.id] = source
        checkpointCopies.removeValue(forKey: source.id)
        forgottenIds.remove(source.id)
        try persistJournalLocked(vaultKey: vaultKey)
    }

    @discardableResult
    public func correctSegment(sourceId: UUID, segmentId: UUID, newText: String) throws -> Source {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        guard var src = sourcesMap[sourceId],
              let idx = src.segments.firstIndex(where: { $0.id == segmentId }) else {
            throw VaultError.corruptedRecord("Source or segment not found")
        }
        let vaultKey = try ensureVaultKeyUnlocked()
        var seg = src.segments[idx]
        if seg.priorText == nil { seg.priorText = seg.text }
        seg.text = newText
        seg.provenance = .userCorrected
        src.segments[idx] = seg
        src.revision += 1
        sourcesMap[sourceId] = src
        checkpointCopies.removeValue(forKey: sourceId)
        try persistJournalLocked(vaultKey: vaultKey)
        return src
    }

    public func forgetSource(_ sourceId: UUID) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        let vaultKey = try ensureVaultKeyUnlocked()
        sourcesMap.removeValue(forKey: sourceId)
        checkpointCopies.removeValue(forKey: sourceId)
        forgottenIds.insert(sourceId)
        deleteAudioFilesLocked(for: sourceId)
        try persistJournalLocked(vaultKey: vaultKey)
        deleteStagedFilesLocked(for: sourceId)
    }

    @discardableResult
    public func deleteRetainedAudioOnly(_ sourceId: UUID) throws -> Source {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        guard var src = sourcesMap[sourceId] else {
            throw VaultError.corruptedRecord("Source not found")
        }
        let vaultKey = try ensureVaultKeyUnlocked()
        deleteAudioFilesLocked(for: sourceId)
        src.retainedAudio = src.retainedAudio.map { chunk in
            var copy = chunk
            copy.state = .deleted
            copy.bytes = 0
            return copy
        }
        sourcesMap[sourceId] = src
        try persistJournalLocked(vaultKey: vaultKey)
        return src
    }

    public func storeRetainedAudio(
        sourceId: UUID,
        sequence: Int64,
        audioBytes: Data
    ) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        let vaultKey = try ensureVaultKeyUnlocked()
        let srcDir = audioDir.appendingPathComponent(sourceId.uuidString, isDirectory: true)
        try ProtectedFileSystem.prepareDirectory(srcDir)
        let aad = Data("\(sourceId.uuidString):\(sequence)".utf8)
        let sealed = try AesGcmBox.seal(audioBytes, keyData: vaultKey, aad: aad)
        let target = srcDir.appendingPathComponent("chunk-\(sequence).m4a.enc")
        try ProtectedFileSystem.writeProtected(sealed, to: target, protection: .classAComplete)
    }

    /// Decrypts retained audio strictly in memory (zero temporary plaintext files on disk).
    public func decryptRetainedAudioInMemory(sourceId: UUID, sequence: Int64) throws -> Data {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        let vaultKey = try ensureVaultKeyUnlocked()
        let target = audioDir
            .appendingPathComponent(sourceId.uuidString, isDirectory: true)
            .appendingPathComponent("chunk-\(sequence).m4a.enc")
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw VaultError.corruptedRecord("Retained audio chunk unavailable or expired")
        }
        let raw = try Data(contentsOf: target)
        let aad = Data("\(sourceId.uuidString):\(sequence)".utf8)
        return try AesGcmBox.open(raw, keyData: vaultKey, aad: aad)
    }

    /// Purges expired Companion rolling-buffer audio files and updates chunk states to `.expired`.
    @discardableResult
    public func enforceRollingBufferExpiry(nowMs: Int64) throws -> Int {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        guard isOpenState else { throw VaultError.locked }
        let vaultKey = try ensureVaultKeyUnlocked()
        var purged = 0
        for (id, var src) in sourcesMap {
            var modified = false
            for idx in src.retainedAudio.indices {
                let chunk = src.retainedAudio[idx]
                if chunk.retention == .companionRolling,
                   chunk.state == .available,
                   let exp = chunk.expiresAtMs,
                   nowMs >= exp {
                    let target = audioDir
                        .appendingPathComponent(id.uuidString, isDirectory: true)
                        .appendingPathComponent("chunk-\(chunk.sequence).m4a.enc")
                    try? FileManager.default.removeItem(at: target)
                    src.retainedAudio[idx].state = .expired
                    modified = true
                    purged += 1
                }
            }
            if modified {
                sourcesMap[id] = src
            }
        }
        if purged > 0 {
            try persistJournalLocked(vaultKey: vaultKey)
        }
        return purged
    }

    private func deleteAudioFilesLocked(for sourceId: UUID) {
        let srcDir = audioDir.appendingPathComponent(sourceId.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: srcDir)
    }

    private func persistJournalLocked(vaultKey: Data) throws {
        var entries = sortedSourcesLocked().reversed().map { JournalEntry.upsertSource($0) }
        entries += checkpointCopies
            .filter { sourcesMap[$0.key] != nil }
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { JournalEntry.checkpointCopy($0.key, sequence: $0.value) }
        entries += forgottenIds.sorted { $0.uuidString < $1.uuidString }.map { JournalEntry.deleteSource($0) }
        let encoded = try JSONEncoder().encode(entries)
        let sealed = try AesGcmBox.seal(encoded, keyData: vaultKey, aad: Data("journal-v1".utf8))
        try ProtectedFileSystem.writeProtected(sealed, to: journalFile, protection: .classAComplete)
    }

    public func eraseAll() throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        sourcesMap.removeAll()
        checkpointCopies.removeAll()
        forgottenIds.removeAll()
        isOpenState = false
        try? FileManager.default.removeItem(at: journalFile)
        try? FileManager.default.removeItem(at: hybridPubFile)
        try? FileManager.default.removeItem(at: stagedDir)
        try? FileManager.default.removeItem(at: audioDir)
        try ProtectedFileSystem.prepareDirectory(stagedDir)
        try ProtectedFileSystem.prepareDirectory(audioDir)
        try keyStore.deleteKey(account: vaultKeyAccount, tier: .vaultUnlockedOnly)
        try keyStore.deleteKey(account: hybridPrivAccount, tier: .vaultUnlockedOnly)
    }
}
