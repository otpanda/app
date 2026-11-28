package org.otpanda.totp

import java.security.MessageDigest

// Durable, native-owned admission of ONE encrypted offline workspace per install, independent of any server session. Pure JVM logic over three small
// stores (all injectable): the admission document, a create-only canary, and the existing install id and owner custody state. It never creates, opens or
// deletes the database or its wrapping key (Dart does, using the scope returned here), never stores a secret, and never logs. Not wired into the app.
//
// Model. A "scope" is (owner, install). Its namespace (wrapping-key name) and database file name are derived here, stable and hash-only, so Dart never supplies a
// path or a name. ONE document (`admission`) holds the canary id, the ledger of known scopes (pending|armed|ready; armed = canary was created, a missing canary is then ambiguous) and the ACTIVE pointer (a scope key or none), so every
// state change is one atomic replace. The canary is a separate create-only file whose value must equal the document's canary id.
//
// Create permission is one-shot: the call that durably arms a scope may return true.
// Every later admit is open-existing-only, even while pending. A crash after arm
// but before key/database creation strands pending bootstrap explicitly. It does
// not establish absence and never authorizes a replacement key or database.
// Before arm, an interrupted document/canary write may complete on authenticated
// retry. Cold discover only returns confirmed-ready scopes, never createAllowed.
// No operation here deletes anything. invalidate only sets the active pointer to none (the scope, canary, key and database stay; a re-admission resumes the SAME scope).
//
// UNVERIFIED: real file semantics on a device (see AndroidWorkspaceAdmissionStore), and rollback of the private directory by someone who can replace app files.

/** Staged-record creation grant phase kept in the ledger. NOT_PERMITTED: never granted (also: no ledger). ALLOWED: granted by a fresh admission, nothing created. RESERVED: creation began. COMPLETE: record and authenticated inventory created and read back; never recreated. */
enum class StagedInitPhase { NOT_PERMITTED, ALLOWED, RESERVED, COMPLETE }

enum class AdmissionError {
    INVALID_INPUT, UNAVAILABLE, DISABLED, EPOCH_MISMATCH, INSTALL_MISSING, INSTALL_CHANGED, OWNER_CONFLICT, NOT_ADMITTED, CORRUPT, AMBIGUOUS, LEDGER_FULL,
    /** A captured retirement for this owner is not terminal: nothing may be admitted, confirmed or discovered until it is. */ RETIREMENT_OWED,
    /** A receipt does not match the captured intent, or arrived out of order. Nothing changed. */ RECEIPT_MISMATCH,
    /** Retirement was requested without a verified staged preflight. Unknown is not none. */ PREFLIGHT_NOT_VERIFIED,
    /** A create attempt is reserved but its key was not proven by a readback receipt: confirm is refused. */ CREATE_INCOMPLETE,
    /** The key of this scope is already complete or the scope is ready: a key is only read from now on, never created again. */ CREATE_COMPLETE,
    /** The document does not match the external digest anchor: it was rolled back, replaced or deleted. Nothing is changed or trusted. */ ROLLBACK_DETECTED,
}
/** External committed/pending digest of the whole admission document. [pending] is a digest announced before a write; [committed] is the digest of the last document known written.
 * Each call is durable when it returns and throws on any failure. The anchor must live outside the document's own storage for it to catch a rollback of that storage. */
class AnchorState(val committed: String?, val pending: String?)
interface AdmissionDigestAnchor {
    fun read(): AnchorState
    fun prepare(digest: String)
    fun commit(digest: String)
}
/** Carries only the kind. */
class AdmissionFailure(val error: AdmissionError) : Exception(error.name)

/** Durable document store. read returns null ONLY for a definite absence; any other failure throws. write is an atomic replace that is durable when it returns. */
interface AdmissionDocs {
    fun read(): String?
    fun write(text: String)
}
/** The per-install workspace canary: create-only, durable. Backed by InstallIdFile on a device, so the same create-only machinery is reused. */
typealias AdmissionCanary = InstallIdStore

data class WorkspaceScope(val owner: String, val install: String, val epoch: Long, val namespace: String, val path: String)
sealed class DiscoverResult {
    data class Ready(val scope: WorkspaceScope) : DiscoverResult()
    object Absent : DiscoverResult()
    data class Unavailable(val reason: AdmissionError) : DiscoverResult()
}
data class Admitted(val scope: WorkspaceScope, val createAllowed: Boolean)
/** The persisted, exact initial-create attempt of one scope. The id is derived from the scope key and epoch, so a retry after any crash names the same attempt. */
class CreateAttempt(val id: String, val scope: WorkspaceScope)
enum class CreatePhase { NONE, RESERVED, KEY_COMPLETE }
fun createAttemptId(scopeKey: String, epoch: Long): String {
    val d = MessageDigest.getInstance("SHA-256")
    fun field(s: String) { val b = s.toByteArray(Charsets.UTF_8); d.update(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte())); d.update(b) }
    field("otpanda.workspace.create.v1"); field(scopeKey); field(epoch.toString())
    return hex(d.digest())
}
/** Built by the native adapter only AFTER it read the key back for exactly this attempt. A value, not proof by itself: public constructor, identity checked by the ledger. */
class KeyReadbackReceipt(val attemptId: String, val owner: String, val install: String, val epoch: Long, val namespace: String)

private const val DOC_HEADER = "otpanda-workspace-admission-v1"
private const val DOC_HEADER_V2 = "otpanda-workspace-admission-v2" // written only once a scope is retired or an intent exists; v1 documents stay v1 until then
private const val MAX_SCOPES = 32
private const val MAX_INTENTS = MAX_SCOPES // an intent names a distinct scope, so capture never needs capacity beyond the scope row that already exists
private val hex64 = Regex("[0-9a-f]{64}")
private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
private fun b64(s: String) = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(s.toByteArray(Charsets.UTF_8))
private fun unb64(s: String) = String(java.util.Base64.getUrlDecoder().decode(s), Charsets.UTF_8)

