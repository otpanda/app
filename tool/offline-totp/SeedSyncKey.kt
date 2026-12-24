package org.otpanda.totp

import java.security.SecureRandom
import java.util.Base64

// Dedicated per-owner seed-sync enrollment key and its persisted deny-first erase state machine (seed-sync design v4, section 1, 2 and reviewer
// correction 1). INACTIVE: not wired to the app, no network, no API route, synthetic keys only. It never touches the shared durable device key.
//
// One enrollment = one P-256 signing key under its own random vault alias, recorded per owner in a durable document. Erase is fail closed and ordered:
//   a. commit, in ONE atomic write: the key moved from `active` to a deny record AND an `owed` purge (or opt-out) obligation. Every use of a key reads the
//      durable document, so a denied key is never used again, in this process or after a restart.
//      If this commit fails, an in-memory erase INTENT for the owner is kept for the life of the process: sign and enroll refuse (ERASE_INCOMPLETE) until a later
//      erase or [retryPending] commits it. Legacy unscoped cleanup keeps its best-effort retry; exact manual and automatic records must be checked before
//      physical deletion. A visible but unconfirmed checked record is re-verified before native retry consumes it.
//      WIRING REQUIREMENT (unproven here): the caller persists its own sign-out/disable/switch intent and re-runs erase or [retryPending] until it succeeds,
//      because a process death in that window (commit failed and delete failed) leaves the durable document saying `active`.
//   b. purge the owner's seeds (sign-out, owner switch, definitive remote code) or opt the owner out (disable) through NativeSeedCustodyCore. `owed` is cleared only
//      after the call reports the seeds purged; any failure (custody error, RuntimeException) keeps `owed` durable. Each new erase captures the real native epoch; retries replay that durable capture without advancing again.
//   c. ALWAYS (try/finally, whatever step b threw) delete the vault alias and wait for the vault's affirmative confirmation. Only then is the
//      deny record cleared. A still-present or unconfirmed alias keeps the deny record; [retryPending] repeats this at app start, foreground and unlock.
// A new enrollment always uses a fresh random alias and key id. It never reuses a name. An unresolved deny record of an earlier key does not block it, but an
// owed purge, an erase intent, or 15 unresolved deny records do (ERASE_INCOMPLETE). Documents hold at most 16 deny records.
// Corrupt documents: the owner stays unusable, seeds are still purged on erase, nothing is deleted blindly (no owner or alias is grounded), and
// [resetUnreadableState] is the explicit, caller-driven recovery (it records an owed purge, then [sweepOrphans] removes the unreferenced alias).
// Keystore deletion is best effort and unproven on real devices; the deny record is what keeps a lingering alias unusable.
// No seed is handled here. The signature format and the signed message bytes are NOT defined here: they come from the API contract.

enum class SyncKeyError { NOT_ENROLLED, MISSING_KEY, UNAVAILABLE, METADATA_UNAVAILABLE, INVALID_INPUT, ERASE_INCOMPLETE }

/** Carries only the error kind: never a key, alias, message or platform text. */
class SyncKeyFailure(val error: SyncKeyError) : Exception(error.name)

/** Signing-key vault. No private-key read exists. Real implementation (Android Keystore EC P-256) is not part of this change. */
interface SyncKeyVault {
    fun containsAlias(alias: String): Boolean
    fun aliases(): Set<String>
    /** Creates a non-exportable P-256 signing key under [alias] and returns its public key (X9.62 uncompressed point). Throws VaultException. */
    fun generate(alias: String): ByteArray
    /** Signs [message] with the alias's key. Throws VaultException (LOCKED, INVALIDATED, UNAVAILABLE). */
    fun sign(alias: String, message: ByteArray): ByteArray
    fun delete(alias: String)
    /** Return true only with positive evidence that deletion completed. The
     * default is for vaults whose readback distinguishes absence from error. */
    fun deleteConfirmed(alias: String): Boolean {
        try { delete(alias) } catch (_: Exception) {}
        return !containsAlias(alias)
    }
}

/** Durable non-secret enrollment state, one document per owner key. Same contract as [OwnerStateStore] but a SEPARATE store instance (its own directory). */
interface SyncStateStore {
    fun read(key: String): String?
    fun readSettled(key: String): String? { throw java.io.IOException("settled seed-sync read unsupported") }
    /** Atomic replace. A failed write must leave the previous document intact. */
    fun write(key: String, text: String)
    /** Checked replacement of an irreversible OFF record. Returns only after
     * file and directory sync are confirmed. A failed call is ambiguous. */
    fun writeChecked(key: String, text: String)
    /** Confirm and fsync exactly this existing state before a physical retry. */
    fun confirmChecked(key: String, text: String)
    /** Every stored key. An unlistable store must throw, never return an empty set. */
    fun keys(): Set<String>
}

enum class EraseTrigger { SIGN_OUT, DISABLE, OWNER_SWITCH, REMOTE_KEY_REVOKED, REMOTE_DEVICE_REVOKED, REMOTE_SESSION_REVOKED, GENERATION_CHANGED }

/** [seedsPurged] false means a physical seed delete or the custody step is still pending. [keyDeleted] false means the deny record is retained for retry. */
data class EraseOutcome(val seedsPurged: Boolean, val keyDeleted: Boolean, val epoch: Long, val retiredThrough: Long)

/** [keyDeletesPending] deny records still unresolved; [purgesOwed] owners whose seed purge or opt-out is still owed; [unreadableOwners] documents that could not be used
 * (left untouched). Each owner is handled independently: one failure never stops the others. */
data class RetryResult(val keyDeletesPending: Int, val purgesOwed: Int, val unreadableOwners: Int) {
    val clean: Boolean get() = keyDeletesPending == 0 && purgesOwed == 0 && unreadableOwners == 0
}

/** [generation] and [installId] are the values recorded durably at enrollment; every later proof takes them from the record, never from a caller. */
data class Enrollment(val keyId: String, val publicKey: ByteArray, val generation: Long, val installId: String)

/** What a signing step may rely on, all read under the core lock from native state: the active key's id, its enrollment generation and install id, and the
 * owner's REAL native epoch (read lazily from custody; a failed read refuses the proof that needs it). */
class SignContext internal constructor(val keyId: String, val generation: Long, val installId: String, private val epochRead: () -> Long) {
    val epoch: Long get() = epochRead()
}

enum class RemoteCodeAction { PURGE, SUSPEND, IGNORE }

/** Design v4 section 4. Only these exact definitive codes purge; session or idle expiry suspends and keeps seeds; anything else (bare 401/403, captive portal,
 * wrong schema, 5xx, timeout, skew, null, unknown) changes nothing. The caller must have verified the signed schema before passing a code. */
fun classifyRemoteCode(code: String?): RemoteCodeAction = when (code) {
    "seed-sync-key-revoked", "device-revoked", "session-revoked", "security-generation-changed" -> RemoteCodeAction.PURGE
    "session-expired", "idle-expired" -> RemoteCodeAction.SUSPEND
    else -> RemoteCodeAction.IGNORE
}
fun eraseTriggerFor(code: String?): EraseTrigger? = when (code) {
    "seed-sync-key-revoked" -> EraseTrigger.REMOTE_KEY_REVOKED
    "device-revoked" -> EraseTrigger.REMOTE_DEVICE_REVOKED
    "session-revoked" -> EraseTrigger.REMOTE_SESSION_REVOKED
    "security-generation-changed" -> EraseTrigger.GENERATION_CHANGED
    else -> null
}

private const val SYNC_HEADER = "otpanda-seedsync-state-v1"
private const val SYNC_ALIAS_PREFIX = "otpanda.seedsync.v1."
private val SYNC_ALIAS = Regex("otpanda\\.seedsync\\.v1\\.[0-9a-f]{32}")
private val SYNC_KEY_ID = Regex("[0-9a-f]{32}")
private val SYNC_INSTALL = Regex("[A-Za-z0-9_-]{22,64}")
private val LOGOUT_GRANT_SESSION = Regex("[0-9a-f]{64}")


