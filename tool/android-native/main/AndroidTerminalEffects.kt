package app.otpanda

import org.otpanda.totp.*
import org.json.JSONObject

/** Local physical retirement only. Remote logout of the old credential lives in [AndroidOwedLogoutTransport] and is driven from the sign-out journal. */
internal class AndroidTerminalEffects(
    private val lifecycle:NativeRotationCore,
    private val driver:WorkspaceRetirementDriver,
):NativeTerminalEffects {
    override fun retireLocal(intent:NativeOuterIntent):Boolean {
        if(intent.workspaceId==null)return false // custody-only physical driver not built
        val receipt=driver.completed(intent.workspaceId) ?: (driver.resume(intent.owner) as? RetirementProgress.Complete)?.intent ?: return false
        return receipt.id==intent.workspaceId&&receipt.owner==intent.owner&&receipt.oldEpoch==intent.oldEpoch&&receipt.install==intent.install
    }
}
