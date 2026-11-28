package app.otpanda

import org.otpanda.totp.*

/**
 * Production-boundary glue between the queued sign-out journal, the staged vault and the workspace retirement ledger.
 * REFERENCE ONLY: nothing registers it, no channel reaches it. One journal owns the owed-logout queue (no second outer queue).
 */

/** The immutable identity of the retirement capture this preflight is for: the journal capture id (= WAL CAPTURED row id), the exact old WAL row, owner, install and old epoch.
 * The host takes them from the retirement capture, never from Dart. Nothing is joined by owner+install alone. */
data class SignOutRetirementBinding(val captureId: String, val owner: String, val install: String, val oldRowId: String, val oldEpoch: Long)

/**
 * Preflight never fails open. NONE_VERIFIED needs ALL of: the bound journal entry exists with exactly this capture id, owner, install and old WAL row, is COMMITTED, is the LAST entry
 * for this owner+install (no newer capture) with no unfinished entry beside it; the WAL pin for that exact capture still holds; the vault holds that id as an owed logout intent;
 * every sealed row opens under its key (authenticated, read-only) and, for KEEP, the key count is not below the unsynced count journaled at capture; and the vault life matches the choice
 * (KEEP: KEPT, so the data is sealed and stays through any purge; DISCARD: DISCARDED with no rows).
 * A missing or uninitialized vault, a missing indexed record, a missing or unreadable key, a stale binding or a newer capture is UNVERIFIED (or NEEDS_DECISION when a choice is owed),
 * never none. With no journal entry the only route to none is a VERIFIED authenticated inventory created at admission (see StagedSeedVault.initializeAtAdmission) plus the exact WAL pin;
 * a legacy record without a manifest, or a record that was never initialized, proves nothing. Unreadable journal or vault state is Failed(UNAVAILABLE).
 * Read-only: creates no key, doc or directory.
 */
class SignOutStagedPreflight(
    private val vault: StagedSeedVault, private val journal: SignOutChoiceJournal, private val pins: LogoutIntentPins, private val binding: SignOutRetirementBinding,
    /** True only when the WAL holds a CAPTURED row for exactly (captureId) that denies exactly (oldRowId): see [SignOutPins]; the host passes `{ id, row -> lifecycle.oldRowOfCapture(id)?.first?.id == row }`. */
    private val walPin: (String, String) -> Boolean,
) {
    fun preflight(intent: RetirementIntent): EffectResult<StagedPreflightReceipt> {
        fun receipt(v: StagedPreflightVerdict) = EffectResult.Done(StagedPreflightReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch, v))
        val unverified = { receipt(StagedPreflightVerdict.UNVERIFIED) }
        val decision = { receipt(StagedPreflightVerdict.NEEDS_DECISION) }
        return try {
            if (intent.owner != binding.owner || intent.install != binding.install || intent.oldEpoch != binding.oldEpoch) return unverified()
            val mine = journal.read().filter { it.owner == binding.owner && it.install == binding.install }
            if (mine.any { it.state != ChoiceState.COMMITTED }) return decision() // a choice is journaled but unfinished
            val e = mine.firstOrNull { it.id == binding.captureId && it.oldRowId == binding.oldRowId } ?: return noEntry(intent)
            if (mine.last().id != e.id) return unverified() // a newer capture exists: this binding is stale
            if (!pins.isPinned(e.owner, e.install, e.id)) return unverified()
            val held = (vault.verifyReadable(e.owner, e.install) ?: return unverified()).held
            if (e.id !in vault.owedIntents(e.owner, e.install) || (e.choice == SignOutChoice.KEEP && held.keys < e.unsynced)) return unverified()
            val ok = when (e.choice) {
                SignOutChoice.KEEP -> held.life == StagedLife.KEPT
                SignOutChoice.DISCARD -> held.life == StagedLife.DISCARDED && held.batches == 0
            }
            receipt(if (ok) StagedPreflightVerdict.NONE_VERIFIED else StagedPreflightVerdict.UNVERIFIED)
        } catch (e: StagedFailure) {
            when (e.error) {
                StagedError.TAMPER, StagedError.NOT_FOUND -> unverified()
                else -> EffectResult.Failed(EffectFailure.UNAVAILABLE)
            }
        } catch (_: Exception) { EffectResult.Failed(EffectFailure.UNAVAILABLE) }
    }

    /** No exact committed entry. Unfinished choice, CAPTURED or at-risk ACTIVE rows: NEEDS_DECISION. Otherwise only a VERIFIED initialized inventory (authenticated manifest, every row opens)
     * on an ACTIVE record, together with the exact WAL capture pin, is none. KEPT/DISCARDED without the exact committed entry, a missing manifest (legacy record) and a missing record are UNVERIFIED. */
    private fun noEntry(intent: RetirementIntent): EffectResult<StagedPreflightReceipt> {
        fun receipt(v: StagedPreflightVerdict) = EffectResult.Done(StagedPreflightReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch, v))
        val r = vault.verifyReadable(binding.owner, binding.install) ?: return receipt(StagedPreflightVerdict.UNVERIFIED)
        if (r.held.life == StagedLife.CAPTURED || r.held.life == StagedLife.DISCARDING) return receipt(StagedPreflightVerdict.NEEDS_DECISION)
        if (r.held.life != StagedLife.ACTIVE) return receipt(StagedPreflightVerdict.UNVERIFIED)
        val atRisk = vault.list(binding.owner, binding.install).any { it.state == StagedState.STAGED || it.state == StagedState.SENDING || it.state == StagedState.UNKNOWN }
        if (atRisk) return receipt(StagedPreflightVerdict.NEEDS_DECISION)
        return receipt(if (r.inventory && walPin(binding.captureId, binding.oldRowId)) StagedPreflightVerdict.NONE_VERIFIED else StagedPreflightVerdict.UNVERIFIED)
    }
}

/** Only the staged preflight is replaced; every other effect is the delegate's (UnavailableRetirementEffects until a concrete adapter exists). */
class SignOutRetirementEffects(private val delegate: RetirementEffects, private val preflight: SignOutStagedPreflight) : RetirementEffects by delegate {
    override fun stagedPreflight(intent: RetirementIntent) = preflight.preflight(intent)
}

enum class RemoteAckResult {
    /** The exact COMMITTED entry was cleared (journal entry and vault owed intent). */
    CLEARED,
    /** No such entry: nothing was changed. This is NOT proof that any credential, old or newer, was revoked. */
    ABSENT_NO_PROOF,
}

/**
 * Remote-logout acknowledgement bound to the exact old credential. The session lane calls it only after the server confirmed THIS revocation, naming the journal intent id AND the
 * owner, install and old WAL row it revoked. Mismatch or an unfinished entry: error, no change. An absent entry is a pure no-op (ABSENT_NO_PROOF, no write) and never evidence that a
 * newer credential was retired. Retirement completion and same-owner reopen never call this and never wait for it.
 */
class SignOutRemoteAck(private val co: NativeSignOutCoordinator) {
    fun acknowledge(intent: String, owner: String, install: String, oldRowId: String): RemoteAckResult {
        val e = co.remoteOwed().firstOrNull { it.id == intent }
        if (e == null) {
            co.confirmRemote(intent) // refuses an unfinished entry (NOT_CURRENT); for an absent id it reads and returns without any write
            return RemoteAckResult.ABSENT_NO_PROOF
        }
        if (e.owner != owner || e.install != install || e.oldRowId != oldRowId) throw StagedFailure(StagedError.CONFLICT)
        co.confirmRemote(intent)
        return RemoteAckResult.CLEARED
    }
}
