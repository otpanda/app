package org.otpanda.totp

// Resumes a captured admission retirement through typed adapter receipts. The ledger (WorkspaceAdmissionCore) is the only durable state; this driver keeps none.
// It never turns a boolean into proof: each effect returns a receipt naming the exact identity it acted on, and the ledger refuses a receipt that does not match the captured
// intent or arrives out of order. An effect that fails, is unreadable, still shows the key, or is unavailable leaves the intent owed at the same step. Nothing is ever skipped,
// guessed or reset, and no new admission is possible until the intent is RETIRED. No concrete adapter exists in this slice: [UnavailableRetirementEffects] is the default.
// Remote logout is not part of this layer: it needs the exact old credential identity, so the owner of that credential records it.

enum class EffectFailure { STILL_PRESENT, UNREADABLE, UNAVAILABLE }
sealed class EffectResult<out T> {
    data class Done<T>(val receipt: T) : EffectResult<T>()
    data class Failed(val kind: EffectFailure) : EffectResult<Nothing>()
}

/** Adapter-owned effects. Each takes the immutable captured intent (id, exact old scope, old epoch, effective epoch once recorded) and returns a receipt carrying that intent id, so a retry after a crash replays the same
 * identity. Each must prove absence by read-back and never widen to the install, the owner or a guessed namespace. */
interface RetirementEffects {
    /** False means no concrete implementation: the driver does not call anything. */
    val capable: Boolean
    /** Across-epoch staged-vault answer for this owner and install. Anything but a real verified none is NEEDS_DECISION or UNVERIFIED. */
    fun stagedPreflight(intent: RetirementIntent): EffectResult<StagedPreflightReceipt>
    /** Idempotent custody purge for intent.oldEpoch; must advance to at least oldEpoch+1 and never erase a newer epoch. */
    fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt>
    /** Deny, delete and read back the exact sync key of the old epoch. A corrupt or unreadable key store is a failure, not absence. */
    fun syncKeyAbsent(intent: RetirementIntent): EffectResult<SyncKeyAbsentReceipt>
    /**
     * Native-only. Runs inside the same lifecycle lane as every other wrapping-key path (WrappingKeyHost read/create/delete included),
     * for exactly intent.oldScope.namespace, never a Dart-supplied one. All root-owned DB handles are closed first.
     * Absence needs BOTH the blob gone AND the Keystore alias gone (containsAlias read-back). read(null) proves only the blob.
     * A late create for a retired namespace must be refused by that same lane.
     */
    fun workspaceKeyAbsent(intent: RetirementIntent): EffectResult<WorkspaceKeyAbsentReceipt>
    /** Delete only the native-derived database and sidecars at intent.oldScope.path; reject links and surprising files; prove they are gone. */
    fun filesCleaned(intent: RetirementIntent): EffectResult<FilesCleanedReceipt>
}

object UnavailableRetirementEffects : RetirementEffects {
    override val capable = false
    private fun <T> no(): EffectResult<T> = EffectResult.Failed(EffectFailure.UNAVAILABLE)
    override fun stagedPreflight(intent: RetirementIntent) = no<StagedPreflightReceipt>()
    override fun purgeCustody(intent: RetirementIntent) = no<CustodyPurgeReceipt>()
    override fun syncKeyAbsent(intent: RetirementIntent) = no<SyncKeyAbsentReceipt>()
    override fun workspaceKeyAbsent(intent: RetirementIntent) = no<WorkspaceKeyAbsentReceipt>()
    override fun filesCleaned(intent: RetirementIntent) = no<FilesCleanedReceipt>()
}

