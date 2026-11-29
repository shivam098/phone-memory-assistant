package dev.phonememory

import android.app.KeyguardManager
import android.content.Context
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Wraps and unwraps small sensitive records in `noBackupFilesDir` using Android Keystore AES-256-GCM.
 */
internal object KeystoreSealedBox {
    fun write(file: File, key: SecretKey, aadTag: String, plain: ByteArray) {
        file.parentFile?.mkdirs()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        check(cipher.iv.size == 12)
        cipher.updateAAD(aadTag.toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(plain)
        val atomic = AtomicFile(file)
        val stream = atomic.startWrite()
        try {
            stream.write(cipher.iv)
            stream.write(ciphertext)
            atomic.finishWrite(stream)
        } catch (e: IOException) {
            atomic.failWrite(stream)
            throw e
        }
    }

    fun read(file: File, key: SecretKey, aadTag: String): ByteArray {
        if (!file.isFile || file.length() !in 28L..65536L) {
            throw IOException("Invalid sealed keystore record")
        }
        val bytes = AtomicFile(file).readFully()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(aadTag.toByteArray(Charsets.UTF_8))
        return cipher.doFinal(bytes, 12, bytes.size - 12)
    }
}

/**
 * Provides the unlocked-only 32-byte raw SQLCipher key wrapped by Android Keystore (`phone-memory-v2`).
 */
internal class SqlCipherKeyManager(
    private val context: Context,
    private val vaultKey: VaultKey,
    private val keyFile: File = File(context.noBackupFilesDir, "index-v1/sqlcipher.key")
) {
    private val lock get() = context.getSystemService(KeyguardManager::class.java)
    private val aadTag = "sqlcipher-index-key-v1"

    @Synchronized fun openRawKey(): ByteArray {
        if (lock.isDeviceLocked || !lock.isDeviceSecure) {
            throw LocalProblem("Set a secure screen lock and unlock to open the memory index.")
        }
        if (keyFile.isFile) {
            val raw = KeystoreSealedBox.read(keyFile, vaultKey.get(create = false), aadTag)
            if (raw.size != 32) {
                raw.fill(0)
                throw LocalProblem("Encrypted index key is invalid.")
            }
            return raw
        }
        val created = ByteArray(32).also { SecureRandom().nextBytes(it) }
        return try {
            KeystoreSealedBox.write(keyFile, vaultKey.get(create = true), aadTag, created)
            created.copyOf()
        } finally {
            created.fill(0)
        }
    }
}

/**
 * Android Keystore credential store enforcing strict two-class credential separation:
 * - [CredentialClass.VAULT_CLOUD]: unlocked-only Keystore key (`unlockedOnly = true`); inaccessible while locked.
 * - [CredentialClass.PENDING_CLOUD_ASR]: separate pending-class Keystore key (`unlockedOnly = false`) populated ONLY
 *   when the user explicitly enables locked background Cloud ASR.
 *
 * Credentials are never stored in `SharedPreferences`, backups, logs, or exports.
 */
class AndroidKeystoreCredentialStore(private val context: Context) : CloudCredentialStore {
    private val lock get() = context.getSystemService(KeyguardManager::class.java)
    private val vaultCredKey = VaultKey("phone-memory-cloud-vault-v1", unlockedOnly = true)
    private val pendingAsrCredKey = VaultKey("phone-memory-cloud-pending-v1", unlockedOnly = false)
    private val rootDir = File(context.noBackupFilesDir, "cloud-credentials-v1")

    private fun fileFor(credentialKeyId: String, credentialClass: CredentialClass): File {
        val safeId = credentialKeyId.replace(Regex("[^a-zA-Z0-9._-]"), "_").take(64)
        val sub = if (credentialClass == CredentialClass.VAULT_CLOUD) "vault" else "pending"
        return File(File(rootDir, sub), "$safeId.bin")
    }

    private fun keyFor(credentialClass: CredentialClass, create: Boolean): SecretKey =
        if (credentialClass == CredentialClass.VAULT_CLOUD) vaultCredKey.get(create)
        else pendingAsrCredKey.get(create)

    private fun aadFor(credentialKeyId: String, credentialClass: CredentialClass): String =
        "cred-v1:${credentialClass.name}:$credentialKeyId"

    @Synchronized fun hasApiKey(credentialKeyId: String, credentialClass: CredentialClass): Boolean =
        fileFor(credentialKeyId, credentialClass).isFile

    @Synchronized override fun getApiKey(
        credentialKeyId: String,
        credentialClass: CredentialClass,
        deviceUnlocked: Boolean
    ): CharArray? {
        if (credentialClass == CredentialClass.VAULT_CLOUD) {
            if (!deviceUnlocked || lock.isDeviceLocked) return null
        }
        val file = fileFor(credentialKeyId, credentialClass)
        if (!file.isFile) return null
        return try {
            val bytes = KeystoreSealedBox.read(
                file = file,
                key = keyFor(credentialClass, create = false),
                aadTag = aadFor(credentialKeyId, credentialClass)
            )
            try {
                val decoded = Charsets.UTF_8.decode(ByteBuffer.wrap(bytes))
                CharArray(decoded.remaining()).also { decoded.get(it) }
            } finally {
                bytes.fill(0)
            }
        } catch (_: Exception) {
            null
        }
    }

    @Synchronized override fun putApiKey(
        credentialKeyId: String,
        credentialClass: CredentialClass,
        apiKey: CharArray
    ) {
        if (lock.isDeviceLocked || !lock.isDeviceSecure) {
            throw LocalProblem("Set a secure screen lock and unlock before saving an API key.")
        }
        val encoded = Charsets.UTF_8.encode(CharBuffer.wrap(apiKey))
        val bytes = ByteArray(encoded.remaining()).also { encoded.get(it) }
        try {
            KeystoreSealedBox.write(
                file = fileFor(credentialKeyId, credentialClass),
                key = keyFor(credentialClass, create = true),
                aadTag = aadFor(credentialKeyId, credentialClass),
                plain = bytes
            )
        } finally {
            bytes.fill(0)
            if (encoded.hasArray()) encoded.array().fill(0)
        }
    }

