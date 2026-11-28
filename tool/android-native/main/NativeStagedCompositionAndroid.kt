package app.otpanda

import android.content.Context
import org.otpanda.totp.*

/** The ONLY Android construction of [NativeStagedComposition]: AndroidStagedSealer (Keystore), StagedDocFileStore (AtomicFile, noBackup), SignOutChoiceFile (java.nio, fsync, ATOMIC_MOVE, noBackup).
 * [admission] must be the one built by androidWorkspaceAdmissionCore (mandatory digest anchor). UNVERIFIED on a device. */
internal fun nativeStagedCompositionAndroid(app: Context, lifecycle: NativeRotationCore, admission: WorkspaceAdmissionCore,
    journalHook: (String) -> Unit = {}, vaultHooks: StagedHooks = StagedHooks.NONE, coordinatorHook: (String) -> Unit = {}) =
    NativeStagedComposition(lifecycle, admission, AndroidStagedSealer(), StagedDocFileStore(app), app.noBackupFilesDir.toPath().resolve("otpanda-signout-choice-v1"), journalHook, vaultHooks, coordinatorHook)