sealed class RetirementProgress {
    data class Complete(val intent: RetirementIntent) : RetirementProgress()
    /** Still owed at [step] (the next step to run); the ledger is unchanged beyond earlier steps. */
    data class Owed(val intent: RetirementIntent, val next: RetireStep, val kind: EffectFailure) : RetirementProgress()
    /** The captured retirement is denied but held: the staged preflight is not a verified none. Nothing destructive ran. */
    data class PreflightHeld(val intent: RetirementIntent, val verdict: StagedPreflightVerdict) : RetirementProgress()
    /** The ledger refused: corrupt, unreadable or a mismatching receipt. Nothing was reset. */
    data class Refused(val error: AdmissionError) : RetirementProgress()
}

class WorkspaceRetirementDriver(private val core: WorkspaceAdmissionCore, private val effects: RetirementEffects = UnavailableRetirementEffects) {
    private val lock = Any()

    fun completed(id:String):RetirementIntent? = synchronized(lock) { core.completedRetirement(id) }

    /** Runs the open retirement for [owner] as far as the receipts allow. Returns null when none is open. Safe to call repeatedly and after a crash; concurrent calls serialize. */
    fun resume(owner: String): RetirementProgress? = synchronized(lock) {
        try {
            var intent = core.openRetirement(owner) ?: return null
            while (true) {
                val next = RetireStep.values()[intent.step.ordinal + 1]
                if (!effects.capable) return RetirementProgress.Owed(intent, next, EffectFailure.UNAVAILABLE)
                fun <T> run(e: () -> EffectResult<T>): EffectResult<T> = try { e() } catch (_: Exception) { EffectResult.Failed(EffectFailure.UNAVAILABLE) }
                val cur = intent
                when (next) {
                    RetireStep.PREFLIGHT_COMMITTED -> when (val r = run { effects.stagedPreflight(cur) }) {
                        is EffectResult.Done -> {
                            if (r.receipt.verdict != StagedPreflightVerdict.NONE_VERIFIED) {
                                // Ask the ledger anyway so the same checks apply; it refuses and changes nothing.
                                try { core.commitPreflight(cur.id, r.receipt) } catch (e: AdmissionFailure) { if (e.error != AdmissionError.PREFLIGHT_NOT_VERIFIED) throw e }
                                return RetirementProgress.PreflightHeld(cur, r.receipt.verdict)
                            }
                            intent = core.commitPreflight(cur.id, r.receipt)
                        }
                        is EffectResult.Failed -> return RetirementProgress.Owed(intent, next, r.kind)
                    }
                    RetireStep.CUSTODY_PURGED -> when (val r = run { effects.purgeCustody(cur) }) {
                        is EffectResult.Done -> intent = core.recordCustodyPurge(cur.id, r.receipt)
                        is EffectResult.Failed -> return RetirementProgress.Owed(intent, next, r.kind)
                    }
                    RetireStep.SYNC_KEY_ABSENT -> when (val r = run { effects.syncKeyAbsent(cur) }) {
                        is EffectResult.Done -> intent = core.recordSyncKeyAbsent(cur.id, r.receipt)
                        is EffectResult.Failed -> return RetirementProgress.Owed(intent, next, r.kind)
                    }
                    RetireStep.WORKSPACE_KEY_ABSENT -> when (val r = run { effects.workspaceKeyAbsent(cur) }) {
                        is EffectResult.Done -> intent = core.recordWorkspaceKeyAbsent(cur.id, r.receipt)
                        is EffectResult.Failed -> return RetirementProgress.Owed(intent, next, r.kind)
                    }
                    RetireStep.FILES_CLEANED -> when (val r = run { effects.filesCleaned(cur) }) {
                        is EffectResult.Done -> intent = core.recordFilesCleaned(cur.id, r.receipt)
                        is EffectResult.Failed -> return RetirementProgress.Owed(intent, next, r.kind)
                    }
                    RetireStep.RETIRED -> { intent = core.completeRetirement(intent.id); return RetirementProgress.Complete(intent) }
                    RetireStep.CAPTURED -> throw IllegalStateException()
                }
            }
            @Suppress("UNREACHABLE_CODE") null
        } catch (e: AdmissionFailure) { RetirementProgress.Refused(e.error) }
    }
}
