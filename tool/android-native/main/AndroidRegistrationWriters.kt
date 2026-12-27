package app.otpanda

import android.content.Context

internal object AndroidRegistrationWriters {
    val guard = AndroidRegistrationRetirement()
    val logoutLease = AndroidLogoutProcessLease()

    /** Only registration.retire may invoke this, after the exact cold
     * admission pointer has been released on its serialized worker. */
    fun removeMatchedRegistration(context: Context, old: AndroidRegistrationRetirement.Identity): Boolean {
        val prefs = context.getSharedPreferences("otpanda_native", Context.MODE_PRIVATE)
        val keys = java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!prefs.edit().remove("device_id").remove("active").commit()) return false
        if (prefs.contains("device_id") || prefs.contains("active")) return false
        keys.deleteEntry(old.alias)
        return !java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.containsAlias(old.alias)
    }

    fun identity(context: Context): AndroidRegistrationRetirement.Identity? {
        val prefs = context.getSharedPreferences("otpanda_native", Context.MODE_PRIVATE)
        val device = prefs.getString("device_id", null) ?: return null
        val alias = prefs.getString("active", null)?.takeIf { it in AndroidLogoutRenewalIdentity.allowed } ?: return null
        val fingerprint = AndroidLogoutRenewalIdentity.fingerprintForAlias(alias) ?: return null
        return AndroidRegistrationRetirement.Identity(device, alias, fingerprint)
    }
}
