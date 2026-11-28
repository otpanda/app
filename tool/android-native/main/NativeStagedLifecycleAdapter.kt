package app.otpanda

import org.otpanda.totp.*
import java.util.UUID

/** Same id [NativeRotationCore.captureSelected] gives the CAPTURED row: a pure function of the old selected row and the lifecycle it was captured out of. */
internal fun retireCaptureId(oldRowId: String, capturedFromGeneration: Long): String =
    UUID.nameUUIDFromBytes(("otpanda.retire.capture.v1/" + oldRowId + "/" + capturedFromGeneration).toByteArray(Charsets.UTF_8)).toString()

/** Adapters between the staged-seed vault and the native lifecycle WAL and workspace admission. Not registered; no host calls it.
 * LOCK ORDER: staged vault lock, then the WAL lock, then the admission lock. Never call the staged vault from inside a WAL callback (withCurrent/withSelected/captureSelected):
 * the WAL lock is not reentrant and the adapters then answer "not current" (fail closed).
 *
 * Sign-out order this supports: staged.capture (needs the session still current) -> user choice (cancel is still possible) -> [pinLogoutIntent] (native capture: fsynced deny of
 * the old lifecycle, and the pin) -> staged.commitKeep/commitDiscard(intent). A crash after the native capture and before the staged commit leaves the staged record CAPTURED
 * (sealed, denied, nothing deleted): the choice is not remembered and the data is retained, never discarded. */
class NativeStagedLifecycle(private val lifecycle: NativeRotationCore, private val admission: WorkspaceAdmissionCore) {
    /** True only when the CURRENT lifecycle generation's selected session is [owner]'s and the admitted workspace scope for that owner is on [install]. Any refusal or failure is false. */
    val admissionCheck = AdmissionCheck { owner, install ->
        try {
            val gen = lifecycle.generation()
            lifecycle.withCurrent(owner, gen) { admission.selectedScope(owner).install == install }
        } catch (_: Exception) { false }
    }

    /** The external ledger anchor for staged-record creation. The ledger decides; nothing here asserts a grant. */
    val anchor = object : StagedInitAnchor {
        override fun phase(owner: String, install: String) = admission.stagedInitPhase(owner, install)
        override fun reserve(owner: String, install: String) = admission.reserveStagedInit(owner, install)
        override fun complete(owner: String, install: String) = admission.completeStagedInit(owner, install)
        override fun docState(owner: String, install: String) = admission.stagedDocState(owner, install)
        override fun prepareDoc(owner: String, install: String, digest: String) = admission.prepareStagedDoc(owner, install, digest)
        override fun commitDoc(owner: String, install: String, digest: String) = admission.commitStagedDoc(owner, install, digest)
    }

    /** Pinned only when the WAL holds a CAPTURED row with exactly this id, the id equals the deterministic capture id of the old selected row it denied, and that row is [owner]'s.
     * The WAL is append-only, so a pin is immutable and is never garbage-collected. The WAL has no install field: the install is verified at pin time by [pinLogoutIntent]. */
    val pins = LogoutIntentPins { owner, _, intent ->
        try {
            val (old, capturedTo) = lifecycle.oldRowOfCapture(intent) ?: return@LogoutIntentPins false
            old.binding?.owner == owner && retireCaptureId(old.id, capturedTo - 1) == intent
        } catch (_: Exception) { false }
    }

    /** Native capture of the CURRENT selected session, atomically under the WAL lock, and the intent id to hand to commitKeep/commitDiscard. Idempotent: a retry of the same capture
     * returns the same id. Names exactly the selected old row; it can never target a session that starts later. Throws when the selected session is not [owner]'s, the admitted install
     * differs, or the lifecycle is unavailable. */
    fun pinLogoutIntent(owner: String, install: String): String = lifecycle.captureSelectedGuarded(
        { old ->
            if (old.binding?.owner != owner) throw RotationStale()
            if (admission.selectedScope(owner).install != install) throw RotationStale()
        },
        { old, gen -> retireCaptureId(old.id, gen - 1) })
}
