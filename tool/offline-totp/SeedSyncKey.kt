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
//      erase or [retryPending] commits it. The alias is also deleted best effort and the seeds are still purged, then ERASE_INCOMPLETE is thrown.
//      WIRING REQUIREMENT (unproven here): the caller persists its own sign-out/disable/switch intent and re-runs erase or [retryPending] until it succeeds,
//      because a process death in that window (commit failed and delete failed) leaves the durable document saying `active`.
//   b. purge the owner's seeds (sign-out, owner switch, definitive remote code) or opt the owner out (disable) through NativeSeedCustodyCore. `owed` is cleared only
//      after the call reports the seeds purged; any failure (custody error, RuntimeException) keeps `owed` durable. Each new erase captures the real native epoch; retries replay that durable capture without advancing again.
//   c. ALWAYS (try/finally, whatever step b threw) delete the vault alias, then READ BACK (fresh containsAlias) that it is absent. A delete that throws but
//      leaves the alias absent counts as deleted; deleting an absent alias is not an error. Only then is the deny record cleared. A still-present alias keeps
//      the deny record; [retryPending] repeats this at app start, foreground and unlock.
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
}

/** Durable non-secret enrollment state, one document per owner key. Same contract as [OwnerStateStore] but a SEPARATE store instance (its own directory). */
interface SyncStateStore {
    fun read(key: String): String?
    /** Atomic replace. A failed write must leave the previous document intact. */
    fun write(key: String, text: String)
    /** Every stored key. An unlistable store must throw, never return an empty set. */
    fun keys(): Set<String>
}

enum class EraseTrigger { SIGN_OUT, DISABLE, OWNER_SWITCH, REMOTE_KEY_REVOKED, REMOTE_DEVICE_REVOKED, REMOTE_SESSION_REVOKED, GENERATION_CHANGED }

/** [seedsPurged] false means a physical seed delete or the custody step is still pending. [keyDeleted] false means the deny record is retained for retry. */
data class EraseOutcome(val seedsPurged: Boolean, val keyDeleted: Boolean, val epoch: Long)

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
private const val SYNC_HEADER_V2 = "otpanda-seedsync-state-v2" // written only while a retirement record exists; a document without one stays byte-identical v1
private val RETIRE_ID = Regex("[0-9a-f]{64}")
private const val MAX_RETIRE_REFS = 17 // the active key plus at most 16 deny records
private const val SYNC_ALIAS_PREFIX = "otpanda.seedsync.v1."
private val SYNC_ALIAS = Regex("otpanda\\.seedsync\\.v1\\.[0-9a-f]{32}")
private val SYNC_KEY_ID = Regex("[0-9a-f]{32}")
private val SYNC_INSTALL = Regex("[A-Za-z0-9_-]{22,64}")


private const val MAX_DENY = 16
internal enum class Owed { NONE, PURGE, DISABLE }

internal data class SyncKeyRef(val keyId: String, val alias: String)

/** Exact retirement capture for one outer retirement intent. [refs] are the key refs that existed at capture and nothing else; phase "open" while any may remain,
 * "absent" once every one was deleted and read back absent (the record then stays as the idempotent tombstone of that intent). */
internal class SyncRetire(val id: String, val install: String, val epoch: Long, var phase: String, val refs: ArrayList<SyncKeyRef>)

internal class SyncState(val owner: String) {
    var active: SyncKeyRef? = null
    var activeGeneration = 0L
    var activeInstall = ""
    var publicPoint: String? = null
    var enrollmentPhase = "prepared"
    var signedAction: String? = null
    var owed = Owed.NONE
    var owedEpoch: Long? = null
    var retire: SyncRetire? = null
    val deny = ArrayList<SyncKeyRef>()

