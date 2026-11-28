package app.otpanda

import org.otpanda.totp.*

/** Concrete serialized wrappers. Not registered: existing custody host must
 * route ALL direct channels through them before enforcement can be claimed.
 * Lifecycle generation comes from NativeRotationCore.capture's fsynced WAL.
 * Epoch is still independently checked by actual custody/admission cores.
 * No staged adapter or destructive erase is added here. */
class NativeLifecycleWorkspaceLane(
    private val lifecycle:NativeRotationCore,
    private val custody:NativeSeedCustodyCore,
    private val admission:WorkspaceAdmissionCore,
) {
    // Cold offline selection requires persisted lifecycle, NOT a bearer.
    // Failed WAL read remains unavailable, never interpreted as signed out.
    fun discover():DiscoverResult=lifecycle.withSelected{owner,_->
        val r=admission.discover()
        if(r is DiscoverResult.Ready&&r.scope.owner!=owner)throw RotationStale()
        r
    }
    fun provision(owner:String,generation:Long,entry:String,version:Long,algorithm:TotpCalculator.Algorithm,digits:Int,period:Int,seed:ByteArray,epoch:Long) =
        try { lifecycle.withCurrent(owner,generation) { custody.provision(owner,entry,version,algorithm,digits,period,seed,epoch) } }
        finally {seed.fill(0)}
    fun reconcile(owner:String,generation:Long,snapshot:Snapshot)=lifecycle.withCurrent(owner,generation){custody.reconcile(owner,snapshot)}
    fun admit(owner:String,generation:Long,epoch:Long)=lifecycle.withCurrent(owner,generation){admission.admit(owner,epoch)}
    fun confirm(owner:String,generation:Long,epoch:Long)=lifecycle.withCurrent(owner,generation){admission.confirm(owner,epoch)}
    fun generate(owner:String,generation:Long,entry:String,version:Long,unixSeconds:Long)=lifecycle.withCurrent(owner,generation){custody.generate(owner,entry,version,unixSeconds)}
    // Synced local erase must NOT use withCurrent: capture intentionally removes
    // current authority. It needs its own captured owner/epoch intent receipt,
    // not credential binding. That destructive protocol remains unmounted.
}
