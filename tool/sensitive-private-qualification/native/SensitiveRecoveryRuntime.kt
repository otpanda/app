package org.otpanda.sensitive

import android.content.Context
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** Unmounted process holder. Nothing calls install from application startup.
 * One owner lifetime, no replacement/retry API in this disabled slice.
 */
internal object SensitiveRecoveryProcess {
    fun install(context: Context): SensitiveRecoveryRuntime = PrivateRecoveryRpc.installRuntime(context)

}

/** Preparation touches only the H11 observer. Sidecars throw ambiguous and are
 * exposed as recovery-required via preparationFailureKind; no base/backup precedence chosen.
 * A clean ledger may have no active record; that is not server finality either.
 * The future engine owner calls close BEFORE detach/replacement. No hooks mounted.
 */
internal class SensitiveRecoveryRuntime internal constructor(context: Context, private val acquireRpc: (BinaryMessenger) -> PrivateRecoveryRpc) {
    private val observer = SensitiveLedgerObserver(context)
    private val rpc = AtomicReference<PrivateRecoveryRpc?>(null)
    private val bound = AtomicBoolean(false)
    @Volatile var preparationFailureKind: String? = null; private set
    private fun worker() { check(Looper.myLooper() != Looper.getMainLooper()) { "worker required" } }
    private val gate = SensitiveRecoveryGate(::worker, {
        try {
            if (observer.read() == null) SensitiveRecoveryGate.LocalPreparation.NoLocalJournal
            else SensitiveRecoveryGate.LocalPreparation.CleanLedger
        } catch (e: SensitiveLedgerReadFailure) {
            preparationFailureKind = if (e.kind == "ambiguous") "recovery-required" else e.kind
            throw e
        }
    }, { rpc.get()?.close() })
    fun prepare() = gate.prepare()
    fun state() = gate.state()

    /** No raw Host/wire or writer escapes. Only original-finality reads are exposed.
     * bind itself performs no RPC/network/key work. Caller supplies read-only key
     * access; create is refused here regardless of that supplied capability.
     */
    fun bind(messenger: BinaryMessenger, readKey: (String) -> CandidateEvidence?): ReadOnly {
        worker(); gate.checkReady()
        check(bound.compareAndSet(false, true)) { "engine already bound" }
        val channel = acquireRpc(messenger)
        rpc.set(channel)
        try {
            gate.checkReady()
            val store = object: PendingEnrollmentStore {
                override fun read(): PendingEnrollment { gate.checkReady(); return observer.read()?.active ?: throw SensitiveNoLocalJournal() }
                override fun write(record: PendingEnrollment): Unit = error("read-only runtime")
            }
            val wire = PrivateRecoveryWire(channel) { store.read() }
            val base = object: EnrollmentWire {
                override fun session() = wire.session()
                override fun authorityRevision() = wire.authorityRevision()
                override fun post(step: String, body: Map<String, Any>, expected: EnrollmentSession): Map<String, Any?> = error("read-only runtime")
            }
            val keys = object: EnrollmentKeyAccess {
                override fun createOrRead(alias: String, challengeHex: String): CandidateEvidence = error("read-only runtime")
                override fun read(alias: String) = readKey(alias)
            }
            val host = SensitiveEnrollmentHost(store, keys, { error("read-only runtime") },
                { error("read-only runtime") }, base, SystemClock::elapsedRealtime, recoveryWire = wire)
            gate.checkReady()
            return ReadOnly { gate.read(host::readOriginalFinality) }
        } catch (e: Throwable) { channel.close(); throw e }
    }
    // Idempotent, disk-free. In-flight reads fail their gate postcheck and RPC retires.
    fun close() = gate.close()
    internal data class ChannelState(val incarnation:String,val revision:Long,val retired:Boolean)
    internal fun channelState():ChannelState? = rpc.get()?.let { ChannelState(it.incarnation,it.revision.get(),it.isRetired()) }
    class ReadOnly internal constructor(private val read: () -> FinalityResponse.Terminal) {
        fun readOriginalFinality(): FinalityResponse.Terminal = read()
    }
}
