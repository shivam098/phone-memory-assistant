package dev.phonememory

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.spec.MGF1ParameterSpec
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource
import javax.crypto.spec.SecretKeySpec

/** Separate capabilities: sealing never calls the private-key supplier. */
class OvernightEnvelope(private val recipient: () -> PublicKey, private val unlock: () -> PrivateKey) {
    private val oaep = OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA1, PSource.PSpecified.DEFAULT)
    private fun identity(id: UUID, seq: Long, domain: String) = "phone-memory:$domain:v1:$id:$seq".toByteArray()

    fun seal(id: UUID, seq: Long, plain: ByteArray): ByteArray =
        sealWithDomain(id, seq, plain, "sealed", MAX_PAYLOAD)

    fun open(id: UUID, seq: Long, sealed: ByteArray): ByteArray =
        openWithDomain(id, seq, sealed, "sealed", MAX_PAYLOAD)

    fun sealAudio(id: UUID, seq: Long, plain: ByteArray): ByteArray =
        sealWithDomain(id, seq, plain, "sealed-audio", MAX_AUDIO_PAYLOAD)

    fun openAudio(id: UUID, seq: Long, sealed: ByteArray): ByteArray =
        openWithDomain(id, seq, sealed, "sealed-audio", MAX_AUDIO_PAYLOAD)

    private fun sealWithDomain(id: UUID, seq: Long, plain: ByteArray, domain: String, maxPayload: Int): ByteArray {
        require(plain.size in 1..maxPayload)
        val raw = ByteArray(32).also { SecureRandom().nextBytes(it) }
        try {
            val rsa = Cipher.getInstance("RSA/ECB/OAEPPadding")
            rsa.init(Cipher.ENCRYPT_MODE, recipient(), oaep)
            val wrapped = rsa.doFinal(raw)
            val aes = Cipher.getInstance("AES/GCM/NoPadding")
            aes.init(Cipher.ENCRYPT_MODE, SecretKeySpec(raw, "AES"))
            check(aes.iv.size == 12)
            aes.updateAAD(identity(id, seq, domain)); aes.updateAAD(wrapped)
            val stream = ByteArrayOutputStream()
            DataOutputStream(stream).use { out ->
                out.writeInt(1); out.writeInt(wrapped.size); out.write(wrapped)
                out.write(aes.iv); out.write(aes.doFinal(plain))
            }
            return stream.toByteArray()
        } finally { raw.fill(0) }
    }

    private fun openWithDomain(id: UUID, seq: Long, sealed: ByteArray, domain: String, maxPayload: Int): ByteArray {
        if (sealed.size !in 292..(maxPayload + 1024)) throw IOException("Invalid sealed result")
        DataInputStream(sealed.inputStream()).use { input ->
            if (input.readInt() != 1) throw IOException("Unsupported sealed result")
            val n = input.readInt()
            if (n !in 256..512) throw IOException("Invalid wrapped key")
            val wrapped = ByteArray(n).also(input::readFully)
            val iv = ByteArray(12).also(input::readFully)
            val rsa = Cipher.getInstance("RSA/ECB/OAEPPadding")
            rsa.init(Cipher.DECRYPT_MODE, unlock(), oaep)
            val raw = rsa.doFinal(wrapped)
            try {
                require(raw.size == 32)
                val aes = Cipher.getInstance("AES/GCM/NoPadding")
                aes.init(Cipher.DECRYPT_MODE, SecretKeySpec(raw, "AES"), GCMParameterSpec(128, iv))
                aes.updateAAD(identity(id, seq, domain)); aes.updateAAD(wrapped)
                return aes.doFinal(input.readBytes())
            } finally { raw.fill(0) }
        }
    }

    private companion object {
        const val MAX_PAYLOAD = 64 * 1024
        const val MAX_AUDIO_PAYLOAD = MAX_ENCODED + 4096
    }
}

data class EncodedPlaybackAudio(val bytes: ByteArray, val codec: String, val bitrateBps: Int) : AutoCloseable {
    override fun close() { bytes.fill(0) }
}

data class PassagePick(val from: Int, val until: Int, val line: Int, val producer: String) {
    fun resolve(source: Source, segment: Segment): Excerpt? {
        val span = EvidenceSpan(source.id, source.revision, segment.id, from, until)
        return span.resolve(source)?.takeIf { it.isNotBlank() }?.let { Excerpt(span, line, it) }
    }
}

