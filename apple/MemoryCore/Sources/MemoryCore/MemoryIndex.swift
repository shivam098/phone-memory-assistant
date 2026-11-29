import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct RecallSearchOptions: Equatable, Sendable {
    public var useEmbeddings: Bool
    public var limit: Int
    public var window: ResolvedTimeWindow?

    public init(useEmbeddings: Bool = true, limit: Int = 20, window: ResolvedTimeWindow? = nil) {
        self.useEmbeddings = useEmbeddings
        self.limit = limit
        self.window = window
    }
}

public struct RecallHit: Equatable, Sendable, Identifiable {
    public var id: UUID { segmentId }
    public var sourceId: UUID
    public var segmentId: UUID
    public var revision: Int64
    public var score: Double
    public var snippet: String
    public var provenance: Provenance
    public var startMs: Int64?
    public var endMs: Int64?

    public init(
        sourceId: UUID,
        segmentId: UUID,
        revision: Int64,
        score: Double,
        snippet: String,
        provenance: Provenance,
        startMs: Int64?,
        endMs: Int64?
    ) {
        self.sourceId = sourceId
        self.segmentId = segmentId
        self.revision = revision
        self.score = score
        self.snippet = snippet
        self.provenance = provenance
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// Encrypted SQLite3 + FTS5 (`unicode61`) + Accelerate hybrid index.
/// Uses in-memory SQLite3 serialized with `sqlite3_serialize` / `sqlite3_deserialize` and sealed on disk
/// via CryptoKit AES-256-GCM (`memory.index.enc`) so zero plaintext ever touches disk or temp files.
public final class MemoryIndex: @unchecked Sendable {
    private let lockQueue = NSLock()
    private let encryptedFileURL: URL?
    private let keyProvider: (@Sendable () throws -> Data)?
    private let embedderFactory: @Sendable () -> (any EmbeddingEngine)?
    private var db: OpaquePointer?

    public init(
        encryptedFileURL: URL? = nil,
        keyProvider: (@Sendable () throws -> Data)? = nil,
        embedderFactory: @escaping @Sendable () -> (any EmbeddingEngine)? = { CrossScriptFeatureEmbedder() }
    ) {
        self.encryptedFileURL = encryptedFileURL
        self.keyProvider = keyProvider
        self.embedderFactory = embedderFactory
    }

    deinit {
        if let existing = db {
            sqlite3_close_v2(existing)
        }
    }

    public var isOpen: Bool {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        return db != nil
    }

    public func open() throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        try ensureOpenLocked()
    }

    public func lock() {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        if let existing = db {
            sqlite3_close_v2(existing)
            db = nil
        }
    }

    public func close() {
        lock()
    }

    private func ensureOpenLocked() throws {
        if db != nil { return }
        var handle: OpaquePointer?
        let rc = sqlite3_open(":memory:", &handle)
        guard rc == SQLITE_OK, let opened = handle else {
            throw VaultError.corruptedRecord("Failed to open SQLite3 in-memory handle (\(rc))")
        }
        db = opened
        try execLocked("PRAGMA temp_store = MEMORY; PRAGMA secure_delete = ON;")

        if let url = encryptedFileURL,
           FileManager.default.fileExists(atPath: url.path),
           let kp = keyProvider {
            let key = try kp()
            let sealed = try Data(contentsOf: url)
            let rawDb = try AesGcmBox.open(sealed, keyData: key, aad: Data("sqlite-fts5-index-v1".utf8))
            if !rawDb.isEmpty {
                let byteCount = rawDb.count
                guard let sqliteBuf = sqlite3_malloc64(sqlite3_uint64(byteCount)) else {
                    throw VaultError.corruptedRecord("sqlite3_malloc64 failed")
                }
                rawDb.withUnsafeBytes { src in
                    if let base = src.baseAddress {
                        memcpy(sqliteBuf, base, byteCount)
                    }
                }
                let flags = UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_RESIZEABLE)
                let desRc = sqlite3_deserialize(
                    opened,
                    "main",
                    sqliteBuf.assumingMemoryBound(to: UInt8.self),
                    sqlite3_int64(byteCount),
                    sqlite3_int64(byteCount),
                    flags
                )
                guard desRc == SQLITE_OK else {
                    throw VaultError.corruptedRecord("sqlite3_deserialize failed (\(desRc))")
                }
                try execLocked("PRAGMA temp_store = MEMORY; PRAGMA secure_delete = ON;")
            }
        }

        try createSchemaLocked()
    }

