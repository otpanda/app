package app.otpanda

/** Exact credential disposition after scoped storage completion. This
 * protocol is deliberately not registered yet: its adapter must publish an
 * independently durable Android marker and fence all old credential paths.
 * A SharedPreferences commit result or in-memory absence is not that proof. */
internal class AndroidLogoutCredentialRetirement(private val store: Store) {
    enum class Result { COMPLETE, PENDING, SUPERSEDED }
    enum class Attempt { MATCHED, PENDING, SUPERSEDED }

    internal interface Store {
        /** Verify exact live registration+key or the exact already-durable
         * retirement marker. On a new match publish and force the marker
         * before returning MATCHED. An uncertain write must return PENDING.
         * Every credential accessor must deny that recorded old registration
         * once the marker is known to be durable, even after process restart. */
        fun denyAndVerify(old: AndroidProtectedLogoutRecords.Exact): Attempt

        /** Delete and verify only the originally captured alias and device
         * registration under the same native credential worker. A differently
         * bound, reused alias is never removed. Inaccessible means pending. */
        fun removeAndVerifyExact(old: AndroidProtectedLogoutRecords.Exact): Attempt

        /** Atomically record exact terminal completion after positive readback.
         * This lets the protected journal be cleared without treating a later
         * sign-in or missing key as proof of completed sign-out. */
        fun publishAndVerifyTerminal(old: AndroidProtectedLogoutRecords.Exact): Boolean
    }

    /** [old] is obtained only by fresh native read of the protected confirmed
     * journal. The storage worker must separately confirm the same terminal
     * admission proof before calling this method. */
    fun finish(old: AndroidProtectedLogoutRecords.Exact): Result {
        if (old.phase != AndroidProtectedLogoutRecords.Phase.CONFIRMED) return Result.PENDING
        when (store.denyAndVerify(old)) {
            Attempt.PENDING -> return Result.PENDING
            Attempt.SUPERSEDED -> return Result.SUPERSEDED
            Attempt.MATCHED -> Unit
        }
        when (store.removeAndVerifyExact(old)) {
            Attempt.PENDING -> return Result.PENDING
            Attempt.SUPERSEDED -> return Result.SUPERSEDED
            Attempt.MATCHED -> Unit
        }
        return if (store.publishAndVerifyTerminal(old)) Result.COMPLETE else Result.PENDING
    }
}
