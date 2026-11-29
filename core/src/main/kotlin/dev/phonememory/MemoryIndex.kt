package dev.phonememory

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.sql.DriverManager
import java.time.ZoneId
import java.util.UUID
import javax.crypto.SecretKey

data class IndexedSegmentRow(
    val segmentId: UUID,
    val sourceId: UUID,
    val revision: Long,
    val segOrder: Long,
    val wallStartMs: Long,
    val wallEndMs: Long,
    val origin: Origin,
    val captureMode: CaptureMode?,
    val provenance: Provenance,
    val text: String,
    val searchKeys: String,
    val embedding: FloatArray?
)

data class RecallSearchHit(
    val segmentId: UUID,
    val sourceId: UUID,
    val revision: Long,
    val score: Double,
    val matchedByFts: Boolean,
    val matchedByEmbedding: Boolean
)

data class RecallSearchOptions(
    val useEmbeddings: Boolean = true,
    val limit: Int = 12,
    val windowStartMs: Long? = null,
    val windowEndMs: Long? = null,
    val selectedSourceIds: Set<UUID>? = null,
    val captureModes: Set<CaptureMode>? = null
)

/**
 * Pluggable encrypted SQLite FTS5 backend.
 * - `:core` (JVM/Desktop) uses [JdbcEncryptedSqliteBackend] (in-memory SQLite FTS5 + AES-256-GCM encrypted persistence).
 * - `:app` (Android) uses SQLCipher (`net.zetetic:sqlcipher-android`) page-encrypted SQLite FTS5.
 */
interface SqliteIndexBackend : AutoCloseable {
    val isOpen: Boolean
    fun open()
    fun clearAll()
    fun deleteSource(sourceId: UUID)
    fun upsertSourceSegments(sourceId: UUID, rows: List<IndexedSegmentRow>)
    fun ftsSearch(ftsMatchExpression: String, options: RecallSearchOptions): List<UUID>
    fun candidateEmbeddings(options: RecallSearchOptions): List<Pair<UUID, FloatArray>>
    fun putEpisodeCard(card: EpisodeCard)
    fun getEpisodeCard(episodeId: UUID): EpisodeCard?
    fun getEpisodeCardsForSources(sourceIds: Set<UUID>): List<EpisodeCard>
    fun putDailyDigest(digest: DailyDigest)
    fun getDailyDigest(localDay: String): DailyDigest?
    fun invalidateAllDigests()
    fun persistIfNeeded()
}

/**
 * JVM SQLite FTS5 backend (`jdbc:sqlite::memory:`) whose persistent snapshot is encrypted at rest
 * with AES-256-GCM under the vault key (`master`). Never writes plaintext SQLite pages to disk.
 */
