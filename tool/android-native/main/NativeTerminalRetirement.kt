package app.otpanda

import org.otpanda.totp.*

/** Native effects never accept caller receipts. Local completion must come
 * from the exact physical driver, remote completion from actual 204 transport.
 * A lost remote reply remains owed. No TTL, 401, or absent catalog is success. */
internal interface NativeTerminalEffects {
    fun retireLocal(intent:NativeOuterIntent):Boolean
    fun logout204(intent:NativeOuterIntent):Boolean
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
        if(!i.remoteConfirmed){
            // Do not hold lifecycle WAL over network. Global durable deny stays
            // active, selected row and outer ID cannot change until completion.
            if(effects.logout204(i)){
                val current=outer.read()?:throw RotationUnavailable()
                if(current.id!=i.id)throw RotationStale()
                outer.recordRemote(i.id);i=outer.read()?:throw RotationUnavailable()
            }
        }
        if(i.localRetired&&i.remoteConfirmed){
            lifecycle.withCaptured(i.owner,i.generation){outer.complete(i.id)}
            lifecycle.markCaptureCompleted()
            fence.releaseAfterTerminal(i.id,outer)
        }
        return mapOf("localRetired" to i.localRetired,"remoteConfirmed" to i.remoteConfirmed)
    }
}
