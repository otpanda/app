package app.otpanda

import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap

/** Unregistered native in-memory bearer publication gate. Fixed-origin HTTPS
 * observes every publication. Caller-provided owner/device fields are ignored.
 * Ticket is scoped to exact persisted native selection, not a Dart generation.
 * No disk bearer storage. A bearer already released to HTTP cannot be revoked
 * by local capture; every final local callback must still use lifecycle fence.
 */
class NativeBearerGate(private val lifecycle:NativeRotationCore) {
    private data class Granted(val operation:RotationRow,val access:String)
    private val tickets=ConcurrentHashMap<String,Granted>()
    fun observeAndPublish(access:String):Map<String,Any> {
        val observed=NativeSessionBindingReader().observe(access)
        return publishObserved(access,observed)
    }
    // Native-only testing seam; never a MethodChannel DTO or API adapter.
    internal fun publishObserved(access:String,observed:SessionBinding):Map<String,Any> = lifecycle.withSelectedBinding { selected ->
        if(selected.binding!=observed)throw RotationStale()
        if(tickets.size>=16)throw RotationUnavailable()
        require(Regex("otpda_[A-Za-z0-9_-]{55}").matches(access))
        val ticket=ByteArray(24).also{SecureRandom().nextBytes(it)}.joinToString(""){"%02x".format(it)}
        tickets[ticket]=Granted(selected,access)
        mapOf("ticket" to ticket,"owner" to observed.owner,"device" to observed.device,"lifecycleGeneration" to selected.lifecycle)
    }
    fun access(ticket:String):String {
        val grant=tickets[ticket]?:throw RotationStale()
        return lifecycle.withSelectedBinding { selected ->if(selected!=grant.operation)throw RotationStale();grant.access}
    }
    fun release(ticket:String){tickets.remove(ticket)}
    fun forgetAll(){tickets.clear()}
}
