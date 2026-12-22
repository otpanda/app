package app.otpanda

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import org.otpanda.totp.CUSTODY_MAX_SAFE_INT
import org.otpanda.totp.LogoutAdmissionBinding
import org.otpanda.totp.LogoutSeedBinding
import org.otpanda.totp.validCustodyId
import org.otpanda.totp.validInstallId

/** The native worker re-reads this protected record to authorize post-204
 * steps. A current enrollment, callback tuple and generic 401 are not proof.
 * No Flutter channel or cleanup command is registered by this class. */
internal class AndroidProtectedLogoutRecords(context: Context) {
    enum class Phase { PREPARED, CONFIRMED }
    internal data class Exact internal constructor(
        val workspace: LogoutAdmissionBinding,
        val seeds: LogoutSeedBinding,
        val renewalFingerprint: String,
        private val request: String,
        val phase: Phase,
    ) {
        internal fun sameOperation(other: Exact): Boolean = workspace == other.workspace &&
            seeds == other.seeds && renewalFingerprint == other.renewalFingerprint && request == other.request
        override fun toString(): String = "AndroidProtectedLogoutRecord(redacted)"
    }
    private val cell = AndroidLogoutJournalCell(context)

    private fun parse(text: String): Exact {
        require(text.length <= 26_000)
        val v = JSONArray(text)
        require(v.length() == 10 && v[0] == 1)
        val phase = when (v[1]) { "prepared" -> Phase.PREPARED; "confirmed" -> Phase.CONFIRMED; else -> error("logout journal phase unavailable") }
        val owner = v[2] as? String ?: error("logout record unavailable")
        val install = v[3] as? String ?: error("logout record unavailable")
        val device = v[4] as? String ?: error("logout record unavailable")
        val epoch = when (val n = v[5]) { is Int -> n.toLong(); is Long -> n; else -> error("logout record unavailable") }
        val incarnation = v[6] as? String ?: error("logout record unavailable")
        val key = v[7] as? String ?: error("logout record unavailable")
        val seedKey = if (v.isNull(8)) null else v[8] as? String ?: error("logout record unavailable")
        val request = v[9] as? String ?: error("logout record unavailable")
        require(validCustodyId(owner) && validInstallId(install) && validInstallId(incarnation))
        require(Regex("[A-Za-z0-9_-]{12}").matches(device) && epoch in 0 until CUSTODY_MAX_SAFE_INT)
        require(Regex("[0-9a-f]{64}").matches(key) && (seedKey == null || Regex("[0-9a-f]{32}").matches(seedKey)))
        require(request.toByteArray(Charsets.UTF_8).size in 1..4096)
        val body = JSONObject(request)
        require(body.keys().asSequence().toSet() == setOf("device_id", "nonce", "expires_at", "signature"))
        require(body["device_id"] == device)
        val nonce = body["nonce"] as? String ?: error("logout request unavailable")
        require(nonce.isNotEmpty() && nonce.length <= 160)
        val expiry = when (val n = body["expires_at"]) { is Int -> n.toLong(); is Long -> n; else -> error("logout request unavailable") }
        require(expiry in 1..CUSTODY_MAX_SAFE_INT)
        val signature = body["signature"] as? String ?: error("logout request unavailable")
        require(Regex("[A-Za-z0-9_-]{86}").matches(signature))
        val workspace = LogoutAdmissionBinding(owner, install, epoch, device, incarnation)
        return Exact(workspace, LogoutSeedBinding(workspace, seedKey), key, request, phase)
    }

    fun readForRecovery(): String? = cell.read()?.also { parse(it) }
    fun reserved(): Exact? = cell.read()?.let(::parse)
    fun confirmed(): Exact? = reserved()?.takeIf { it.phase == Phase.CONFIRMED }
    fun confirmedForColdRenewal(): Exact? = cell.readSettled()?.let(::parse)?.takeIf { it.phase == Phase.CONFIRMED }

    /** Bounded message-thread adapters supply only exact compare-and-swap.
     * Any terminal clear must also verify the native scoped terminal proof. */
    fun change(expected: String?, replacement: String?, canPrepare: (Exact) -> Boolean, canClear: (Exact) -> Boolean): Boolean {
        val old = expected?.let(::parse)
        val next = replacement?.let(::parse)
        val allowed = when {
            old == null && next?.phase == Phase.PREPARED -> canPrepare(next)
            old?.phase == Phase.PREPARED && next?.phase == Phase.CONFIRMED -> old.sameOperation(next)
            old?.phase == Phase.CONFIRMED && next == null -> confirmed()?.let { it.sameOperation(old) && canClear(it) } == true
            else -> false
        }
        return allowed && cell.compareAndSwap(expected, replacement)
    }
}