/** Stable, hash-only scope key: SHA-256 over length-prefixed install and owner. The namespace (<= 64 chars, [A-Za-z0-9_-]) and the file name derive from it. */
fun workspaceScopeKey(owner: String, install: String): String {
    val d = MessageDigest.getInstance("SHA-256")
    fun field(s: String) { val b = s.toByteArray(Charsets.UTF_8); d.update(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte())); d.update(b) }
    field("otpanda.workspace.scope.v1"); field(install); field(owner)
    return hex(d.digest())
}
/** Epoch-specific key for a scope allocated after a retirement. Never equal to the v1 key, so an old namespace and path are never reused. */
fun workspaceScopeKeyV2(owner: String, install: String, epoch: Long): String {
    val d = MessageDigest.getInstance("SHA-256")
    fun field(s: String) { val b = s.toByteArray(Charsets.UTF_8); d.update(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte())); d.update(b) }
    field("otpanda.workspace.scope.v2"); field(install); field(owner); field(epoch.toString())
    return hex(d.digest())
}
fun workspaceNamespace(scopeKey: String) = "ws-" + scopeKey.substring(0, 48) // 51 chars

/** Persisted initial-create attempt phase. NONE: no attempt reserved (a legacy armed scope stays here and keeps the old admit/confirm flow). RESERVED: exact attempt identity
 * persisted before any effect. KEY_COMPLETE: the key was read back for that attempt; from then on it is only ever read. */
internal const val CREATE_NONE = 0; internal const val CREATE_RESERVED = 1; internal const val CREATE_KEY_COMPLETE = 2
/** Durable staged-record creation grant per owner+install, kept in the ledger so it survives deletion of the staged doc. ALLOWED is written ONLY by admit() when it creates the first scope for
 * this owner+install; there is no other way to obtain it, and no caller asserts it. */
/** [docCommitted]/[docPending]: SHA-256 (hex) of the staged vault document last known written / announced before a write ("absent" for a deleted document). Part of the ledger, whose own
 * document is covered by the external digest anchor, so a rollback of the staged document to an older valid copy no longer matches. null/null: a pre-anchor grant, adopted once. */
internal class StagedGrant(val owner: String, val install: String, var phase: StagedInitPhase, var docCommitted: String? = null, var docPending: String? = null)
internal class LedgerScope(val key: String, val owner: String, val install: String, val epoch: Long, var ready: Boolean, var armed: Boolean = ready, var retired: Boolean = false, var create: Int = CREATE_NONE)

/** Monotonic local retirement steps. Remote logout is not tracked here: it needs the exact old credential identity, which this ledger does not hold. */
enum class RetireStep { CAPTURED, PREFLIGHT_COMMITTED, CUSTODY_PURGED, SYNC_KEY_ABSENT, WORKSPACE_KEY_ABSENT, FILES_CLEANED, RETIRED }
internal class LedgerIntent(val id: String, val owner: String, val install: String, val oldKey: String, val oldEpoch: Long, var step: RetireStep, var effectiveEpoch: Long) {
    val open get() = step != RetireStep.RETIRED
}
internal fun intentId(owner: String, install: String, oldKey: String, oldEpoch: Long): String {
    val d = MessageDigest.getInstance("SHA-256")
    for (f in listOf("otpanda.workspace.retire.v1", install, owner, oldKey, oldEpoch.toString())) { val b = f.toByteArray(Charsets.UTF_8); d.update(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte())); d.update(b) }
    return hex(d.digest())
}

