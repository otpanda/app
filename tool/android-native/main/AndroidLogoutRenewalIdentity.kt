package app.otpanda

import android.content.Context
import java.security.KeyStore
import java.security.MessageDigest
import java.security.interfaces.ECPublicKey

/** No generation or mutation, and no raw key leaves the Android host. */
internal object AndroidLogoutRenewalIdentity {
    internal val allowed = setOf("otpanda_renewal_a", "otpanda_renewal_b", "otpanda_phone_request_a", "otpanda_phone_request_b")
    fun fingerprint(context: Context, device: String): String {
        require(Regex("[A-Za-z0-9_-]{12}").matches(device))
        val prefs = context.getSharedPreferences("otpanda_native", Context.MODE_PRIVATE)
        check(prefs.getString("device_id", null) == device)
        val active = prefs.getString("active", null)?.takeIf { it in allowed } ?: error("logout credential unavailable")
        val fingerprint = fingerprintForAlias(active) ?: error("logout credential unavailable")
        check(prefs.getString("device_id", null) == device && prefs.getString("active", null) == active)
        return fingerprint
    }

    fun fingerprintForAlias(alias: String): String? {
        require(alias in allowed)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!store.containsAlias(alias)) return null
        val point = (store.getCertificate(alias)?.publicKey as? ECPublicKey)?.w ?: error("logout credential unavailable")
        fun fixed(b: java.math.BigInteger): ByteArray {
            val raw = b.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
            require(raw.size <= 32)
            return ByteArray(32 - raw.size) + raw
        }
        val bytes = byteArrayOf(4) + fixed(point.affineX) + fixed(point.affineY)
        return MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}
