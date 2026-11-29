package dev.phonememory

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.security.SecureRandom
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class SqlCipherRecallTest {
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test
    fun sqlCipherEncryptsPagesAndSupportsCrossScriptRecall() {
        val testDir = File(context.noBackupFilesDir, "sqlcipher-test-${UUID.randomUUID()}")
        val dbFile = File(testDir, "memory-index.db")
        val keyBytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        try {
            val backend = SqlCipherIndexBackend(dbFile) { keyBytes.copyOf() }
            val embedder = CrossScriptFeatureEmbedder()
            val index = MemoryIndex(backend) { embedder }
            index.open()

            val src = Source(
                id = UUID.randomUUID(),
                createdAt = 1_774_100_000_000L,
                origin = Origin.LISTENING,
                revision = 1L,
                segments = listOf(
                    Segment(
                        id = UUID.randomUUID(),
                        order = 1L,
                        text = "Spare sensor neele dibbe mein hai.",
                        provenance = Provenance.LOCAL_ASR,
                        producer = "test",
                        startMs = 0L,
                        endMs = 4_000L
                    )
                ),
                coverage = Coverage(
                    phase = CapturePhase.STOPPED,
                    sample = 64_000L,
                    lastAt = 1_774_100_004_000L,
                    sequence = 1L,
                    mode = CaptureMode.DICTAPHONE
                )
            )
            index.syncSource(src)

            val hits = index.search(
                query = "सेंसर कहाँ है",
                sourcesById = mapOf(src.id to src),
                options = RecallSearchOptions(useEmbeddings = true)
            )
            assertEquals(1, hits.size)
            assertEquals(src.id, hits.first().sourceId)

            index.lock()
            assertFalse(index.isOpen)

            val rawOnDisk = dbFile.readBytes().toString(Charsets.ISO_8859_1)
            assertFalse("SQLCipher database must not contain plaintext", rawOnDisk.contains("neele dibbe"))
            assertFalse("SQLCipher database must not have unencrypted SQLite header", rawOnDisk.startsWith("SQLite format 3"))
        } finally {
            keyBytes.fill(0)
            testDir.deleteRecursively()
        }
    }

    @Test
    fun offlineBuildPolicyEnforcesOfflineOnly() {
        val prefs = ProviderPreferences(context, cloudBuildEnabled = false)
        val saved = prefs.saveSettings(
            ProviderSettings(
                offlineOnly = false,
                selections = mapOf(CapabilityKind.QUESTION_ANSWERING to ProviderKind.CLOUD),
                allowLockedCloudAsr = true
            )
        )
        assertTrue(saved.offlineOnly)
        assertEquals(ProviderKind.LOCAL, saved.providerFor(CapabilityKind.QUESTION_ANSWERING))
        assertFalse(saved.allowLockedCloudAsr)
    }
}
