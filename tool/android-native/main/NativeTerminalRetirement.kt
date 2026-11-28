package app.otpanda

import org.otpanda.totp.*

/** Native effects never accept caller receipts. Local completion must come from the exact physical driver. Remote logout of the old credential is NOT part of this
 * outer intent: the sign-out journal alone owns it (see [NativeOwedLogoutDrain]); local retirement never waits for, performs or records any HTTP. */
internal interface NativeTerminalEffects {
    fun retireLocal(intent:NativeOuterIntent):Boolean
}
internal class NativeTerminalRetirement(
    private val closure:NativeRetirementClosure,
    private val outer:NativeOuterIntents,
    private val lifecycle:NativeRotationCore,
    private val fence:NativeRetirementFence,
    private val effects:NativeTerminalEffects,
) {
    fun resume():Map<String,Boolean> {
        var i=closure.withBarrier{it}
        if(!i.localRetired){
            val completed=closure.withBarrier{current->effects.retireLocal(current)}
            if(completed){outer.recordLocal(i.id);i=outer.read()?:throw RotationUnavailable()}
        }
        if(i.localRetired){
            lifecycle.withCaptured(i.owner,i.generation){outer.complete(i.id)}
            lifecycle.markCaptureCompleted()
            fence.releaseAfterTerminal(i.id,outer)
        }
        return mapOf("localRetired" to i.localRetired,"remoteConfirmed" to false)
    }
}
