package org.otpanda.sensitive

import java.security.MessageDigest

/** Inactive sensitive-only record. Never reuse possession-only device-proof metadata. */
data class SensitiveBinding(val ownerId: String, val deviceId: String, val generation: Long,
    val enrollmentId: String, val keyHandle: String, val spkiSha256: String) {
    init {
        listOf(ownerId, deviceId, enrollmentId).forEach(::validId)
        require(generation in 0..9007199254740991L)
        require(keyHandle.matches(Regex("otpanda\\.sensitive\\.v1\\.[a-zA-Z0-9-]{1,64}")))
        require(spkiSha256.matches(Regex("[0-9a-f]{64}")))
    }
    fun matchesSpki(spki: ByteArray) = sha256(spki) == spkiSha256
}
internal fun validId(s: String) { require(s.length in 1..128 && s.all { it.code in 0x21..0x7e }) }
internal fun sha256(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it.toInt() and 255) }
private fun json(s: String) = "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"") + "\""

/** Immutable full tuple reconstructed without a general-purpose JSON coercion layer.
 * Readable labels stay in the strict Dart review; this native boundary verifies tuple bytes,
 * exact stored key identity, and a monotonic remaining-time budget independently. */
class SensitiveAction(val ownerId: String, val generation: Long, val requesterDeviceId: String,
    val changeId: String, val expiresAt: Long, val targetDeviceId: String,
    payloadUtf8: ByteArray, payloadSha256: String, remainingMs: Long, receivedElapsedMs: Long) {
    private val bytes = payloadUtf8.copyOf()
    private val deadline: Long
    init {
        listOf(ownerId, requesterDeviceId, changeId, targetDeviceId).forEach(::validId)
        require(generation in 0..9007199254740991L && expiresAt in 0..9007199254740991L)
        require(receivedElapsedMs >= 0 && remainingMs > 1000 && remainingMs <= Long.MAX_VALUE - receivedElapsedMs)
        deadline = receivedElapsedMs + remainingMs
        val canonical = "[\"otpanda-sensitive-approval\",2,${json(ownerId)},$generation,${json(requesterDeviceId)},${json(changeId)},$expiresAt,\"session-revoke\",${json(targetDeviceId)}]".toByteArray(Charsets.UTF_8)
        require(bytes.contentEquals(canonical) && sha256(bytes) == payloadSha256)
    }
    fun checkedBytes(binding: SensitiveBinding, elapsedMs: Long): ByteArray {
        require(binding.ownerId == ownerId && binding.generation == generation)
        require(binding.deviceId != requesterDeviceId)
        require(elapsedMs >= 0 && elapsedMs < deadline - 1000) { "expired" }
        return bytes.copyOf()
    }
}

/** Provider metadata prefilter only. Legacy KeyInfo docs specify -1; keystore2
 * reports 0 for absent AUTH_TIMEOUT. Neither proves per-use hardware enforcement.
 * Server must still reject an explicitly attested timeout, including zero. */
internal fun localPerUseDuration(seconds: Int) = seconds == -1 || seconds == 0
