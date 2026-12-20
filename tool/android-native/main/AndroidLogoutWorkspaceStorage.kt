package app.otpanda

import android.content.Context
import org.otpanda.totp.AndroidDirSync
import org.otpanda.totp.WorkspaceAdmissionCore
import org.otpanda.totp.SeedSyncKeyCore
import org.otpanda.totp.noOpenWorkspaceDescriptors
import org.otpanda.wrappingkey.androidWrappingKeyCore

/** Exact native storage step for the confirmed logout coordinator. No
 * channel calls it until signed proof, quiescence and final readback are
 * wired. The caller never supplies either a filesystem path or key name. */
internal class AndroidLogoutWorkspaceStorage(context: Context, private val admission: WorkspaceAdmissionCore) {
    private val keyStore = androidWrappingKeyCore(context)
    private val directory = AndroidDirSync()

    private val protected = AndroidProtectedLogoutRecords(context)

    fun denyFromConfirmedJournal(incarnation: String, seedSync: SeedSyncKeyCore): Boolean {
        val old = protected.confirmed()?.takeIf { it.workspace.incarnation == incarnation } ?: return false
        if (!seedSync.matchesConfirmedLogoutSeeds(old.seeds)) return false
        return admission.denyCapturedLogout(old.workspace)
    }

    /** Must be invoked on the same worker as admission and seed operations,
     * after Flutter has drained and closed the exact old mount. All scope
     * authority is taken from fresh protected readback, not the caller. */
    fun removeFromConfirmedJournalAfterClose(incarnation: String, seedSync: SeedSyncKeyCore): Boolean {
        val old = protected.confirmed()?.takeIf { it.workspace.incarnation == incarnation } ?: return false
        if (!seedSync.matchesConfirmedLogoutSeeds(old.seeds)) return false
        return admission.finishDeniedLogout(old.workspace, directory, keyStore::deleteAndVerify,
            verifyWriterClosed = { database -> noOpenWorkspaceDescriptors(database) }) {
            seedSync.removeConfirmedLogoutSeeds(old.seeds)
        }
    }
}
