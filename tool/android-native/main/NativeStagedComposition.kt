package app.otpanda

import org.otpanda.totp.*
import java.nio.file.Path

/** THE canonical staged-seed composition: org.otpanda.totp.StagedSeedVault behind NativeSignOutAssembly/NativeSignOutCoordinator, the sign-out choice journal, and ONE admission core (whose digest anchor
 * is mandatory in production, see androidWorkspaceAdmissionCore). There is no second vault, store or queue. Pure Kotlin (no Android types) so a JVM test builds exactly what the app builds.
 * Construction runs [NativeSignOutCoordinator.recoverStartup] and throws when anything is unresolved, so no caller can hold a composition whose RESERVED creations or journal are unrecovered.
 * Not registered; MainActivity does not reach it.
 * OWNERSHIP: exactly one admission core and anchor per install and one lifecycle lane. The caller passes the SAME [admission] and [lifecycle] it uses for every other lane. */
internal class NativeStagedComposition(
    val lifecycle: NativeRotationCore,
    val admission: WorkspaceAdmissionCore,
    sealer: StagedSealer,
    store: StagedDocStore,
    journalRoot: Path,
    journalHook: (String) -> Unit = {},
    vaultHooks: StagedHooks = StagedHooks.NONE,
    coordinatorHook: (String) -> Unit = {},
) {
    val journal: SignOutChoiceJournal = SignOutChoiceFile(journalRoot, journalHook)
    val signout: NativeSignOutAssembly = NativeSignOutAssembly.create(lifecycle, admission, sealer, store, journal, vaultHooks, coordinatorHook)
    val coordinator get() = signout.coordinator
    val vault get() = signout.vault
    val remoteAck = SignOutRemoteAck(signout.coordinator)
    /** The only remote-logout owner: journal-driven, independent of the outer retirement intent. */
    fun owedLogoutDrain(transport: OwedLogoutTransport) = NativeOwedLogoutDrain(lifecycle, signout.coordinator, remoteAck, transport)
    init { signout.coordinator.recoverStartup() }

    /** The exact binding of the staged preflight to the retirement capture, from the durable outer intent and the intent itself, never from Dart: capture id = the WAL CAPTURED row id derived from the old
     * selected row and the generation it was captured out of; old row = the outer intent's selected row. A wrong derivation can only make the preflight UNVERIFIED (the journal entry must match exactly). */
    internal fun bindingFor(outer: NativeOuterIntent, intent: RetirementIntent): SignOutRetirementBinding =
        SignOutRetirementBinding(retireCaptureId(outer.selectedRow, outer.generation - 1), intent.owner, intent.install, outer.selectedRow, intent.oldEpoch)

    /** [delegate] keeps every gate: capable, custody purge, key absence and file cleanup stay the delegate's (Unavailable until a concrete adapter exists). Only the staged preflight is answered here,
     * by the canonical journal and vault, bound to the exact capture. [captured] supplies the durable outer intent of the CURRENT retirement; it throws when there is none. */
    fun retirementEffects(delegate: RetirementEffects, captured: () -> NativeOuterIntent): RetirementEffects = object : RetirementEffects by delegate {
        override fun stagedPreflight(intent: RetirementIntent): EffectResult<StagedPreflightReceipt> = try {
            val outer = captured()
            if (outer.workspaceId != intent.id || outer.owner != intent.owner || outer.install != intent.install || outer.oldEpoch != intent.oldEpoch) {
                EffectResult.Done(StagedPreflightReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch, StagedPreflightVerdict.UNVERIFIED))
            } else {
                val b = bindingFor(outer, intent)
                SignOutRetirementEffects(delegate, SignOutStagedPreflight(vault, journal, SignOutPins(lifecycle, journal), b) { id, row -> lifecycle.oldRowOfCapture(id)?.first?.id == row }).stagedPreflight(intent)
            }
        } catch (_: Exception) { EffectResult.Failed(EffectFailure.UNAVAILABLE) }
    }
}
