package app.otpanda

import org.otpanda.totp.*
import org.json.JSONObject

/** Exact old credential logout, independent of local cleanup. Never deletes or
 * reassigns the old key. 401/timeout/lost response remain owed, not confirmed. */
internal class AndroidTerminalEffects(
    private val lifecycle:NativeRotationCore,
    private val driver:WorkspaceRetirementDriver,
    private val outer:NativeOuterIntents,
):NativeTerminalEffects {
    override fun retireLocal(intent:NativeOuterIntent):Boolean {
        if(intent.workspaceId==null)return false // custody-only physical driver not built
        val receipt=driver.completed(intent.workspaceId) ?: (driver.resume(intent.owner) as? RetirementProgress.Complete)?.intent ?: return false
        return receipt.id==intent.workspaceId&&receipt.owner==intent.owner&&receipt.oldEpoch==intent.oldEpoch&&receipt.install==intent.install
    }
    override fun logout204(intent:NativeOuterIntent):Boolean {
        val row=lifecycle.row(intent.selectedRow)
        if(row.binding?.owner!=intent.owner||row.binding.device!=intent.device||row.lifecycle>=intent.generation)throw RotationStale()
        val http=NativeFixedOriginJson()
        var persisted=outer.read()?.takeIf{it.id==intent.id}?:throw RotationStale()
        if(persisted.logoutNonce==null){
            val c=http.post("/auth/native/challenge",JSONObject().put("device_id",intent.device).put("purpose","logout"))
            require(c.length()==3&&c.opt("device_id")==intent.device)
            val nonce=c.opt("nonce") as? String?:throw RotationUnavailable()
            val exp=c.opt("expires_at");require(exp is Int||exp is Long)
            outer.recordChallenge(intent.id,nonce,(exp as Number).toLong())
            persisted=outer.read()?.takeIf{it.id==intent.id}?:throw RotationStale()
        }
        // Never obtain a replacement challenge after uncertain submission. A
        // retained exact request can prove a lost204 even after nonce expiry.
        val nonce=persisted.logoutNonce?:throw RotationUnavailable()
        val expires=persisted.logoutExpiresAt?:throw RotationUnavailable()
        val der=AndroidLifecycleSigning(lifecycle).signLogout(row.id,intent.device,nonce,expires)
        val raw=legacyDerToRaw(der)
        return http.logout204(JSONObject().put("device_id",intent.device).put("nonce",nonce).put("expires_at",expires).put("signature",java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(raw)))
    }
}
