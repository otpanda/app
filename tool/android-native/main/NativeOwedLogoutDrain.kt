package app.otpanda

import org.otpanda.totp.*

/** Network side of one owed old-credential logout. Implementations never see or choose a credential: the exact old WAL row and device are named by the journal entry. */
internal interface OwedLogoutTransport {
    /** A fresh server challenge for [device]; only asked when the journal entry has none. */
    fun challenge(device: String): Pair<String, Long>
    /** Submits the logout signed by the OLD row [entry].oldRowId with the persisted [nonce]/[expiresAt]. true only for an exact 204. 401, timeout, lost reply and anything else: false (still owed). */
    fun logout204(entry: ChoiceEntry, device: String, nonce: String, expiresAt: Long): Boolean
}

/**
 * Drains the journal's owed old logouts. THE only owner of remote logout: the sign-out journal (COMMITTED entries, durable nonce/expiry per entry, one queue). It never reads or writes the
 * outer retirement intent, never signs with or asks about the current credential, and a failure of one entry never blocks another or local retirement / a new owner. A confirmed 204 calls
 * [SignOutRemoteAck] with the entry's own owner, install and old row, so a late reply for an earlier intent can only clear that intent.
 */
internal class NativeOwedLogoutDrain(
    private val lifecycle: NativeRotationCore,
    private val coordinator: NativeSignOutCoordinator,
    private val ack: SignOutRemoteAck,
    private val transport: OwedLogoutTransport,
) {
    /** Returns the intent ids cleared by this pass. Unfinished journal entries are never touched. */
    fun drain(): List<String> {
        val cleared = ArrayList<String>()
        for (listed in coordinator.remoteOwed()) { // snapshot, oldest first
            try {
                val row = lifecycle.row(listed.oldRowId)
                val device = row.binding?.device ?: continue
                if (row.binding?.owner != listed.owner) continue
                var e = listed
                if (e.logoutNonce == null) { // challenge once; never replaced after a possibly submitted request
                    val (n, x) = transport.challenge(device)
                    e = coordinator.recordChallenge(e.id, n, x)
                }
                val nonce = e.logoutNonce ?: continue; val exp = e.logoutExpiresAt ?: continue
                if (transport.logout204(e, device, nonce, exp) && ack.acknowledge(e.id, e.owner, e.install, e.oldRowId) == RemoteAckResult.CLEARED) cleared.add(e.id)
            } catch (_: Exception) { /* stays owed */ }
        }
        return cleared
    }
}
