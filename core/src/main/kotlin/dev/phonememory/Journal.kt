package dev.phonememory

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.SecretKey

data class Queued(val source: UUID, val sequence: Long, val start: Long, val end: Long,
                  val samples: Int, val at: Long, val bytes: Long)
fun recentWindow(queue: List<Queued>, source: UUID, minutes: Int, endWall: Long): List<Queued> =
    queue.filter { it.source == source && it.at <= endWall &&
        it.at - (it.end - it.start) * 1000 / SAMPLE_RATE >= endWall - minutes * 60_000L }.sortedBy { it.sequence }
data class AudioInput(val item: Queued, val revision: Long, val encoded: ByteArray) : AutoCloseable {
    override fun close() { encoded.fill(0) }
}

/** One instance per process. Native inference runs outside this transaction boundary. */
class Journal(private val root: File, private val master: (Boolean) -> SecretKey,
              private val captureMaster: (Boolean) -> SecretKey,
              private val syncDir: (File) -> Unit, private val maxChunks: Int = QUEUE_CHUNKS,
              private val maxBytes: Long = QUEUE_BYTES, private val guardJournalRead: () -> Unit = {}) {
    private var active: Writer? = null
    private val pending = mutableMapOf<Pair<UUID, Long>, Queued>()
    private val sealed = mutableSetOf<Pair<UUID, Long>>()
    private var queueLoaded = false
    @Volatile var awaitingUnlock = 0; private set
    @Volatile private var backlogSize = Backlog()
    var initialized = false; private set
    private fun files(dir: File): List<File> = dir.listFiles()?.toList() ?: throw IOException("Store unavailable")
    private fun dirs() = files(root).filter { it.isDirectory && '.' !in it.name }
    private fun revisions(dir: File) = files(dir).filter { it.extension == "rev" }
        .map { it.nameWithoutExtension.toLong() }.sorted()
    private fun isMicOrigin(kind: Origin) = kind == Origin.LISTENING || kind == Origin.DICTAPHONE
    private fun retentionPlanFor(c: Coverage, item: Queued): Pair<AudioRetentionKind, Long?>? = when {
        c.baseline -> null
        c.mode == CaptureMode.DICTAPHONE -> AudioRetentionKind.DICTAPHONE_KEPT to null
        c.mode == CaptureMode.COMPANION && c.bufferPolicy.durationMs != null ->
            AudioRetentionKind.COMPANION_ROLLING to (item.at + c.bufferPolicy.durationMs)
        else -> null
    }

    private fun pendingBox(dir: File, id: UUID, create: Boolean = false): SealedRecords {
        val wrapped = File(dir, "capture-key")
        if (create && !wrapped.exists()) {
            require(files(dir).none { it.extension in setOf("chunk", "sealed") || it.name == "capture.state" })
            val raw = ByteArray(32).also { SecureRandom().nextBytes(it) }
            try { seal(wrapped, id, captureMaster(dirs().none { File(it, "capture-key").exists() }), raw); syncDir(dir) }
            finally { raw.fill(0) }
        }
        return SealedRecords(dir, id, unseal(wrapped, id, captureMaster(false)))
    }
    private fun box(id: UUID): SealedRecords {
        guardJournalRead()
        val dir = File(root, id.toString())
        if (!dir.isDirectory) throw LocalProblem("Source forgotten or unavailable.")
        return SealedRecords(dir, id, unseal(File(dir, "key"), id, master(false)))
    }
    private fun snapshot(b: SealedRecords): Source {
        val (created, kind) = b.read("source") { readLong() to Origin.valueOf(readUTF()) }
        val revs = revisions(b.dir)
        val segments = linkedMapOf<UUID, Segment>()
        revs.forEachIndexed { i, rev ->
            guardJournalRead()
            if (rev != i + 1L) throw IOException("Missing revision")
            for (s in b.segments(rev)) {
                segments[s.id] = if (s.pick != null && rev != revs.last()) s.copy(pick = null) else s
            }
        }
        guardJournalRead()
        val cov = if (isMicOrigin(kind)) pendingBox(b.dir, b.id).use { it.state() } else null
        val bmMap = linkedMapOf<UUID, Bookmark>()
        for (bm in b.bookmarks()) bmMap[bm.id] = bm
        for (pb in cov?.pendingBookmarks.orEmpty()) {
            if (pb.id !in bmMap) {
                bmMap[pb.id] = Bookmark(pb.id, b.id, pb.atMs, pb.sample, pb.createdAt, pb.note)
            }
        }
        val bookmarks = bmMap.values.sortedWith(compareBy({ it.atMs }, { it.createdAt }))
        val retained = b.retainedMeta().map { ch ->
            if (ch.state == AudioAvailability.AVAILABLE && !File(b.dir, "${ch.sequence}.retained").isFile) {
                ch.copy(state = if (ch.retention == AudioRetentionKind.COMPANION_ROLLING) AudioAvailability.EXPIRED else AudioAvailability.DELETED)
            } else ch
        }.sortedBy { it.sequence }
        return Source(b.id, created, kind, revs.lastOrNull() ?: 0, segments.values.sortedBy { it.order }, cov, bookmarks, retained)
    }
    private fun promotePendingBookmarks(b: SealedRecords) {
        if (!File(b.dir, "capture-key").isFile || active?.id == b.id) return
        pendingBox(b.dir, b.id).use { q ->
            if (!File(b.dir, "capture.state").isFile) return
            val c = q.state()
            if (c.pendingBookmarks.isEmpty()) return
            val merged = linkedMapOf<UUID, Bookmark>()
            for (bm in b.bookmarks()) merged[bm.id] = bm
            for (pb in c.pendingBookmarks) {
                if (pb.id !in merged) merged[pb.id] = Bookmark(pb.id, b.id, pb.atMs, pb.sample, pb.createdAt, pb.note)
            }
            b.saveBookmarks(merged.values.sortedWith(compareBy({ it.atMs }, { it.createdAt })))
            q.saveState(c.copy(pendingBookmarks = emptyList()))
            syncDir(b.dir)
        }
    }
    private fun make(source: Source, originFp: Pair<String, Long>? = null) {
        if (dirs().size >= 100) throw LocalProblem("Notebook full (100 sources). Forget a source first.")
        val id = source.id
        val temp = File(root, "$id.creating")
        if (!temp.mkdir()) throw IOException("Cannot stage source")
        val key = ByteArray(32).also { SecureRandom().nextBytes(it) }
        try {
            seal(File(temp, "key"), id, master(dirs().isEmpty() && !File(root, "forget.markers").isFile), key)
            SealedRecords(temp, id, key).use { b ->
                b.write("source") { writeLong(source.createdAt); writeUTF(source.origin.name) }
                source.segments.forEachIndexed { i, s -> b.writeSegment(i + 1L, s) }
                if (source.bookmarks.isNotEmpty()) b.saveBookmarks(source.bookmarks)
                if (source.retainedAudio.isNotEmpty()) b.saveRetainedMeta(source.retainedAudio)
                if (originFp != null) b.saveOriginFingerprint(originFp.first, originFp.second)
                source.coverage?.let { c -> pendingBox(temp, id, create = true).use { it.saveState(c) } }
            }
            Files.move(temp.toPath(), File(root, id.toString()).toPath(), StandardCopyOption.ATOMIC_MOVE)
            syncDir(root)
        } finally { key.fill(0); remove(temp) }
    }
    private fun remove(f: File) {
        if (f.exists() && !f.deleteRecursively()) throw IOException("Cleanup incomplete")
    }

    /** M2 encrypted both domains with one key. Only an unlocked open may transcode old records. */
    private fun migrateCapture(b: SealedRecords) {
        val oldState = File(b.dir, "coverage")
        if (!oldState.isFile) return
        pendingBox(b.dir, b.id, create = true).use { q ->
            if (!File(b.dir, "capture.state").exists()) q.saveState(b.state("coverage"))
            for (old in files(b.dir).filter { it.extension == "audio" }) {
                val target = "${old.nameWithoutExtension}.chunk"
                b.read(old.name) {
                    val bytes = readBytes()
                    try {
                        if (!File(b.dir, target).exists()) q.writeChunk(target) { write(bytes) }
                        q.readChunk(target) {
                            val copied = readBytes()
                            try { check(bytes.contentEquals(copied)) } finally { copied.fill(0) }
                        }
                    } finally { bytes.fill(0) }
                }
                syncDir(b.dir); Files.delete(old.toPath())
            }
            syncDir(b.dir)
            Files.delete(oldState.toPath()); syncDir(b.dir)
        }
    }

    /** Cold charging worker: inspect only the AFU queue. No source, revision content or private recipient key. */
    @Synchronized fun loadPending() {
        if (queueLoaded) return
        pending.clear(); sealed.clear()
        if (root.isDirectory) for (dir in dirs()) {
            val id = UUID.fromString(dir.name)
            val entries = files(dir)
            entries.filter { it.extension == "sealed" && !it.nameWithoutExtension.endsWith(".retained") }
                .forEach { sealed.add(id to it.nameWithoutExtension.toLong()) }
            if (entries.none { it.extension == "chunk" }) continue
            pendingBox(dir, id).use { q ->
                for (file in entries.filter { it.extension == "chunk" }) {
                    val seq = file.nameWithoutExtension.toLong()
                    if (id to seq !in sealed) pending[id to seq] = q.readChunk(file.name) {
                        Queued(id, seq, readLong(), readLong(), readInt(), readLong(), file.length())
                    }
                }
            }
        }
        recalculate(); queueLoaded = true
    }

    @Synchronized fun open(legacy: Vault? = null, nowMs: Long = System.currentTimeMillis()): List<Source> {
        if (initialized) {
            expireAudio(nowMs)
            return dirs().map { source(UUID.fromString(it.name)) }.sortedByDescending { it.createdAt }
        }
        if (!root.isDirectory && !root.mkdirs()) throw IOException("Cannot open notebook")
        files(root).filter { it.extension in setOf("creating", "trash") }.forEach(::remove)
        legacy?.load()?.forEach { old ->
            if (!File(root, old.id.toString()).exists()) make(old)
            // Both copies may survive a kill immediately after publishing the directory.
            if (source(old.id) != old) throw IOException("Migration conflict")
            legacy.forget(old.id)
        }
        for (dir in dirs()) {
            val id = UUID.fromString(dir.name)
            files(dir).filter { it.extension == "part" }.forEach(::remove)
            box(id).use { b ->
                migrateCapture(b)
                promotePendingBookmarks(b)
                if (File(dir, "capture-key").exists()) {
                    val done = snapshot(b).segments.mapTo(hashSetOf()) { it.order }
                    files(dir).filter { it.extension == "chunk" && it.nameWithoutExtension.toLong() in done }.forEach(::remove)
                }
            }
        }
        queueLoaded = false; loadPending()
        expireAudioInternal(nowMs)
        val result = dirs().map { dir ->
            val id = UUID.fromString(dir.name)
            val src = source(id)
            val old = src.coverage
            if (old != null) {
                pendingBox(dir, id).use { q ->
                    var c = repaired(q, old)
                    if (c.phase == CapturePhase.ACTIVE && active?.id != id) {
                        c = ended(c, EndReason.PROCESS, c.lastAt, c.sample)
                    }
                    if (c != old) q.saveState(c)
                    src.copy(coverage = c)
                }
            } else src
        }.sortedByDescending { it.createdAt }
        recalculate()
        initialized = true
        return result
    }
    private fun repaired(q: SealedRecords, c: Coverage): Coverage {
        val missing = pending.values.filter { it.source == q.id && it.sequence > c.sequence }
        val tail = missing.maxByOrNull { it.sequence } ?: return c
        return c.copy(sequence = tail.sequence, sample = tail.end, lastAt = tail.at,
            speechSamples = c.speechSamples + missing.sumOf { it.samples.toLong() })
    }
    @Synchronized fun source(id: UUID) = box(id).use { b -> promotePendingBookmarks(b); snapshot(b) }
    @Synchronized fun currentRevision(id: UUID): Long? =
        if (!File(root, id.toString()).isDirectory) null else box(id).use { revisions(it.dir).lastOrNull() ?: 0L }
    @Synchronized fun sourceIfPresent(id: UUID) = if (File(root, id.toString()).isDirectory) source(id) else null
    @Synchronized fun add(
        origin: Origin,
        value: String,
        allowForgottenReimport: Boolean = false,
        nowMs: Long = System.currentTimeMillis()
    ): Source {
        val cleaned = cleanText(value)
        val fp = if (origin == Origin.IMPORT) {
            val rawBytes = cleaned.toByteArray(Charsets.UTF_8)
            val mKey = master(dirs().isEmpty() && !File(root, "forget.markers").isFile)
            val computed = ForgetMarkerStore.computeFingerprint(root, mKey, rawBytes)
            if (!allowForgottenReimport && ForgetMarkerStore.isForgotten(root, mKey, computed.first, computed.second)) {
                throw ForgottenImportException()
            }
            computed
        } else null
        return Source(UUID.randomUUID(), nowMs, origin, cleaned).also { make(it, fp) }
    }

    @Synchronized fun importBytes(
        rawBytes: ByteArray,
        allowForgottenReimport: Boolean = false,
        nowMs: Long = System.currentTimeMillis()
    ): Source {
        val cleaned = readTextImport(rawBytes.inputStream())
        val mKey = master(dirs().isEmpty() && !File(root, "forget.markers").isFile)
        val computed = ForgetMarkerStore.computeFingerprint(root, mKey, rawBytes)
        if (!allowForgottenReimport && ForgetMarkerStore.isForgotten(root, mKey, computed.first, computed.second)) {
            throw ForgottenImportException()
        }
        return Source(UUID.randomUUID(), nowMs, Origin.IMPORT, cleaned).also { make(it, computed) }
    }

    @Synchronized fun forgetMarkers(): List<ForgetMarker> {
        if (!File(root, "forget.markers").isFile) return emptyList()
        return ForgetMarkerStore.markers(root, master(false))
    }

    @Synchronized fun forget(id: UUID, nowMs: Long = System.currentTimeMillis()) {
        if (active?.id == id) throw LocalProblem("Stop recording before forgetting this session.")
        val originFp = try {
            if (File(root, id.toString()).isDirectory) box(id).use { it.originFingerprint() } else null
        } catch (_: Exception) {
            null
        }
        if (originFp != null) {
            ForgetMarkerStore.recordForgotten(root, master(false), originFp.first, originFp.second, nowMs)
        }
        val trash = File(root, "$id.trash")
        Files.move(File(root, id.toString()).toPath(), trash.toPath(), StandardCopyOption.ATOMIC_MOVE)
        syncDir(root)
        pending.keys.removeAll { it.first == id }
        sealed.removeAll { it.first == id }
        recalculate()
        remove(trash)
    }
    fun backlog() = backlogSize
    private fun recalculate() {
        awaitingUnlock = sealed.size
        backlogSize = Backlog(pending.size, pending.values.sumOf { it.bytes }, pending.values.sumOf { it.samples.toLong() })
    }
    private fun reserve() {
        if (!backlog().canReserve(maxChunks - sealed.size, maxBytes)) throw CaptureHalt(EndReason.BACKLOG)
        if (root.usableSpace < 8 * 1024 * 1024L) throw CaptureHalt(EndReason.STORAGE)
    }
    @Synchronized fun begin(
        resume: UUID?,
        now: Long,
        battery: Int = -1,
        charge: Long = -1,
        baseline: Boolean = false,
        mode: CaptureMode = CaptureMode.COMPANION,
        processPolicy: DictaphoneProcessPolicy = DictaphoneProcessPolicy.ON_STOP,
        bufferPolicy: RollingBufferPolicy = RollingBufferPolicy.OFF
    ): Writer {
        check(initialized)
        check(active == null)
        reserve()
        val id = resume ?: UUID.randomUUID()
        val kind = if (mode == CaptureMode.DICTAPHONE) Origin.DICTAPHONE else Origin.LISTENING
        if (resume == null) make(Source(id, now, kind, 0, emptyList(),
            Coverage(CapturePhase.ACTIVE, 0, now, 0, startBattery = battery, lastBattery = battery,
                startCharge = charge, lastCharge = charge, baseline = baseline,
                mode = mode, processPolicy = processPolicy, bufferPolicy = bufferPolicy)))
        box(id).close() // Only an unlocked, live source may acquire a writer.
        val b = pendingBox(File(root, id.toString()), id)
        try {
            var c = b.state()
            if (resume != null) {
                if (c.phase != CapturePhase.PAUSED || c.baseline != baseline || c.mode != mode) {
                    throw LocalProblem("This source cannot resume in this mode.")
                }
                val gaps = c.boundaries.toMutableList()
                gaps[gaps.lastIndex] = gaps.last().copy(resumedAt = now)
                c = c.copy(phase = CapturePhase.ACTIVE, lastAt = now, boundaries = gaps,
                    startBattery = battery, lastBattery = battery, startCharge = charge, lastCharge = charge,
                    processPolicy = if (c.mode == CaptureMode.DICTAPHONE) processPolicy else c.processPolicy,
                    bufferPolicy = if (c.mode == CaptureMode.COMPANION) bufferPolicy else c.bufferPolicy,
                    waitReason = null)
                b.saveState(c)
            }
            return Writer(b, c).also { active = it }
        } catch (e: Exception) { b.close(); throw e }
    }
    private fun ended(c: Coverage, reason: EndReason, now: Long, sample: Long) = c.copy(
        phase = if (reason == EndReason.STOP) CapturePhase.STOPPED else CapturePhase.PAUSED,
        lastAt = now, sample = sample, boundaries = c.boundaries + Boundary(now, sample, reason)
    )
    inner class Writer internal constructor(private val b: SealedRecords, private var c: Coverage) {
        val id get() = b.id
        val firstSample = c.sample
        val mode get() = c.mode
        val processPolicy get() = c.processPolicy
        val bufferPolicy get() = c.bufferPolicy
        fun append(start: Long, end: Long, samples: Int, encoded: ByteArray, now: Long): Queued = synchronized(this@Journal) {
            check(active === this)
            require(samples in 1..(CHUNK_SECONDS * SAMPLE_RATE) && end - start >= samples && encoded.size in 1..MAX_ENCODED)
            reserve()
            val seq = c.sequence + 1
            b.writeChunk("$seq.chunk") {
                writeLong(start); writeLong(end); writeInt(samples); writeLong(now); write(encoded)
            }
            val item = Queued(id, seq, start, end, samples, now, File(b.dir, "$seq.chunk").length())
            pending[id to seq] = item
            recalculate()
            c = c.copy(sequence = seq, lastAt = now, sample = maxOf(c.sample, end), speechSamples = c.speechSamples + samples)
            b.saveState(c)
            syncDir(b.dir)
            item
        }
        fun bookmark(sample: Long, now: Long, note: String = ""): Bookmark = synchronized(this@Journal) {
            check(active === this)
            if (c.mode != CaptureMode.DICTAPHONE || c.baseline) {
                throw LocalProblem("Bookmarks are available only during Dictaphone recording.")
            }
            require(sample >= 0) { "Invalid bookmark sample offset" }
            val pb = PendingBookmark(UUID.randomUUID(), sample, now, cleanBookmarkNote(note))
            c = c.copy(pendingBookmarks = c.pendingBookmarks + pb, lastAt = maxOf(c.lastAt, now))
            b.saveState(c)
            syncDir(b.dir)
            Bookmark(pb.id, id, pb.atMs, pb.sample, pb.createdAt, pb.note)
        }
        fun reserveNext() = synchronized(this@Journal) { check(active === this); reserve() }
        fun checkpoint(position: Long, now: Long) = synchronized(this@Journal) {
            check(active === this)
            c = c.copy(sample = maxOf(c.sample, position), lastAt = now)
            b.saveState(c)
        }
        fun end(reason: EndReason, now: Long, position: Long, battery: Int = -1, charge: Long = -1) = synchronized(this@Journal) {
            check(active === this)
            val failedWrite = reason == EndReason.STORAGE || reason == EndReason.CODEC || reason == EndReason.BACKLOG
            try { b.saveState(ended(c.copy(lastBattery = battery, lastCharge = charge), reason,
                if (failedWrite) c.lastAt else now, if (failedWrite) c.sample else maxOf(position, c.sample))) }
            finally { active = null; b.close() }
        }
    }

    @Synchronized fun addBookmark(id: UUID, atMs: Long, now: Long, note: String = ""): Source = box(id).use { b ->
        promotePendingBookmarks(b)
        val src = snapshot(b)
        if (src.captureMode != CaptureMode.DICTAPHONE) {
            throw LocalProblem("Bookmarks are available only for Dictaphone recordings.")
        }
        require(atMs >= 0) { "Invalid bookmark timestamp" }
        val sample = atMs * SAMPLE_RATE / 1000L
        val created = Bookmark(UUID.randomUUID(), id, atMs, sample, now, cleanBookmarkNote(note))
        val updated = (src.bookmarks + created).sortedWith(compareBy({ it.atMs }, { it.createdAt }))
        b.saveBookmarks(updated)
        syncDir(b.dir)
        snapshot(b)
    }

    @Synchronized fun updateBookmarkNote(id: UUID, bookmarkId: UUID, note: String): Source = box(id).use { b ->
        promotePendingBookmarks(b)
        val existing = b.bookmarks()
        if (existing.none { it.id == bookmarkId }) throw LocalProblem("Bookmark not found.")
        val cleaned = cleanBookmarkNote(note)
        b.saveBookmarks(existing.map { if (it.id == bookmarkId) it.copy(note = cleaned) else it })
        syncDir(b.dir)
        snapshot(b)
    }

    @Synchronized fun setWaitReason(id: UUID, reason: String?) {
        val dir = File(root, id.toString())
        if (!dir.isDirectory || !File(dir, "capture-key").isFile || active?.id == id) return
        pendingBox(dir, id).use { q ->
            val c = q.state()
            if (c.waitReason != reason) {
                q.saveState(c.copy(waitReason = reason))
                syncDir(dir)
            }
        }
    }

    @Synchronized fun finishPaused(id: UUID, now: Long) = box(id).use { source -> pendingBox(source.dir, id).use { b ->
        val c = b.state()
        if (c.phase != CapturePhase.PAUSED) throw LocalProblem("Not a paused source.")
        val gaps = c.boundaries.toMutableList()
        gaps[gaps.lastIndex] = gaps.last().copy(resumedAt = now)
        b.saveState(ended(c.copy(boundaries = gaps), EndReason.STOP, now, c.sample))
    } }
    @Synchronized fun queue(): List<Queued> = pending.values.toList()
    @Synchronized fun queueForSource(id: UUID): List<Queued> =
        pending.values.filter { it.source == id }.sortedBy { it.sequence }
    @Synchronized fun hasSealed(id: UUID, seq: Long) = File(File(root, id.toString()), "$seq.sealed").isFile
    @Synchronized fun needsRetainedAudio(id: UUID): Boolean {
        val dir = File(root, id.toString())
        if (!dir.isDirectory || !File(dir, "capture-key").isFile) return false
        return pendingBox(dir, id).use { q ->
            val c = q.state()
            !c.baseline && (c.mode == CaptureMode.DICTAPHONE || (c.mode == CaptureMode.COMPANION && c.bufferPolicy != RollingBufferPolicy.OFF))
        }
    }
    @Synchronized fun input(id: UUID, seq: Long): AudioInput? {
        val dir = File(root, id.toString())
        val file = File(dir, "$seq.chunk")
        if (!file.isFile || File(dir, "$seq.sealed").isFile) return null
        return pendingBox(dir, id).use { b ->
            val rev = revisions(b.dir).lastOrNull() ?: 0L
            b.readChunk(file.name) {
                val item = Queued(id, seq, readLong(), readLong(), readInt(), readLong(), file.length())
                // A cold locked worker opens only its assigned chunk; no vault/queue-wide scan.
                pending[id to seq] = item
                AudioInput(item, rev, readBytes())
            }
        }
    }

    private fun storeRetainedChunk(
        b: SealedRecords,
        q: SealedRecords,
        meta: MutableMap<Long, RetainedAudioChunk>,
        schedule: MutableMap<Long, Long>,
        chunkMeta: RetainedAudioChunk,
        audioBytes: ByteArray,
        nowMs: Long
    ) {
        val expired = chunkMeta.expiresAtMs != null && nowMs >= chunkMeta.expiresAtMs
        if (expired) {
            Files.deleteIfExists(File(b.dir, "${chunkMeta.sequence}.retained").toPath())
            schedule.remove(chunkMeta.sequence)
            meta[chunkMeta.sequence] = chunkMeta.copy(bytes = 0L, state = AudioAvailability.EXPIRED)
        } else {
            val fileName = "${chunkMeta.sequence}.retained"
            Files.deleteIfExists(File(b.dir, fileName).toPath())
            b.writeChunk(fileName) { write(audioBytes) }
            val diskBytes = File(b.dir, fileName).length()
            meta[chunkMeta.sequence] = chunkMeta.copy(bytes = diskBytes, state = AudioAvailability.AVAILABLE)
            if (chunkMeta.expiresAtMs != null) {
                schedule[chunkMeta.sequence] = chunkMeta.expiresAtMs
            }
        }
        b.saveRetainedMeta(meta.values.sortedBy { it.sequence })
        q.saveExpirySchedule(schedule.entries.sortedBy { it.key }.map { ExpiryEntry(it.key, it.value) })
    }

    @Synchronized fun publish(
        input: AudioInput,
        value: String,
        producer: String,
        playbackAudio: EncodedPlaybackAudio? = null,
        nowMs: Long = System.currentTimeMillis(),
        provenance: Provenance = Provenance.LOCAL_ASR,
        audioInput: AudioInputKind = AudioInputKind.LOSSLESS_FLAC
    ): Segment = box(input.item.source).use { b ->
        val rev = revisions(b.dir).lastOrNull() ?: 0L
        val item = input.item
        val chunk = File(b.dir, "${item.sequence}.chunk")
        if (pending[b.id to item.sequence] != item || !chunk.isFile || rev != input.revision)
            throw LocalProblem("Stale transcription; nothing published.")
        val seg = input.passage(value, producer, provenance, audioInput)
        b.writeSegment(rev + 1, seg)
        if (File(b.dir, "capture-key").isFile) {
            pendingBox(b.dir, b.id).use { q ->
                val c = q.state()
                val plan = retentionPlanFor(c, item)
                if (plan != null && playbackAudio != null) {
                    val meta = b.retainedMeta().associateByTo(linkedMapOf()) { it.sequence }
                    val schedule = q.expirySchedule().associateTo(linkedMapOf()) { it.sequence to it.expiresAtMs }
                    val rc = RetainedAudioChunk(
                        sequence = item.sequence,
                        startMs = item.start * 1000L / SAMPLE_RATE,
                        endMs = item.end * 1000L / SAMPLE_RATE,
                        samples = item.samples,
                        codec = playbackAudio.codec,
                        bitrateBps = playbackAudio.bitrateBps,
                        capturedAtMs = item.at,
                        retention = plan.first,
                        expiresAtMs = plan.second,
                        bytes = playbackAudio.bytes.size.toLong()
                    )
                    storeRetainedChunk(b, q, meta, schedule, rc, playbackAudio.bytes, nowMs)
                }
                val remainingForSource = pending.keys.count { it.first == b.id && it.second != item.sequence }
                if (remainingForSource == 0 && c.waitReason != null && active?.id != b.id) {
                    q.saveState(c.copy(waitReason = null))
                }
            }
        }
        promotePendingBookmarks(b)
        syncDir(b.dir)
        pending.remove(b.id to item.sequence)
        recalculate()
        Files.delete(chunk.toPath())
        syncDir(b.dir)
        seg
    }

    @Synchronized fun sealResult(
        input: AudioInput,
        segment: Segment,
        envelope: OvernightEnvelope,
        playbackAudio: EncodedPlaybackAudio? = null
    ) {
        val item = input.item
        val ref = item.source to item.sequence
        val dir = File(root, item.source.toString())
        val chunk = File(dir, "${item.sequence}.chunk")
        if (pending[ref] != item || !chunk.isFile) throw LocalProblem("Input forgotten or retired. No result published.")
        if (input.revision != (revisions(dir).lastOrNull() ?: 0L)) throw RevisionAdvanced()
        require(segment.id == asrId(item.source, item.sequence) && segment.order == item.sequence)
        pendingBox(dir, item.source).use { q ->
            val c = q.state()
            val next = repaired(q, c)
            if (c != next) q.saveState(next)
            val plan = retentionPlanFor(next, item)
            if (plan != null && playbackAudio != null) {
                val rc = RetainedAudioChunk(
                    sequence = item.sequence,
                    startMs = item.start * 1000L / SAMPLE_RATE,
                    endMs = item.end * 1000L / SAMPLE_RATE,
                    samples = item.samples,
                    codec = playbackAudio.codec,
                    bitrateBps = playbackAudio.bitrateBps,
                    capturedAtMs = item.at,
                    retention = plan.first,
                    expiresAtMs = plan.second,
                    bytes = playbackAudio.bytes.size.toLong()
                )
                val audioPayload = NightRetainedAudio(input.revision, rc, playbackAudio.bytes).encode()
                try {
                    val opaqueAudio = envelope.sealAudio(item.source, item.sequence, audioPayload)
                    q.write("${item.sequence}.retained.sealed", replace = true) {
                        writeLong(input.revision); writeLong(item.sequence); write(opaqueAudio)
                    }
                } finally { audioPayload.fill(0) }
            }
            val bytes = NightPassage(input.revision, segment).encode()
            try {
                val opaque = envelope.seal(item.source, item.sequence, bytes)
                // Authenticate the expected job with the queue key. A public-key ciphertext alone
                // does not prove that the local worker made it. The queue key cannot open opaque.
                q.write("${item.sequence}.sealed") {
                    writeLong(input.revision); writeLong(item.sequence); write(opaque)
                }
            } finally { bytes.fill(0) }
        }
        // fsync the rename, not only file data, before unlinking the sole audio copy.
        syncDir(dir)
        pending.remove(ref); sealed.add(ref); recalculate()
        Files.delete(chunk.toPath()); syncDir(dir)
    }

    @Synchronized fun mergeSealed(
        envelope: OvernightEnvelope,
        nowMs: Long = System.currentTimeMillis(),
        checkUnlocked: () -> Unit
    ): MergeResult {
        var merged = 0; var stale = 0
        val changed = mutableSetOf<UUID>()
        for ((id, entries) in sealed.groupBy { it.first }) {
            checkUnlocked()
            box(id).use { b ->
                val src = snapshot(b)
                val done = src.segments.mapTo(hashSetOf()) { it.order }
                val publish = mutableListOf<NightPassage>()
                val publishAudio = mutableListOf<NightRetainedAudio>()
                for ((_, seq) in entries.sortedBy { it.second }) {
                    checkUnlocked()
                    val result = pendingBox(b.dir, id).use { q -> q.read("$seq.sealed") {
                        val base = readLong(); check(readLong() == seq)
                        val bytes = envelope.open(id, seq, readBytes())
                        try { NightPassage.decode(id, bytes).also { check(it.base == base) } } finally { bytes.fill(0) }
                    } }
                    val audioResult = if (File(b.dir, "$seq.retained.sealed").isFile) {
                        pendingBox(b.dir, id).use { q -> q.read("$seq.retained.sealed") {
                            val base = readLong(); check(readLong() == seq)
                            val bytes = envelope.openAudio(id, seq, readBytes())
                            try { NightRetainedAudio.decode(bytes).also { check(it.base == base && it.chunk.sequence == seq) } }
                            finally { bytes.fill(0) }
                        } }
                    } else null
                    require(result.segment.order == seq)
                    when {
                        seq in done -> audioResult?.encoded?.fill(0) // committed batch, crash before cleanup
                        result.base != src.revision -> {
                            stale++
                            audioResult?.encoded?.fill(0)
                        }
                        else -> {
                            publish.add(result)
                            if (audioResult != null) publishAudio.add(audioResult)
                        }
                    }
                }
                checkUnlocked()
                try {
                    if (publish.isNotEmpty()) {
                        b.writeBatch(src.revision + 1, publish)
                        if (publishAudio.isNotEmpty() && File(b.dir, "capture-key").isFile) {
                            pendingBox(b.dir, id).use { q ->
                                val meta = b.retainedMeta().associateByTo(linkedMapOf()) { it.sequence }
                                val schedule = q.expirySchedule().associateTo(linkedMapOf()) { it.sequence to it.expiresAtMs }
                                for (ar in publishAudio) {
                                    storeRetainedChunk(b, q, meta, schedule, ar.chunk, ar.encoded, nowMs)
                                }
                            }
                        }
                        syncDir(b.dir)
                        merged += publish.size; changed.add(id)
                    }
                    promotePendingBookmarks(b)
                } finally {
                    publishAudio.forEach { it.encoded.fill(0) }
                }
                // Never let a crash leave only the retired input (especially for rejected jobs).
                for ((_, seq) in entries) Files.deleteIfExists(File(b.dir, "$seq.chunk").toPath())
                syncDir(b.dir)
                for (entry in entries) {
                    val seq = entry.second
                    Files.deleteIfExists(File(b.dir, "$seq.retained.sealed").toPath())
                    Files.delete(File(b.dir, "$seq.sealed").toPath())
                    sealed.remove(entry)
                }
                syncDir(b.dir); recalculate()
            }
        }
        return MergeResult(merged, stale, changed)
    }

    /**
     * Deletes expired Companion buffered audio files and their wrapped content keys while locked,
     * using only the AFU pending-key expiry schedule (never touches saved-memory vault keys).
     */
    @Synchronized fun expireAudioWhileLocked(nowMs: Long = System.currentTimeMillis()): Int {
        if (!root.isDirectory) return 0
        var deleted = 0
        for (dir in dirs()) {
            if (!File(dir, "capture-key").isFile || !File(dir, "expiry.schedule").isFile) continue
            val id = UUID.fromString(dir.name)
            pendingBox(dir, id).use { q ->
                val entries = q.expirySchedule()
                val due = entries.filter { nowMs >= it.expiresAtMs }
                if (due.isNotEmpty()) {
                    for (e in due) {
                        if (Files.deleteIfExists(File(dir, "${e.sequence}.retained").toPath())) deleted++
                    }
                    q.saveExpirySchedule(entries.filter { nowMs < it.expiresAtMs })
                    syncDir(dir)
                }
            }
        }
        return deleted
    }

    @Synchronized fun expireAudio(nowMs: Long = System.currentTimeMillis()): Set<UUID> {
        guardJournalRead()
        return expireAudioInternal(nowMs)
    }

    private fun expireAudioInternal(nowMs: Long): Set<UUID> {
        if (!root.isDirectory) return emptySet()
        val affected = mutableSetOf<UUID>()
        for (dir in dirs()) {
            if (!File(dir, "retained.meta").isFile) continue
            val id = UUID.fromString(dir.name)
            box(id).use { b ->
                val existing = b.retainedMeta()
                var changed = false
                val updated = existing.map { ch ->
                    val expiredByTime = ch.expiresAtMs != null && nowMs >= ch.expiresAtMs
                    val fileMissing = ch.state == AudioAvailability.AVAILABLE && !File(dir, "${ch.sequence}.retained").isFile
                    if ((expiredByTime || fileMissing) && ch.state == AudioAvailability.AVAILABLE) {
                        Files.deleteIfExists(File(dir, "${ch.sequence}.retained").toPath())
                        changed = true
                        ch.copy(
                            bytes = 0L,
                            state = if (ch.retention == AudioRetentionKind.COMPANION_ROLLING) AudioAvailability.EXPIRED else AudioAvailability.DELETED
                        )
                    } else ch
                }
                if (changed) {
                    b.saveRetainedMeta(updated)
                    if (File(dir, "capture-key").isFile) {
                        pendingBox(dir, id).use { q ->
                            val liveSchedule = updated
                                .filter { it.state == AudioAvailability.AVAILABLE && it.expiresAtMs != null }
                                .map { ExpiryEntry(it.sequence, it.expiresAtMs!!) }
                            q.saveExpirySchedule(liveSchedule)
                        }
                    }
                    syncDir(dir)
                    affected.add(id)
                }
            }
        }
        return affected
    }

    @Synchronized fun nextAudioExpiryMs(): Long? {
        if (!root.isDirectory) return null
        var earliest: Long? = null
        for (dir in dirs()) {
            if (!File(dir, "capture-key").isFile || !File(dir, "expiry.schedule").isFile) continue
            val id = UUID.fromString(dir.name)
            pendingBox(dir, id).use { q ->
                for (e in q.expirySchedule()) {
                    if (earliest == null || e.expiresAtMs < earliest!!) earliest = e.expiresAtMs
                }
            }
        }
        return earliest
    }

    @Synchronized fun applyRollingBufferPolicy(policy: RollingBufferPolicy, nowMs: Long = System.currentTimeMillis()): Set<UUID> {
        guardJournalRead()
        if (!root.isDirectory) return emptySet()
        val affected = mutableSetOf<UUID>()
        for (dir in dirs()) {
            val id = UUID.fromString(dir.name)
            box(id).use { b ->
                val (_, kind) = b.read("source") { readLong() to Origin.valueOf(readUTF()) }
                if (kind != Origin.LISTENING) return@use
                var changed = false
                if (File(dir, "capture-key").isFile && active?.id != id) {
                    pendingBox(dir, id).use { q ->
                        val c = q.state()
                        if (c.mode == CaptureMode.COMPANION && c.bufferPolicy != policy) {
                            q.saveState(c.copy(bufferPolicy = policy))
                            changed = true
                        }
                    }
                }
                val existing = b.retainedMeta()
                if (existing.isNotEmpty()) {
                    val updated = existing.map { ch ->
                        if (ch.retention != AudioRetentionKind.COMPANION_ROLLING || ch.state != AudioAvailability.AVAILABLE) {
                            ch
                        } else if (policy.durationMs == null) {
                            Files.deleteIfExists(File(dir, "${ch.sequence}.retained").toPath())
                            changed = true
                            ch.copy(bytes = 0L, expiresAtMs = null, state = AudioAvailability.DELETED)
                        } else {
                            val newExpiry = minOf(ch.expiresAtMs ?: Long.MAX_VALUE, ch.capturedAtMs + policy.durationMs)
                            if (nowMs >= newExpiry) {
                                Files.deleteIfExists(File(dir, "${ch.sequence}.retained").toPath())
                                changed = true
                                ch.copy(bytes = 0L, expiresAtMs = newExpiry, state = AudioAvailability.EXPIRED)
                            } else if (newExpiry != ch.expiresAtMs) {
                                changed = true
                                ch.copy(expiresAtMs = newExpiry)
                            } else ch
                        }
                    }
                    if (changed) {
                        b.saveRetainedMeta(updated)
                        if (File(dir, "capture-key").isFile) {
                            pendingBox(dir, id).use { q ->
                                val liveSchedule = updated
                                    .filter { it.state == AudioAvailability.AVAILABLE && it.expiresAtMs != null }
                                    .map { ExpiryEntry(it.sequence, it.expiresAtMs!!) }
                                q.saveExpirySchedule(liveSchedule)
                            }
                        }
                    }
                }
                if (changed) {
                    syncDir(dir)
                    affected.add(id)
                }
            }
        }
        return affected
    }

    @Synchronized fun deleteRetainedAudio(id: UUID): Source = box(id).use { b ->
        val existing = b.retainedMeta()
        for (ch in existing) {
            Files.deleteIfExists(File(b.dir, "${ch.sequence}.retained").toPath())
        }
        for (f in files(b.dir).filter { it.extension == "retained" }) {
            Files.deleteIfExists(f.toPath())
        }
        if (existing.isNotEmpty()) {
            b.saveRetainedMeta(existing.map {
                if (it.state == AudioAvailability.EXPIRED) it else it.copy(bytes = 0L, state = AudioAvailability.DELETED)
            })
        }
        if (File(b.dir, "capture-key").isFile) {
            pendingBox(b.dir, id).use { q -> q.saveExpirySchedule(emptyList()) }
        }
        syncDir(b.dir)
        snapshot(b)
    }

    @Synchronized fun readRetainedAudio(
        id: UUID,
        sequence: Long,
        nowMs: Long = System.currentTimeMillis()
    ): Pair<RetainedAudioChunk, ByteArray>? = box(id).use { b ->
        val existing = b.retainedMeta()
        val ch = existing.firstOrNull { it.sequence == sequence } ?: return null
        if (ch.availabilityAt(nowMs) != AudioAvailability.AVAILABLE) {
            if (ch.state == AudioAvailability.AVAILABLE && ch.expiresAtMs != null && nowMs >= ch.expiresAtMs) {
                Files.deleteIfExists(File(b.dir, "$sequence.retained").toPath())
                b.saveRetainedMeta(existing.map {
                    if (it.sequence == sequence) it.copy(bytes = 0L, state = AudioAvailability.EXPIRED) else it
                })
                syncDir(b.dir)
            }
            return null
        }
        val file = File(b.dir, "$sequence.retained")
        if (!file.isFile) return null
        val bytes = b.readChunk(file.name) { readBytes() }
        ch to bytes
    }

    @Synchronized fun review(id: UUID, expected: Long, segment: UUID, text: String): Source = box(id).use { b ->
        val src = snapshot(b)
        if (src.revision != expected) throw LocalProblem("Source changed; reopen the passage.")
        val old = src.segments.single { it.id == segment }
        val updated = cleanText(text)
        b.writeSegment(expected + 1, old.copy(text = updated, pick = null, provenance =
            if (updated == old.text) Provenance.USER_REVIEWED else Provenance.USER_CORRECTED))
        snapshot(b)
    }
}