    @Synchronized override fun removeApiKey(
        credentialKeyId: String,
        credentialClass: CredentialClass
    ) {
        val file = fileFor(credentialKeyId, credentialClass)
        if (file.exists()) {
            AtomicFile(file).delete()
        }
    }
}

/**
 * Non-secret provider configuration (Offline Only toggle, capability routing, endpoint URLs, model IDs,
 * and hybrid embedding retrieval toggle). API keys never pass through this class.
 */
class ProviderPreferences(
    context: Context,
    private val cloudBuildEnabled: Boolean = BuildConfig.CLOUD_ENABLED
) {
    companion object {
        const val DEFAULT_CREDENTIAL_ID = "byok-primary"
        private const val FILE_NAME = "provider-settings-v1.json"
    }

    private val file = File(context.noBackupFilesDir, FILE_NAME)

    @Volatile var useEmbeddings: Boolean = true
        private set

    init {
        loadFromDisk()?.let { (_, embed) -> useEmbeddings = embed }
    }

    @Synchronized fun loadSettings(): ProviderSettings {
        val loaded = loadFromDisk()?.first ?: defaultSettings()
        return enforceBuildPolicy(loaded)
    }

    @Synchronized fun saveSettings(settings: ProviderSettings, embeddingsEnabled: Boolean = useEmbeddings): ProviderSettings {
        val effective = enforceBuildPolicy(settings)
        useEmbeddings = embeddingsEnabled
        val root = JSONObject().apply {
            put("offlineOnly", effective.offlineOnly)
            put("allowLockedCloudAsr", effective.allowLockedCloudAsr)
            put("useEmbeddings", embeddingsEnabled)
            val selObj = JSONObject()
            for (cap in CapabilityKind.entries) {
                selObj.put(cap.name, effective.providerFor(cap).name)
            }
            put("selections", selObj)
            val cfgObj = JSONObject()
            for ((cap, cfg) in effective.cloudConfigs) {
                cfgObj.put(
                    cap.name,
                    JSONObject()
                        .put("endpointUrl", cfg.endpointUrl)
                        .put("modelId", cfg.modelId)
                        .put("credentialKeyId", cfg.credentialKeyId)
                )
            }
            put("cloudConfigs", cfgObj)
        }
        file.parentFile?.mkdirs()
        val atomic = AtomicFile(file)
        val out = atomic.startWrite()
        try {
            out.write(root.toString().toByteArray(Charsets.UTF_8))
            atomic.finishWrite(out)
        } catch (e: IOException) {
            atomic.failWrite(out)
            throw e
        }
        return effective
    }

    private fun enforceBuildPolicy(settings: ProviderSettings): ProviderSettings {
        if (cloudBuildEnabled) return settings
        return settings.copy(
            offlineOnly = true,
            selections = CapabilityKind.entries.associateWith { ProviderKind.LOCAL },
            allowLockedCloudAsr = false
        )
    }

    private fun defaultSettings(): ProviderSettings = ProviderSettings(
        offlineOnly = true,
        selections = CapabilityKind.entries.associateWith { ProviderKind.LOCAL },
        cloudConfigs = mapOf(
            CapabilityKind.SPEECH_ASR to CloudEndpointConfig(
                endpointUrl = "",
                modelId = "whisper-1",
                credentialKeyId = DEFAULT_CREDENTIAL_ID
            ),
            CapabilityKind.EPISODE_AND_DIGEST to CloudEndpointConfig(
                endpointUrl = "",
                modelId = "gpt-4o-mini",
                credentialKeyId = DEFAULT_CREDENTIAL_ID
            ),
            CapabilityKind.QUESTION_ANSWERING to CloudEndpointConfig(
                endpointUrl = "",
                modelId = "gpt-4o-mini",
                credentialKeyId = DEFAULT_CREDENTIAL_ID
            )
        ),
        allowLockedCloudAsr = false
    )

    private fun loadFromDisk(): Pair<ProviderSettings, Boolean>? {
        if (!file.isFile) return null
        return try {
            val root = JSONObject(String(AtomicFile(file).readFully(), Charsets.UTF_8))
            val selections = mutableMapOf<CapabilityKind, ProviderKind>()
            val selObj = root.optJSONObject("selections")
            for (cap in CapabilityKind.entries) {
                val raw = selObj?.optString(cap.name)
                selections[cap] = ProviderKind.entries.firstOrNull { it.name == raw } ?: ProviderKind.LOCAL
            }
            val configs = defaultSettings().cloudConfigs.toMutableMap()
            val cfgObj = root.optJSONObject("cloudConfigs")
            if (cfgObj != null) {
                for (cap in CapabilityKind.entries) {
                    val item = cfgObj.optJSONObject(cap.name) ?: continue
                    configs[cap] = CloudEndpointConfig(
                        endpointUrl = item.optString("endpointUrl", ""),
                        modelId = item.optString("modelId", ""),
                        credentialKeyId = item.optString("credentialKeyId", DEFAULT_CREDENTIAL_ID)
                    )
                }
            }
            val settings = ProviderSettings(
                offlineOnly = root.optBoolean("offlineOnly", true),
                selections = selections,
                cloudConfigs = configs,
                allowLockedCloudAsr = root.optBoolean("allowLockedCloudAsr", false)
            )
            settings to root.optBoolean("useEmbeddings", true)
        } catch (_: Exception) {
            null
        }
    }
}
