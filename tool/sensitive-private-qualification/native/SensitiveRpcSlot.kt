package org.otpanda.sensitive

/** Pure slot logic; one monitor serializes claim, creation, retirement and close.
 * A private instance in RPC is authoritative. Token identity is an in-process
 * visibility convention, not protection against adversarial same-module code.
 */
internal class SensitiveRpcSlot<T:Any> {
    private var claimed: Any? = null
    private var current: T? = null
    private var consumed=false
    @Synchronized fun legacy(create: () -> T, retire: (T) -> Unit): T {
        check(claimed == null) { "runtime ownership claimed" }
        current?.let(retire)
        return create().also { current=it }
    }
    @Synchronized fun <R> claim(build: (Any) -> R): R {
        check(claimed == null && current == null) { "RPC ownership unavailable" }
        val token=Any(); claimed=token
        // Permanent even if build throws. Install failure burns this process claim.
        return build(token)
    }
    @Synchronized fun owned(token: Any, create: () -> T): T {
        check(claimed === token && current == null && !consumed) { "RPC owner mismatch or already bound" }
        consumed=true // A failed owned create also consumes the one process bind.
        return create().also { current=it }
    }
    @Synchronized fun close(value: T, retire: () -> Unit) {
        retire() // Including an old already-retired legacy handle, idempotent below.
        if(current === value) current=null
    }
}