internal class AdmissionDoc(val canary: String, val scopes: MutableList<LedgerScope>, var active: String?, val intents: MutableList<LedgerIntent> = mutableListOf(), val staged: MutableList<StagedGrant> = mutableListOf()) {
    fun encode(): String = buildString {
        val v2 = intents.isNotEmpty() || staged.isNotEmpty() || scopes.any { it.retired || it.create != CREATE_NONE }
        append(if (v2) DOC_HEADER_V2 else DOC_HEADER).append('\n').append("canary ").append(canary).append('\n').append("active ").append(active ?: "none").append('\n')
        for (s in scopes) append("scope ").append(s.key).append(' ').append(b64(s.owner)).append(' ').append(s.install).append(' ').append(s.epoch).append(' ').append(if (s.retired) "retired" else if (s.ready) "ready" else if (s.create == CREATE_KEY_COMPLETE) "keycomplete" else if (s.create == CREATE_RESERVED) "reserved" else if (s.armed) "armed" else "pending").append('\n')
        for (g in staged) { append("staged ").append(b64(g.owner)).append(' ').append(g.install).append(' ').append(g.phase.name.lowercase())
            if (g.docCommitted != null || g.docPending != null) append(' ').append(g.docCommitted ?: "-").append(' ').append(g.docPending ?: "-")
            append('\n') }
        for (i in intents) append("intent ").append(i.id).append(' ').append(b64(i.owner)).append(' ').append(i.install).append(' ').append(i.oldKey).append(' ').append(i.oldEpoch).append(' ').append(i.step.name.lowercase()).append(' ').append(i.effectiveEpoch).append('\n')
    }
    companion object {
        fun decode(text: String): AdmissionDoc {
            val lines = text.split('\n').let { if (it.isNotEmpty() && it.last().isEmpty()) it.dropLast(1) else it }
            if (lines.size < 3 || (lines[0] != DOC_HEADER && lines[0] != DOC_HEADER_V2)) throw AdmissionFailure(AdmissionError.CORRUPT)
            val v2 = lines[0] == DOC_HEADER_V2
            if (!lines[1].startsWith("canary ") || !lines[2].startsWith("active ")) throw AdmissionFailure(AdmissionError.CORRUPT)
            val canary = lines[1].removePrefix("canary "); val activeText = lines[2].removePrefix("active ")
            if (!validInstallId(canary)) throw AdmissionFailure(AdmissionError.CORRUPT)
            val scopes = ArrayList<LedgerScope>(); val intents = ArrayList<LedgerIntent>(); val staged = ArrayList<StagedGrant>()
            try {
                val states = if (v2) setOf("ready", "armed", "pending", "retired", "reserved", "keycomplete") else setOf("ready", "armed", "pending")
                for (l in lines.drop(3)) {
                    val p = l.split(' ')
                    if (p[0] == "staged") {
                        if (!v2 || intents.isNotEmpty() || (p.size != 4 && p.size != 6) || !validInstallId(p[2]) || staged.size >= MAX_SCOPES) throw AdmissionFailure(AdmissionError.CORRUPT)
                        val owner = unb64(p[1]); val ph = StagedInitPhase.values().firstOrNull { it.name.lowercase() == p[3] && it != StagedInitPhase.NOT_PERMITTED } ?: throw AdmissionFailure(AdmissionError.CORRUPT)
                        if (!validCustodyId(owner) || staged.any { it.owner == owner && it.install == p[2] }) throw AdmissionFailure(AdmissionError.CORRUPT)
                        val dg = { t: String -> if (t == "-") null else if (t == "absent" || hex64.matches(t)) t else throw AdmissionFailure(AdmissionError.CORRUPT) }
                        staged.add(if (p.size == 6) StagedGrant(owner, p[2], ph, dg(p[4]), dg(p[5])) else StagedGrant(owner, p[2], ph)); continue
                    }
                    if (p[0] == "intent") {
                        if (!v2 || intents.size >= MAX_INTENTS || p.size != 8 || !hex64.matches(p[1]) || !validInstallId(p[3]) || !hex64.matches(p[4])) throw AdmissionFailure(AdmissionError.CORRUPT)
                        val owner = unb64(p[2]); val oldEpoch = p[5].toLong(); val eff = p[7].toLong()
                        val step = RetireStep.values().firstOrNull { it.name.lowercase() == p[6] } ?: throw AdmissionFailure(AdmissionError.CORRUPT)
                        if (!validCustodyId(owner) || oldEpoch < 0 || oldEpoch >= CUSTODY_MAX_SAFE_INT) throw AdmissionFailure(AdmissionError.CORRUPT)
                        if (step >= RetireStep.CUSTODY_PURGED) { if (eff <= oldEpoch || eff >= CUSTODY_MAX_SAFE_INT) throw AdmissionFailure(AdmissionError.CORRUPT) } else if (eff != -1L) throw AdmissionFailure(AdmissionError.CORRUPT)
                        if (intentId(owner, p[3], p[4], oldEpoch) != p[1] || intents.any { it.id == p[1] }) throw AdmissionFailure(AdmissionError.CORRUPT)
                        intents.add(LedgerIntent(p[1], owner, p[3], p[4], oldEpoch, step, eff))
                        continue
                    }
                    if (intents.isNotEmpty() || staged.isNotEmpty()) throw AdmissionFailure(AdmissionError.CORRUPT) // scopes precede grants and intents
                    if (p.size != 6 || p[0] != "scope" || !hex64.matches(p[1]) || !validInstallId(p[3])) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val owner = unb64(p[2]); val epoch = p[4].toLong()
                    if (!validCustodyId(owner) || epoch < 0 || epoch >= CUSTODY_MAX_SAFE_INT || p[5] !in states) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val keyOk = p[1] == workspaceScopeKey(owner, p[3]) || (v2 && p[1] == workspaceScopeKeyV2(owner, p[3], epoch))
                    if (!keyOk || scopes.any { it.key == p[1] }) throw AdmissionFailure(AdmissionError.CORRUPT)
                    scopes.add(LedgerScope(p[1], owner, p[3], epoch, p[5] == "ready", p[5] != "pending", p[5] == "retired", when (p[5]) { "reserved" -> CREATE_RESERVED; "keycomplete" -> CREATE_KEY_COMPLETE; else -> CREATE_NONE }))
                }
            } catch (e: AdmissionFailure) { throw e } catch (_: Exception) { throw AdmissionFailure(AdmissionError.CORRUPT) }
            val active = if (activeText == "none") null else activeText
            if (active != null && scopes.none { it.key == active && !it.retired }) throw AdmissionFailure(AdmissionError.CORRUPT)
            if (scopes.size > MAX_SCOPES) throw AdmissionFailure(AdmissionError.CORRUPT)
            // At most one live scope per owner and install; retired scopes are terminal.
            if (scopes.filter { !it.retired }.groupBy { it.owner to it.install }.any { it.value.size > 1 }) throw AdmissionFailure(AdmissionError.CORRUPT)
            // An intent names an existing scope of the same identity and epoch; scope retired <=> its intent is RETIRED; one open intent per identity.
            for (i in intents) {
                val sc = scopes.firstOrNull { it.key == i.oldKey } ?: throw AdmissionFailure(AdmissionError.CORRUPT)
                if (sc.owner != i.owner || sc.install != i.install || sc.epoch != i.oldEpoch || sc.retired != (i.step == RetireStep.RETIRED)) throw AdmissionFailure(AdmissionError.CORRUPT)
            }
            if (scopes.any { it.retired && intents.none { i -> i.oldKey == it.key } }) throw AdmissionFailure(AdmissionError.CORRUPT)
            if (intents.filter { it.open }.groupBy { it.owner to it.install }.any { it.value.size > 1 }) throw AdmissionFailure(AdmissionError.CORRUPT)
            // Retirement of a scope that was active is never left active.
            for (i in intents) if (i.open && active == i.oldKey) throw AdmissionFailure(AdmissionError.CORRUPT)
            if (staged.any { g -> scopes.none { it.owner == g.owner && it.install == g.install } }) throw AdmissionFailure(AdmissionError.CORRUPT) // a grant needs a scope of the same identity
            return AdmissionDoc(canary, scopes, active, intents, staged)
        }
    }
}

