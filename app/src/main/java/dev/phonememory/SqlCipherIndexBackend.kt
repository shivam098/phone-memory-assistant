package dev.phonememory

import android.content.ContentValues
import net.zetetic.database.sqlcipher.SQLiteDatabase
import java.io.File
import java.util.UUID

/**
 * Page-encrypted SQLite + FTS5 recall index backed by SQLCipher (`net.zetetic:sqlcipher-android`).
 *
 * The 32-byte database key is wrapped on disk by the unlocked-only Android Keystore `VaultKey`,
 * unwrapped in memory only when opening while unlocked, and zeroed immediately after opening.
 * Calling [close] (invoked by `MemoryIndex.lock()` when the device locks) closes the SQLCipher handle.
 */
class SqlCipherIndexBackend(
    private val dbFile: File,
    private val rawKeyProvider: () -> ByteArray
) : SqliteIndexBackend {
    companion object {
        @Volatile private var nativeLoaded = false

        @Synchronized private fun ensureNativeLoaded() {
            if (!nativeLoaded) {
                System.loadLibrary("sqlcipher")
                nativeLoaded = true
            }
        }
    }

    private var db: SQLiteDatabase? = null

    override val isOpen: Boolean
        @Synchronized get() = db?.isOpen == true

    @Synchronized override fun open() {
        if (db?.isOpen == true) return
        ensureNativeLoaded()
        dbFile.parentFile?.mkdirs()
        val rawKey = rawKeyProvider()
        val opened = try {
            SQLiteDatabase.openOrCreateDatabase(dbFile, rawKey, null, null)
        } finally {
            rawKey.fill(0)
        }
        try {
            opened.rawExecSQL("PRAGMA cipher_memory_security = ON;")
            opened.execSQL(
                """
                CREATE TABLE IF NOT EXISTS segments_meta (
                    segment_id TEXT PRIMARY KEY,
                    source_id TEXT NOT NULL,
                    revision INTEGER NOT NULL,
                    seg_order INTEGER NOT NULL,
                    wall_start_ms INTEGER NOT NULL,
                    wall_end_ms INTEGER NOT NULL,
                    origin TEXT NOT NULL,
                    capture_mode TEXT,
                    provenance TEXT NOT NULL,
                    raw_text TEXT NOT NULL,
                    search_keys TEXT NOT NULL,
                    embedding BLOB
                );
                """.trimIndent()
            )
            opened.execSQL(
                """
                CREATE INDEX IF NOT EXISTS idx_segments_meta_window
                ON segments_meta(wall_start_ms, wall_end_ms, source_id);
                """.trimIndent()
            )
            opened.execSQL(
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS segments_fts USING fts5(
                    segment_id UNINDEXED,
                    raw_text,
                    search_keys,
                    tokenize = 'unicode61'
                );
                """.trimIndent()
            )
            opened.execSQL(
                """
                CREATE TABLE IF NOT EXISTS episode_cards (
                    episode_id TEXT PRIMARY KEY,
                    source_id TEXT NOT NULL,
                    source_revision INTEGER NOT NULL,
                    card_json TEXT NOT NULL
                );
                """.trimIndent()
            )
            opened.execSQL(
                """
                CREATE TABLE IF NOT EXISTS daily_digests (
                    local_day TEXT PRIMARY KEY,
                    digest_json TEXT NOT NULL
                );
                """.trimIndent()
            )
            db = opened
        } catch (t: Throwable) {
            opened.close()
            throw t
        }
    }

    private fun requireDb(): SQLiteDatabase =
        db?.takeIf { it.isOpen } ?: throw LocalProblem("Unlock the notebook to search memories.")

    @Synchronized override fun clearAll() {
        val c = requireDb()
        c.beginTransaction()
        try {
            c.execSQL("DELETE FROM segments_meta")
            c.execSQL("DELETE FROM segments_fts")
            c.execSQL("DELETE FROM episode_cards")
            c.execSQL("DELETE FROM daily_digests")
            c.setTransactionSuccessful()
        } finally {
            c.endTransaction()
        }
    }

    @Synchronized override fun deleteSource(sourceId: UUID) {
        val c = requireDb()
        val idText = sourceId.toString()
        c.beginTransaction()
        try {
            c.execSQL(
                "DELETE FROM segments_fts WHERE segment_id IN (SELECT segment_id FROM segments_meta WHERE source_id = ?)",
                arrayOf<Any>(idText)
            )
            c.execSQL("DELETE FROM segments_meta WHERE source_id = ?", arrayOf<Any>(idText))
            c.execSQL("DELETE FROM episode_cards WHERE source_id = ?", arrayOf<Any>(idText))
            c.execSQL("DELETE FROM daily_digests")
            c.setTransactionSuccessful()
        } finally {
            c.endTransaction()
        }
    }

    @Synchronized override fun upsertSourceSegments(sourceId: UUID, rows: List<IndexedSegmentRow>) {
        val c = requireDb()
        val idText = sourceId.toString()
        c.beginTransaction()
        try {
            c.execSQL(
                "DELETE FROM segments_fts WHERE segment_id IN (SELECT segment_id FROM segments_meta WHERE source_id = ?)",
                arrayOf<Any>(idText)
            )
            c.execSQL("DELETE FROM segments_meta WHERE source_id = ?", arrayOf<Any>(idText))
            c.execSQL("DELETE FROM episode_cards WHERE source_id = ?", arrayOf<Any>(idText))
            c.execSQL("DELETE FROM daily_digests")

            for (row in rows) {
                val capMode = row.captureMode
                val emb = row.embedding
                val meta = ContentValues().apply {
                    put("segment_id", row.segmentId.toString())
                    put("source_id", row.sourceId.toString())
                    put("revision", row.revision)
                    put("seg_order", row.segOrder)
                    put("wall_start_ms", row.wallStartMs)
                    put("wall_end_ms", row.wallEndMs)
                    put("origin", row.origin.name)
                    if (capMode != null) put("capture_mode", capMode.name) else putNull("capture_mode")
                    put("provenance", row.provenance.name)
                    put("raw_text", row.text)
                    put("search_keys", row.searchKeys)
                    if (emb != null) {
                        put("embedding", VectorMath.encodeFloats(emb))
                    } else {
                        putNull("embedding")
                    }
                }
                c.insertWithOnConflict("segments_meta", null, meta, SQLiteDatabase.CONFLICT_REPLACE)

                val fts = ContentValues().apply {
                    put("segment_id", row.segmentId.toString())
                    put("raw_text", row.text)
                    put("search_keys", row.searchKeys)
                }
                c.insert("segments_fts", null, fts)
            }
            c.setTransactionSuccessful()
        } finally {
            c.endTransaction()
        }
    }

    @Synchronized override fun ftsSearch(
        ftsMatchExpression: String,
        options: RecallSearchOptions
    ): List<UUID> {
        if (ftsMatchExpression.isBlank()) return emptyList()
        val c = requireDb()
        val args = mutableListOf<String>(ftsMatchExpression)
        val filterSql = buildFilterClause(options, "m", args)
        args += (options.limit * 4).coerceAtLeast(20).toString()
        val sql = """
            SELECT m.segment_id
            FROM segments_fts
            JOIN segments_meta m ON m.segment_id = segments_fts.segment_id
            WHERE segments_fts MATCH ? $filterSql
            ORDER BY bm25(segments_fts) ASC, m.wall_start_ms DESC
            LIMIT ?
        """.trimIndent()
        val out = mutableListOf<UUID>()
        c.rawQuery(sql, args.toTypedArray()).use { cursor ->
            while (cursor.moveToNext()) {
                out += UUID.fromString(cursor.getString(0))
            }
        }
        return out
    }

    @Synchronized override fun candidateEmbeddings(
        options: RecallSearchOptions
    ): List<Pair<UUID, FloatArray>> {
        val c = requireDb()
        val args = mutableListOf<String>()
        val filterSql = buildFilterClause(options, "m", args)
        val sql = """
            SELECT m.segment_id, m.embedding
            FROM segments_meta m
            WHERE m.embedding IS NOT NULL $filterSql
        """.trimIndent()
        val out = mutableListOf<Pair<UUID, FloatArray>>()
        c.rawQuery(sql, args.toTypedArray()).use { cursor ->
            while (cursor.moveToNext()) {
                val id = UUID.fromString(cursor.getString(0))
                val blob = cursor.getBlob(1)
                if (blob != null && blob.isNotEmpty()) {
                    out += id to VectorMath.decodeFloats(blob)
                }
            }
        }
        return out
    }

    @Synchronized override fun putEpisodeCard(card: EpisodeCard) {
        val c = requireDb()
        val values = ContentValues().apply {
            put("episode_id", card.episodeId.toString())
            put("source_id", card.sourceId.toString())
            put("source_revision", card.revision)
            put("card_json", LayerJsonCodec.encodeCard(card))
        }
        c.insertWithOnConflict("episode_cards", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    @Synchronized override fun getEpisodeCard(episodeId: UUID): EpisodeCard? {
        val c = requireDb()
        c.rawQuery(
            "SELECT card_json FROM episode_cards WHERE episode_id = ?",
            arrayOf(episodeId.toString())
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return LayerJsonCodec.decodeCard(cursor.getString(0))
        }
    }

    @Synchronized override fun getEpisodeCardsForSources(sourceIds: Set<UUID>): List<EpisodeCard> {
        if (sourceIds.isEmpty()) return emptyList()
        val c = requireDb()
        val placeholders = sourceIds.joinToString(",") { "?" }
        val args = sourceIds.map { it.toString() }.toTypedArray()
        val out = mutableListOf<EpisodeCard>()
        c.rawQuery(
            "SELECT card_json FROM episode_cards WHERE source_id IN ($placeholders)",
            args
        ).use { cursor ->
            while (cursor.moveToNext()) {
                out += LayerJsonCodec.decodeCard(cursor.getString(0))
            }
        }
        return out
    }

    @Synchronized override fun putDailyDigest(digest: DailyDigest) {
        val c = requireDb()
        val values = ContentValues().apply {
            put("local_day", digest.localDay)
            put("digest_json", LayerJsonCodec.encodeDigest(digest))
        }
        c.insertWithOnConflict("daily_digests", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    @Synchronized override fun getDailyDigest(localDay: String): DailyDigest? {
        val c = requireDb()
        c.rawQuery(
            "SELECT digest_json FROM daily_digests WHERE local_day = ?",
            arrayOf(localDay)
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return LayerJsonCodec.decodeDigest(cursor.getString(0))
        }
    }

    @Synchronized override fun invalidateAllDigests() {
        requireDb().execSQL("DELETE FROM daily_digests")
    }

    @Synchronized override fun persistIfNeeded() {
        // SQLCipher persists page-encrypted writes directly to dbFile inside transactions.
    }

    @Synchronized override fun close() {
        try {
            db?.close()
        } finally {
            db = null
        }
    }

    private fun buildFilterClause(
        options: RecallSearchOptions,
        alias: String,
        args: MutableList<String>
    ): String {
        val clauses = mutableListOf<String>()
        if (options.windowStartMs != null && options.windowEndMs != null) {
            clauses += "$alias.wall_end_ms > ? AND $alias.wall_start_ms < ?"
            args += options.windowStartMs.toString()
            args += options.windowEndMs.toString()
        }
        val selected = options.selectedSourceIds
        if (selected != null) {
            if (selected.isEmpty()) return " AND 1 = 0"
            val placeholders = selected.joinToString(",") { "?" }
            clauses += "$alias.source_id IN ($placeholders)"
            selected.forEach { args += it.toString() }
        }
        val modes = options.captureModes
        if (!modes.isNullOrEmpty()) {
            val placeholders = modes.joinToString(",") { "?" }
            clauses += "$alias.capture_mode IN ($placeholders)"
            modes.forEach { args += it.name }
        }
        return if (clauses.isEmpty()) "" else " AND " + clauses.joinToString(" AND ")
    }
}
