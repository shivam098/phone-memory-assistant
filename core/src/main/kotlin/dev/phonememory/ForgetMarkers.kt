package dev.phonememory

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec

/**
 * Content-free origin marker recorded when a text import is forgotten so that
 * re-importing identical bytes (even under a new filename) cannot silently resurrect
 * forgotten content without an explicit user override.
 *
 * Stores only a vault-keyed HMAC-SHA256 digest and byte length — never text, filenames, or paths.
 */
data class ForgetMarker(
    val digestHex: String,
    val byteLength: Long,
    val forgottenAtMs: Long
)

class ForgottenImportException : LocalProblem(
    "This file matches a previously forgotten import and was not re-added automatically."
)

internal object ForgetMarkerStore {
    private val FILE_ID: UUID = UUID.fromString("00000000-0000-4000-8000-000000000f07")
    private const val FILE_NAME = "forget.markers"
    private const val MAX_MARKERS = 500

    private data class State(val hmacKey: ByteArray, val markers: List<ForgetMarker>)

    private fun loadState(root: File, masterKey: SecretKey): State {
        val file = File(root, FILE_NAME)
        if (!file.isFile) {
            val freshKey = ByteArray(32).also { SecureRandom().nextBytes(it) }
            val initial = State(freshKey, emptyList())
            saveState(root, masterKey, initial)
            return initial
        }
        val plain = unseal(file, FILE_ID, masterKey)
        try {
            return DataInputStream(plain.inputStream()).use { input ->
                val version = input.readUTF()
                require(version == "forget-v1") { "Unsupported forget marker version" }
                val keyLen = input.readInt()
                require(keyLen == 32) { "Invalid forget marker HMAC key" }
                val hmacKey = ByteArray(32).also(input::readFully)
                val count = input.readInt()
                require(count in 0..MAX_MARKERS) { "Invalid forget marker count" }
                val markers = List(count) {
                    ForgetMarker(input.readUTF(), input.readLong(), input.readLong())
                }
                State(hmacKey, markers)
            }
        } finally {
            plain.fill(0)
        }
    }

    private fun saveState(root: File, masterKey: SecretKey, state: State) {
        val out = ByteArrayOutputStream()
        DataOutputStream(out).use { d ->
            d.writeUTF("forget-v1")
            d.writeInt(state.hmacKey.size)
            d.write(state.hmacKey)
            val trimmed = state.markers.takeLast(MAX_MARKERS)
            d.writeInt(trimmed.size)
            for (m in trimmed) {
                d.writeUTF(m.digestHex)
                d.writeLong(m.byteLength)
                d.writeLong(m.forgottenAtMs)
            }
        }
        val plain = out.toByteArray()
        try {
            seal(File(root, FILE_NAME), FILE_ID, masterKey, plain, replace = true)
        } finally {
            plain.fill(0)
        }
    }

    fun computeFingerprint(root: File, masterKey: SecretKey, rawBytes: ByteArray): Pair<String, Long> {
        val state = loadState(root, masterKey)
        try {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(state.hmacKey, "HmacSHA256"))
            mac.update("phone-memory:import-origin:v1:".toByteArray())
            mac.update(rawBytes)
            val digest = mac.doFinal()
            val hex = buildString(digest.size * 2) {
                for (b in digest) append("%02x".format(b))
            }
            return hex to rawBytes.size.toLong()
        } finally {
            state.hmacKey.fill(0)
        }
    }

    fun isForgotten(root: File, masterKey: SecretKey, digestHex: String, byteLength: Long): Boolean {
        val file = File(root, FILE_NAME)
        if (!file.isFile) return false
        val state = loadState(root, masterKey)
        try {
            return state.markers.any { it.digestHex == digestHex && it.byteLength == byteLength }
        } finally {
            state.hmacKey.fill(0)
        }
    }

    fun recordForgotten(root: File, masterKey: SecretKey, digestHex: String, byteLength: Long, nowMs: Long) {
        val state = loadState(root, masterKey)
        try {
            val filtered = state.markers.filterNot { it.digestHex == digestHex && it.byteLength == byteLength }
            val updated = filtered + ForgetMarker(digestHex, byteLength, nowMs)
            saveState(root, masterKey, State(state.hmacKey.copyOf(), updated))
        } finally {
            state.hmacKey.fill(0)
        }
    }

    fun markers(root: File, masterKey: SecretKey): List<ForgetMarker> {
        val file = File(root, FILE_NAME)
        if (!file.isFile) return emptyList()
        val state = loadState(root, masterKey)
        try {
            return state.markers
        } finally {
            state.hmacKey.fill(0)
        }
    }
}