data class MergeResult(val merged: Int = 0, val stale: Int = 0, val sources: Set<UUID> = emptySet())
class RevisionAdvanced : Exception()
internal data class NightPassage(val base: Long, val segment: Segment) {
    fun encode(): ByteArray {
        val buf = ByteArrayOutputStream()
        DataOutputStream(buf).use {
            it.writeLong(base)
            it.writeLong(segment.order); it.writeLong(requireNotNull(segment.startMs)); it.writeLong(requireNotNull(segment.endMs))
            it.writeUTF(segment.producer); it.writeUTF(segment.text)
            val pick = segment.pick
            it.writeBoolean(pick != null)
            if (pick != null) { it.writeInt(pick.from); it.writeInt(pick.until); it.writeInt(pick.line); it.writeUTF(pick.producer) }
            if (segment.provenance != Provenance.LOCAL_ASR || segment.audioInput != AudioInputKind.LOSSLESS_FLAC) {
                it.writeByte(2)
                it.writeUTF(segment.provenance.name)
                it.writeUTF(segment.audioInput.name)
            }
        }
        return buf.toByteArray()
    }
    companion object {
        fun decode(source: UUID, bytes: ByteArray): NightPassage = DataInputStream(bytes.inputStream()).use {
            val base = it.readLong(); val seq = it.readLong(); val start = it.readLong(); val end = it.readLong()
            val producer = it.readUTF(); val text = cleanText(it.readUTF())
            val pick = if (it.readBoolean()) PassagePick(it.readInt(), it.readInt(), it.readInt(), it.readUTF()) else null
            val marker = it.read()
            val (prov, inputKind) = when (marker) {
                -1 -> Provenance.LOCAL_ASR to AudioInputKind.LOSSLESS_FLAC
                2 -> {
                    val p = Provenance.valueOf(it.readUTF())
                    val k = AudioInputKind.valueOf(it.readUTF())
                    require(it.read() == -1)
                    p to k
                }
                else -> throw IllegalArgumentException("Unexpected trailing NightPassage tag")
            }
            require(base >= 0 && seq > 0 && start >= 0 && end >= start)
            NightPassage(base, Segment(asrId(source, seq), seq, text, prov, producer, start, end, pick, inputKind))
        }
    }
}

internal data class NightRetainedAudio(
    val base: Long,
    val chunk: RetainedAudioChunk,
    val encoded: ByteArray
) {
    fun encode(): ByteArray {
        val buf = ByteArrayOutputStream()
        DataOutputStream(buf).use {
            it.writeLong(base)
            it.writeLong(chunk.sequence)
            it.writeLong(chunk.startMs)
            it.writeLong(chunk.endMs)
            it.writeInt(chunk.samples)
            it.writeUTF(chunk.codec)
            it.writeInt(chunk.bitrateBps)
            it.writeLong(chunk.capturedAtMs)
            it.writeUTF(chunk.retention.name)
            it.writeLong(chunk.expiresAtMs ?: -1L)
            it.writeInt(encoded.size)
            it.write(encoded)
        }
        return buf.toByteArray()
    }

    companion object {
        fun decode(bytes: ByteArray): NightRetainedAudio = DataInputStream(bytes.inputStream()).use {
            val base = it.readLong()
            val seq = it.readLong()
            val startMs = it.readLong()
            val endMs = it.readLong()
            val samples = it.readInt()
            val codec = it.readUTF()
            val bitrate = it.readInt()
            val capturedAt = it.readLong()
            val retention = AudioRetentionKind.valueOf(it.readUTF())
            val expiresAt = it.readLong().takeIf { v -> v >= 0 }
            val n = it.readInt()
            require(base >= 0 && seq > 0 && startMs >= 0 && endMs >= startMs && samples > 0 && n in 1..MAX_ENCODED)
            val audio = ByteArray(n).also(it::readFully)
            require(it.read() == -1)
            NightRetainedAudio(
                base,
                RetainedAudioChunk(seq, startMs, endMs, samples, codec, bitrate, capturedAt, retention, expiresAt, n.toLong()),
                audio
            )
        }
    }
}

internal fun asrId(id: UUID, seq: Long) = UUID.nameUUIDFromBytes("$id:$seq".toByteArray())
fun AudioInput.passage(
    text: String,
    producer: String,
    provenance: Provenance = Provenance.LOCAL_ASR,
    audioInput: AudioInputKind = AudioInputKind.LOSSLESS_FLAC
) = Segment(
    asrId(item.source, item.sequence),
    item.sequence,
    cleanText(text),
    provenance,
    producer,
    item.start * 1000 / SAMPLE_RATE,
    item.end * 1000 / SAMPLE_RATE,
    audioInput = audioInput
)
