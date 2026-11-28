package app.otpanda

import org.json.JSONObject

/** Real transport for an owed old logout: fixed-origin HTTP, signed by the exact OLD native session row named by the journal entry (never the current credential). Not exercised on a device yet. */
internal class AndroidOwedLogoutTransport(private val lifecycle: NativeRotationCore) : OwedLogoutTransport {
    override fun challenge(device: String): Pair<String, Long> {
        val c = NativeFixedOriginJson().post("/auth/native/challenge", JSONObject().put("device_id", device).put("purpose", "logout"))
        require(c.length() == 3 && c.opt("device_id") == device)
        val nonce = c.opt("nonce") as? String ?: throw RotationUnavailable()
        val exp = c.opt("expires_at"); require(exp is Int || exp is Long)
        return nonce to (exp as Number).toLong()
    }
    override fun logout204(entry: ChoiceEntry, device: String, nonce: String, expiresAt: Long): Boolean {
        val row = lifecycle.row(entry.oldRowId)
        if (row.binding?.owner != entry.owner || row.binding.device != device) throw RotationStale()
        val der = AndroidLifecycleSigning(lifecycle).signLogout(row.id, device, nonce, expiresAt)
        val raw = legacyDerToRaw(der)
        return NativeFixedOriginJson().logout204(JSONObject().put("device_id", device).put("nonce", nonce).put("expires_at", expiresAt).put("signature", java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(raw)))
    }
}