class WorkspaceAdmissionCore(
    private val docs: AdmissionDocs,
    private val canary: AdmissionCanary,
    private val installIds: InstallIdStore,
    /** Owner custody state (epoch, enabled). Throws CustodyFailure when unreadable. */
    private val ownerState: (String) -> CustodyOwnerState,
    /** Native-owned database path for a scope key (noBackup, private). Dart never supplies it. */
    private val pathFor: (String) -> String,
    private val randomCanaryId: () -> String,
    /** Creates the private database directory and confirms it durable. Throws on failure. Called by admit only, before it returns a scope. */
    private val prepareStorage: () -> Unit = {},
    /** Optional external per-save digest anchor. Without it a rollback of the whole document to an older valid one is NOT detected. */
    private val digestAnchor: AdmissionDigestAnchor? = null,
) {
    private val lock = Any()
    private fun fail(e: AdmissionError): Nothing = throw AdmissionFailure(e)
    private fun scope(s: LedgerScope) = WorkspaceScope(s.owner, s.install, s.epoch, workspaceNamespace(s.key), pathFor(s.key))

    private fun digestOf(t: String) = hex(MessageDigest.getInstance("SHA-256").digest(t.toByteArray(Charsets.UTF_8)))
    private fun loadDoc(): AdmissionDoc? = try {
        val text = docs.read()
        val a = digestAnchor
        if (a != null) {
            val st = a.read()
            if (text == null) { if (st.committed != null) fail(AdmissionError.ROLLBACK_DETECTED) }
            else {
                val dg = digestOf(text)
                when {
                    dg == st.committed -> {}
                    dg == st.pending -> a.commit(dg) // crash after the write, before the commit: the write is the newest state
                    st.committed == null && st.pending == null && !text.lines().any { it.startsWith("staged ") } -> { a.prepare(dg); a.commit(dg) } // pre-anchor document without grants: adopted once
                    else -> fail(AdmissionError.ROLLBACK_DETECTED)
                }
            }
        }
        text?.let { AdmissionDoc.decode(it) }
    } catch (e: AdmissionFailure) { throw e } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun saveDoc(d: AdmissionDoc) {
        try {
            val t = d.encode(); val a = digestAnchor; val dg = digestOf(t)
            a?.prepare(dg); docs.write(t); a?.commit(dg)
        } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    }
    private fun readCanary(): String? = try { canary.read() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun install(): String = try { installIds.read() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) } ?: fail(AdmissionError.INSTALL_MISSING)
    private fun custody(owner: String): CustodyOwnerState = try { ownerState(owner) } catch (_: CustodyFailure) { fail(AdmissionError.UNAVAILABLE) } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun prepare() { try { prepareStorage() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) } }
    private fun checkInput(owner: String, epoch: Long) { if (!validCustodyId(owner) || epoch < 0 || epoch >= CUSTODY_MAX_SAFE_INT) fail(AdmissionError.INVALID_INPUT) }
    private fun custodyOk(owner: String, epoch: Long) { val c = custody(owner); if (!c.enabled) fail(AdmissionError.DISABLED); if (c.epoch != epoch) fail(AdmissionError.EPOCH_MISMATCH) }

    /** The canary must exist and equal the document's id. A pending-only history (no scope was ever ready) may complete a missing canary from the document: nothing was bootstrapped yet,
     * or Dart will fail closed on an existing database it cannot open. Otherwise a missing or different canary is ambiguous. [mayComplete] is false for read-only calls. */
    private fun checkCanary(d: AdmissionDoc, mayComplete: Boolean) {
        val c = readCanary()
        when {
            c == d.canary -> {}
            c == null && mayComplete && d.scopes.none { it.armed } -> {
                val r = try { canary.createIfAbsent(d.canary) } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
                if (r.first != d.canary) fail(AdmissionError.AMBIGUOUS)
            }
            else -> fail(AdmissionError.AMBIGUOUS)
        }
    }

    /** Cold discovery: no mutation, no creation, no session. Ready only for the one ACTIVE, confirmed scope whose owner is not opted out and whose epoch and install still match. */
    fun discover(): DiscoverResult = synchronized(lock) {
        try {
            val d = loadDoc()
            if (d == null) {
                return if (readCanary() == null) DiscoverResult.Absent else DiscoverResult.Unavailable(AdmissionError.AMBIGUOUS) // a canary without a document is never "fresh"
            }
            checkCanary(d, false)
            if (d.intents.any { it.open }) return DiscoverResult.Unavailable(AdmissionError.RETIREMENT_OWED) // an interrupted retirement is resumed before anything is shown
            val key = d.active ?: return DiscoverResult.Absent
            val s = d.scopes.first { it.key == key }
            if (!s.ready) return DiscoverResult.Unavailable(AdmissionError.NOT_ADMITTED) // bootstrap never confirmed: no cache can be trusted, retry needs an authenticated admit
            if (install() != s.install) fail(AdmissionError.INSTALL_CHANGED)
            custodyOk(s.owner, s.epoch)
            DiscoverResult.Ready(scope(s))
        } catch (e: AdmissionFailure) { DiscoverResult.Unavailable(e.error) }
    }

    /** Explicit admission after Dart authenticated the owner. createAllowed is true in exactly one reply per scope (the call that durably arms it); every later admit of that scope is open-existing-and-confirm only. Native re-checks custody (enabled, same epoch) and the install id. Returns the scope and whether this call may create. */
    fun admit(owner: String, epoch: Long): Admitted = synchronized(lock) {
        checkInput(owner, epoch)
        loadDoc()?.let { d0 -> if (d0.intents.any { it.open && it.owner == owner }) fail(AdmissionError.RETIREMENT_OWED) }
        custodyOk(owner, epoch)
        val inst = install()
        val key = workspaceScopeKey(owner, inst)
        val existing = loadDoc()
        if (existing == null) {
            if (readCanary() != null) fail(AdmissionError.AMBIGUOUS) // canary without a document: never infer a fresh install
            val s = LedgerScope(key, owner, inst, epoch, false)
            val d = AdmissionDoc(randomCanaryId().also { if (!validInstallId(it)) fail(AdmissionError.UNAVAILABLE) }, mutableListOf(s), key)
            d.staged.add(StagedGrant(owner, inst, StagedInitPhase.ALLOWED)) // first ever admission of this owner+install: the only place a creation grant is issued
            saveDoc(d)                      // 1: durable pending scope, active
            checkCanary(d, true)            // 2: create-only canary with the document's id
            s.armed = true; saveDoc(d)      // 2b: durable mark that the canary existed; from here a missing canary is ambiguous, never completed
            prepare()
            return Admitted(scope(s), true)
        }
        checkCanary(existing, true)
        if (existing.intents.any { it.open && it.owner == owner }) fail(AdmissionError.RETIREMENT_OWED)
        val live = existing.scopes.firstOrNull { it.owner == owner && it.install == inst && !it.retired }
        val wasUnarmed = live?.let { !it.armed } ?: false // no reply was ever issued for it: crash between document write and canary
        if (existing.scopes.any { !it.armed }) { existing.scopes.forEach { it.armed = true }; saveDoc(existing) } // canary verified present with the document id
        if (existing.scopes.any { it.install != inst }) fail(AdmissionError.INSTALL_CHANGED)
        val inUse = existing.active?.let { a -> existing.scopes.first { it.key == a } }
        if (inUse != null && inUse.owner != owner) fail(AdmissionError.OWNER_CONFLICT) // another owner is active; it must be invalidated (logout/opt-out) first
        val known = live
        if (known != null) {
            val key = known.key
            if (known.epoch != epoch) fail(AdmissionError.EPOCH_MISMATCH) // an epoch rise needs a policy decision (new scope or purge) that is not invented here
            if (existing.active != key) { existing.active = key; saveDoc(existing) }
            prepare()
            return Admitted(scope(known), wasUnarmed) // create permission is issued exactly once per scope (the arming call); an armed pending scope is open-existing-and-confirm only
        }
        if (existing.scopes.size >= MAX_SCOPES) fail(AdmissionError.LEDGER_FULL)
        // No live scope. When this owner and install were retired before, the new scope is allocated under an epoch-specific key (never the old namespace or path), and only at an epoch past every completed retirement.
        val retiredBefore = existing.scopes.any { it.owner == owner && it.install == inst }
        val newKey = if (!retiredBefore) key else workspaceScopeKeyV2(owner, inst, epoch)
        if (retiredBefore) {
            val floor = existing.intents.filter { it.owner == owner && it.install == inst && it.step == RetireStep.RETIRED }.maxOfOrNull { it.effectiveEpoch } ?: fail(AdmissionError.CORRUPT)
            if (epoch < floor) fail(AdmissionError.EPOCH_MISMATCH)
            if (existing.scopes.any { it.key == newKey }) fail(AdmissionError.AMBIGUOUS)
        }
        val s = LedgerScope(newKey, owner, inst, epoch, false, true)
        if (!retiredBefore && existing.staged.none { it.owner == owner && it.install == inst }) existing.staged.add(StagedGrant(owner, inst, StagedInitPhase.ALLOWED))
        existing.scopes.add(s); existing.active = newKey
        saveDoc(existing)
        prepare()
        return Admitted(scope(s), true)
    }

    /** After Dart's SQLCipher bootstrap succeeded for the admitted scope: pending -> ready. Idempotent. Re-checks custody and install. */
    fun confirm(owner: String, epoch: Long): WorkspaceScope = synchronized(lock) {
        checkInput(owner, epoch)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        if (d.intents.any { it.open && it.owner == owner }) fail(AdmissionError.RETIREMENT_OWED)
        custodyOk(owner, epoch)
        val inst = install()
        val s = d.scopes.firstOrNull { it.owner == owner && it.install == inst && !it.retired && it.epoch == epoch } ?: fail(AdmissionError.NOT_ADMITTED)
        val key = s.key
        if (d.active != key) fail(AdmissionError.NOT_ADMITTED)
        if (s.create == CREATE_RESERVED) fail(AdmissionError.CREATE_INCOMPLETE)
        if (!s.ready) { s.ready = true; s.create = CREATE_NONE; saveDoc(d) }
        scope(s)
    }

    /** Native selected-scope read for wrapping recovery, including armed
     * bootstrap. Does not grant DB creation or change admission state. */
    fun selectedScope(owner: String): WorkspaceScope = synchronized(lock) {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val s = d.scopes.firstOrNull { it.key == d.active && it.owner == owner && !it.retired && it.armed } ?: fail(AdmissionError.NOT_ADMITTED)
        if (d.intents.any { it.open && it.owner == owner }) fail(AdmissionError.RETIREMENT_OWED)
        if (install() != s.install) fail(AdmissionError.INSTALL_CHANGED)
        custodyOk(owner, s.epoch)
        scope(s)
    }

    private fun liveByNamespace(d: AdmissionDoc, owner: String, namespace: String): LedgerScope {
        val s = d.scopes.firstOrNull { workspaceNamespace(it.key) == namespace } ?: fail(AdmissionError.NOT_ADMITTED)
        if (s.retired || s.owner != owner) fail(AdmissionError.NOT_ADMITTED)
        if (d.intents.any { it.open && it.owner == s.owner }) fail(AdmissionError.RETIREMENT_OWED)
        return s
    }

    /** Native-only. Reserves, durably and BEFORE any effect, the one initial-create attempt of the live scope [owner] / [namespace] (the namespace is native-derived; the owner comes from
     * the native lifecycle selection, never from Dart). Idempotent: every later call, after any crash, returns the same attempt while the owner is still the active, enabled custody owner at
     * the scope's epoch on the same install with no retirement open. Refused with CREATE_COMPLETE once the key is complete or the scope is ready: a missing key is then never recreated.
     * It does not say the key is absent. CONTRACT for the caller, which this ledger cannot check: under the shared lifecycle lane it first READS the namespace; an existing blob is
     * recovered (read back, then [markKeyComplete]), never replaced; only a definite absent blob, an exact absent alias AND a qualified absence of the scope's database and sidecars may
     * lead to a fresh create-only on the SAME namespace; any uncertainty creates nothing. A scope armed by an older ledger can also be reserved, so a key or database the old flow may
     * have created is covered by the same read-first rule. */
    fun reserveCreate(owner: String, namespace: String): CreateAttempt = synchronized(lock) {
        if (!validCustodyId(owner) || !Regex("ws-[0-9a-f]{48}").matches(namespace)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val s = liveByNamespace(d, owner, namespace)
        if (d.active != s.key) fail(AdmissionError.NOT_ADMITTED)
        custodyOk(s.owner, s.epoch)
        if (install() != s.install) fail(AdmissionError.INSTALL_CHANGED)
        if (s.ready || s.create == CREATE_KEY_COMPLETE) fail(AdmissionError.CREATE_COMPLETE)
        if (!s.armed) fail(AdmissionError.NOT_ADMITTED)
        if (s.create == CREATE_NONE) { s.create = CREATE_RESERVED; saveDoc(d) }
        CreateAttempt(createAttemptId(s.key, s.epoch), scope(s))
    }

    /** Read-only phase of the scope, for recovery. Never changes anything. */
    fun createPhase(owner: String, namespace: String): CreatePhase = synchronized(lock) {
        if (!validCustodyId(owner) || !Regex("ws-[0-9a-f]{48}").matches(namespace)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        val s = liveByNamespace(d, owner, namespace)
        if (s.ready || s.create == CREATE_KEY_COMPLETE) CreatePhase.KEY_COMPLETE else if (s.create == CREATE_RESERVED) CreatePhase.RESERVED else CreatePhase.NONE
    }

    /** Records that the key of exactly this reserved attempt was read back. Idempotent after completion. The receipt must carry the derived attempt id, owner, install, epoch and
     * namespace of the live scope. Refused (RECEIPT_MISMATCH) for any other attempt or an unreserved scope. After this the scope may be confirmed; the key is never created again. */
    fun markKeyComplete(r: KeyReadbackReceipt): CreateAttempt = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val s = liveByNamespace(d, r.owner, r.namespace)
        if (r.attemptId != createAttemptId(s.key, s.epoch) || r.install != s.install || r.epoch != s.epoch) fail(AdmissionError.RECEIPT_MISMATCH)
        if (s.ready || s.create == CREATE_KEY_COMPLETE) return@synchronized CreateAttempt(r.attemptId, scope(s))
        if (s.create != CREATE_RESERVED) fail(AdmissionError.RECEIPT_MISMATCH)
        s.create = CREATE_KEY_COMPLETE; saveDoc(d)
        CreateAttempt(r.attemptId, scope(s))
    }

    /** Read-only. NOT_PERMITTED when the ledger never granted creation for this owner+install, or no ledger exists. Unreadable or corrupt ledger throws. */
    fun stagedInitPhase(owner: String, install: String): StagedInitPhase = synchronized(lock) {
        if (!validCustodyId(owner) || !validInstallId(install)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return@synchronized StagedInitPhase.NOT_PERMITTED
        checkCanary(d, false)
        d.staged.firstOrNull { it.owner == owner && it.install == install }?.phase ?: StagedInitPhase.NOT_PERMITTED
    }

    /** Read-only: the staged document digests the ledger holds for this owner+install (committed, pending). Both null for no grant or a pre-anchor grant. */
    fun stagedDocState(owner: String, install: String): Pair<String?, String?> = synchronized(lock) {
        if (!validCustodyId(owner) || !validInstallId(install)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return@synchronized null to null
        checkCanary(d, false)
        d.staged.firstOrNull { it.owner == owner && it.install == install }?.let { it.docCommitted to it.docPending } ?: (null to null)
    }
    private fun docDigestOk(t: String) = t == "absent" || hex64.matches(t)
    /** Announces the digest of the staged document about to be written (durable before the write). Needs an existing grant. */
    fun prepareStagedDoc(owner: String, install: String, digest: String) = synchronized(lock) {
        if (!docDigestOk(digest)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val g = d.staged.firstOrNull { it.owner == owner && it.install == install } ?: fail(AdmissionError.NOT_ADMITTED)
        if (g.docPending != digest) { g.docPending = digest; saveDoc(d) }
    }
    /** Marks [digest] as the committed staged document. Idempotent. Refused unless it equals the announced pending digest or the already committed one. */
    fun commitStagedDoc(owner: String, install: String, digest: String) = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val g = d.staged.firstOrNull { it.owner == owner && it.install == install } ?: fail(AdmissionError.NOT_ADMITTED)
        if (g.docCommitted == digest && g.docPending == null) return@synchronized
        if (g.docPending != digest && g.docCommitted != digest) fail(AdmissionError.RECEIPT_MISMATCH)
        g.docCommitted = digest; g.docPending = null; saveDoc(d)
    }

    /** Every owner+install whose creation grant is RESERVED (creation began, completion not recorded). Read-only; for startup recovery before any channel opens. */
    fun reservedStagedInits(): List<Pair<String, String>> = synchronized(lock) {
        val d = loadDoc() ?: return@synchronized emptyList()
        checkCanary(d, false)
        d.staged.filter { it.phase == StagedInitPhase.RESERVED }.map { it.owner to it.install }
    }

    /** ALLOWED -> RESERVED. Needs the live scope of this owner+install, active, on the current install, with no retirement open. COMPLETE is refused (never recreated). */
    fun reserveStagedInit(owner: String, install: String) = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val g = d.staged.firstOrNull { it.owner == owner && it.install == install } ?: fail(AdmissionError.NOT_ADMITTED)
        val live = d.scopes.firstOrNull { it.owner == owner && it.install == install && !it.retired } ?: fail(AdmissionError.NOT_ADMITTED)
        if (d.active != live.key || install() != install) fail(AdmissionError.NOT_ADMITTED)
        if (d.intents.any { it.open && it.owner == owner }) fail(AdmissionError.RETIREMENT_OWED)
        when (g.phase) {
            StagedInitPhase.ALLOWED -> { g.phase = StagedInitPhase.RESERVED; saveDoc(d) }
            StagedInitPhase.RESERVED -> {}
            else -> fail(AdmissionError.CREATE_COMPLETE)
        }
    }

    /** RESERVED -> COMPLETE. The caller is the vault, after it created the key and the record and read the record back with its authenticated inventory. Idempotent. */
    fun completeStagedInit(owner: String, install: String) = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val g = d.staged.firstOrNull { it.owner == owner && it.install == install } ?: fail(AdmissionError.NOT_ADMITTED)
        when (g.phase) {
            StagedInitPhase.RESERVED -> { g.phase = StagedInitPhase.COMPLETE; saveDoc(d) }
            StagedInitPhase.COMPLETE -> {}
            else -> fail(AdmissionError.RECEIPT_MISMATCH)
        }
    }

    /** Logout, opt-out or owner switch: durably removes ONLY the cold selection when [owner] is the active one. Never touches the scope, canary, key or database. True when it changed. */
    fun invalidate(owner: String): Boolean = synchronized(lock) {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return false
        val a = d.active?.let { k -> d.scopes.first { it.key == k } } ?: return false
        if (a.owner != owner) return false
        d.active = null
        saveDoc(d)
        true
    }

    // ---- Retirement ledger. Pure bookkeeping: nothing here deletes a key, a file or custody. Every step needs a typed receipt that names the exact captured identity. ----

    private fun view(d: AdmissionDoc, i: LedgerIntent) = RetirementIntent(i.id, i.owner, i.install, d.scopes.first { it.key == i.oldKey }.let { scope(it) }, i.oldEpoch, i.step, i.effectiveEpoch)

    /** The open (non-terminal) retirement for [owner], read-only, or null. Unreadable or corrupt state throws: it is never "none". */
    fun openRetirement(owner: String): RetirementIntent? = synchronized(lock) {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return null
        d.intents.firstOrNull { it.open && it.owner == owner }?.let { view(d, it) }
    }

    /** Native recovery only: exact immutable terminal receipt, never infer from no open intent. */
    fun completedRetirement(id:String):RetirementIntent? = synchronized(lock) {
        val d=loadDoc()?:return null
        checkCanary(d,false)
        d.intents.firstOrNull{it.id==id&&it.step==RetireStep.RETIRED}?.let{view(d,it)}
    }

    /** Captures the exact old scope and epoch as one canonical intent and removes the cold selection in the same durable write. The denial persists whatever the staged preflight says: it is deny-first and destroys nothing.
     * A repeated capture returns the same open intent (no new epoch, no second intent). Destructive steps need a separately committed preflight, see [commitPreflight]. Returns null when the ledger holds no live scope for
     * [owner] (nothing of this ledger to retire; custody-only sign-out is the caller's own intent). An intent adds no scope row, so capture never fails for capacity. */
    fun captureRetirement(owner: String): RetirementIntent? = synchronized(lock) {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: run { if (readCanary() != null) fail(AdmissionError.AMBIGUOUS); return null }
        checkCanary(d, false)
        val inst = install()
        if (d.scopes.any { it.install != inst }) fail(AdmissionError.INSTALL_CHANGED)
        d.intents.firstOrNull { it.open && it.owner == owner }?.let { return view(d, it) }
        val s = d.scopes.firstOrNull { it.owner == owner && it.install == inst && !it.retired } ?: return null
        if (d.intents.size >= MAX_INTENTS) fail(AdmissionError.LEDGER_FULL) // unreachable while every intent has its own scope; kept as a bound
        val i = LedgerIntent(intentId(owner, inst, s.key, s.epoch), owner, inst, s.key, s.epoch, RetireStep.CAPTURED, -1)
        if (d.intents.any { it.id == i.id }) fail(AdmissionError.CORRUPT)
        d.intents.add(i)
        if (d.active == s.key) d.active = null
        saveDoc(d)
        view(d, i)
    }

    /** Commits the staged preflight for exactly this intent. Only NONE_VERIFIED advances; any other verdict changes nothing and the intent stays captured and denied. Unknown is not none. */
    fun commitPreflight(id: String, r: StagedPreflightReceipt): RetirementIntent = advance(id, RetireStep.PREFLIGHT_COMMITTED, { i ->
        if (r.intentId != id || r.owner != i.owner || r.install != i.install || r.oldEpoch != i.oldEpoch) fail(AdmissionError.RECEIPT_MISMATCH)
        if (r.verdict != StagedPreflightVerdict.NONE_VERIFIED && i.step < RetireStep.PREFLIGHT_COMMITTED) fail(AdmissionError.PREFLIGHT_NOT_VERIFIED)
    }) { _, i -> i.step = RetireStep.PREFLIGHT_COMMITTED }

    private fun advance(id: String, target: RetireStep, check: (LedgerIntent) -> Unit, apply: (AdmissionDoc, LedgerIntent) -> Unit): RetirementIntent = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        val i = d.intents.firstOrNull { it.id == id } ?: fail(AdmissionError.NOT_ADMITTED)
        check(i)
        if (i.step >= target) return view(d, i) // replay of a recorded step (same receipt identity was verified above)
        if (target.ordinal != i.step.ordinal + 1) fail(AdmissionError.RECEIPT_MISMATCH) // no skipping, no reordering
        apply(d, i)
        saveDoc(d)
        view(d, i)
    }

    fun recordCustodyPurge(id: String, r: CustodyPurgeReceipt): RetirementIntent {
        return advance(id, RetireStep.CUSTODY_PURGED, { i ->
            if (r.intentId != id || r.owner != i.owner || r.capturedEpoch != i.oldEpoch || r.effectiveEpoch <= i.oldEpoch || r.effectiveEpoch >= CUSTODY_MAX_SAFE_INT) fail(AdmissionError.RECEIPT_MISMATCH)
            if (i.step >= RetireStep.CUSTODY_PURGED && i.effectiveEpoch != r.effectiveEpoch) fail(AdmissionError.RECEIPT_MISMATCH) // the epoch advances once
        }) { _, i -> i.step = RetireStep.CUSTODY_PURGED; i.effectiveEpoch = r.effectiveEpoch }
    }

    fun recordSyncKeyAbsent(id: String, r: SyncKeyAbsentReceipt): RetirementIntent = advance(id, RetireStep.SYNC_KEY_ABSENT, { i ->
        if (r.intentId != id || r.owner != i.owner || r.install != i.install || r.capturedEpoch != i.oldEpoch) fail(AdmissionError.RECEIPT_MISMATCH)
    }) { _, i -> i.step = RetireStep.SYNC_KEY_ABSENT }

    fun recordWorkspaceKeyAbsent(id: String, r: WorkspaceKeyAbsentReceipt): RetirementIntent = advance(id, RetireStep.WORKSPACE_KEY_ABSENT, { i ->
        if (r.intentId != id || r.owner != i.owner || r.install != i.install || r.namespace != workspaceNamespace(i.oldKey)) fail(AdmissionError.RECEIPT_MISMATCH)
    }) { _, i -> i.step = RetireStep.WORKSPACE_KEY_ABSENT }

    fun recordFilesCleaned(id: String, r: FilesCleanedReceipt): RetirementIntent = advance(id, RetireStep.FILES_CLEANED, { i ->
        if (r.intentId != id || r.path != pathFor(i.oldKey)) fail(AdmissionError.RECEIPT_MISMATCH)
    }) { _, i -> i.step = RetireStep.FILES_CLEANED }

    /** Terminal local step, one atomic document write: the old scope becomes a retired record (kept forever, never re-armed from missing files) and the intent becomes RETIRED. */
    fun completeRetirement(id: String): RetirementIntent = advance(id, RetireStep.RETIRED, { }) { d, i ->
        d.scopes.first { it.key == i.oldKey }.retired = true
        if (d.active == i.oldKey) d.active = null
        i.step = RetireStep.RETIRED
    }

}