    private func createSchemaLocked() throws {
        try execLocked("""
            CREATE TABLE IF NOT EXISTS indexed_segments (
                segment_id TEXT PRIMARY KEY NOT NULL,
                source_id TEXT NOT NULL,
                revision INTEGER NOT NULL,
                seg_order INTEGER NOT NULL,
                wall_start_ms INTEGER NOT NULL,
                wall_end_ms INTEGER NOT NULL,
                raw_text TEXT NOT NULL,
                normalized_keys TEXT NOT NULL,
                provenance TEXT NOT NULL,
                embedding BLOB
            );
            CREATE INDEX IF NOT EXISTS idx_seg_source ON indexed_segments(source_id);
            CREATE VIRTUAL TABLE IF NOT EXISTS recall_fts USING fts5(
                segment_id UNINDEXED,
                raw_text,
                normalized_keys,
                tokenize = 'unicode61'
            );
        """)
    }

    private func persistEncryptedSnapshotLocked() throws {
        guard let url = encryptedFileURL, let kp = keyProvider, let opened = db else { return }
        let key = try kp()
        var size: sqlite3_int64 = 0
        guard let ptr = sqlite3_serialize(opened, "main", &size, 0), size > 0 else { return }
        defer { sqlite3_free(ptr) }
        let serialized = Data(bytes: ptr, count: Int(size))
        let sealed = try AesGcmBox.seal(serialized, keyData: key, aad: Data("sqlite-fts5-index-v1".utf8))
        try ProtectedFileSystem.writeProtected(sealed, to: url, protection: .classAComplete)
    }

