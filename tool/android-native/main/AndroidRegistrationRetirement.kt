package app.otpanda

import java.util.UUID

/** The process-wide serialization shared by Android registration writers.
 * The capture is volatile: it is never a cleanup journal or restart authority.
 * A mutation retires it even if the same device, alias and key become current
 * again or the mutation's outcome is uncertain. */
internal class AndroidRegistrationRetirement {
    internal data class Identity(val device: String, val alias: String, val fingerprint: String) {
        override fun toString() = "AndroidRegistrationIdentity(redacted)"
    }

    private data class Capture(val ticket: String, val identity: Identity)
    internal enum class Result { RETIRED, SUPERSEDED, UNAVAILABLE }

    private val lock = Any()
    private var capture: Capture? = null
    private var publicationPending = false
    private var inside = false // A JVM monitor alone admits same-thread re-entry.

    private inline fun <T> exclusive(action: () -> T): T {
        check(!inside)
        inside = true
        try {
            return action()
        } finally {
            inside = false
        }
    }

    fun <T> readRegistration(read: () -> T): T = synchronized(lock) {
        exclusive(read)
    }

    fun <T> mutate(write: () -> T): T = synchronized(lock) {
        exclusive {
            capture = null
            write()
        }
    }

    // Legacy Dart adoption publishes an ID in one call and commits the
    // matching key in another. No Activity may capture between those calls.
    fun beginDevicePublication(write: () -> Unit) = mutate {
        publicationPending = true
        write()
    }

    fun completeDevicePublication(write: () -> Unit) = mutate {
        write()
        publicationPending = false
    }

    fun capture(expectedDevice: String, read: () -> Identity?): String? = synchronized(lock) {
        if (inside || publicationPending) return@synchronized null
        capture = null
        val identity = try { exclusive(read) } catch (_: Exception) { null }
        if (identity == null || identity.device != expectedDevice) return@synchronized null
        val ticket = UUID.randomUUID().toString()
        capture = Capture(ticket, identity)
        ticket
    }

    fun isCurrent(ticket: String, read: () -> Identity?): Boolean = synchronized(lock) {
        val held = capture ?: return@synchronized false
        if (inside || held.ticket != ticket) return@synchronized false
        try { exclusive(read) == held.identity } catch (_: Exception) { false }
    }

    /** Bind one native step to the same exact volatile capture without
     * consuming it. The action is synchronous and cannot mutate registration. */
    fun <T> withCurrent(ticket: String, read: () -> Identity?, action: (Identity) -> T): T? = synchronized(lock) {
        val old = capture ?: return@synchronized null
        if (inside || old.ticket != ticket) return@synchronized null
        exclusive {
            val now = read() ?: return@exclusive null
            if (now != old.identity) return@exclusive null
            action(now)
        }
    }

    /** Called only after positive receipt for the exact live action. Reading
     * the active identity and retiring just that identity must not have an
     * asynchronous boundary or release the registration writer lock. */
    fun retire(
        ticket: String,
        read: () -> Identity?,
        removeAndVerifyExact: (Identity) -> Boolean,
    ): Result = synchronized(lock) {
        if (inside) return@synchronized Result.UNAVAILABLE
        val old = capture ?: return@synchronized Result.SUPERSEDED
        if (old.ticket != ticket) return@synchronized Result.SUPERSEDED
        capture = null
        try {
            exclusive {
                val current = read() ?: return@exclusive Result.UNAVAILABLE
                if (current != old.identity) return@exclusive Result.SUPERSEDED
                if (removeAndVerifyExact(old.identity)) Result.RETIRED else Result.UNAVAILABLE
            }
        } catch (_: Exception) {
            Result.UNAVAILABLE
        }
    }
}

/** The accepted live preparation is compared by its sealed operation, not
 * by the currently installed ID or key. The owner is the custody worker. */
internal class AndroidLiveLogoutOperation<T : Any>(private val sameOperation: (T, T) -> Boolean) {
    private var original: Pair<T, String>? = null

    fun reserve(operation: T, ticket: String) { original = operation to ticket }
    fun clear() { original = null }
    fun stillOwns(operation: T, ticket: String?): Boolean =
        original?.let { ticket != null && ticket == it.second && sameOperation(operation, it.first) } == true
}

/** A native deny is written only after the original ticket comparison.
 * The normal credential gate reads this proof, never the receipt journal.
 * Missing prefs may be the result of partial cleanup; only a matching
 * retained key is fenced in that case. No part of this is deletion authority. */
internal data class AndroidNativeCredentialDenial(
    val identity: AndroidRegistrationRetirement.Identity,
    val complete: Boolean,
) {
    fun denies(device: String?, alias: String?, fingerprint: (String) -> String?): Boolean =
        !complete && (device == null || device == identity.device) &&
            (alias == null || alias == identity.alias) && fingerprint(identity.alias) == identity.fingerprint
}