enum class StagedPreflightVerdict { NONE_VERIFIED, NEEDS_DECISION, UNVERIFIED }
class StagedPreflightReceipt(val intentId: String, val owner: String, val install: String, val oldEpoch: Long, val verdict: StagedPreflightVerdict)
class CustodyPurgeReceipt(val intentId: String, val owner: String, val capturedEpoch: Long, val effectiveEpoch: Long)
class SyncKeyAbsentReceipt(val intentId: String, val owner: String, val install: String, val capturedEpoch: Long)
class WorkspaceKeyAbsentReceipt(val intentId: String, val owner: String, val install: String, val namespace: String)
class FilesCleanedReceipt(val intentId: String, val path: String)
class RetirementIntent(val id: String, val owner: String, val install: String, val oldScope: WorkspaceScope, val oldEpoch: Long, val step: RetireStep, val effectiveEpoch: Long)

/** Definite presence of the admission document, by file-system facts only. A FileNotFoundException from opening a file also means "exists but unreadable" (permission, directory), so it is never used as absence.
 * ABSENT only when the directory itself is definitely not there, or the directory is a real directory and neither the base file nor AtomicFile's leftovers (.bak, .new) exist. A non-directory parent, a
 * base that is not a regular file, and any check that cannot decide (unknown) are UNKNOWN or PRESENT, so the caller must read (and fail closed on any error) or fail. */
enum class DocPresence { ABSENT, PRESENT, UNKNOWN }
fun admissionDocPresence(dir: java.io.File, name: String = "admission"): DocPresence {
    val nf = arrayOf(java.nio.file.LinkOption.NOFOLLOW_LINKS)
    val d = dir.toPath()
    try {
        if (java.nio.file.Files.notExists(d, *nf)) return DocPresence.ABSENT
        if (!java.nio.file.Files.isDirectory(d, *nf)) return DocPresence.UNKNOWN
        val base = d.resolve(name)
        val others = listOf(base, d.resolve("$name.bak"), d.resolve("$name.new"))
        if (others.all { java.nio.file.Files.notExists(it, *nf) }) return DocPresence.ABSENT
        return if (java.nio.file.Files.isRegularFile(base, *nf) || others.drop(1).any { java.nio.file.Files.exists(it, *nf) }) DocPresence.PRESENT else DocPresence.UNKNOWN
    } catch (_: Exception) { return DocPresence.UNKNOWN }
}