    public func syncSources(_ sources: [Source]) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        try ensureOpenLocked()
        for src in sources {
            try syncSourceLocked(src)
        }
        try persistEncryptedSnapshotLocked()
    }

    public func syncSource(_ source: Source) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        try ensureOpenLocked()
        try syncSourceLocked(source)
        try persistEncryptedSnapshotLocked()
    }

    private func syncSourceLocked(_ source: Source) throws {
        try removeSourceLocked(source.id)
        let embedder = embedderFactory()
        let useEmb = embedder?.isAvailable() == true

        for seg in source.segments {
            let segIdStr = seg.id.uuidString.lowercased()
            let srcIdStr = source.id.uuidString.lowercased()
            let normKeys = HinglishNormalizer.searchKeysString(seg.text)
            let wallRange = LayerValidation.segmentWallRangeMs(source: source, segment: seg)
            let embData: Data? = useEmb ? VectorMath.encodeFloats(embedder!.embed(seg.text, isQuery: false)) : nil

            var insSeg: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT INTO indexed_segments (segment_id, source_id, revision, seg_order, wall_start_ms, wall_end_ms, raw_text, normalized_keys, provenance, embedding) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                -1,
                &insSeg,
                nil
            ) == SQLITE_OK else {
                throw VaultError.corruptedRecord("Failed preparing segment insert")
            }
            defer { sqlite3_finalize(insSeg) }

            sqlite3_bind_text(insSeg, 1, segIdStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(insSeg, 2, srcIdStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_int64(insSeg, 3, source.revision)
            sqlite3_bind_int64(insSeg, 4, seg.order)
            sqlite3_bind_int64(insSeg, 5, wallRange.lowerBound)
            sqlite3_bind_int64(insSeg, 6, wallRange.upperBound)
            sqlite3_bind_text(insSeg, 7, seg.text, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(insSeg, 8, normKeys, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(insSeg, 9, seg.provenance.rawValue, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if let embData {
                embData.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(insSeg, 10, raw.baseAddress, Int32(embData.count), SQLITE_TRANSIENT_DESTRUCTOR)
                }
            } else {
                sqlite3_bind_null(insSeg, 10)
            }
            guard sqlite3_step(insSeg) == SQLITE_DONE else {
                throw VaultError.corruptedRecord("Failed inserting indexed segment")
            }

            var insFts: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT INTO recall_fts (segment_id, raw_text, normalized_keys) VALUES (?, ?, ?);",
                -1,
                &insFts,
                nil
            ) == SQLITE_OK else {
                throw VaultError.corruptedRecord("Failed preparing FTS5 insert")
            }
            defer { sqlite3_finalize(insFts) }
            sqlite3_bind_text(insFts, 1, segIdStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(insFts, 2, seg.text, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(insFts, 3, normKeys, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            guard sqlite3_step(insFts) == SQLITE_DONE else {
                throw VaultError.corruptedRecord("Failed inserting FTS5 row")
            }
        }
    }

    public func removeSource(_ sourceId: UUID) throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        try ensureOpenLocked()
        try removeSourceLocked(sourceId)
        try persistEncryptedSnapshotLocked()
    }

    private func removeSourceLocked(_ sourceId: UUID) throws {
        let srcIdStr = sourceId.uuidString.lowercased()
        var selStmt: OpaquePointer?
        var segIds: [String] = []
        if sqlite3_prepare_v2(db, "SELECT segment_id FROM indexed_segments WHERE source_id = ?;", -1, &selStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selStmt, 1, srcIdStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(selStmt, 0) {
                    segIds.append(String(cString: cStr))
                }
            }
            sqlite3_finalize(selStmt)
        }
        for sid in segIds {
            var delFts: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM recall_fts WHERE segment_id = ?;", -1, &delFts, nil) == SQLITE_OK {
                sqlite3_bind_text(delFts, 1, sid, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                _ = sqlite3_step(delFts)
                sqlite3_finalize(delFts)
            }
        }
        var delSeg: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM indexed_segments WHERE source_id = ?;", -1, &delSeg, nil) == SQLITE_OK {
            sqlite3_bind_text(delSeg, 1, srcIdStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            _ = sqlite3_step(delSeg)
            sqlite3_finalize(delSeg)
        }
    }

    public func eraseAll() throws {
        lockQueue.lock()
        defer { lockQueue.unlock() }
        if let existing = db {
            sqlite3_close_v2(existing)
            db = nil
        }
        if let url = encryptedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func search(
        query: String,
        sourcesById: [UUID: Source],
        options: RecallSearchOptions = RecallSearchOptions()
    ) throws -> [RecallHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        lockQueue.lock()
        defer { lockQueue.unlock() }
        try ensureOpenLocked()

        let ftsRankList = queryFtsLocked(query: trimmed, sourcesById: sourcesById, window: options.window)
        var rankedLists: [[UUID]] = []
        if !ftsRankList.isEmpty {
            rankedLists.append(ftsRankList)
        }

        if options.useEmbeddings, let embedder = embedderFactory(), embedder.isAvailable() {
            let qVec = embedder.embed(trimmed, isQuery: true)
            let candidates = loadEmbeddingsLocked(sourcesById: sourcesById, window: options.window)
            let topSemantic = VectorMath.exactTopK(
                queryVector: qVec,
                candidates: candidates,
                k: max(options.limit * 2, 20),
                minSimilarity: 0.25
            ).map(\.0)
            if !topSemantic.isEmpty {
                rankedLists.append(topSemantic)
            }
        }

        guard !rankedLists.isEmpty else { return [] }
        let fused = VectorMath.reciprocalRankFusion(rankedLists: rankedLists, limit: options.limit)

        var hits: [RecallHit] = []
        for (segId, score) in fused {
            guard let (src, seg) = findLiveSegment(segmentId: segId, sourcesById: sourcesById, window: options.window) else {
                continue
            }
            hits.append(
                RecallHit(
                    sourceId: src.id,
                    segmentId: seg.id,
                    revision: src.revision,
                    score: score,
                    snippet: seg.text,
                    provenance: seg.provenance,
                    startMs: seg.startMs,
                    endMs: seg.endMs
                )
            )
        }
        return hits
    }

    private func queryFtsLocked(
        query: String,
        sourcesById: [UUID: Source],
        window: ResolvedTimeWindow?
    ) -> [UUID] {
        let stopWords: Set<String> = [
            "ka", "ki", "ke", "ko", "hai", "he", "ho", "hoga", "aur",
            "is", "in", "the", "to", "my", "did", "what", "will",
            "kab", "kya", "kahan", "kaunsa", "kitne", "baje", "where"
        ]
        let allTokens = HinglishNormalizer.searchKeyTokens(query)
        let contentTokens = allTokens.filter { !stopWords.contains($0) }
        let effectiveTokens = contentTokens.isEmpty ? allTokens : contentTokens
        guard !effectiveTokens.isEmpty else { return [] }

        // First try strict AND on content tokens, then OR with BM25 ordering.
        var orderedIds: [UUID] = []
        var seen = Set<UUID>()

        let expressions: [String] = [
            effectiveTokens.map { "\"\(escapeFts($0))\"*" }.joined(separator: " AND "),
            effectiveTokens.map { "\"\(escapeFts($0))\"*" }.joined(separator: " OR ")
        ]

        for expr in expressions where !expr.isEmpty {
            var stmt: OpaquePointer?
            let sql = "SELECT segment_id FROM recall_fts WHERE recall_fts MATCH ? ORDER BY bm25(recall_fts) ASC LIMIT 40;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, expr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 0),
                       let id = UUID(uuidString: String(cString: cStr)),
                       findLiveSegment(segmentId: id, sourcesById: sourcesById, window: window) != nil,
                       seen.insert(id).inserted {
                        orderedIds.append(id)
                    }
                }
                sqlite3_finalize(stmt)
            }
        }
        return orderedIds
    }

    private func loadEmbeddingsLocked(
        sourcesById: [UUID: Source],
        window: ResolvedTimeWindow?
    ) -> [(UUID, [Float])] {
        var out: [(UUID, [Float])] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT segment_id, embedding FROM indexed_segments WHERE embedding IS NOT NULL;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0),
                  let segId = UUID(uuidString: String(cString: cStr)),
                  findLiveSegment(segmentId: segId, sourcesById: sourcesById, window: window) != nil else {
                continue
            }
            let bytesCount = Int(sqlite3_column_bytes(stmt, 1))
            if bytesCount > 0, let blobPtr = sqlite3_column_blob(stmt, 1) {
                let data = Data(bytes: blobPtr, count: bytesCount)
                let floats = VectorMath.decodeFloats(data)
                if !floats.isEmpty {
                    out.append((segId, floats))
                }
            }
        }
        return out
    }

    private func findLiveSegment(
        segmentId: UUID,
        sourcesById: [UUID: Source],
        window: ResolvedTimeWindow?
    ) -> (Source, Segment)? {
        for src in sourcesById.values {
            if let window, !window.matchesSource(src) { continue }
            if let seg = src.segments.first(where: { $0.id == segmentId }) {
                if let window {
                    let wallRange = LayerValidation.segmentWallRangeMs(source: src, segment: seg)
                    if !window.overlaps(rangeStartMs: wallRange.lowerBound, rangeEndMs: wallRange.upperBound) {
                        return nil
                    }
                }
                return (src, seg)
            }
        }
        return nil
    }

    private func escapeFts(_ token: String) -> String {
        token.replacingOccurrences(of: "\"", with: "")
    }

    private func execLocked(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw VaultError.corruptedRecord(msg)
        }
    }
}
