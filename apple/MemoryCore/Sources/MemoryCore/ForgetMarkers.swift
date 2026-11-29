import CryptoKit
import Foundation

public struct ForgottenImportError: Error, LocalizedError, Sendable {
    public let contentHashHex: String
    public let explanation: String

    public init(contentHashHex: String) {
        self.contentHashHex = contentHashHex
        self.explanation = "This file matches a previously forgotten import. Confirm explicitly if you want to import it again."
    }

    public var errorDescription: String? { explanation }
}

/// Encrypted SHA-256 content marker store (`forget.markers`) preventing silent re-import of forgotten files.
public final class ForgetMarkerStore: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private let keyProvider: @Sendable () throws -> Data

    public init(fileURL: URL, keyProvider: @escaping @Sendable () throws -> Data) {
        self.fileURL = fileURL
        self.keyProvider = keyProvider
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func recordForgottenImport(_ rawData: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = try keyProvider()
        var hashes = try loadHashesLocked(key: key)
        hashes.insert(Self.sha256Hex(rawData))
        try saveHashesLocked(hashes, key: key)
    }

    public func checkCanImport(_ rawData: Data, allowForgottenReimport: Bool) throws {
        if allowForgottenReimport { return }
        lock.lock()
        defer { lock.unlock() }
        let key = try keyProvider()
        let hashes = try loadHashesLocked(key: key)
        let hash = Self.sha256Hex(rawData)
        if hashes.contains(hash) {
            throw ForgottenImportError(contentHashHex: hash)
        }
    }

    public func eraseAll() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func loadHashesLocked(key: Data) throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let raw = try Data(contentsOf: fileURL)
        let plain = try AesGcmBox.open(raw, keyData: key, aad: Data("forget-markers-v1".utf8))
        let arr = try JSONDecoder().decode([String].self, from: plain)
        return Set(arr)
    }

    private func saveHashesLocked(_ hashes: Set<String>, key: Data) throws {
        let sorted = hashes.sorted()
        let plain = try JSONEncoder().encode(sorted)
        let sealed = try AesGcmBox.seal(plain, keyData: key, aad: Data("forget-markers-v1".utf8))
        try ProtectedFileSystem.writeProtected(sealed, to: fileURL, protection: .classAComplete)
    }
}