private const val MAX_DENY = 16
internal enum class Owed { NONE, PURGE, DISABLE }

internal data class SyncKeyRef(val keyId: String, val alias: String)
internal data class LogoutSeedBinding(val workspace: LogoutAdmissionBinding, val keyId: String?)
internal data class LogoutSeedRecord(val install: String, val epoch: Long, val incarnation: String, val ref: SyncKeyRef?, val complete: Boolean)
internal enum class OffQueueChoice { KEEP, DISCARD }
internal data class RetiredOffWorkspace(val install: String, val epoch: Long, val queue: OffQueueChoice)
/** A checked automatic predecessor is evidence of retirement, never a queue choice. */
internal enum class AutomaticRetirement { REVOKED, GENERATION_CHANGED, KEY_LOST }
internal data class RetiredAutomaticWorkspace(val install: String?, val epoch: Long, val keyId: String?, val reason: AutomaticRetirement)
internal data class SeedDisableNotice(val keyId: String, val install: String, val generation: Long, val signature: String)

internal class SyncState(val owner: String) {
    var active: SyncKeyRef? = null
    var activeGeneration = 0L
    var activeInstall = ""
    var publicPoint: String? = null
    var enrollmentPhase = "prepared"
    var signedAction: String? = null
    var owed = Owed.NONE
    var owedEpoch: Long? = null
    val deny = ArrayList<SyncKeyRef>()
    val disableNotices = ArrayList<SeedDisableNotice>()
    val retiredOff = ArrayList<RetiredOffWorkspace>()
    val retiredAutomatic = ArrayList<RetiredAutomaticWorkspace>()
    var logoutRetirement: LogoutSeedRecord? = null
    // A native registration binding, never the grant, secret, alias or HTTP credential.
    var logoutGrantSession: String? = null

    fun encode(): String = buildString {
        append(SYNC_HEADER).append('\n').append("owner ").append(Base64.getUrlEncoder().withoutPadding().encodeToString(owner.toByteArray(Charsets.UTF_8))).append('\n')
        append(active?.let { "active ${it.keyId} ${it.alias} $activeGeneration $activeInstall" } ?: "active none").append('\n')
        append("owed ").append(owed.name.lowercase()).append('\n')
        append("epoch ").append(owedEpoch?.toString() ?: "none").append('\n')
        if (active != null && publicPoint != null) append("enrollment $enrollmentPhase $publicPoint ${signedAction ?: "none"}\n")
        for (d in deny.sortedWith(compareBy({ it.alias }, { it.keyId }))) append("deny ${d.keyId} ${d.alias}\n")
        for (n in disableNotices.sortedBy { it.install }) append("disable ${n.keyId} ${n.install} ${n.generation} ${n.signature}\n")
        for (r in retiredOff.sortedBy { it.install }) append("offline-off ${r.install} ${r.epoch} ${r.queue.name.lowercase()}\n")
        for (r in retiredAutomatic.sortedBy { it.install }) append("offline-auto ${r.install ?: "none"} ${r.epoch} ${r.keyId ?: "none"} ${r.reason.name.lowercase()}\n")
        logoutRetirement?.let {
            append("logout ${it.install} ${it.epoch} ${it.incarnation} ${it.ref?.keyId ?: "none"} ${it.ref?.alias ?: "none"} ${if (it.complete) "complete" else "pending"}\n")
        }
        logoutGrantSession?.let { append("logout-grant-session $it\n") }
        append("end\n")
    }

    companion object {
        /** Strict: exact grammar, canonical re-encoding, owner must match. Anything else is unusable (callers fail closed). */
        fun decode(text: String, expectedOwner: String): SyncState {
            require(text.length <= 65_536)
            val lines = text.split('\n')
            require(lines.size >= 7 && lines.last().isEmpty() && lines[lines.size - 2] == "end" && lines[0] == SYNC_HEADER && lines[1].startsWith("owner "))
            val owner = String(Base64.getUrlDecoder().decode(lines[1].removePrefix("owner ")), Charsets.UTF_8)
            require(owner == expectedOwner && validCustodyId(owner))
            val s = SyncState(owner)
            if (lines[2] != "active none") {
                val p = lines[2].split(' ')
                require(p.size == 5 && p[0] == "active" && p[1].matches(SYNC_KEY_ID) && p[2].matches(SYNC_ALIAS) && p[3].matches(Regex("0|[1-9][0-9]{0,15}")) && p[4].matches(SYNC_INSTALL))
                s.active = SyncKeyRef(p[1], p[2]); s.activeGeneration = p[3].toLong(); s.activeInstall = p[4]
            }
            require(lines[3].startsWith("owed ")); s.owed = Owed.values().firstOrNull { it.name.lowercase() == lines[3].removePrefix("owed ") } ?: throw IllegalArgumentException()
            require(lines[4].startsWith("epoch "))
            s.owedEpoch = lines[4].removePrefix("epoch ").let { if (it == "none") null else it.toLong().also { n -> require(n >= 0 && n < Long.MAX_VALUE) } }
            require(s.owed != Owed.NONE || s.owedEpoch == null)
            var start = 5
            if (lines[5].startsWith("enrollment ")) {
                val p = lines[5].split(' ')
                require(s.active != null && p.size == 4 && p[1] in setOf("prepared", "signed", "confirmed"))
                val raw = SeedSyncWire.unb64(p[2], 65); SeedSyncWire.checkPoint(raw)
                require(p[3] == "none" || p[3].matches(Regex("[0-9a-f]{64}")))
                require((p[1] == "prepared") == (p[3] == "none"))
                s.publicPoint = p[2]; s.enrollmentPhase = p[1]; s.signedAction = p[3].takeUnless { it == "none" }; start++
                if (s.signedAction != null) require(s.signedAction == SeedSyncWire.enrollActionDigest(owner, s.activeInstall, s.active!!.keyId, raw, s.activeGeneration))
            }
            for (i in start until lines.size - 2) {
                val p = lines[i].split(' ')
                when (p[0]) {
                    "deny" -> {
                        require(p.size == 3 && p[1].matches(SYNC_KEY_ID) && p[2].matches(SYNC_ALIAS))
                        s.deny.add(SyncKeyRef(p[1], p[2]))
                    }
                    "disable" -> {
                        require(p.size == 5 && p[3].matches(Regex("0|[1-9][0-9]{0,15}")))
                        val generation = p[3].toLong()
                        SeedSyncWire.disableNoticeMessage(owner, p[1], p[2], generation)
                        SeedSyncWire.unb64(p[4], 64)
                        require(s.disableNotices.none { it.install == p[2] || it.keyId == p[1] } && s.active?.keyId != p[1])
                        s.disableNotices.add(SeedDisableNotice(p[1], p[2], generation, p[4]))
                    }
                    "offline-off" -> {
                        require(p.size == 4 && p[1].matches(SYNC_INSTALL) && p[2].matches(Regex("0|[1-9][0-9]{0,15}")))
                        val epoch = p[2].toLong()
                        require(epoch in 0 until CUSTODY_MAX_SAFE_INT && s.retiredOff.none { it.install == p[1] })
                        val mode = OffQueueChoice.values().single { it.name.lowercase() == p[3] }
                        s.retiredOff.add(RetiredOffWorkspace(p[1], epoch, mode))
                    }
                    "offline-auto" -> {
                        require(p.size == 5 && p[2].matches(Regex("0|[1-9][0-9]{0,15}")))
                        val epoch = p[2].toLong()
                        val reason = AutomaticRetirement.values().single { it.name.lowercase() == p[4] }
                        val install = p[1].takeUnless { it == "none" }
                        val key = p[3].takeUnless { it == "none" }
                        require(install == null || install.matches(SYNC_INSTALL))
                        require(key == null || (key.matches(SYNC_KEY_ID) && s.active?.keyId != key))
                        require((install != null && key != null) || reason == AutomaticRetirement.KEY_LOST)
                        require(install != null || key == null)
                        require(epoch in 0 until CUSTODY_MAX_SAFE_INT && s.retiredAutomatic.none { it.install == install })
                        s.retiredAutomatic.add(RetiredAutomaticWorkspace(install, epoch, key, reason))
                    }
                    "logout" -> {
                        require(p.size == 7 && s.logoutRetirement == null && p[1].matches(SYNC_INSTALL) && validInstallId(p[3]))
                        val epoch = p[2].toLong(); require(epoch in 0 until CUSTODY_MAX_SAFE_INT)
                        val ref = if (p[4] == "none" && p[5] == "none") null else {
                            require(p[4].matches(SYNC_KEY_ID) && p[5].matches(SYNC_ALIAS))
                            SyncKeyRef(p[4], p[5])
                        }
                        require(p[6] == "complete" || p[6] == "pending")
                        val complete = p[6] == "complete"
                        require(complete || (s.active == null && s.owed == Owed.NONE && s.deny.isEmpty()))
                        s.logoutRetirement = LogoutSeedRecord(p[1], epoch, p[3], ref, complete)
                    }
                    "logout-grant-session" -> {
                        val retired = s.logoutRetirement
                        require(p.size == 2 && s.logoutGrantSession == null && p[1].matches(LOGOUT_GRANT_SESSION) &&
                            retired != null && retired.complete && s.active != null && s.activeInstall == retired.install &&
                            s.publicPoint != null && s.active?.keyId != retired.ref?.keyId && s.owed == Owed.NONE)
                        s.logoutGrantSession = p[1]
                    }
                    else -> throw IllegalArgumentException("Unknown sync record")
                }
            }
            require(s.deny.size <= MAX_DENY && s.disableNotices.size <= MAX_DENY && s.retiredOff.size <= MAX_DENY && s.retiredAutomatic.size <= MAX_DENY)
            require(s.deny.map { it.alias }.toSet().size == s.deny.size && s.active?.let { a -> s.deny.none { it.alias == a.alias } } != false)
            require(s.encode() == text) { "not canonical" }
            return s
        }
    }
}