class JdbcEncryptedSqliteBackend(
    private val encryptedFile: File? = null,
    private val vaultKeyProvider: (() -> SecretKey)? = null
) : SqliteIndexBackend {
    private companion object {
        val INDEX_FILE_ID: UUID = UUID.fromString("00000000-0000-4000-8000-0000000001de")
    }

    private var conn: java.sql.Connection? = null
    override val isOpen: Boolean get() = conn != null

    @Synchronized override fun open() {
        if (conn != null) return
        val c = DriverManager.getConnection("jdbc:sqlite::memory:")
        c.createStatement().use { st ->
            st.execute(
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
                    text TEXT NOT NULL,
                    search_keys TEXT NOT NULL,
                    embedding BLOB
                )
                """.trimIndent()
            )
            st.execute(
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS segments_fts USING fts5(
                    segment_id UNINDEXED,
                    original_text,
                    search_keys,
                    tokenize = 'unicode61'
                )
                """.trimIndent()
            )
            st.execute(
                """
                CREATE TABLE IF NOT EXISTS episode_cards (
                    episode_id TEXT PRIMARY KEY,
                    source_id TEXT NOT NULL,
                    revision INTEGER NOT NULL,
                    payload_json TEXT NOT NULL
                )
                """.trimIndent()
            )
            st.execute(
                """
                CREATE TABLE IF NOT EXISTS daily_digests (
                    local_day TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL
                )
                """.trimIndent()
            )
        }
        conn = c
        loadEncryptedSnapshotIfPresent()
    }

    private fun requireConn(): java.sql.Connection =
        conn ?: throw LocalProblem("Memory index is locked.")

    @Synchronized override fun clearAll() {
        val c = requireConn()
        c.createStatement().use { st ->
            st.execute("DELETE FROM segments_fts")
            st.execute("DELETE FROM segments_meta")
            st.execute("DELETE FROM episode_cards")
            st.execute("DELETE FROM daily_digests")
        }
    }

    @Synchronized override fun deleteSource(sourceId: UUID) {
        val c = requireConn()
        val sid = sourceId.toString()
        c.prepareStatement("DELETE FROM segments_fts WHERE segment_id IN (SELECT segment_id FROM segments_meta WHERE source_id = ?)").use {
            it.setString(1, sid)
            it.executeUpdate()
        }
        c.prepareStatement("DELETE FROM segments_meta WHERE source_id = ?").use {
            it.setString(1, sid)
            it.executeUpdate()
        }
        c.prepareStatement("DELETE FROM episode_cards WHERE source_id = ?").use {
            it.setString(1, sid)
            it.executeUpdate()
        }
        invalidateAllDigests()
    }

    @Synchronized override fun upsertSourceSegments(sourceId: UUID, rows: List<IndexedSegmentRow>) {
        val c = requireConn()
        c.autoCommit = false
        try {
            deleteSource(sourceId)
            c.prepareStatement(
                """
                INSERT INTO segments_meta(
                    segment_id, source_id, revision, seg_order, wall_start_ms, wall_end_ms,
                    origin, capture_mode, provenance, text, search_keys, embedding
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """.trimIndent()
            ).use { metaPs ->
                c.prepareStatement(
                    "INSERT INTO segments_fts(segment_id, original_text, search_keys) VALUES (?, ?, ?)"
                ).use { ftsPs ->
                    for (r in rows) {
                        metaPs.setString(1, r.segmentId.toString())
                        metaPs.setString(2, r.sourceId.toString())
                        metaPs.setLong(3, r.revision)
                        metaPs.setLong(4, r.segOrder)
                        metaPs.setLong(5, r.wallStartMs)
                        metaPs.setLong(6, r.wallEndMs)
                        metaPs.setString(7, r.origin.name)
                        metaPs.setString(8, r.captureMode?.name)
                        metaPs.setString(9, r.provenance.name)
                        metaPs.setString(10, r.text)
                        metaPs.setString(11, r.searchKeys)
                        if (r.embedding != null) {
                            metaPs.setBytes(12, VectorMath.encodeFloats(r.embedding))
                        } else {
                            metaPs.setNull(12, java.sql.Types.BLOB)
                        }
                        metaPs.addBatch()

                        ftsPs.setString(1, r.segmentId.toString())
                        ftsPs.setString(2, r.text)
                        ftsPs.setString(3, r.searchKeys)
                        ftsPs.addBatch()
                    }
                    metaPs.executeBatch()
                    ftsPs.executeBatch()
                }
            }
            c.commit()
        } catch (e: Exception) {
            c.rollback()
            throw e
        } finally {
            c.autoCommit = true
        }
    }

    @Synchronized override fun ftsSearch(ftsMatchExpression: String, options: RecallSearchOptions): List<UUID> {
        if (ftsMatchExpression.isBlank()) return emptyList()
        val c = requireConn()
        val sql = StringBuilder(
            """
            SELECT m.segment_id
            FROM segments_fts f
            JOIN segments_meta m ON m.segment_id = f.segment_id
            WHERE segments_fts MATCH ?
            """.trimIndent()
        )
        val args = mutableListOf<Any>(ftsMatchExpression)
        appendFilterClauses(sql, args, options)
        sql.append(" ORDER BY bm25(segments_fts) ASC, m.wall_start_ms DESC LIMIT ?")
        args.add(maxOf(options.limit * 3, 24))

        return c.prepareStatement(sql.toString()).use { ps ->
            bindArgs(ps, args)
            ps.executeQuery().use { rs ->
                val out = mutableListOf<UUID>()
                while (rs.next()) {
                    out.add(UUID.fromString(rs.getString(1)))
                }
                out
            }
        }
    }

    @Synchronized override fun candidateEmbeddings(options: RecallSearchOptions): List<Pair<UUID, FloatArray>> {
        val c = requireConn()
        val sql = StringBuilder("SELECT m.segment_id, m.embedding FROM segments_meta m WHERE m.embedding IS NOT NULL")
        val args = mutableListOf<Any>()
        appendFilterClauses(sql, args, options)
        return c.prepareStatement(sql.toString()).use { ps ->
            bindArgs(ps, args)
            ps.executeQuery().use { rs ->
                val out = mutableListOf<Pair<UUID, FloatArray>>()
                while (rs.next()) {
                    val id = UUID.fromString(rs.getString(1))
                    val bytes = rs.getBytes(2) ?: continue
                    out.add(id to VectorMath.decodeFloats(bytes))
                }
                out
            }
        }
    }

    private fun appendFilterClauses(sql: StringBuilder, args: MutableList<Any>, options: RecallSearchOptions) {
        options.windowStartMs?.let {
            sql.append(" AND m.wall_end_ms >= ?")
            args.add(it)
        }
        options.windowEndMs?.let {
            sql.append(" AND m.wall_start_ms <= ?")
            args.add(it)
        }
        options.selectedSourceIds?.let { ids ->
            if (ids.isEmpty()) {
                sql.append(" AND 1 = 0")
            } else {
                val placeholders = ids.joinToString(",") { "?" }
                sql.append(" AND m.source_id IN ($placeholders)")
                ids.forEach { args.add(it.toString()) }
            }
        }
        options.captureModes?.let { modes ->
            if (modes.isEmpty()) {
                sql.append(" AND 1 = 0")
            } else {
                val placeholders = modes.joinToString(",") { "?" }
                sql.append(" AND m.capture_mode IN ($placeholders)")
                modes.forEach { args.add(it.name) }
            }
        }
    }

    private fun bindArgs(ps: java.sql.PreparedStatement, args: List<Any>) {
        args.forEachIndexed { idx, v ->
            val pos = idx + 1
            when (v) {
                is String -> ps.setString(pos, v)
                is Long -> ps.setLong(pos, v)
                is Int -> ps.setInt(pos, v)
                else -> ps.setObject(pos, v)
            }
        }
    }

    @Synchronized override fun putEpisodeCard(card: EpisodeCard) {
        val c = requireConn()
        c.prepareStatement(
            "INSERT OR REPLACE INTO episode_cards(episode_id, source_id, revision, payload_json) VALUES (?, ?, ?, ?)"
        ).use { ps ->
            ps.setString(1, card.episodeId.toString())
            ps.setString(2, card.sourceId.toString())
            ps.setLong(3, card.revision)
            ps.setString(4, LayerJsonCodec.encodeCard(card))
            ps.executeUpdate()
        }
    }

    @Synchronized override fun getEpisodeCard(episodeId: UUID): EpisodeCard? {
        val c = requireConn()
        return c.prepareStatement("SELECT payload_json FROM episode_cards WHERE episode_id = ?").use { ps ->
            ps.setString(1, episodeId.toString())
            ps.executeQuery().use { rs ->
                if (rs.next()) LayerJsonCodec.decodeCard(rs.getString(1)) else null
            }
        }
    }

    @Synchronized override fun getEpisodeCardsForSources(sourceIds: Set<UUID>): List<EpisodeCard> {
        if (sourceIds.isEmpty()) return emptyList()
        val c = requireConn()
        val placeholders = sourceIds.joinToString(",") { "?" }
        return c.prepareStatement("SELECT payload_json FROM episode_cards WHERE source_id IN ($placeholders)").use { ps ->
            sourceIds.forEachIndexed { i, id -> ps.setString(i + 1, id.toString()) }
            ps.executeQuery().use { rs ->
                val out = mutableListOf<EpisodeCard>()
                while (rs.next()) out.add(LayerJsonCodec.decodeCard(rs.getString(1)))
                out
            }
        }
    }

    @Synchronized override fun putDailyDigest(digest: DailyDigest) {
        val c = requireConn()
        c.prepareStatement("INSERT OR REPLACE INTO daily_digests(local_day, payload_json) VALUES (?, ?)").use { ps ->
            ps.setString(1, digest.localDay)
            ps.setString(2, LayerJsonCodec.encodeDigest(digest))
            ps.executeUpdate()
        }
    }

    @Synchronized override fun getDailyDigest(localDay: String): DailyDigest? {
        val c = requireConn()
        return c.prepareStatement("SELECT payload_json FROM daily_digests WHERE local_day = ?").use { ps ->
            ps.setString(1, localDay)
            ps.executeQuery().use { rs ->
                if (rs.next()) LayerJsonCodec.decodeDigest(rs.getString(1)) else null
            }
        }
    }

    @Synchronized override fun invalidateAllDigests() {
        val c = conn ?: return
        c.createStatement().use { it.execute("DELETE FROM daily_digests") }
    }

    @Synchronized override fun persistIfNeeded() {
        val target = encryptedFile ?: return
        val keyProvider = vaultKeyProvider ?: return
        val c = conn ?: return
        val out = ByteArrayOutputStream()
        DataOutputStream(out).use { d ->
            d.writeUTF("memidx-v1")
            c.createStatement().use { st ->
                st.executeQuery(
                    "SELECT segment_id, source_id, revision, seg_order, wall_start_ms, wall_end_ms, origin, capture_mode, provenance, text, search_keys, embedding FROM segments_meta"
                ).use { rs ->
                    val rows = mutableListOf<IndexedSegmentRow>()
                    while (rs.next()) {
                        val embBytes = rs.getBytes(12)
                        rows.add(
                            IndexedSegmentRow(
                                segmentId = UUID.fromString(rs.getString(1)),
                                sourceId = UUID.fromString(rs.getString(2)),
                                revision = rs.getLong(3),
                                segOrder = rs.getLong(4),
                                wallStartMs = rs.getLong(5),
                                wallEndMs = rs.getLong(6),
                                origin = Origin.valueOf(rs.getString(7)),
                                captureMode = rs.getString(8)?.let(CaptureMode::valueOf),
                                provenance = Provenance.valueOf(rs.getString(9)),
                                text = rs.getString(10),
                                searchKeys = rs.getString(11),
                                embedding = embBytes?.let(VectorMath::decodeFloats)
                            )
                        )
                    }
                    d.writeInt(rows.size)
                    for (r in rows) {
                        d.writeUTF(r.segmentId.toString())
                        d.writeUTF(r.sourceId.toString())
                        d.writeLong(r.revision)
                        d.writeLong(r.segOrder)
                        d.writeLong(r.wallStartMs)
                        d.writeLong(r.wallEndMs)
                        d.writeUTF(r.origin.name)
                        d.writeUTF(r.captureMode?.name ?: "")
                        d.writeUTF(r.provenance.name)
                        d.writeUTF(r.text)
                        d.writeUTF(r.searchKeys)
                        if (r.embedding != null) {
                            val eb = VectorMath.encodeFloats(r.embedding)
                            d.writeInt(eb.size)
                            d.write(eb)
                        } else {
                            d.writeInt(0)
                        }
                    }
                }
                st.executeQuery("SELECT payload_json FROM episode_cards").use { rs ->
                    val cards = mutableListOf<String>()
                    while (rs.next()) cards.add(rs.getString(1))
                    d.writeInt(cards.size)
                    cards.forEach(d::writeUTF)
                }
                st.executeQuery("SELECT payload_json FROM daily_digests").use { rs ->
                    val digests = mutableListOf<String>()
                    while (rs.next()) digests.add(rs.getString(1))
                    d.writeInt(digests.size)
                    digests.forEach(d::writeUTF)
                }
            }
        }
        val plain = out.toByteArray()
        try {
            target.parentFile?.mkdirs()
            seal(target, INDEX_FILE_ID, keyProvider(), plain, replace = true)
        } finally {
            plain.fill(0)
        }
    }

    private fun loadEncryptedSnapshotIfPresent() {
        val target = encryptedFile ?: return
        val keyProvider = vaultKeyProvider ?: return
        if (!target.isFile) return
        val plain = try {
            unseal(target, INDEX_FILE_ID, keyProvider())
        } catch (_: Exception) {
            return
        }
        try {
            DataInputStream(plain.inputStream()).use { d ->
                if (d.readUTF() != "memidx-v1") return
                val rowCount = d.readInt()
                val bySource = linkedMapOf<UUID, MutableList<IndexedSegmentRow>>()
                repeat(rowCount) {
                    val segId = UUID.fromString(d.readUTF())
                    val srcId = UUID.fromString(d.readUTF())
                    val rev = d.readLong()
                    val order = d.readLong()
                    val ws = d.readLong()
                    val we = d.readLong()
                    val origin = Origin.valueOf(d.readUTF())
                    val modeStr = d.readUTF()
                    val mode = if (modeStr.isEmpty()) null else CaptureMode.valueOf(modeStr)
                    val prov = Provenance.valueOf(d.readUTF())
                    val text = d.readUTF()
                    val keys = d.readUTF()
                    val embLen = d.readInt()
                    val emb = if (embLen > 0) {
                        val b = ByteArray(embLen).also(d::readFully)
                        VectorMath.decodeFloats(b)
                    } else null
                    bySource.getOrPut(srcId) { mutableListOf() }.add(
                        IndexedSegmentRow(segId, srcId, rev, order, ws, we, origin, mode, prov, text, keys, emb)
                    )
                }
                for ((srcId, rows) in bySource) upsertSourceSegments(srcId, rows)
                val cardCount = d.readInt()
                repeat(cardCount) { putEpisodeCard(LayerJsonCodec.decodeCard(d.readUTF())) }
                val digestCount = d.readInt()
                repeat(digestCount) { putDailyDigest(LayerJsonCodec.decodeDigest(d.readUTF())) }
            }
        } finally {
            plain.fill(0)
        }
    }

    @Synchronized override fun close() {
        try {
            conn?.close()
        } finally {
            conn = null
        }
    }
}

