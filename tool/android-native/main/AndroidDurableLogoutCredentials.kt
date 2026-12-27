package app.otpanda

import android.content.Context
import java.security.KeyStore
import org.json.JSONArray
import org.otpanda.totp.validInstallId

/** Dedicated native credential denial. Preference cleanup is convenience,
 * not authority: once this protected record is durable, every native read or
 * mutation that could revive the exact old credential must obey it. Live
 * retirement and ordinary access share the process registration guard. */
internal class AndroidDurableLogoutCredentials(context: Context) : AndroidLogoutCredentialRetirement.Store {
    private data class Record(val device: String, val alias: String, val fingerprint: String, val incarnation: String, val complete: Boolean) {
        fun encode() = JSONArray(listOf(1, device, alias, fingerprint, incarnation, complete)).toString()
        fun matches(old: AndroidProtectedLogoutRecords.Exact) =
            device == old.workspace.device && fingerprint == old.renewalFingerprint && incarnation == old.workspace.incarnation
    }
    private val prefs = context.getSharedPreferences("otpanda_native", Context.MODE_PRIVATE)
    private val cell = AndroidLogoutJournalCell(context, AndroidLogoutJournalCell.Purpose.CREDENTIAL)

    private fun decode(text: String): Record {
        require(text.length <= 1024)
        val a = JSONArray(text)
        require(a.length() == 6 && a[0] == 1)
        val r = Record(a[1] as String, a[2] as String, a[3] as String, a[4] as String, a[5] as Boolean)
        require(Regex("[A-Za-z0-9_-]{12}").matches(r.device) && r.alias in AndroidLogoutRenewalIdentity.allowed)
        require(Regex("[0-9a-f]{64}").matches(r.fingerprint) && validInstallId(r.incarnation) && r.encode() == text)
        return r
    }

    private fun currentDevice() = prefs.getString("device_id", null)
    private fun currentAlias() = prefs.getString("active", null)
    private fun fingerprint(alias: String) = AndroidLogoutRenewalIdentity.fingerprintForAlias(alias)

    /** The receipt is not a credential deny. The separate marker is created
     * only by a guarded finish of the original exact operation. An actual
     * pending marker must still fence the compared key after process death. */
    fun deniesExactLiveRegistration(): Boolean {
        val r = cell.read()?.let(::decode) ?: return false
        val denial = AndroidNativeCredentialDenial(
            AndroidRegistrationRetirement.Identity(r.device, r.alias, r.fingerprint), r.complete,
        )
        return denial.denies(currentDevice(), currentAlias(), ::fingerprint)
    }

    fun activeDevice(): String? = currentDevice()?.takeUnless { deniesExactLiveRegistration() }

    /** Returns the exact retired device only after the protected terminal
     * marker agrees with the seed/storage incarnation. Not a live identity. */
    fun retiredDeviceFor(incarnation: String): String? =
        cell.read()?.let(::decode)?.takeIf { it.complete && it.incarnation == incarnation }?.device

    fun terminal(old: AndroidProtectedLogoutRecords.Exact): Boolean =
        cell.read()?.let(::decode)?.let { it.matches(old) && it.complete } == true

    override fun denyAndVerify(old: AndroidProtectedLogoutRecords.Exact): AndroidLogoutCredentialRetirement.Attempt {
        val existingText = cell.read()
        val existing = existingText?.let(::decode)
        if (existing?.matches(old) == true) return AndroidLogoutCredentialRetirement.Attempt.MATCHED
        if (existing?.complete == false) return AndroidLogoutCredentialRetirement.Attempt.PENDING
        val alias = currentAlias() ?: return AndroidLogoutCredentialRetirement.Attempt.PENDING
        if (currentDevice() != old.workspace.device || alias !in AndroidLogoutRenewalIdentity.allowed || fingerprint(alias) != old.renewalFingerprint) {
            return AndroidLogoutCredentialRetirement.Attempt.SUPERSEDED
        }
        val r = Record(old.workspace.device, alias, old.renewalFingerprint, old.workspace.incarnation, false)
        if (!cell.compareAndSwap(existingText, r.encode())) return AndroidLogoutCredentialRetirement.Attempt.PENDING
        return if (cell.read() == r.encode()) AndroidLogoutCredentialRetirement.Attempt.MATCHED else AndroidLogoutCredentialRetirement.Attempt.PENDING
    }

    override fun removeAndVerifyExact(old: AndroidProtectedLogoutRecords.Exact): AndroidLogoutCredentialRetirement.Attempt {
        val r = cell.read()?.let(::decode)?.takeIf { it.matches(old) } ?: return AndroidLogoutCredentialRetirement.Attempt.PENDING
        if (r.complete) return AndroidLogoutCredentialRetirement.Attempt.MATCHED
        val dev = currentDevice(); val alias = currentAlias()
        if ((dev != null && dev != r.device) || (alias != null && alias != r.alias)) return AndroidLogoutCredentialRetirement.Attempt.SUPERSEDED
        val key = fingerprint(r.alias)
        if (key != null && key != r.fingerprint) return AndroidLogoutCredentialRetirement.Attempt.SUPERSEDED
        // The checked protected denial is the safety fence; this mutation
        // merely prevents stale aliases/identifiers lingering in prefs.
        if (dev != null || alias != null) {
            if (!prefs.edit().remove("device_id").remove("active").commit()) return AndroidLogoutCredentialRetirement.Attempt.PENDING
        }
        if (key != null) KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(r.alias)
        return if (fingerprint(r.alias) == null) AndroidLogoutCredentialRetirement.Attempt.MATCHED else AndroidLogoutCredentialRetirement.Attempt.PENDING
    }

    override fun publishAndVerifyTerminal(old: AndroidProtectedLogoutRecords.Exact): Boolean {
        val text = cell.read() ?: return false
        val r = decode(text)
        if (!r.matches(old)) return false
        if (r.complete) return true
        if (fingerprint(r.alias) != null) return false
        val terminal = r.copy(complete = true).encode()
        return cell.compareAndSwap(text, terminal) && cell.read() == terminal
    }
}