class SeedSyncKeyCore(
    private val vault: SyncKeyVault,
    private val store: SyncStateStore,
    private val custody: NativeSeedCustodyCore,
    private val authorizeLogoutGrant: (String, Long) -> String? = { _, _ -> null },
    private val randomHex: () -> String = { ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) } },
) {
    private val lock = Any()
    /** True only while [runIfActive] runs its block (set and read under [lock], so only the owning thread can see it). Every entry point refuses while it is set: a
     * provision callback that tries to sign, enroll, erase or retry would otherwise pass the reentrant monitor and break the check-then-provision guarantee. */
    private var inBlock = false
    private fun noReentry() { if (inBlock) fail(SyncKeyError.ERASE_INCOMPLETE) }
    /** Process-lifetime erase intents whose durable commit has not succeeded (owner to trigger). While present, sign and enroll refuse. */
    private val intents = HashMap<String, EraseTrigger>()
    private val automaticIntents = HashMap<String, RetiredAutomaticWorkspace>()
    private fun fail(e: SyncKeyError): Nothing = throw SyncKeyFailure(e)

    private fun load(owner: String, settledOnly: Boolean = false): SyncState = try {
        val key = ownerKey(owner)
        val text = if (settledOnly) store.readSettled(key) else store.read(key)
        text?.let { SyncState.decode(it, owner) } ?: SyncState(owner)
    } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
    private fun save(state: SyncState, checked: Boolean = state.disableNotices.isNotEmpty() || state.retiredOff.isNotEmpty() || state.retiredAutomatic.isNotEmpty() || state.logoutRetirement != null) {
        try {
            val key = ownerKey(state.owner); val text = state.encode()
            if (checked) {
                store.writeChecked(key, text)
                if (store.read(key) != text) fail(SyncKeyError.METADATA_UNAVAILABLE)
            } else store.write(key, text)
        } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
    }
    private fun confirmOffBeforeRetry(state: SyncState) {
        if ((state.disableNotices.isEmpty() && state.retiredAutomatic.isEmpty()) || (state.owed == Owed.NONE && state.deny.isEmpty())) return
        try { store.confirmChecked(ownerKey(state.owner), state.encode()) }
        catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
    }
    private fun checkOwner(owner: String) { if (!validCustodyId(owner)) fail(SyncKeyError.INVALID_INPUT) }

    /** True when a durable enrollment exists and no erase is in flight. Never creates anything. */
    fun enrolled(owner: String): Boolean = synchronized(lock) { checkOwner(owner); owner !in intents && load(owner).active != null }

    /** Unresolved deny records (keys whose deletion is not confirmed). No aliases are exposed. */
    fun pendingKeyDeletes(owner: String): Int = synchronized(lock) { checkOwner(owner); load(owner).deny.size }

    /** Cold workspace admission fails closed during deny-first erase, even
     * before custody records the advanced epoch. This is a read, not a replay. */
    fun erasePending(owner: String): Boolean = erasePending(owner, false)
    internal fun erasePendingForColdRenewal(owner: String): Boolean = erasePending(owner, true)

    private fun erasePending(owner: String, settledOnly: Boolean): Boolean = synchronized(lock) {
        checkOwner(owner)
        owner in intents || load(owner, settledOnly).let { it.owed != Owed.NONE || it.logoutRetirement?.complete == false }
    }

    /** True while a seed purge or opt-out is still owed for the owner (durable). */
    fun purgeOwed(owner: String): Boolean = synchronized(lock) { checkOwner(owner); load(owner).owed != Owed.NONE }

    /** Creates a fresh enrollment key. Refused (ERASE_INCOMPLETE) while an erase is unresolved: an owed purge, an uncommitted erase intent, or 15 deny records.
     * An existing enrollment is moved to a deny record in the same write that records the new key, then deleted and confirmed absent. A crash between key
     * creation and the write leaves only an orphan alias for [sweepOrphans]. */
    fun enroll(owner: String, installId: String, generation: Long): Enrollment =
        enrollBound(owner, installId, generation, null)

    private fun enrollBound(owner: String, installId: String, generation: Long, logoutSession: String?): Enrollment = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (!SYNC_INSTALL.matches(installId) || generation < 0 || generation > 9_007_199_254_740_991L) fail(SyncKeyError.INVALID_INPUT)
        val state = load(owner)
        if (owner in intents || state.owed != Owed.NONE || state.deny.size >= MAX_DENY - 1 || state.logoutRetirement?.complete == false) fail(SyncKeyError.ERASE_INCOMPLETE)
        val ref = SyncKeyRef(randomHex(), SYNC_ALIAS_PREFIX + randomHex())
        if (!ref.keyId.matches(SYNC_KEY_ID) || !ref.alias.matches(SYNC_ALIAS) || state.deny.any { it.alias == ref.alias } || state.active?.alias == ref.alias) fail(SyncKeyError.INVALID_INPUT)
        val pub = try { vault.generate(ref.alias) } catch (_: Exception) { fail(SyncKeyError.UNAVAILABLE) }
        val old = state.active
        if (old != null) state.deny.add(old)
        state.active = ref; state.activeGeneration = generation; state.activeInstall = installId
        state.publicPoint = SeedSyncWire.b64(pub); state.enrollmentPhase = "prepared"; state.signedAction = null
        state.logoutGrantSession = logoutSession
        try { save(state) } catch (e: SyncKeyFailure) { try { vault.delete(ref.alias) } catch (_: Exception) {}; throw e }
        if (old != null) confirmDeleted(state, old)
        Enrollment(ref.keyId, pub, generation, installId)
    }

    /** The sign-in grant is bound to the exact custody epoch captured before
     * its ceremony; a completed retirement never converts it into explicit authority. */
    private fun requireGrantEpoch(owner: String, grantEpoch: Long?): String? {
        if (grantEpoch == null) return null
        val state = custody.readOwnerState(owner)
        if (!state.enabled || state.epoch != grantEpoch) fail(SyncKeyError.ERASE_INCOMPLETE)
        if (permitsAutomaticEnrollment(owner)) return null
        // The default retirement lane still refuses grants. Only the native
        // host can authorize this exact terminal logout's next epoch, bound
        // to a different, freshly authenticated device registration.
        val retired = logoutSuccessorSeedProof(owner, false)
        if (retired == null || retired.oldEpoch + 1 != grantEpoch) fail(SyncKeyError.ERASE_INCOMPLETE)
        return authorizeLogoutGrant(owner, grantEpoch)?.takeIf { it.matches(LOGOUT_GRANT_SESSION) }
            ?: fail(SyncKeyError.ERASE_INCOMPLETE)
    }

    /** Feature enrollment is create-only. Existing/pending keys are never replacement candidates. */
    fun prepareEnrollment(owner: String, installId: String, generation: Long, grantEpoch: Long? = null): Enrollment = synchronized(lock) {
        checkOwner(owner)
        val logoutSession = requireGrantEpoch(owner, grantEpoch)
        val state = load(owner)
        if (state.active != null || (logoutSession != null && state.logoutRetirement?.install != installId)) fail(SyncKeyError.ERASE_INCOMPLETE)
        enrollBound(owner, installId, generation, logoutSession)
    }

    data class EnrollmentJournal(val keyId: String, val publicKey: ByteArray, val installId: String, val generation: Long, val phase: String, val actionDigest: String?)
    fun enrollmentJournal(owner: String): EnrollmentJournal? = enrollmentJournal(owner, false)
    internal fun settledEnrollmentJournal(owner: String): EnrollmentJournal? = enrollmentJournal(owner, true)
    private fun enrollmentJournal(owner: String, settledOnly: Boolean): EnrollmentJournal? = synchronized(lock) {
        checkOwner(owner)
        if (owner in intents) fail(SyncKeyError.ERASE_INCOMPLETE)
        val s = load(owner, settledOnly)
        if (s.owed != Owed.NONE) fail(SyncKeyError.ERASE_INCOMPLETE)
        val a = s.active ?: return null
        val point = s.publicPoint ?: fail(SyncKeyError.METADATA_UNAVAILABLE) // old state is never adopted
        EnrollmentJournal(a.keyId, SeedSyncWire.unb64(point, 65), s.activeInstall, s.activeGeneration, s.enrollmentPhase, s.signedAction)
    }

    /** The signature cannot leave native until its full tuple is durably journaled.
     * The outer lock also fences erase between signature creation and the journal write. */
    internal fun signEnrollment(owner: String, keyId: String, actionDigest: String, grantEpoch: Long? = null, build: (SignContext) -> ByteArray): ByteArray = synchronized(lock) {
        val bound = requireGrantEpoch(owner, grantEpoch)
        val j = enrollmentJournal(owner) ?: fail(SyncKeyError.NOT_ENROLLED)
        if (j.keyId != keyId) throw WireException("key")
        if (j.phase == "confirmed") fail(SyncKeyError.INVALID_INPUT)
        val s = load(owner)
        if (grantEpoch != null && s.logoutGrantSession != bound) fail(SyncKeyError.ERASE_INCOMPLETE)
        val signature = signBuilt(owner, build)
        // An explicit ceremony is not evidence of grant-driven setup.
        s.logoutGrantSession = bound
        s.enrollmentPhase = "signed"; s.signedAction = actionDigest
        save(s) // on failure no signature returned, pending tuple remains
        signature
    }

    /** Called only after exact successful finish or key-signed status active. No KEEP result is authority here. */
    fun confirmEnrollment(owner: String, keyId: String, actionDigest: String, grantEpoch: Long? = null): Boolean = synchronized(lock) {
        val bound = requireGrantEpoch(owner, grantEpoch)
        val j = enrollmentJournal(owner) ?: return false
        if (j.keyId != keyId || j.actionDigest != actionDigest || j.phase !in setOf("signed", "confirmed")) return false
        val s = load(owner)
        if (grantEpoch != null && s.logoutGrantSession != bound) fail(SyncKeyError.ERASE_INCOMPLETE)
        if (j.phase == "signed") s.logoutGrantSession = bound
        s.enrollmentPhase = "confirmed"; save(s); true
    }

    /** TEST ONLY: signs raw bytes. No production code may call it (release guard); production signing is [signBuilt] through SeedSyncWire, where native builds
     * every message. */
    internal fun signRawForTests(owner: String, message: ByteArray): ByteArray = signBuilt(owner) { message }

    /** Signs a message that [build] constructs from the [SignContext] of the very key that signs (key id, enrollment generation, install id, real native epoch),
     * read under the same lock. The durable document is read on every call: a denied, missing or unreadable state, or an unresolved erase intent or owed purge,
     * refuses the use. INTERNAL: only SeedSyncWire may call it. [build] must not call back into this core. */
    internal fun signBuilt(owner: String, build: (SignContext) -> ByteArray): ByteArray = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (owner in intents) fail(SyncKeyError.ERASE_INCOMPLETE)
        val state = load(owner)
        if (state.owed != Owed.NONE) fail(SyncKeyError.ERASE_INCOMPLETE)
        val active = state.active ?: fail(SyncKeyError.NOT_ENROLLED)
        // A metadata boolean is not a loss proof. The vault's signing path
        // must use a key lookup that distinguishes absent keys from errors.
        val message = build(SignContext(active.keyId, state.activeGeneration, state.activeInstall) {
            try { custody.readOwnerState(owner).epoch } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        })
        try { vault.sign(active.alias, message) } catch (e: VaultException) {
            fail(if (e.kind == VaultException.Kind.INVALIDATED) SyncKeyError.MISSING_KEY else SyncKeyError.UNAVAILABLE)
        } catch (_: Exception) { fail(SyncKeyError.UNAVAILABLE) }
    }

    /** The owner's real native epoch (custody), or null if it cannot be read. Never changes anything. */
    internal fun nativeEpochOrNull(owner: String): Long? = synchronized(lock) {
        checkOwner(owner)
        try { custody.readOwnerState(owner).epoch } catch (_: Exception) { null }
    }

    /** Id of the active enrollment key, or null when not enrolled, an erase is pending, or the state is unreadable. Never exposes an alias. */
    internal fun activeKeyIdFor(owner: String): String? = synchronized(lock) {
        checkOwner(owner)
        if (owner in intents) return null
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return null }
        if (st.owed != Owed.NONE) null else st.active?.keyId
    }

    /** True only while [keyId] is still the owner's active enrollment key and no erase is pending or owed (read from the durable document every call). Used to gate
     * in-flight batches: a sign-out, disable, switch, revoke or re-enrollment in the middle stops any further seed from being provisioned. */
    internal fun activeFor(owner: String, keyId: String): Boolean = synchronized(lock) {
        checkOwner(owner)
        if (owner in intents) return false
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return false }
        st.owed == Owed.NONE && st.active?.keyId == keyId
    }

    /** Runs [block] only if, at this very moment and under the core lock, [keyId] is still the active key with no erase pending or owed and the real native epoch
     * equals [epoch]. Returns null when it ran, or the refusal reason ("epoch" or "inactive"). Because erase, enroll and sign take the same lock, no erase can land
     * between the check and [block]; an erase that arrives meanwhile waits until [block] returns and then purges whatever it provisioned. Lock order is always
     * core lock, then custody lock; [block] may call custody but must not call back into this core. INTERNAL: used by SeedSyncBatchHandle and the complete-download commit handler. */
    internal fun runIfActive(owner: String, keyId: String, epoch: Long, block: () -> Unit): String? = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (owner in intents) return "inactive"
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return "inactive" }
        if (st.owed != Owed.NONE || st.active?.keyId != keyId) return "inactive"
        if (nativeEpochOrNull(owner) != epoch) return "epoch"
        inBlock = true
        try { block() } finally { inBlock = false }
        null
    }

    /** Result of [eraseIfActive]. ERASED: the asked key was active and the erase ran. SUPERSEDED: the asked key is not the active key (re-enrolled, or already erased
     * with nothing pending): nothing changed and nothing is owed, so the caller must not retry. PENDING: an erase intent, owed purge or unresolved key delete exists:
     * retryPending owns it, no new purge is started. UNREADABLE: the durable document cannot be read: nothing changed. */
    internal enum class StatusErase { ERASED, SUPERSEDED, PENDING, UNREADABLE }
    internal data class StatusEraseResult(val outcome: StatusErase, val retiredThrough: Long? = null)

    /** Erase for a purge decided by a STATUS answer about key [expectKeyId]: under the core lock, acts only if that exact key is STILL the active key with no erase
     * pending or owed. Otherwise returns a typed no-op result. Runs the same erase sequence with the REAL native epoch read here (never a caller value); an unreadable
     * epoch throws METADATA_UNAVAILABLE with nothing changed, so the caller retries later. INTERNAL: SeedSyncWire.applyStatus is the only caller. */
    internal fun eraseIfActive(owner: String, expectKeyId: String, trigger: EraseTrigger): StatusEraseResult = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (owner in intents) return StatusEraseResult(StatusErase.PENDING)
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return StatusEraseResult(StatusErase.UNREADABLE) }
        if (st.owed != Owed.NONE) return StatusEraseResult(StatusErase.PENDING)
        val act = st.active
        if (act == null) return if (st.deny.isNotEmpty()) StatusEraseResult(StatusErase.PENDING) else StatusEraseResult(StatusErase.SUPERSEDED)
        if (act.keyId != expectKeyId) return StatusEraseResult(StatusErase.SUPERSEDED)
        val real = nativeEpochOrNull(owner) ?: fail(SyncKeyError.METADATA_UNAVAILABLE)
        val reason = when (trigger) {
            EraseTrigger.REMOTE_KEY_REVOKED -> AutomaticRetirement.REVOKED
            EraseTrigger.GENERATION_CHANGED -> AutomaticRetirement.GENERATION_CHANGED
            else -> fail(SyncKeyError.INVALID_INPUT)
        }
        val predecessor = RetiredAutomaticWorkspace(st.activeInstall, real, act.keyId, reason)
        val erase = eraseLocked(owner, real, trigger, automatic = predecessor)
        StatusEraseResult(StatusErase.ERASED, erase.retiredThrough)
    }

    /** Install id recorded in the ACTIVE enrollment, or null (not enrolled, erase pending, unreadable). Public data. INTERNAL: the channel uses it to refuse a changed
     * install id for the same owner. */
    internal fun installIdFor(owner: String): String? = synchronized(lock) {
        checkOwner(owner)
        if (owner in intents) return null
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return null }
        if (st.owed != Owed.NONE || st.active == null) null else st.activeInstall
    }

    /** Explicit Settings OFF must never follow an old dialog into a newer
     * enrollment. Refuse before recording any intent or deleting anything. */
    internal fun disableConfirmed(owner: String, install: String, epoch: Long, keyId: String, queue: OffQueueChoice = OffQueueChoice.KEEP): EraseOutcome? = synchronized(lock) {
        noReentry()
        val journal = enrollmentJournal(owner) ?: return@synchronized null
        if (journal.phase != "confirmed" || journal.keyId != keyId || journal.installId != install) return@synchronized null
        val state = custody.readOwnerState(owner)
        if (!state.enabled || state.epoch != epoch) return@synchronized null
        val signature = SeedSyncWire.b64(SeedSyncWire.derToP1363(signBuilt(owner) { signing ->
            if (signing.keyId != keyId || signing.installId != install || signing.generation != journal.generation || signing.epoch != epoch) fail(SyncKeyError.ERASE_INCOMPLETE)
            SeedSyncWire.disableNoticeMessage(owner, signing.keyId, signing.installId, signing.generation)
        }))
        eraseLocked(owner, epoch, EraseTrigger.DISABLE, SeedDisableNotice(keyId, install, journal.generation, signature), RetiredOffWorkspace(install, epoch, queue))
    }

    internal fun retiredOfflineQueue(owner: String, install: String, epoch: Long): OffQueueChoice? = synchronized(lock) {
        checkOwner(owner)
        val state = load(owner)
        if (owner in intents || state.owed != Owed.NONE) return@synchronized null
        state.retiredOff.singleOrNull { it.install == install && it.epoch == epoch }?.queue
    }

    /** Explicit OFF remains in force for enrollment authority even when a
     * manual setup enabled custody and then stopped before passkey verification. */
    internal fun permitsAutomaticEnrollment(owner: String): Boolean = synchronized(lock) {
        checkOwner(owner)
        val st = load(owner)
        if (owner in intents || st.owed != Owed.NONE || st.deny.isNotEmpty()) return@synchronized false
        val state = custody.readOwnerState(owner)
        state.enabled && st.retiredOff.isEmpty() && st.retiredAutomatic.isEmpty() && st.logoutRetirement == null
    }

    /** Native-only readback of checked logout and a later confirmed seed.
     * Returns the prior protected install/epoch/incarnation, never an alias.
     * Before explicit setup it may also report old proof with no successor. */
    internal data class LogoutSuccessorSeedProof(val install: String, val oldEpoch: Long, val incarnation: String)
    internal fun logoutSuccessorSeedProof(owner: String, requireConfirmedSuccessor: Boolean): LogoutSuccessorSeedProof? = synchronized(lock) {
        checkOwner(owner)
        val st = load(owner)
        val old = st.logoutRetirement ?: return@synchronized null
        if (!old.complete || owner in intents || st.owed != Owed.NONE || st.deny.isNotEmpty()) return@synchronized null
        val current = custody.readOwnerState(owner)
        if (current.epoch != old.epoch + 1) return@synchronized null
        if (requireConfirmedSuccessor) {
            val active = st.active ?: return@synchronized null
            if (!current.enabled || st.activeInstall != old.install || st.enrollmentPhase != "confirmed" ||
                active.keyId == old.ref?.keyId || !vault.containsAlias(active.alias)) return@synchronized null
        }
        try { store.confirmChecked(ownerKey(owner), st.encode()) }
        catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        LogoutSuccessorSeedProof(old.install, old.epoch, old.incarnation)
    }

    /** Read-only recovery proof, not a grant. It is never available from an
     * unconfirmed enrollment, nor from a different or explicitly set-up registration. */
    internal fun confirmedLogoutGrantSuccessor(owner: String, registration: String): LogoutSuccessorSeedProof? = synchronized(lock) {
        checkOwner(owner)
        if (!registration.matches(LOGOUT_GRANT_SESSION) || load(owner).logoutGrantSession != registration) return@synchronized null
        logoutSuccessorSeedProof(owner, true)
    }

    /** Capture the exact old enrollment at the same worker as admission.
     * This is a proof only; it does not deny or remove anything. */
    internal fun captureLogoutSeedBinding(workspace: LogoutAdmissionBinding): LogoutSeedBinding = synchronized(lock) {
        noReentry(); checkOwner(workspace.owner)
        val st = load(workspace.owner)
        if (workspace.owner in intents || st.owed != Owed.NONE || st.deny.isNotEmpty() || st.logoutRetirement?.complete == false ||
            !custody.canStartLogoutEpoch(workspace.owner, workspace.epoch, workspace.incarnation) ||
            (st.active != null && st.activeInstall != workspace.install)) fail(SyncKeyError.ERASE_INCOMPLETE)
        LogoutSeedBinding(workspace, st.active?.keyId)
    }

    /** Non-mutating preflight on the same native worker that will remove the
     * three storage layers. A newer enrollment fails before file/key cleanup. */
    internal fun matchesConfirmedLogoutSeeds(expected: LogoutSeedBinding): Boolean = synchronized(lock) {
        noReentry()
        val ws = expected.workspace
        checkOwner(ws.owner)
        val st = load(ws.owner)
        val old = st.logoutRetirement
        if (old != null && old.install == ws.install && old.epoch == ws.epoch &&
            old.incarnation == ws.incarnation && old.ref?.keyId == expected.keyId) {
            try { store.confirmChecked(ownerKey(ws.owner), st.encode()) }
            catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
            return@synchronized old.complete || custody.canStartLogoutEpoch(ws.owner, ws.epoch, ws.incarnation)
        }
        ws.owner !in intents && st.owed == Owed.NONE && st.deny.isEmpty() && old?.complete != false &&
            custody.canStartLogoutEpoch(ws.owner, ws.epoch, ws.incarnation) && st.active?.keyId == expected.keyId &&
            (st.active == null || st.activeInstall == ws.install)
    }

    /** Only for the exact captured workspace after durable positive logout and
     * native denial. The scoped receipt is a separate journal from manual OFF
     * and automatic retirement. Ordinary workers never author it. */
    internal fun removeConfirmedLogoutSeeds(expected: LogoutSeedBinding): Boolean = synchronized(lock) {
        noReentry()
        val ws = expected.workspace
        checkOwner(ws.owner)
        if (!SYNC_INSTALL.matches(ws.install) || !validInstallId(ws.incarnation) || ws.epoch !in 0 until CUSTODY_MAX_SAFE_INT) fail(SyncKeyError.INVALID_INPUT)
        val st = load(ws.owner)
        val old = st.logoutRetirement
        fun matches(r: LogoutSeedRecord) = r.install == ws.install && r.epoch == ws.epoch &&
            r.incarnation == ws.incarnation && r.ref?.keyId == expected.keyId
        val task = if (old != null && matches(old)) {
            try { store.confirmChecked(ownerKey(ws.owner), st.encode()) }
            catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
            if (old.complete) return@synchronized true
            old
        } else {
            if (ws.owner in intents || st.owed != Owed.NONE || st.deny.isNotEmpty() || old?.complete == false ||
                custody.readOwnerState(ws.owner).epoch != ws.epoch || st.active?.keyId != expected.keyId ||
                (st.active != null && st.activeInstall != ws.install)) return@synchronized false
            val pending = LogoutSeedRecord(ws.install, ws.epoch, ws.incarnation, st.active, false)
            st.active = null
            st.logoutGrantSession = null
            st.logoutRetirement = pending
            save(st, checked = true)
            pending
        }
        // Never select or purge the current epoch on retry. A later visible
        // workspace's seed aliases are not in this checked old receipt.
        if (!custody.purgeConfirmedLogoutEpoch(ws.owner, ws.epoch, ws.incarnation)) return@synchronized false
        if (task.ref != null && !vault.deleteConfirmed(task.ref.alias)) return@synchronized false
        st.logoutRetirement = task.copy(complete = true)
        save(st, checked = true)
        true
    }

    /** Host-only entry from a positively identified native vault failure.
     * No Dart owner/epoch assertion can invoke it. If this came from seed-sync
     * signing, the exact losing key must still be active. */
    internal fun retireAfterNativeKeyLoss(owner: String, expectedKeyId: String? = null, installedId: String? = null): Unit = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (owner in intents) return@synchronized
        val st = load(owner)
        if (st.owed != Owed.NONE || (expectedKeyId != null && st.active?.keyId != expectedKeyId)) return@synchronized
        val opaque = custody.readOwnerState(owner)
        if (!opaque.enabled) return@synchronized
        val active = st.active
        // A seed may have been queued and provisioned before enrollment. Use
        // only the native installation ID in that case, never a Dart value.
        // If even that is unavailable, still persist deny/owed, but the
        // unbound marker cannot reopen an encrypted queue.
        val knownInstall = if (active != null) st.activeInstall else installedId?.takeIf(SYNC_INSTALL::matches)
        val predecessor = RetiredAutomaticWorkspace(knownInstall, opaque.epoch, active?.keyId, AutomaticRetirement.KEY_LOST)
        eraseLocked(owner, opaque.epoch, EraseTrigger.DISABLE, automatic = predecessor)
        Unit
    }

    internal data class NativeLossReceipt(val through: Long, val denied: Boolean, val complete: Boolean)
    /** Read only. In-flight intent fences use but is not proof of deletion. */
    internal fun nativeLossReceipt(owner: String, install: String): NativeLossReceipt? = synchronized(lock) {
        checkOwner(owner)
        if (!SYNC_INSTALL.matches(install)) return@synchronized null
        val pending = automaticIntents[owner]?.takeIf { it.install == install && it.reason == AutomaticRetirement.KEY_LOST }
        if (pending != null) return@synchronized NativeLossReceipt(pending.epoch, false, false)
        val st = load(owner)
        val state = custody.readOwnerState(owner)
        val proof = st.retiredAutomatic.singleOrNull { it.install == install && it.reason == AutomaticRetirement.KEY_LOST && (it.epoch == state.epoch || it.epoch + 1 == state.epoch) } ?: return@synchronized null
        try { store.confirmChecked(ownerKey(owner), st.encode()) } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        val denied = !state.enabled && proof.epoch + 1 == state.epoch
        NativeLossReceipt(proof.epoch, denied, denied && st.owed == Owed.NONE && st.deny.isEmpty())
    }

    /** Read-only exact proof for a later explicit recovery. No queue mode. */
    internal fun automaticPredecessor(owner: String, install: String, previous: Long): AutomaticRetirement? = synchronized(lock) {
        checkOwner(owner)
        if (!SYNC_INSTALL.matches(install) || previous !in 0 until CUSTODY_MAX_SAFE_INT || owner in intents) return@synchronized null
        val st = load(owner)
        if (st.owed != Owed.NONE || st.deny.isNotEmpty() || custody.readOwnerState(owner).epoch != previous + 1) return@synchronized null
        val found = st.retiredAutomatic.singleOrNull { it.install == install && it.epoch == previous } ?: return@synchronized null
        try { store.confirmChecked(ownerKey(owner), st.encode()) } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        found.reason
    }

    internal fun confirmedAutomaticSuccessor(owner: String, install: String, previous: Long, next: Long): AutomaticRetirement? = synchronized(lock) {
        if (next != previous + 1 || !custody.readOwnerState(owner).enabled) return@synchronized null
        val reason = automaticPredecessor(owner, install, previous) ?: return@synchronized null
        val st = load(owner)
        val proof = st.retiredAutomatic.singleOrNull { it.install == install && it.epoch == previous && it.reason == reason } ?: return@synchronized null
        if (st.active == null || st.active?.keyId == proof.keyId || st.activeInstall != install || st.enrollmentPhase != "confirmed") return@synchronized null
        reason
    }

    /** A manual OFF recorded the predecessor, and a different enrollment is
     * now confirmed after explicit re-enable at exactly the next epoch. */
    internal fun confirmedSuccessor(owner: String, install: String, previous: Long, next: Long): OffQueueChoice? = synchronized(lock) {
        checkOwner(owner)
        if (next != previous + 1 || owner in intents) return@synchronized null
        val st = load(owner)
        if (st.owed != Owed.NONE || st.deny.isNotEmpty() ||
            st.active == null || st.activeInstall != install || st.enrollmentPhase != "confirmed") return@synchronized null
        val state = custody.readOwnerState(owner)
        if (!state.enabled || state.epoch != next) return@synchronized null
        st.retiredOff.singleOrNull { it.install == install && it.epoch == previous }?.queue
    }

    internal fun disableNotices(owner: String): List<SeedDisableNotice> = synchronized(lock) {
        checkOwner(owner)
        val st = load(owner)
        confirmOffBeforeRetry(st)
        st.disableNotices.toList()
    }

    internal fun acknowledgeDisabled(owner: String, keyId: String, install: String, generation: Long): Boolean = synchronized(lock) {
        checkOwner(owner)
        val st = load(owner)
        // Keep the durable retry guard while either physical step is owed.
        if (st.owed != Owed.NONE || st.deny.any { it.keyId == keyId }) return@synchronized false
        if (!st.disableNotices.removeAll { it.keyId == keyId && it.install == install && it.generation == generation }) return@synchronized false
        save(st, checked = true)
        true
    }

    /** The one erase sequence captures the real native epoch to erase all owner records even with a stale caller bound.
     * DISABLE is the persistent opt-out (clearOwner); every other trigger is a purge that leaves the preference alone. Always attempts every step.
     * A custody failure is rethrown after the key steps, and an uncommitted erase throws ERASE_INCOMPLETE, so a caller never mistakes either for success. */
    fun erase(owner: String, epoch: Long, trigger: EraseTrigger): EraseOutcome = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (owner in automaticIntents) fail(SyncKeyError.ERASE_INCOMPLETE)
        eraseLocked(owner, epoch, trigger)
    }

    private fun eraseLocked(
        owner: String, epoch: Long, trigger: EraseTrigger,
        notice: SeedDisableNotice? = null, retired: RetiredOffWorkspace? = null,
        automatic: RetiredAutomaticWorkspace? = null,
    ): EraseOutcome {
        val priorIntent = intents[owner]
        // The intent comes first and is in memory only: from here no use of this owner's key is possible in this process until the durable commit lands.
        intents[owner] = if (intents[owner] == EraseTrigger.DISABLE) EraseTrigger.DISABLE else trigger
        if (automatic != null) automaticIntents[owner] = automatic
        val state = try { load(owner) } catch (e: SyncKeyFailure) {
            if (automatic != null) throw e
            if (notice != null) {
                intents.remove(owner)
                throw e // Scoped manual OFF must not fall into generic recovery.
            }
            // Unreadable document: no owner or alias is grounded, so nothing is deleted. Seeds are still purged; the intent stays for retryPending.
            try { if (trigger == EraseTrigger.DISABLE) custody.clearOwner(owner, epoch) else custody.purgeOwner(owner, epoch) } catch (_: Exception) {}
            throw e
        }
        if (state.logoutRetirement?.complete == false) {
            if (priorIntent == null) intents.remove(owner) else intents[owner] = priorIntent
            if (automatic != null) automaticIntents.remove(owner)
            fail(SyncKeyError.ERASE_INCOMPLETE)
        }
        // a. deny and owed, one atomic write. Nothing is used from this key afterwards.
        val victim = state.active
        if (notice != null) {
            val current = try { custody.readOwnerState(owner) } catch (_: Exception) {
                intents.remove(owner)
                fail(SyncKeyError.METADATA_UNAVAILABLE)
            }
            if (victim?.keyId != notice.keyId || state.activeInstall != notice.install ||
                state.activeGeneration != notice.generation || state.enrollmentPhase != "confirmed" ||
                state.owed != Owed.NONE || !current.enabled || current.epoch != epoch) {
                intents.remove(owner)
                fail(SyncKeyError.ERASE_INCOMPLETE)
            }
            // A confirmed successor for this install already superseded its
            // previous enrollment on the server. Only the newest needs notice.
            state.disableNotices.removeAll { it.install == notice.install }
            if (state.disableNotices.size >= MAX_DENY) {
                intents.remove(owner)
                fail(SyncKeyError.METADATA_UNAVAILABLE)
            }
            state.disableNotices.add(notice)
        }
        if (retired != null) {
            state.retiredOff.removeAll { it.install == retired.install }
            if (state.retiredOff.size >= MAX_DENY) {
                intents.remove(owner)
                fail(SyncKeyError.METADATA_UNAVAILABLE)
            }
            state.retiredOff.add(retired)
        }
        if (automatic != null) {
            val current = custody.readOwnerState(owner)
            if (victim?.keyId != automatic.keyId || (victim != null && state.activeInstall != automatic.install) ||
                state.owed != Owed.NONE || current.epoch != automatic.epoch) {
                fail(SyncKeyError.ERASE_INCOMPLETE)
            }
            state.retiredAutomatic.removeAll { it.install == automatic.install }
            if (state.retiredAutomatic.size >= MAX_DENY) fail(SyncKeyError.METADATA_UNAVAILABLE)
            state.retiredAutomatic.add(automatic)
        }
        val wantOwed = if (trigger == EraseTrigger.DISABLE || state.owed == Owed.DISABLE) Owed.DISABLE else Owed.PURGE
        if (victim != null) { state.deny.add(victim); state.active = null }
        state.logoutGrantSession = null
        // This layer erases the whole owner, not an epoch-scoped work ticket.
        // Every new erase captures native state again, including an erase while an older physical delete is still owed.
        val realEpoch = if (notice != null || automatic != null) epoch else try { custody.readOwnerState(owner).epoch } catch (_: Exception) { null }
        if (realEpoch != null) state.owedEpoch = realEpoch
        state.owed = wantOwed
        var commitFailed = false
        try { save(state) } catch (_: SyncKeyFailure) {
            if (automatic != null) fail(SyncKeyError.ERASE_INCOMPLETE) // leave exact proof fenced for retry
            if (notice != null) {
                // An uncertain write is reconciled from disk. Do not delete the
                // signing key if we cannot prove the deny + notice is durable.
                intents.remove(owner)
                fail(SyncKeyError.ERASE_INCOMPLETE)
            }
            commitFailed = true
            if (victim != null) try { vault.delete(victim.alias) } catch (_: Exception) {} // intent not durable: remove the key itself anyway
        }
        if (!commitFailed) { intents.remove(owner); automaticIntents.remove(owner) }
        var custodyFailure: Exception? = null
        var purged = false; var effective = epoch; var retiredThrough = epoch
        var keyDeleted = false
        try {
            // b. seeds. Whatever it throws, step c still runs (finally).
            try {
                if (!commitFailed && state.owedEpoch == null) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
                val useEpoch = if (realEpoch != null && epoch > realEpoch) epoch else state.owedEpoch ?: epoch
                retiredThrough = useEpoch
                val o = attemptOwed(owner, useEpoch, wantOwed)
                purged = o.first; effective = o.second
                if (purged && !commitFailed) clearOwed(state, wantOwed) // a failed clear only repeats an idempotent purge
            } catch (e: Exception) { custodyFailure = e }
        } finally {
            // c. delete and confirm absent. With a failed commit the document is stale, so only confirm state-recorded keys.
            if (!commitFailed) keyDeleted = confirmAll(state)
        }
        if (commitFailed) fail(SyncKeyError.ERASE_INCOMPLETE)
        custodyFailure?.let { throw it }
        return EraseOutcome(purged, keyDeleted, effective, retiredThrough)
    }

    /** Persists owed=NONE. The in-memory value is restored if the write does not complete (exception or death), so a later write of this state never drops
     * a durable obligation that was not actually cleared. */
    private fun clearOwed(state: SyncState, was: Owed) {
        var done = false
        val epoch = state.owedEpoch
        try { state.owed = Owed.NONE; state.owedEpoch = null; save(state); done = true } catch (_: SyncKeyFailure) {} finally { if (!done) { state.owed = was; state.owedEpoch = epoch } }
    }

    /** Runs the owed seed step with [epoch]. Returns (seeds physically purged, effective epoch). Throws custody errors. */
    private fun attemptOwed(owner: String, epoch: Long, owed: Owed): Pair<Boolean, Long> =
        if (owed == Owed.DISABLE) { val p = custody.clearOwner(owner, epoch).purged; p to custody.readOwnerState(owner).epoch }
        else custody.purgeOwner(owner, epoch).let { it.purged to it.epoch }

    /** Repeat unresolved work for every owner: uncommitted erase intents, owed seed purges (replaying their durably captured epoch), and key deletions. Call at app
     * start, foreground and unlock. Owners are independent; unreadable documents are counted and left untouched. An unlistable store throws METADATA_UNAVAILABLE. */
    fun retryPending(allowOwnerMutation: (String) -> Boolean = { true }): RetryResult = synchronized(lock) {
        noReentry()
        val keys = try { store.keys() } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        val owners = LinkedHashSet<String>(intents.keys)
        var unreadable = 0
        for (k in keys) {
            val owner = try {
                val text = store.read(k) ?: throw java.io.IOException("Listed seed-sync record unavailable")
                Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8).also { require(ownerKey(it) == k && validCustodyId(it)) }
            } catch (_: Exception) { unreadable++; continue }
            owners.add(owner)
        }
        var keyLeft = 0; var owedLeft = 0
        for (owner in owners) {
            val safe = try { allowOwnerMutation(owner) }
                catch (_: Exception) { unreadable++; continue }
            if (!safe) { owedLeft++; continue }
            try {
                val state = load(owner)
                confirmOffBeforeRetry(state)
                var intent = intents[owner]
                val automatic = automaticIntents[owner]
                if (automatic != null && state.retiredAutomatic.contains(automatic)) {
                    // A checked read above settled a write whose rename was visible.
                    automaticIntents.remove(owner); intents.remove(owner); intent = null
                }
                if (intent != null && automatic != null) {
                    eraseLocked(owner, automatic.epoch, intent, automatic = automatic)
                } else if (intent != null) { // commit the lost erase now, with the real epoch
                    eraseLocked(owner, custody.readOwnerState(owner).epoch, intent)
                } else if (state.owed != Owed.NONE) {
                    val actual = custody.readOwnerState(owner).epoch
                    if (state.owedEpoch == null || state.owedEpoch!! > actual) {
                        state.owedEpoch = actual
                        save(state) // never perform a transition before its retry epoch is durable
                    }
                    val o = attemptOwed(owner, state.owedEpoch!!, state.owed)
                    if (o.first) clearOwed(state, state.owed)
                }
            } catch (_: Exception) { /* isolated: counted below from the durable state */ }
            try {
                val st = load(owner)
                confirmOffBeforeRetry(st)
                confirmAll(st)
                keyLeft += st.deny.size; if (st.owed != Owed.NONE || owner in intents || st.logoutRetirement?.complete == false) owedLeft++
            } catch (_: Exception) { unreadable++ }
        }
        RetryResult(keyLeft, owedLeft, unreadable)
    }

    /** One owner found by [discoverOwners]: [keyId] is the ACTIVE enrollment key or null; [pending] is true while an erase intent, owed purge or unresolved key delete
     * exists (retryPending owns it, no status request). No alias, install id or generation is exposed. */
    data class OwnerEntry(val owner: String, val keyId: String?, val pending: Boolean)
    /** [unreadable] documents could not be used and were left untouched: the listing is complete only when it is 0. */
    data class OwnerDiscovery(val owners: List<OwnerEntry>, val unreadable: Int) { val complete: Boolean get() = unreadable == 0 }

    /** Durable owner discovery, independent of any session or bearer: every owner that has a seed-sync document (or an in-memory erase intent), read from the same store
     * as retryPending. An unlistable store throws METADATA_UNAVAILABLE, so a failure is never an empty result. Read-only. */
    fun discoverOwners(): OwnerDiscovery = synchronized(lock) {
        noReentry()
        val keys = try { store.keys() } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        val owners = LinkedHashSet<String>(intents.keys)
        var unreadable = 0
        for (k in keys) {
            try {
                val text = store.read(k) ?: throw java.io.IOException("Listed seed-sync record unavailable")
                owners.add(Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8).also { require(ownerKey(it) == k && validCustodyId(it)) })
            } catch (_: Exception) { unreadable++ }
        }
        val out = ArrayList<OwnerEntry>()
        for (o in owners) {
            val pendingIntent = o in intents
            val st = try { load(o) } catch (_: SyncKeyFailure) { if (!pendingIntent) unreadable++; null }
            if (st == null) { if (pendingIntent) out.add(OwnerEntry(o, null, true)); continue }
            val logoutPending = st.logoutRetirement?.complete == false
            out.add(OwnerEntry(o, if (pendingIntent || st.owed != Owed.NONE || logoutPending) null else st.active?.keyId, pendingIntent || st.owed != Owed.NONE || st.deny.isNotEmpty() || logoutPending))
        }
        OwnerDiscovery(out.sortedBy { it.owner }, unreadable)
    }

    /** Explicit recovery for ONE owner whose document is present but unusable (corrupt, wrong owner). Never automatic. Replaces it with an empty document that
     * owes a seed purge (the owner's state is unknown, so seeds are not trusted), clears any erase intent, and leaves the old alias unreferenced for
     * [sweepOrphans]. Refuses when the store cannot be read at all or the document is actually valid. */
    fun resetUnreadableState(owner: String) = synchronized(lock) {
        checkOwner(owner)
        val text = try { store.read(ownerKey(owner)) } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) } ?: return@synchronized
        if (runCatching { SyncState.decode(text, owner) }.isSuccess) fail(SyncKeyError.INVALID_INPUT)
        val fresh = SyncState(owner); fresh.owed = Owed.PURGE
        save(fresh); intents.remove(owner)
    }

    /** Removes seed-sync aliases that no durable document references (interrupted enrollment, reset documents). Aborts without deleting if any state is unreadable. */
    fun sweepOrphans(): Set<String> = synchronized(lock) {
        val referenced = HashSet<String>()
        try {
            for (k in store.keys()) {
                val text = store.read(k) ?: throw java.io.IOException("Listed seed-sync record unavailable")
                val owner = Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8)
                require(ownerKey(owner) == k)
                val st = SyncState.decode(text, owner)
                st.active?.let { referenced.add(it.alias) }; st.deny.mapTo(referenced) { it.alias }
                st.logoutRetirement?.takeUnless { it.complete }?.ref?.let { referenced.add(it.alias) }
            }
        } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        val orphans = try { vault.aliases().filter { it.startsWith(SYNC_ALIAS_PREFIX) && it !in referenced }.toSet() } catch (_: Exception) { fail(SyncKeyError.UNAVAILABLE) }
        orphans.forEach { try { vault.delete(it) } catch (_: Exception) {} }
        orphans
    }

    private fun confirmAll(state: SyncState): Boolean {
        var all = true
        for (d in state.deny.toList()) if (!confirmDeleted(state, d)) all = false
        return all
    }

    /** A failed or unconfirmed platform operation keeps the durable deny. */
    private fun confirmDeleted(state: SyncState, ref: SyncKeyRef): Boolean {
        val gone = try { vault.deleteConfirmed(ref.alias) } catch (_: Exception) { false }
        if (!gone) return false
        state.deny.remove(ref)
        return try { save(state); true } catch (_: SyncKeyFailure) { false } // deny record stays on disk: harmless, retried, alias already absent
    }
}
