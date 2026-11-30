package org.otpanda.sensitive

import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.atomic.AtomicBoolean

internal class SensitiveRuntimeNotReady(val observed: SensitiveRecoveryGate.State): IllegalStateException("runtime not ready")
internal class SensitiveRuntimeBusy: IllegalStateException("runtime read already active")
internal class SensitiveNoLocalJournal: IllegalStateException("no local journal")

/** Disabled process-lifetime gate. No monitor is held while calling ledger/Host/RPC.
 * prepare CAS publishes Preparing before waiting on the shared ledger lock. Reads
 * refuse in Preparing rather than queue. Observer owns SensitiveLedgerFiles.lock;
 * Host exclusive is acquired only after prepare returns and without that lock held.
 * Ready means preparation ran, NOT that its disk observation remains true.
 * Failed is sticky for this slice; this does not select a future retry UX.
 */
internal class SensitiveRecoveryGate(
    private val assertWorker: () -> Unit,
    private val observePreparation: () -> LocalPreparation,
    private val retireAuthority: () -> Unit,
) {
    enum class State { Unprepared, Preparing, Ready, Failed, Closed }
    enum class LocalPreparation { NoLocalJournal, CleanLedger }
    private val state = AtomicReference(State.Unprepared)
    private val reading = AtomicBoolean(false)
    fun state(): State = state.get()
    fun prepare(): LocalPreparation {
        assertWorker()
        check(state.compareAndSet(State.Unprepared, State.Preparing)) { "preparation unavailable" }
        try {
            val plan = observePreparation()
            check(state.compareAndSet(State.Preparing, State.Ready)) { "runtime closed" }
            return plan
        } catch (e: Throwable) {
            state.compareAndSet(State.Preparing, State.Failed)
            throw e
        }
    }
    fun checkReady() { val observed=state.get(); if(observed != State.Ready) throw SensitiveRuntimeNotReady(observed) }
    fun <T> read(action: () -> T): T {
        assertWorker(); checkReady()
        if(!reading.compareAndSet(false, true)) throw SensitiveRuntimeBusy()
        try {
            checkReady()
            val result = action()
            checkReady() // A close during a read cannot publish a stale terminal.
            return result
        } finally { reading.set(false) }
    }
    /** Called by the future engine owner before disposing its RPC. No disk effects. */
    fun close() { if (state.getAndSet(State.Closed) != State.Closed) retireAuthority() }
}
