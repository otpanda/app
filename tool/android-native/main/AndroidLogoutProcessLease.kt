package app.otpanda

/** Volatile exact sign-out ownership across Flutter engines in this process.
 * Its short monitor never holds I/O. Detach cancels work that has not claimed
 * its step. A claimed step keeps the fence until the native worker finishes.
 * An engine may stop waiting, but that never grants authority to release an
 * ongoing worker or to dispatch from a journal in another process. */
internal class AndroidLogoutProcessLease {
    internal class Engine
    internal class Step
    internal class SeedStatusWork
    internal enum class Policy { OWNER_READY, PENDING, INACTIVE }
    private data class Operation(val engine: Engine, val ticket: String, var closing: Boolean = false,
                                 var step: Step? = null, var claimed: Boolean = false)
    private var owner: Engine? = null
    private var capture: Pair<Engine, String>? = null
    private var operation: Operation? = null
    private var seedStatusWork: SeedStatusWork? = null

    @Synchronized fun attach(): Engine {
        owner?.let(::detach)
        return Engine().also { owner = it }
    }

    @Synchronized fun restart(engine: Engine): Engine? {
        if (owner !== engine) return null
        return attach()
    }

    @Synchronized fun detach(engine: Engine) {
        if (owner === engine) owner = null
        if (capture?.first === engine) capture = null
        operation?.takeIf { it.engine === engine }?.let(::close)
    }

    @Synchronized fun policy(engine: Engine): Policy = when {
        owner !== engine -> Policy.INACTIVE
        operation != null -> Policy.PENDING
        else -> Policy.OWNER_READY
    }

    @Synchronized fun captured(engine: Engine, ticket: String): Boolean {
        if (policy(engine) != Policy.OWNER_READY) return false
        capture = engine to ticket
        return true
    }

    @Synchronized fun ownsCapture(engine: Engine, ticket: String): Boolean =
        owner === engine && capture == (engine to ticket)

    @Synchronized fun begin(engine: Engine, ticket: String): Boolean {
        if (policy(engine) != Policy.OWNER_READY || seedStatusWork != null || !ownsCapture(engine, ticket)) return false
        capture = null
        operation = Operation(engine, ticket)
        return true
    }

    /** Recheck at worker claim, not just when a status request enters the
     * channel. An already-claimed status action may finish; begin refuses to
     * open a sign-out lease while that action can still perform side effects. */
    @Synchronized fun claimSeedStatusWork(engine: Engine): SeedStatusWork? {
        if (policy(engine) != Policy.OWNER_READY || seedStatusWork != null) return null
        return SeedStatusWork().also { seedStatusWork = it }
    }

    @Synchronized fun completeSeedStatusWork(work: SeedStatusWork) {
        if (seedStatusWork === work) seedStatusWork = null
    }

    @Synchronized fun enqueue(engine: Engine, ticket: String): Step? {
        val op = operation ?: return null
        if (owner !== engine || op.engine !== engine || op.ticket != ticket || op.closing || op.step != null) return null
        return Step().also { op.step = it }
    }

    @Synchronized fun claim(step: Step): Boolean {
        val op = operation ?: return false
        if (op.step !== step || op.claimed || op.closing || owner !== op.engine) return false
        op.claimed = true
        return true
    }

    @Synchronized fun complete(step: Step) {
        val op = operation?.takeIf { it.step === step && it.claimed } ?: return
        op.claimed = false
        op.step = null
        if (op.closing) operation = null
    }

    /** Closing never claims a queued step or abandons a running one. */
    @Synchronized fun finish(engine: Engine, ticket: String): Boolean {
        val op = operation ?: return true
        if (op.engine !== engine || op.ticket != ticket) return false
        close(op)
        return operation == null
    }

    private fun close(op: Operation) {
        op.closing = true
        if (!op.claimed) operation = null
    }
}

/** Writer-lifecycle ownership for the protected logout draft channel. One
 * engine holds it at a time, and a replacement engine may take it only once the
 * engine that held it is gone from the process lease: activity or engine
 * recreation on its own does not prove the previous SQLite handles are closed,
 * but a detached engine must never lock every later engine out. */
internal class LogoutDraftOwnership(private val lease: AndroidLogoutProcessLease) {
    private var owner: AndroidLogoutProcessLease.Engine? = null
    // An engine that has been detached from the lease never regains the writer
    // lifecycle, even if it keeps asking: its SQLite handles were closed.
    private val retired = mutableSetOf<AndroidLogoutProcessLease.Engine>()

    @Synchronized fun claim(engine: AndroidLogoutProcessLease.Engine): Boolean {
        if (retired.contains(engine)) return false
        val current = owner
        if (current === engine) {
            // The fast path still has to answer to the lease: an engine that has
            // since been detached no longer owns anything.
            if (lease.policy(engine) != AndroidLogoutProcessLease.Policy.INACTIVE) return true
            owner = null
            retired.add(engine)
            return false
        }
        if (current != null) {
            if (lease.policy(current) != AndroidLogoutProcessLease.Policy.INACTIVE) return false
            retired.add(current)
        }
        owner = engine
        return true
    }
}
