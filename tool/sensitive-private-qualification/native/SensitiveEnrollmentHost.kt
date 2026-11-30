package org.otpanda.sensitive

import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/** Unregistered single-owner composition. Call on a worker, never on the UI thread.
 * All host enrollment and recovery work uses this one instance. Overlap is refused,
 * not queued: a status read must not invalidate an in-flight finish receipt.
 * No Flutter map, bearer, session snapshot or caller-selected alias enters this API.
 * Passkey inputs still require the future authenticated app bridge. */
internal class RecoveryEvidenceUnavailable:Exception()
internal class SensitiveEnrollmentHost(
    private val pending: PendingEnrollmentStore,
    private val keys: EnrollmentKeyAccess,
    readConfirmed: () -> SensitiveBinding?,
    saveConfirmed: (SensitiveBinding) -> Unit,
    wire: EnrollmentWire,
    elapsed: () -> Long,
    now: () -> Long = System::currentTimeMillis,
    recoveryWire: RecoveryWire? = null,
) {
    private val recoveryWireSource = recoveryWire
    private val recoveryClock = elapsed
    private val recovery = recoveryWire?.let { recover -> RecoveryTransport(object:RecoveryWire {
        override fun session():EnrollmentSession? { val current=wire.session();check(recover.session()==current);return current }
        override fun authorityRevision():Long { val revision=wire.authorityRevision();check(recover.authorityRevision()==revision);return revision }
        override fun post(step:String,body:Map<String,Any>,expected:EnrollmentSession)=recover.post(step,body,expected)
    }, elapsed) }
    private val busy = AtomicBoolean(false)
    private val transport = EnrollmentTransport(wire, elapsed)
    private val coordinator = SensitiveEnrollmentCoordinator(pending, keys, readConfirmed,
        saveConfirmed, wire::session, now, transport)

    private fun <T> exclusive(action: () -> T): T {
        check(busy.compareAndSet(false, true)) { "enrollment operation already active" }
        try { return action() } finally { busy.set(false) }
    }
    private fun alias() = "otpanda.sensitive.v1.${UUID.randomUUID()}"

    /** Explicit passkey-backed initial enrollment only. Not a retry command. */
    fun enroll(passkeyToken: String, passkeyResponse: Map<String, Any>): SensitiveBinding = exclusive {
        check(pending.read() == null) { "pending enrollment must be reconciled" }
        val receipt = transport.issue(passkeyToken, passkeyResponse)
        coordinator.reserve(receipt, alias())
        coordinator.capture(receipt)
        coordinator.finish(receipt)
    }

    /** Explicit NEW passkey operation for a journal which never attempted finish.
     * Retains the old key/journal atomically; capacity and collision rules live in store. */
    fun restartUnsent(passkeyToken: String, passkeyResponse: Map<String, Any>): SensitiveBinding = exclusive {
        val old = pending.read() ?: error("no pending enrollment")
        check(old.phase == EnrollmentPhase.RESERVED || old.phase == EnrollmentPhase.EVIDENCE_READY)
        val receipt = transport.issue(passkeyToken, passkeyResponse)
        coordinator.restartUnsent(receipt, alias())
        coordinator.capture(receipt)
        coordinator.finish(receipt)
    }

    /** Explicit fresh read only. The id comes from the native journal, never UI args.
     * Direct finish confirms id plus original invocation/journal evidence. Recovery
     * additionally requires the server's exact original SPKI hash and active state.
     * Held returns null; absent/refused/unknown throws, with no automatic retry. */
    fun recoverCommitted(): SensitiveBinding? = exclusive {
        val old = pending.read() ?: error("no pending enrollment")
        check(old.phase == EnrollmentPhase.FINISH_ATTEMPTED || old.phase == EnrollmentPhase.CONFIRMED)
        coordinator.reconcileCommitted(transport.status(old.issue.id))
    }

    /** Active journal only. No archive search, disposition, confirmation or key writes. */
    fun readOriginalFinality(): FinalityResponse.Terminal = exclusive {
        val old = snapshot()
        val terminal = recoveryRequest(old).finalRead()
        try{validateJournal(old,terminal)}catch(_:Exception){throw RecoveryEvidenceUnavailable()}
        terminal
    }
    sealed interface CancelStart {
        data class Done(val terminal:FinalityResponse.Terminal):CancelStart
        data class Prompt(val operation:CancelOperation):CancelStart
    }
    inner class CancelOperation internal constructor(private val old:PendingEnrollment,private val receipt:RecoveryTransport.CancelReceipt) {
        /** Explicit submit only. Shared host exclusion plus exact unchanged journal. */
        fun finish(response:Map<String,Any>):FinalityResponse.Terminal = exclusive {
            check(snapshot()==old)
            val terminal=receipt.finish(response)
            try{validateJournal(old,terminal)}catch(_:Exception){throw RecoveryUnknownOutcome()}
            terminal
        }
    }
    fun beginOriginalCancel():CancelStart = exclusive {
        val old=snapshot()
        when(val result=recoveryRequest(old).beginCancel()) {
            is RecoveryTransport.Begin.Done->{try{validateJournal(old,result.terminal)}catch(_:Exception){throw RecoveryEvidenceUnavailable()};CancelStart.Done(result.terminal)}
            is RecoveryTransport.Begin.Prompt->{check(snapshot()==old);CancelStart.Prompt(CancelOperation(old,result.receipt))}
        }
    }
    private fun snapshot():PendingEnrollment {
        val old=pending.read()?:error("no active journal")
        // Roundtrip removes mutable collection aliases and checks the existing codec bounds.
        return PendingCodec.decode(PendingCodec.encode(old))
    }
    private fun recoveryRequest(old:PendingEnrollment):RecoveryTransport.Request {
        val source=recoveryWireSource?:error("recovery wire not configured")
        val admitted=RecoveryAdmission(source,recoveryClock).admit(old)
        check(snapshot()==old)
        return (recovery?:error("recovery transport missing")).original(admitted.session,old.issue.id,admitted.revision)
    }
    private fun validateJournal(old:PendingEnrollment,terminal:FinalityResponse.Terminal) {
        check(snapshot()==old) { "journal changed" }
        if(terminal.state=="committed") {
            val evidence=old.evidence?:error("committed evidence missing locally")
            check(sha256(evidence.spkiBytes())==terminal.spkiSha256) { "original SPKI mismatch" }
            val key=keys.read(old.alias)?:error("original key unavailable")
            check(key==evidence) { "original key evidence changed" }
            check(snapshot()==old)
        }
        // Fact only. No confirmed binding, key deletion, journal transition or restart.
    }
}