    fun encode(): String = buildString {
        append(if (retire != null) SYNC_HEADER_V2 else SYNC_HEADER).append('\n').append("owner ").append(Base64.getUrlEncoder().withoutPadding().encodeToString(owner.toByteArray(Charsets.UTF_8))).append('\n')
        append(active?.let { "active ${it.keyId} ${it.alias} $activeGeneration $activeInstall" } ?: "active none").append('\n')
        append("owed ").append(owed.name.lowercase()).append('\n')
        append("epoch ").append(owedEpoch?.toString() ?: "none").append('\n')
        if (active != null && publicPoint != null) append("enrollment $enrollmentPhase $publicPoint ${signedAction ?: "none"}\n")
        retire?.let { r ->
            append("retire ${r.id} ${r.install} ${r.epoch} ${r.phase}\n")
            for (k in r.refs.sortedWith(compareBy({ it.alias }, { it.keyId }))) append("rkey ${k.keyId} ${k.alias}\n")
        }
        for (d in deny.sortedWith(compareBy({ it.alias }, { it.keyId }))) append("deny ${d.keyId} ${d.alias}\n")
        append("end\n")
    }

    companion object {
        /** Strict: exact grammar, canonical re-encoding, owner must match. Anything else is unusable (callers fail closed). */
        fun decode(text: String, expectedOwner: String): SyncState {
            require(text.length <= 65_536)
            val lines = text.split('\n')
            require(lines.size >= 7 && lines.last().isEmpty() && lines[lines.size - 2] == "end" && (lines[0] == SYNC_HEADER || lines[0] == SYNC_HEADER_V2) && lines[1].startsWith("owner "))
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
                if (p[0] == "retire") {
                    require(s.retire == null && s.deny.isEmpty() && p.size == 5 && p[1].matches(RETIRE_ID) && p[2].matches(SYNC_INSTALL) && p[3].matches(Regex("0|[1-9][0-9]{0,15}")) && p[4] in setOf("open", "absent"))
                    s.retire = SyncRetire(p[1], p[2], p[3].toLong(), p[4], ArrayList()); continue
                }
                if (p[0] == "rkey") {
                    require(s.retire != null && s.deny.isEmpty() && p.size == 3 && p[1].matches(SYNC_KEY_ID) && p[2].matches(SYNC_ALIAS))
                    s.retire!!.refs.add(SyncKeyRef(p[1], p[2])); continue
                }
                require(p.size == 3 && p[0] == "deny" && p[1].matches(SYNC_KEY_ID) && p[2].matches(SYNC_ALIAS))
                s.deny.add(SyncKeyRef(p[1], p[2]))
            }
            require(s.deny.size <= MAX_DENY)
            require((lines[0] == SYNC_HEADER_V2) == (s.retire != null))
            s.retire?.let { r -> require(r.refs.size <= MAX_RETIRE_REFS && (r.phase == "open" || r.refs.isEmpty()) && r.refs.map { it.alias }.toSet().size == r.refs.size
                && r.refs.none { k -> s.deny.any { it.alias == k.alias } || s.active?.alias == k.alias }) }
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
    private val randomHex: () -> String = { ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) } },
) {
    private val lock = Any()
    /** True only while [runIfActive] runs its block (set and read under [lock], so only the owning thread can see it). Every entry point refuses while it is set: a
     * provision callback that tries to sign, enroll, erase or retry would otherwise pass the reentrant monitor and break the check-then-provision guarantee. */
    private var inBlock = false
    private fun noReentry() { if (inBlock) fail(SyncKeyError.ERASE_INCOMPLETE) }
    /** Process-lifetime erase intents whose durable commit has not succeeded (owner to trigger). While present, sign and enroll refuse. */
    private val intents = HashMap<String, EraseTrigger>()
    /** Owners whose retirement capture could not be committed (id of the outer intent). While present every use of the owner's key refuses, exactly like [intents]. The
     * durable record is the outer retirement intent: the caller re-runs [captureRetirement] with the same id until it commits. */
    private val retireHold = HashMap<String, String>()
    private fun held(owner: String) = owner in intents || owner in retireHold
    private fun fail(e: SyncKeyError): Nothing = throw SyncKeyFailure(e)

    private fun load(owner: String): SyncState = try {
        store.read(ownerKey(owner))?.let { SyncState.decode(it, owner) } ?: SyncState(owner)
    } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
    private fun save(state: SyncState) {
        try { store.write(ownerKey(state.owner), state.encode()) } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
    }
    private fun checkOwner(owner: String) { if (!validCustodyId(owner)) fail(SyncKeyError.INVALID_INPUT) }

    /** True when a durable enrollment exists and no erase is in flight. Never creates anything. */
    fun enrolled(owner: String): Boolean = synchronized(lock) { checkOwner(owner); !held(owner) && load(owner).active != null }

    /** Unresolved deny records (keys whose deletion is not confirmed). No aliases are exposed. */
    fun pendingKeyDeletes(owner: String): Int = synchronized(lock) { checkOwner(owner); load(owner).let { it.deny.size + (it.retire?.refs?.size ?: 0) } }

    /** True while a seed purge or opt-out is still owed for the owner (durable). */
    fun purgeOwed(owner: String): Boolean = synchronized(lock) { checkOwner(owner); load(owner).owed != Owed.NONE }

    /** Creates a fresh enrollment key. Refused (ERASE_INCOMPLETE) while an erase is unresolved: an owed purge, an uncommitted erase intent, or 15 deny records.
     * An existing enrollment is moved to a deny record in the same write that records the new key, then deleted and confirmed absent. A crash between key
     * creation and the write leaves only an orphan alias for [sweepOrphans]. */
    fun enroll(owner: String, installId: String, generation: Long): Enrollment = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (!SYNC_INSTALL.matches(installId) || generation < 0 || generation > 9_007_199_254_740_991L) fail(SyncKeyError.INVALID_INPUT)
        val state = load(owner)
        if (held(owner) || state.retire?.phase == "open" || state.owed != Owed.NONE || state.deny.size >= MAX_DENY - 1) fail(SyncKeyError.ERASE_INCOMPLETE)
        val ref = SyncKeyRef(randomHex(), SYNC_ALIAS_PREFIX + randomHex())
        if (!ref.keyId.matches(SYNC_KEY_ID) || !ref.alias.matches(SYNC_ALIAS) || state.deny.any { it.alias == ref.alias } || state.active?.alias == ref.alias) fail(SyncKeyError.INVALID_INPUT)
        val pub = try { vault.generate(ref.alias) } catch (_: Exception) { fail(SyncKeyError.UNAVAILABLE) }
        val old = state.active
        if (old != null) state.deny.add(old)
        state.active = ref; state.activeGeneration = generation; state.activeInstall = installId
        state.publicPoint = SeedSyncWire.b64(pub); state.enrollmentPhase = "prepared"; state.signedAction = null
        try { save(state) } catch (e: SyncKeyFailure) { try { vault.delete(ref.alias) } catch (_: Exception) {}; throw e }
        if (old != null) confirmDeleted(state, old)
        Enrollment(ref.keyId, pub, generation, installId)
    }

    /** Feature enrollment is create-only. Existing/pending keys are never replacement candidates. */
    fun prepareEnrollment(owner: String, installId: String, generation: Long): Enrollment = synchronized(lock) {
        checkOwner(owner)
        if (load(owner).active != null) fail(SyncKeyError.ERASE_INCOMPLETE)
        enroll(owner, installId, generation)
    }

    data class EnrollmentJournal(val keyId: String, val publicKey: ByteArray, val installId: String, val generation: Long, val phase: String, val actionDigest: String?)
    fun enrollmentJournal(owner: String): EnrollmentJournal? = synchronized(lock) {
        checkOwner(owner)
        if (held(owner)) fail(SyncKeyError.ERASE_INCOMPLETE)
        val s = load(owner)
        if (s.owed != Owed.NONE) fail(SyncKeyError.ERASE_INCOMPLETE)
        val a = s.active ?: return null
        val point = s.publicPoint ?: fail(SyncKeyError.METADATA_UNAVAILABLE) // old state is never adopted
        EnrollmentJournal(a.keyId, SeedSyncWire.unb64(point, 65), s.activeInstall, s.activeGeneration, s.enrollmentPhase, s.signedAction)
    }

    /** The signature cannot leave native until its full tuple is durably journaled.
     * The outer lock also fences erase between signature creation and the journal write. */
    internal fun signEnrollment(owner: String, keyId: String, actionDigest: String, build: (SignContext) -> ByteArray): ByteArray = synchronized(lock) {
        val j = enrollmentJournal(owner) ?: fail(SyncKeyError.NOT_ENROLLED)
        if (j.keyId != keyId) throw WireException("key")
        if (j.phase == "confirmed") fail(SyncKeyError.INVALID_INPUT)
        val signature = signBuilt(owner, build)
        val s = load(owner)
        s.enrollmentPhase = "signed"; s.signedAction = actionDigest
        save(s) // on failure no signature returned, pending tuple remains
        signature
    }

    /** Called only after exact successful finish or key-signed status active. No KEEP result is authority here. */
    fun confirmEnrollment(owner: String, keyId: String, actionDigest: String): Boolean = synchronized(lock) {
        val j = enrollmentJournal(owner) ?: return false
        if (j.keyId != keyId || j.actionDigest != actionDigest || j.phase !in setOf("signed", "confirmed")) return false
        val s = load(owner)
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
        if (held(owner)) fail(SyncKeyError.ERASE_INCOMPLETE)
        val state = load(owner)
        if (state.owed != Owed.NONE) fail(SyncKeyError.ERASE_INCOMPLETE)
        val active = state.active ?: fail(SyncKeyError.NOT_ENROLLED)
        val present = try { vault.containsAlias(active.alias) } catch (_: Exception) { fail(SyncKeyError.UNAVAILABLE) }
        if (!present) fail(SyncKeyError.MISSING_KEY)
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
        if (held(owner)) return null
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return null }
        if (st.owed != Owed.NONE) null else st.active?.keyId
    }

    /** True only while [keyId] is still the owner's active enrollment key and no erase is pending or owed (read from the durable document every call). Used to gate
     * in-flight batches: a sign-out, disable, switch, revoke or re-enrollment in the middle stops any further seed from being provisioned. */
    internal fun activeFor(owner: String, keyId: String): Boolean = synchronized(lock) {
        checkOwner(owner)
        if (held(owner)) return false
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return false }
        st.owed == Owed.NONE && st.active?.keyId == keyId
    }

    /** Runs [block] only if, at this very moment and under the core lock, [keyId] is still the active key with no erase pending or owed and the real native epoch
     * equals [epoch]. Returns null when it ran, or the refusal reason ("epoch" or "inactive"). Because erase, enroll and sign take the same lock, no erase can land
     * between the check and [block]; an erase that arrives meanwhile waits until [block] returns and then purges whatever it provisioned. Lock order is always
     * core lock, then custody lock; [block] may call custody but must not call back into this core. INTERNAL: only SeedSyncBatchHandle may call it. */
    internal fun runIfActive(owner: String, keyId: String, epoch: Long, block: () -> Unit): String? = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (held(owner)) return "inactive"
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

    /** Erase for a purge decided by a STATUS answer about key [expectKeyId]: under the core lock, acts only if that exact key is STILL the active key with no erase
     * pending or owed. Otherwise returns a typed no-op result. Runs the same erase sequence with the REAL native epoch read here (never a caller value); an unreadable
     * epoch throws METADATA_UNAVAILABLE with nothing changed, so the caller retries later. INTERNAL: SeedSyncWire.applyStatus is the only caller. */
    internal fun eraseIfActive(owner: String, expectKeyId: String, trigger: EraseTrigger): StatusErase = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (held(owner)) return StatusErase.PENDING
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return StatusErase.UNREADABLE }
        if (st.owed != Owed.NONE) return StatusErase.PENDING
        val act = st.active
        if (act == null) return if (st.deny.isNotEmpty() || st.retire?.phase == "open") StatusErase.PENDING else StatusErase.SUPERSEDED
        if (act.keyId != expectKeyId) return StatusErase.SUPERSEDED
        val real = nativeEpochOrNull(owner) ?: fail(SyncKeyError.METADATA_UNAVAILABLE)
        eraseLocked(owner, real, trigger)
        StatusErase.ERASED
    }

    /** Install id recorded in the ACTIVE enrollment, or null (not enrolled, erase pending, unreadable). Public data. INTERNAL: the channel uses it to refuse a changed
     * install id for the same owner. */
    internal fun installIdFor(owner: String): String? = synchronized(lock) {
        checkOwner(owner)
        if (held(owner)) return null
        val st = try { load(owner) } catch (_: SyncKeyFailure) { return null }
        if (st.owed != Owed.NONE || st.active == null) null else st.activeInstall
    }

    /** The one erase sequence captures the real native epoch to erase all owner records even with a stale caller bound.
     * DISABLE is the persistent opt-out (clearOwner); every other trigger is a purge that leaves the preference alone. Always attempts every step.
     * A custody failure is rethrown after the key steps, and an uncommitted erase throws ERASE_INCOMPLETE, so a caller never mistakes either for success. */
    fun erase(owner: String, epoch: Long, trigger: EraseTrigger): EraseOutcome = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        eraseLocked(owner, epoch, trigger)
    }

    private fun eraseLocked(owner: String, epoch: Long, trigger: EraseTrigger): EraseOutcome {
        // The intent comes first and is in memory only: from here no use of this owner's key is possible in this process until the durable commit lands.
        intents[owner] = if (intents[owner] == EraseTrigger.DISABLE) EraseTrigger.DISABLE else trigger
        val state = try { load(owner) } catch (e: SyncKeyFailure) {
            // Unreadable document: no owner or alias is grounded, so nothing is deleted. Seeds are still purged; the intent stays for retryPending.
            try { if (trigger == EraseTrigger.DISABLE) custody.clearOwner(owner, epoch) else custody.purgeOwner(owner, epoch) } catch (_: Exception) {}
            throw e
        }
        // An open exact retirement owns this owner: the outer intent decides custody, so this legacy path must not recapture a newer epoch or advance it.
        if (state.retire?.phase == "open") { intents.remove(owner); fail(SyncKeyError.ERASE_INCOMPLETE) }
        // a. deny and owed, one atomic write. Nothing is used from this key afterwards.
        val victim = state.active
        val wantOwed = if (trigger == EraseTrigger.DISABLE || state.owed == Owed.DISABLE) Owed.DISABLE else Owed.PURGE
        if (victim != null) { state.deny.add(victim); state.active = null }
        // This layer erases the whole owner, not an epoch-scoped work ticket.
        // Every new erase captures native state again, including an erase while an older physical delete is still owed.
        val realEpoch = try { custody.readOwnerState(owner).epoch } catch (_: Exception) { null }
        if (realEpoch != null) state.owedEpoch = realEpoch
        state.owed = wantOwed
        var commitFailed = false
        try { save(state) } catch (_: SyncKeyFailure) {
            commitFailed = true
            if (victim != null) try { vault.delete(victim.alias) } catch (_: Exception) {} // intent not durable: remove the key itself anyway
        }
        if (!commitFailed) intents.remove(owner)
        var custodyFailure: Exception? = null
        var purged = false; var effective = epoch
        var keyDeleted = false
        try {
            // b. seeds. Whatever it throws, step c still runs (finally).
            try {
                if (!commitFailed && state.owedEpoch == null) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
                val useEpoch = if (realEpoch != null && epoch > realEpoch) epoch else state.owedEpoch ?: epoch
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
        return EraseOutcome(purged, keyDeleted, effective)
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
    fun retryPending(): RetryResult = synchronized(lock) {
        noReentry()
        val keys = try { store.keys() } catch (_: Exception) { fail(SyncKeyError.METADATA_UNAVAILABLE) }
        val owners = LinkedHashSet<String>(intents.keys)
        var unreadable = 0
        for (k in keys) {
            val owner = try {
                val text = store.read(k) ?: continue
                Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8).also { require(ownerKey(it) == k && validCustodyId(it)) }
            } catch (_: Exception) { unreadable++; continue }
            owners.add(owner)
        }
        var keyLeft = 0; var owedLeft = 0
        for (owner in owners) {
            try {
                val state = load(owner)
                val intent = intents[owner]
                if (intent != null) { // commit the lost erase now, with the real epoch
                    eraseLocked(owner, custody.readOwnerState(owner).epoch, intent)
                } else if (state.owed != Owed.NONE && state.retire?.phase != "open") {
                    // While an exact retirement is open the outer intent owns custody: no legacy owed work runs (it could advance custody on its own).
                    val cs = custody.readOwnerState(owner); val actual = cs.epoch
                    if (state.owedEpoch == null || state.owedEpoch!! > actual) {
                        // After a retirement the retry epoch is the outer captured epoch, never the current one, so the replay cannot advance custody a second time.
                        state.owedEpoch = state.retire?.epoch?.coerceAtMost(actual) ?: actual
                        save(state) // never perform a transition before its retry epoch is durable
                    }
                    // A persisted opt-out whose epoch the outer purge already passed cannot be replayed (clearOwner would no longer opt out) and is never cleared by inference:
                    // it stays owed and visible until a caller decides.
                    val lostOptOut = state.owed == Owed.DISABLE && cs.enabled && state.owedEpoch!! < actual
                    if (!lostOptOut) {
                        val o = attemptOwed(owner, state.owedEpoch!!, state.owed)
                        if (o.first) clearOwed(state, state.owed)
                    }
                }
            } catch (_: Exception) { /* isolated: counted below from the durable state */ }
            try {
                val st = load(owner)
                confirmAll(st)
                keyLeft += st.deny.size + (st.retire?.refs?.size ?: 0); if (st.owed != Owed.NONE || owner in intents || owner in retireHold || st.retire?.phase == "open") owedLeft++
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
                val text = store.read(k) ?: continue
                owners.add(Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8).also { require(ownerKey(it) == k && validCustodyId(it)) })
            } catch (_: Exception) { unreadable++ }
        }
        val out = ArrayList<OwnerEntry>()
        for (o in owners) {
            val pendingIntent = o in intents || o in retireHold
            val st = try { load(o) } catch (_: SyncKeyFailure) { if (!pendingIntent) unreadable++; null }
            if (st == null) { if (pendingIntent) out.add(OwnerEntry(o, null, true)); continue }
            val hold = pendingIntent || o in retireHold || st.retire?.phase == "open"
            out.add(OwnerEntry(o, if (hold || st.owed != Owed.NONE) null else st.active?.keyId, hold || st.owed != Owed.NONE || st.deny.isNotEmpty()))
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


    // ---- Exact retirement bound to an outer retirement intent (WorkspaceAdmission). Native-only. Capability stays false until a real vault adapter proves readback. ----

    /** Durable record of one capture. [phase] is "open" until every captured alias was deleted and read back absent, then "absent". Carries no alias. */
    data class RetirementStatus(val intentId: String, val install: String, val capturedEpoch: Long, val phase: String, val remaining: Int)
    /** What a completed retirement proves, and nothing more: every key ref captured for [intentId] was deleted and read back absent from the vault. It says nothing about
     * custody, workspace keys, files or any key created after the capture. The adapter maps it to the admission receipt after checking owner, install and epoch itself. */
    class SyncRetirementProof(val intentId: String, val owner: String, val install: String, val capturedEpoch: Long)

    /** Deny-first capture of exactly the owner's key refs (the active key and every unresolved deny record) for the outer intent [intentId]: in ONE atomic write the
     * active key stops being usable and the exact refs are recorded. Idempotent for the same id, install and epoch. It never reads or advances custody, never uses a
     * current epoch, and later enrollments are never part of it. Call it in the same step as the outer capture, before any destructive step.
     * A different id is refused (ERASE_INCOMPLETE) while another capture is open, and (INVALID_INPUT) is returned for an install that differs from the active enrollment.
     * If the load or commit fails nothing durable changed, and until a later call commits, every use of this owner's key is refused in this process. */
    fun captureRetirement(owner: String, intentId: String, install: String, oldEpoch: Long): RetirementStatus = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (!RETIRE_ID.matches(intentId) || !SYNC_INSTALL.matches(install) || oldEpoch < 0 || oldEpoch > 9_007_199_254_740_991L) fail(SyncKeyError.INVALID_INPUT)
        val st = try { load(owner) } catch (e: SyncKeyFailure) { retireHold[owner] = intentId; throw e }
        val cur = st.retire
        if (cur != null) {
            if (cur.id == intentId) {
                if (cur.install != install || cur.epoch != oldEpoch) fail(SyncKeyError.INVALID_INPUT)
                retireHold.remove(owner); return@synchronized RetirementStatus(cur.id, cur.install, cur.epoch, cur.phase, cur.refs.size)
            }
            if (cur.phase == "open") fail(SyncKeyError.ERASE_INCOMPLETE)
        }
        if (st.active != null && st.activeInstall != install) fail(SyncKeyError.INVALID_INPUT)
        val refs = ArrayList<SyncKeyRef>()
        st.active?.let { refs.add(it) }; refs.addAll(st.deny)
        if (refs.size > MAX_RETIRE_REFS) fail(SyncKeyError.METADATA_UNAVAILABLE)
        st.active = null; st.activeGeneration = 0; st.activeInstall = ""; st.publicPoint = null; st.enrollmentPhase = "prepared"; st.signedAction = null
        st.deny.clear()
        // A legacy owed purge or opt-out that is already durable is reconciled to the outer captured epoch now, never to a later current epoch.
        if (st.owed != Owed.NONE) st.owedEpoch = minOf(st.owedEpoch ?: oldEpoch, oldEpoch)
        val r = SyncRetire(intentId, install, oldEpoch, "open", refs); st.retire = r
        retireHold[owner] = intentId // until the commit is known no use of the owner's key is allowed in this process
        save(st)
        retireHold.remove(owner)
        RetirementStatus(r.id, r.install, r.epoch, r.phase, r.refs.size)
    }

    /** Read-only. True while a capture is open (some captured key may still exist) or its commit is unresolved in this process. */
    fun retirementOpen(owner: String): Boolean = synchronized(lock) { checkOwner(owner); owner in retireHold || load(owner).retire?.phase == "open" }

    /** Deletes every key ref captured for [intentId], reads each back FRESH, persists the progress, and only when none remains records "absent" and returns the proof.
     * Resumes after a crash or a lost reply from the durable record: it never captures anything, never reads custody, never touches a key created later. No capture for
     * this id (or a later capture replaced it) is INVALID_INPUT, never absence. A present alias is ERASE_INCOMPLETE and an unreadable vault is UNAVAILABLE, with the
     * remaining refs kept. A replay after completion returns the same proof without touching the vault. */
    fun resumeRetirement(owner: String, intentId: String): SyncRetirementProof = synchronized(lock) {
        noReentry()
        checkOwner(owner)
        if (!RETIRE_ID.matches(intentId)) fail(SyncKeyError.INVALID_INPUT)
        val st = load(owner)
        val r = st.retire ?: fail(SyncKeyError.INVALID_INPUT)
        if (r.id != intentId) fail(SyncKeyError.INVALID_INPUT)
        if (r.phase == "open") {
            var unreadable = false
            for (ref in r.refs.toList()) {
                try { vault.delete(ref.alias) } catch (_: Exception) {}
                val gone = try { !vault.containsAlias(ref.alias) } catch (_: Exception) { unreadable = true; false }
                if (gone) r.refs.remove(ref)
            }
            if (r.refs.isEmpty()) r.phase = "absent"
            save(st) // a failed save keeps the previous durable refs; the next call repeats the idempotent deletes
            if (r.refs.isNotEmpty()) fail(if (unreadable) SyncKeyError.UNAVAILABLE else SyncKeyError.ERASE_INCOMPLETE)
        }
        SyncRetirementProof(r.id, owner, r.install, r.epoch)
    }

    /** Removes seed-sync aliases that no durable document references (interrupted enrollment, reset documents). Aborts without deleting if any state is unreadable. */
    fun sweepOrphans(): Set<String> = synchronized(lock) {
        val referenced = HashSet<String>()
        try {
            for (k in store.keys()) {
                val text = store.read(k) ?: continue
                val owner = Base64.getUrlDecoder().decode(text.split('\n')[1].removePrefix("owner ")).toString(Charsets.UTF_8)
                require(ownerKey(owner) == k)
                val st = SyncState.decode(text, owner)
                st.active?.let { referenced.add(it.alias) }; st.deny.mapTo(referenced) { it.alias }; st.retire?.refs?.mapTo(referenced) { it.alias }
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

    /** Delete, read back FRESH, and only then drop the deny record (persisted). A delete that throws but leaves the alias absent counts as gone; deleting an
     * absent alias is not an error. A present alias or an unreadable vault keeps the record. */
    private fun confirmDeleted(state: SyncState, ref: SyncKeyRef): Boolean {
        try { vault.delete(ref.alias) } catch (_: Exception) {}
        val gone = try { !vault.containsAlias(ref.alias) } catch (_: Exception) { false }
        if (!gone) return false
        state.deny.remove(ref)
        return try { save(state); true } catch (_: SyncKeyFailure) { false } // deny record stays on disk: harmless, retried, alias already absent
    }
}