/**
 * Encrypted hybrid search index (SQLite FTS5 BM25 + Cross-Script Hinglish keys + Local Embeddings + RRF)
 * and derived Layer 1/2 cache.
 */
class MemoryIndex(
    private val backend: SqliteIndexBackend = JdbcEncryptedSqliteBackend(),
    private val embedderProvider: () -> EmbeddingEngine? = { null }
) : AutoCloseable {

    val isOpen: Boolean get() = backend.isOpen

    @Synchronized fun open() {
        backend.open()
    }

    @Synchronized fun lock() {
        backend.close()
    }

    @Synchronized fun syncSources(sources: Collection<Source>) {
        if (!backend.isOpen) backend.open()
        for (src in sources) {
            upsertSourceInternal(src)
        }
        backend.persistIfNeeded()
    }

    @Synchronized fun syncSource(source: Source) {
        if (!backend.isOpen) backend.open()
        upsertSourceInternal(source)
        backend.invalidateAllDigests()
        backend.persistIfNeeded()
    }

    @Synchronized fun removeSource(sourceId: UUID) {
        if (!backend.isOpen) backend.open()
        backend.deleteSource(sourceId)
        backend.persistIfNeeded()
    }

    @Synchronized fun rebuildAll(sources: Collection<Source>) {
        if (!backend.isOpen) backend.open()
        backend.clearAll()
        for (src in sources) {
            upsertSourceInternal(src)
        }
        backend.persistIfNeeded()
    }

    private fun upsertSourceInternal(source: Source) {
        val embedder = embedderProvider()?.takeIf { it.isAvailable() }
        val rows = source.segments.map { seg ->
            val range = LayerValidation.segmentWallRangeMs(source, seg)
            val keys = HinglishNormalizer.searchKeysString(seg.text)
            val emb = embedder?.embed(seg.text, isQuery = false)
            IndexedSegmentRow(
                segmentId = seg.id,
                sourceId = source.id,
                revision = source.revision,
                segOrder = seg.order,
                wallStartMs = range.first,
                wallEndMs = range.last,
                origin = source.origin,
                captureMode = source.captureMode,
                provenance = seg.provenance,
                text = seg.text,
                searchKeys = keys,
                embedding = emb
            )
        }
        backend.upsertSourceSegments(source.id, rows)
    }

    @Synchronized fun search(
        query: String,
        sourcesById: Map<UUID, Source>,
        options: RecallSearchOptions = RecallSearchOptions()
    ): List<RecallSearchHit> {
        if (!backend.isOpen) backend.open()
        val ftsExpr = buildFtsMatchExpression(query)
        val ftsRanked = if (ftsExpr.isNotBlank()) backend.ftsSearch(ftsExpr, options) else emptyList()

        val embedder = if (options.useEmbeddings) embedderProvider()?.takeIf { it.isAvailable() } else null
        val embRanked = if (embedder != null && query.isNotBlank()) {
            val qVec = embedder.embed(query, isQuery = true)
            val candidates = backend.candidateEmbeddings(options)
            VectorMath.exactTopK(qVec, candidates, k = maxOf(options.limit * 2, 16)).map { it.first }
        } else {
            emptyList()
        }

        val lists = buildList {
            if (ftsRanked.isNotEmpty()) add(ftsRanked)
            if (embRanked.isNotEmpty()) add(embRanked)
        }
        if (lists.isEmpty()) return emptyList()

        val ftsSet = ftsRanked.toSet()
        val embSet = embRanked.toSet()
        val fused = VectorMath.reciprocalRankFusion(lists, rrfK = 60, limit = options.limit * 2)

        val liveHits = mutableListOf<RecallSearchHit>()
        for ((segId, score) in fused) {
            val owner = sourcesById.values.firstOrNull { src -> src.segments.any { it.id == segId } } ?: continue
            liveHits.add(
                RecallSearchHit(
                    segmentId = segId,
                    sourceId = owner.id,
                    revision = owner.revision,
                    score = score,
                    matchedByFts = segId in ftsSet,
                    matchedByEmbedding = segId in embSet
                )
            )
            if (liveHits.size >= options.limit) break
        }
        return liveHits
    }

    @Synchronized fun storeEpisodeCard(card: EpisodeCard) {
        if (!backend.isOpen) backend.open()
        backend.putEpisodeCard(card)
        backend.persistIfNeeded()
    }

    @Synchronized fun validEpisodeCard(episode: Episode, source: Source): EpisodeCard? {
        if (!backend.isOpen) backend.open()
        val raw = backend.getEpisodeCard(episode.id) ?: return null
        return LayerValidation.validateEpisodeCard(raw, episode, source)
    }

    @Synchronized fun storeDailyDigest(digest: DailyDigest) {
        if (!backend.isOpen) backend.open()
        backend.putDailyDigest(digest)
        backend.persistIfNeeded()
    }

    @Synchronized fun validDailyDigest(localDay: String, zoneId: ZoneId, sourcesById: Map<UUID, Source>): DailyDigest? {
        if (!backend.isOpen) backend.open()
        val raw = backend.getDailyDigest(localDay) ?: return null
        if (raw.zoneId != zoneId.id) return null
        return LayerValidation.validateDailyDigest(raw, sourcesById)
    }

    private fun buildFtsMatchExpression(query: String): String {
        val rawWords = query.trim()
            .split(Regex("[^\\p{L}\\p{M}\\p{N}]+"))
            .map { it.trim() }
            .filter { it.length >= 2 || it.any { ch -> ch.isDigit() } }
        val keyTokens = HinglishNormalizer.searchKeyTokens(query)
            .filter { it.length >= 2 || it.any { ch -> ch.isDigit() } }
        val stopKeys = setOf("ka", "ki", "ke", "ko", "hai", "he", "ho", "aur", "is", "in", "the", "to", "my", "did", "what", "kab", "kya", "kahan", "kaunsa", "kitne", "baje")
        val contentTokens = (keyTokens.filterNot { it in stopKeys } + rawWords.filterNot { HinglishNormalizer.normalizeToken(it) in stopKeys })
            .distinct()
            .ifEmpty { (keyTokens + rawWords).distinct() }

        if (contentTokens.isEmpty()) return ""
        return contentTokens.joinToString(" OR ") { tok ->
            val safe = tok.replace("\"", "")
            "\"$safe\""
        }
    }

    @Synchronized override fun close() {
        backend.close()
    }
}
