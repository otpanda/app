package org.otpanda.totp

import java.security.MessageDigest
import java.security.SecureRandom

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

enum class AdmissionError {
    INVALID_INPUT, UNAVAILABLE, DISABLED, EPOCH_MISMATCH, INSTALL_MISSING, INSTALL_CHANGED, OWNER_CONFLICT, NOT_ADMITTED, CORRUPT, AMBIGUOUS, LEDGER_FULL, SESSION_MISMATCH,
}
/** Carries only the kind. */
class AdmissionFailure(val error: AdmissionError) : Exception(error.name)

/** Durable document store. read returns null ONLY for a definite absence; any other failure throws. write is an atomic replace that is durable when it returns. */
interface AdmissionDocs {
    fun read(): String?
    fun write(text: String)
    /** Confirm already-visible bytes without replacing them. */
    fun confirmPublished(text: String)
    fun readSettled(): String? { throw java.io.IOException("settled admission read unsupported") }
    fun confirmSettled(text: String) { throw java.io.IOException("settled admission confirmation unsupported") }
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
private fun newLogoutIncarnation(): String = java.util.Base64.getUrlEncoder().withoutPadding()
    .encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) })

private const val DOC_HEADER = "otpanda-workspace-admission-v1"
private const val MAX_SCOPES = 32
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
fun workspaceNamespace(scopeKey: String) = "ws-" + scopeKey.substring(0, 48) // 51 chars

internal class LedgerScope(
    val key: String, val owner: String, val install: String, val epoch: Long,
    var ready: Boolean, var armed: Boolean = ready, var sessionBinding: String? = null,
    var logoutIncarnation: String? = null, var logoutDenied: Boolean = false, var logoutComplete: Boolean = false,
    var successorNamespaceToken: String? = null, var successorSession: String? = null,
) {
    val physicalKey: String get() = successorNamespaceToken?.let { successorPhysicalKey(key, it) } ?: key
}
internal data class ArchivedLogout(val key: String, val epoch: Long, val session: String, val incarnation: String, val physicalKey: String)
private fun successorPhysicalKey(key: String, fresh: String) = hex(MessageDigest.getInstance("SHA-256")
    .digest("otpanda.workspace.logout-successor.v1\n$key\n$fresh".toByteArray(Charsets.UTF_8)))
internal class AdmissionDoc(val canary: String, val scopes: MutableList<LedgerScope>, var active: String?,
    val archivedLogouts: MutableList<ArchivedLogout> = mutableListOf()) {
    fun encode(): String = buildString {
        append(DOC_HEADER).append('\n').append("canary ").append(canary).append('\n').append("active ").append(active ?: "none").append('\n')
        for (s in scopes) {
            append("scope ").append(s.key).append(' ').append(b64(s.owner)).append(' ').append(s.install).append(' ').append(s.epoch).append(' ').append(if (s.ready) "ready" else if (s.armed) "armed" else "pending")
            s.sessionBinding?.let { append(' ').append(it) }
            s.logoutIncarnation?.let { append(' ').append(it) }
            if (s.logoutDenied) append(if (s.logoutComplete) " logout-complete" else " logout-denied")
            append('\n')
            s.successorNamespaceToken?.let { append("storage ").append(s.key).append(' ').append(it).append(' ').append(s.successorSession).append('\n') }
        }
        for (r in archivedLogouts) append("retired ").append(r.key).append(' ').append(r.epoch).append(' ')
            .append(r.session).append(' ').append(r.incarnation).append(' ').append(r.physicalKey).append('\n')
    }
    companion object {
        fun decode(text: String): AdmissionDoc {
            val lines = text.split('\n').let { if (it.isNotEmpty() && it.last().isEmpty()) it.dropLast(1) else it }
            if (lines.size < 3 || lines[0] != DOC_HEADER) throw AdmissionFailure(AdmissionError.CORRUPT)
            if (!lines[1].startsWith("canary ") || !lines[2].startsWith("active ")) throw AdmissionFailure(AdmissionError.CORRUPT)
            val canary = lines[1].removePrefix("canary "); val activeText = lines[2].removePrefix("active ")
            if (!validInstallId(canary)) throw AdmissionFailure(AdmissionError.CORRUPT)
            val scopes = ArrayList<LedgerScope>()
            val archived = ArrayList<ArchivedLogout>()
            try {
                for (l in lines.drop(3)) {
                    val p = l.split(' ')
                    if (p.firstOrNull() == "storage") {
                        if (p.size != 4 || !validInstallId(p[2]) || !hex64.matches(p[3])) throw AdmissionFailure(AdmissionError.CORRUPT)
                        val row = scopes.singleOrNull { it.key == p[1] } ?: throw AdmissionFailure(AdmissionError.CORRUPT)
                        if (row.successorNamespaceToken != null) throw AdmissionFailure(AdmissionError.CORRUPT)
                        row.successorNamespaceToken = p[2]; row.successorSession = p[3]
                        continue
                    }
                    if (p.firstOrNull() == "retired") {
                        if (p.size != 6 || !hex64.matches(p[1]) || !hex64.matches(p[3]) || !validInstallId(p[4]) || !hex64.matches(p[5]))
                            throw AdmissionFailure(AdmissionError.CORRUPT)
                        val epoch = p[2].toLong()
                        if (epoch !in 0 until CUSTODY_MAX_SAFE_INT || archived.any { it.incarnation == p[4] || it.physicalKey == p[5] })
                            throw AdmissionFailure(AdmissionError.CORRUPT)
                        archived.add(ArchivedLogout(p[1], epoch, p[3], p[4], p[5]))
                        continue
                    }
                    if (p.size !in 6..9 || p[0] != "scope" || !hex64.matches(p[1]) || !validInstallId(p[3])) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val owner = unb64(p[2]); val epoch = p[4].toLong()
                    if (!validCustodyId(owner) || epoch < 0 || epoch >= CUSTODY_MAX_SAFE_INT || p[5] !in setOf("ready", "armed", "pending")) throw AdmissionFailure(AdmissionError.CORRUPT)
                    if (workspaceScopeKey(owner, p[3]) != p[1] || scopes.any { it.key == p[1] }) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val binding = p.getOrNull(6)
                    if (binding != null && (!hex64.matches(binding) || p[5] != "ready")) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val incarnation = p.getOrNull(7)
                    if (incarnation != null && (binding == null || !validInstallId(incarnation))) throw AdmissionFailure(AdmissionError.CORRUPT)
                    val denied = p.size == 9
                    if (denied && (p[8] !in setOf("logout-denied", "logout-complete") || incarnation == null || activeText == p[1])) throw AdmissionFailure(AdmissionError.CORRUPT)
                    scopes.add(LedgerScope(p[1], owner, p[3], epoch, p[5] == "ready", p[5] != "pending", binding, incarnation, denied, p.getOrNull(8) == "logout-complete"))
                }
            } catch (e: AdmissionFailure) { throw e } catch (_: Exception) { throw AdmissionFailure(AdmissionError.CORRUPT) }
            val active = if (activeText == "none") null else activeText
            if (active != null && scopes.none { it.key == active }) throw AdmissionFailure(AdmissionError.CORRUPT)
            if (scopes.size > MAX_SCOPES || archived.size > MAX_SCOPES ||
                archived.any { r -> scopes.none { it.key == r.key && it.epoch > r.epoch } } ||
                scopes.any { row -> (row.successorNamespaceToken != null) != archived.any { it.key == row.key } ||
                    archived.any { it.physicalKey == row.physicalKey } } || scopes.map { it.physicalKey }.distinct().size != scopes.size)
                throw AdmissionFailure(AdmissionError.CORRUPT)
            return AdmissionDoc(canary, scopes, active, archived)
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
    /** The current app-local renewal registration. Never a bearer or a cached inferred owner. */
    private val localDeviceId: () -> String? = { null },
    /** Read exact authored disposition only after deny-first retirement. */
    private val retiredQueue: (String, String, Long) -> String? = { _, _, _ -> null },
    private val confirmedSuccessor: (String, String, Long, Long) -> String? = { _, _, _, _ -> null },
    private val automaticPredecessor: (String, String, Long) -> String? = { _, _, _ -> null },
    private val automaticSuccessor: (String, String, Long, Long) -> String? = { _, _, _, _ -> null },
    private val settledOwnerState: (String) -> CustodyOwnerState = { throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE) },
) {
    private val lock = Any()
    private fun fail(e: AdmissionError): Nothing = throw AdmissionFailure(e)
    private fun scope(s: LedgerScope) = WorkspaceScope(s.owner, s.install, s.epoch, workspaceNamespace(s.physicalKey), pathFor(s.physicalKey))

    // Memoize only an exact, successfully forced document for this native
    // worker. A restart or a write that threw after rename must force the
    // visible target before any cold/admitted/rollover reader can trust it.
    private var confirmedText: String? = null
    private fun loadDoc(settledOnly: Boolean = false): AdmissionDoc? = try {
        val text = if (settledOnly) docs.readSettled() else docs.read()
        if (text == null) { confirmedText = null; null } else {
            val decoded = AdmissionDoc.decode(text)
            if (confirmedText != text) {
                confirmedText = null
                if (settledOnly) docs.confirmSettled(text) else docs.confirmPublished(text)
                confirmedText = text
            }
            decoded
        }
    } catch (e: AdmissionFailure) { throw e } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun saveDoc(d: AdmissionDoc) {
        val text = d.encode()
        confirmedText = null
        try { docs.write(text); confirmedText = text } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    }
    private fun readCanary(): String? = try { canary.read() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun install(): String = try { installIds.read() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) } ?: fail(AdmissionError.INSTALL_MISSING)
    private fun custody(owner: String, settledOnly: Boolean = false): CustodyOwnerState = try { if (settledOnly) settledOwnerState(owner) else ownerState(owner) } catch (_: CustodyFailure) { fail(AdmissionError.UNAVAILABLE) } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun prepare() { try { prepareStorage() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) } }
    private fun checkInput(owner: String, epoch: Long) { if (!validCustodyId(owner) || epoch < 0 || epoch >= CUSTODY_MAX_SAFE_INT) fail(AdmissionError.INVALID_INPUT) }
    private fun custodyOk(owner: String, epoch: Long, settledOnly: Boolean = false) { val c = custody(owner, settledOnly); if (!c.enabled) fail(AdmissionError.DISABLED); if (c.epoch != epoch) fail(AdmissionError.EPOCH_MISMATCH) }

    /** The canary must exist and equal the document's id. A pending-only history (no scope was ever ready) may complete a missing canary from the document: nothing was bootstrapped yet,
     * or Dart will fail closed on an existing database it cannot open. Otherwise a missing or different canary is ambiguous. [mayComplete] is false for read-only calls. */
    private fun checkCanary(d: AdmissionDoc, mayComplete: Boolean) {
        val c = readCanary()
        when {
            c == d.canary -> {}
            c == null && mayComplete && d.archivedLogouts.isEmpty() && d.scopes.none { it.armed } -> {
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
        custodyOk(owner, epoch)
        val inst = install()
        val key = workspaceScopeKey(owner, inst)
        val existing = loadDoc()
        if (existing == null) {
            if (readCanary() != null) fail(AdmissionError.AMBIGUOUS) // canary without a document: never infer a fresh install
            val s = LedgerScope(key, owner, inst, epoch, false)
            val d = AdmissionDoc(randomCanaryId().also { if (!validInstallId(it)) fail(AdmissionError.UNAVAILABLE) }, mutableListOf(s), key)
            saveDoc(d)                      // 1: durable pending scope, active
            checkCanary(d, true)            // 2: create-only canary with the document's id
            s.armed = true; saveDoc(d)      // 2b: durable mark that the canary existed; from here a missing canary is ambiguous, never completed
            prepare()
            return Admitted(scope(s), true)
        }
        checkCanary(existing, true)
        val known = existing.scopes.firstOrNull { it.key == key }
        if (known?.successorSession != null && !known.ready && sessionBinding(owner) != known.successorSession) fail(AdmissionError.SESSION_MISMATCH)
        val wasUnarmed = known?.let { !it.armed } ?: false // no reply was ever issued for it: crash between document write and canary
        if (existing.scopes.any { it.install != inst }) fail(AdmissionError.INSTALL_CHANGED)
        val inUse = existing.active?.let { a -> existing.scopes.first { it.key == a } }
        if (inUse != null && inUse.key != key) fail(AdmissionError.OWNER_CONFLICT) // another owner is active; it must be invalidated (logout/opt-out) first
        if (known != null) {
            if (known.logoutDenied) fail(AdmissionError.NOT_ADMITTED)
            if (known.epoch != epoch) fail(AdmissionError.EPOCH_MISMATCH) // an epoch rise needs a policy decision (new scope or purge) that is not invented here
            if (existing.active != key || !known.armed) {
                existing.active = key; known.armed = true; saveDoc(existing)
            }
            prepare()
            return Admitted(scope(known), wasUnarmed) // create permission is issued exactly once per scope (the arming call); an armed pending scope is open-existing-and-confirm only
        }
        if (existing.scopes.size >= MAX_SCOPES) fail(AdmissionError.LEDGER_FULL)
        val s = LedgerScope(key, owner, inst, epoch, false, true)
        existing.scopes.add(s); existing.active = key
        saveDoc(existing)
        prepare()
        return Admitted(scope(s), true)
    }

    /** After Dart's SQLCipher bootstrap succeeded for the admitted scope: pending -> ready. Idempotent. Re-checks custody and install. */
    fun confirm(owner: String, epoch: Long): WorkspaceScope = synchronized(lock) {
        checkInput(owner, epoch)
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        checkCanary(d, false)
        custodyOk(owner, epoch)
        val key = workspaceScopeKey(owner, install())
        val s = d.scopes.firstOrNull { it.key == key && it.epoch == epoch } ?: fail(AdmissionError.NOT_ADMITTED)
        if (d.active != key) fail(AdmissionError.NOT_ADMITTED)
        if (!s.ready) {
            if (s.successorSession != null && sessionBinding(owner) != s.successorSession) fail(AdmissionError.SESSION_MISMATCH)
            s.ready = true; saveDoc(d)
        }
        scope(s)
    }

    private fun exactActive(d: AdmissionDoc, owner: String, epoch: Long, settledOnly: Boolean = false): LedgerScope {
        checkInput(owner, epoch)
        checkCanary(d, false)
        val key = workspaceScopeKey(owner, install())
        val active = d.scopes.firstOrNull { it.key == key && it.ready && it.epoch == epoch }
            ?: fail(AdmissionError.NOT_ADMITTED)
        if (d.active != key) fail(AdmissionError.NOT_ADMITTED)
        custodyOk(owner, epoch, settledOnly)
        return active
    }

    // Same stable session id as the authenticated cache-v1 response. The
    // server supplies the binding online; a local registration supplies the
    // session component. Neither a legacy ledger nor cold discovery can mint it.
    private fun readDeviceId(): String? = try { localDeviceId() } catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
    private fun bindingFor(owner: String, device: String): String {
        if (!validCustodyId(device) || !validCustodyId(owner)) fail(AdmissionError.SESSION_MISMATCH)
        return hex(MessageDigest.getInstance("SHA-256").digest("otpanda-session-id-v1\n$owner\n$device".toByteArray(Charsets.UTF_8)))
    }
    private fun sessionBinding(owner: String): String = bindingFor(owner, readDeviceId() ?: fail(AdmissionError.SESSION_MISMATCH))

    /** Called only after a live cache-v1 response for the exact admitted scope. */
    fun bindSession(owner: String, epoch: Long, serverSessionId: String): WorkspaceScope = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        val active = exactActive(d, owner, epoch)
        if (!hex64.matches(serverSessionId) || sessionBinding(owner) != serverSessionId) fail(AdmissionError.SESSION_MISMATCH)
        if (active.sessionBinding != serverSessionId) {
            active.sessionBinding = serverSessionId
            active.logoutIncarnation = null
            saveDoc(d)
        }
        scope(active)
    }

    /** Read-only validation. Unlike discover, refuses an unbound legacy scope. */
    fun requireBoundSession(owner: String, install: String, epoch: Long): WorkspaceScope =
        requireBoundSession(owner, install, epoch, null)

    /** Read-only comparison with the actual candidate device from a successful renewal. */
    fun requireRenewalBinding(owner: String, install: String, epoch: Long, renewedDevice: String): WorkspaceScope =
        requireBoundSession(owner, install, epoch, renewedDevice)

    private fun requireBoundSession(owner: String, install: String, epoch: Long, renewedDevice: String?): WorkspaceScope = synchronized(lock) {
        val settledOnly = renewedDevice != null
        val d = loadDoc(settledOnly) ?: fail(AdmissionError.NOT_ADMITTED)
        val active = exactActive(d, owner, epoch, settledOnly)
        if (active.install != install) fail(AdmissionError.INSTALL_CHANGED)
        val binding = active.sessionBinding ?: fail(AdmissionError.SESSION_MISMATCH)
        val device = readDeviceId() ?: fail(AdmissionError.SESSION_MISMATCH)
        if ((renewedDevice != null && device != renewedDevice) || binding != bindingFor(owner, device)) {
            fail(AdmissionError.SESSION_MISMATCH)
        }
        scope(active)
    }

    /** Stages an exact durable identity without deleting or denying anything.
     * No channel calls this yet. Legacy rows get a token only after native
     * admission and the current authenticated registration both match. */
    internal fun captureLogoutBinding(owner: String, install: String, epoch: Long, device: String): LogoutAdmissionBinding = synchronized(lock) {
        val d = loadDoc() ?: fail(AdmissionError.NOT_ADMITTED)
        val active = exactActive(d, owner, epoch)
        if (active.install != install) fail(AdmissionError.INSTALL_CHANGED)
        if (readDeviceId() != device || active.sessionBinding != bindingFor(owner, device)) fail(AdmissionError.SESSION_MISMATCH)
        val token = active.logoutIncarnation ?: newLogoutIncarnation().also {
            active.logoutIncarnation = it
            saveDoc(d)
        }
        LogoutAdmissionBinding(owner, install, epoch, device, token)
    }

    /** Proof only for qualification. The later native retirement must match
     * under this lock and commit denial before erasing; callers MUST NOT use
     * this stand-alone comparison to delete anything. */
    internal fun matchesCapturedLogout(expected: LogoutAdmissionBinding): Boolean = synchronized(lock) {
        checkInput(expected.owner, expected.epoch)
        if (!validInstallId(expected.install) || !validInstallId(expected.incarnation)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return@synchronized false
        checkCanary(d, false)
        val dev = readDeviceId()
        if ((dev != null && dev != expected.device) || install() != expected.install) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        val active = d.scopes.firstOrNull { it.key == key } ?: return@synchronized false
        if (custody(expected.owner).epoch != expected.epoch) return@synchronized false
        d.active == key && active.epoch == expected.epoch && active.ready &&
            active.sessionBinding == bindingFor(expected.owner, expected.device) && active.logoutIncarnation == expected.incarnation
    }

    /** Only a durably confirmed receipt can call this operation in the final
     * host. Not wired to any channel. Matching + deny are one ledger commit
     * under the same lock as admission. Denial is not evidence of file/key
     * removal. No admission can reuse this storage while cleanup is pending. */
    internal fun denyCapturedLogout(expected: LogoutAdmissionBinding): Boolean = synchronized(lock) {
        checkInput(expected.owner, expected.epoch)
        if (!validInstallId(expected.install) || !validInstallId(expected.incarnation)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return@synchronized false
        checkCanary(d, false)
        if (install() != expected.install) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        val binding = bindingFor(expected.owner, expected.device)
        fun denied(doc: AdmissionDoc) = doc.active != key && doc.scopes.any {
            it.key == key && it.logoutDenied && it.epoch == expected.epoch &&
                it.sessionBinding == binding && it.logoutIncarnation == expected.incarnation
        }
        // A repeated call acknowledges only its own durable denial; it can't
        // produce a new denial or confer authority over current credentials.
        if (denied(d)) return@synchronized true
        if (!matchesCapturedLogout(expected)) return@synchronized false
        val target = d.scopes.first { it.key == key }
        target.logoutDenied = true
        d.active = null
        saveDoc(d)
        val persisted = loadDoc() ?: fail(AdmissionError.UNAVAILABLE)
        if (!denied(persisted)) fail(AdmissionError.UNAVAILABLE)
        true
    }

    /** Native-only readback of the exact protected denial. The namespace is
     * returned only to composed workers, never taken from Flutter. */
    internal fun deniedLogoutNamespace(expected: LogoutAdmissionBinding, settledOnly: Boolean = false): String? = synchronized(lock) {
        checkInput(expected.owner, expected.epoch)
        if (!validInstallId(expected.install) || !validInstallId(expected.incarnation)) fail(AdmissionError.INVALID_INPUT)
        val doc = loadDoc(settledOnly) ?: return@synchronized null
        checkCanary(doc, false)
        if (install() != expected.install) return@synchronized null
        val key = workspaceScopeKey(expected.owner, expected.install)
        val binding = bindingFor(expected.owner, expected.device)
        val row = doc.scopes.singleOrNull {
            it.key == key && it.logoutDenied && it.epoch == expected.epoch &&
                it.sessionBinding == binding && it.logoutIncarnation == expected.incarnation
        } ?: return@synchronized null
        if (doc.active == key) return@synchronized null
        workspaceNamespace(row.physicalKey)
    }

    internal fun logoutTerminal(expected: LogoutAdmissionBinding): Boolean = synchronized(lock) {
        if (deniedLogoutNamespace(expected) == null) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        loadDoc()?.scopes?.singleOrNull { it.key == key }?.logoutComplete == true
    }

    /** Remove only the database files for the exact already-denied scope.
     * Caller must have permanently retired and closed the old SQLCipher
     * handle and stopped its writers. No path is accepted from the caller.
     * This deliberately does not clear the denial or delete credentials.
     * Not exposed on a channel until those remaining invariants are wired. */
    internal fun removeDeniedLogoutDatabase(expected: LogoutAdmissionBinding, syncDirectory: DirSync,
        verifyWriterClosed: ((java.io.File) -> Boolean)? = null): Boolean = synchronized(lock) {
        checkInput(expected.owner, expected.epoch)
        if (!validInstallId(expected.install) || !validInstallId(expected.incarnation)) fail(AdmissionError.INVALID_INPUT)
        val doc = loadDoc() ?: return@synchronized false
        checkCanary(doc, false)
        if (install() != expected.install) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        val binding = bindingFor(expected.owner, expected.device)
        val row = doc.scopes.singleOrNull {
            it.key == key && it.logoutDenied && it.epoch == expected.epoch &&
                it.sessionBinding == binding && it.logoutIncarnation == expected.incarnation
        } ?: return@synchronized false
        if (doc.active == key) return@synchronized false
        val physical = row.physicalKey
        val exactFile = java.io.File(pathFor(physical))
        try {
            if (verifyWriterClosed != null && !verifyWriterClosed(exactFile)) return@synchronized false
            removeScopedDatabaseFiles(exactFile, physical, syncDirectory)
        }
        catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
        true
    }

    /** Database and wrapping-key steps under the same native admission lock.
     * The key namespace is derived from the matched denial, never passed in
     * by Dart. Do not release the denial here: seed cleanup and a terminal
     * record still have to settle. */
    internal fun removeDeniedLogoutStorage(expected: LogoutAdmissionBinding, syncDirectory: DirSync,
        removeAndVerifyWrappingKey: (String) -> Unit): Boolean =
        removeDeniedLogoutStorage(expected, syncDirectory, removeAndVerifyWrappingKey, null)

    private fun removeDeniedLogoutStorage(
        expected: LogoutAdmissionBinding,
        syncDirectory: DirSync,
        removeAndVerifyWrappingKey: (String) -> Unit,
        verifyWriterClosed: ((java.io.File) -> Boolean)?,
    ): Boolean = synchronized(lock) {
        val namespace = deniedLogoutNamespace(expected) ?: return@synchronized false
        if (!removeDeniedLogoutDatabase(expected, syncDirectory, verifyWriterClosed)) return@synchronized false
        try { removeAndVerifyWrappingKey(namespace) }
        catch (_: Exception) { fail(AdmissionError.UNAVAILABLE) }
        true
    }

    /** Native completion, not an invitation to re-enroll. All three scoped
     * removal + readback steps must succeed while the denial is held. The
     * terminal ledger stays denied even after app restart and sign-in until
     * a separately authorized fresh offline setup establishes a new scope. */
    internal fun finishDeniedLogout(expected: LogoutAdmissionBinding, syncDirectory: DirSync,
        removeAndVerifyWrappingKey: (String) -> Unit, removeAndVerifySeeds: () -> Boolean): Boolean =
        finishDeniedLogout(expected, syncDirectory, removeAndVerifyWrappingKey, null, removeAndVerifySeeds)

    internal fun finishDeniedLogout(
        expected: LogoutAdmissionBinding,
        syncDirectory: DirSync,
        removeAndVerifyWrappingKey: (String) -> Unit,
        verifyWriterClosed: ((java.io.File) -> Boolean)?,
        removeAndVerifySeeds: () -> Boolean,
    ): Boolean = synchronized(lock) {
        checkInput(expected.owner, expected.epoch)
        if (!validInstallId(expected.install) || !validInstallId(expected.incarnation)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return@synchronized false
        checkCanary(d, false)
        if (install() != expected.install) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        val binding = bindingFor(expected.owner, expected.device)
        fun exact(doc: AdmissionDoc) = doc.scopes.firstOrNull {
            it.key == key && doc.active != key && it.logoutDenied && it.epoch == expected.epoch &&
                it.sessionBinding == binding && it.logoutIncarnation == expected.incarnation
        }
        val target = exact(d) ?: return@synchronized false
        if (target.logoutComplete) return@synchronized true
        if (!removeDeniedLogoutStorage(expected, syncDirectory, removeAndVerifyWrappingKey, verifyWriterClosed)) return@synchronized false
        if (!removeAndVerifySeeds()) return@synchronized false
        target.logoutComplete = true
        saveDoc(d)
        if (loadDoc()?.let(::exact)?.logoutComplete != true) fail(AdmissionError.UNAVAILABLE)
        true
    }

    /** A separate authenticated reopen for delivery/cleanup. Never returned
     * by ordinary discovery, never lets the old epoch generate codes. */
    fun retiredForUpload(owner: String, serverSessionId: String): Pair<WorkspaceScope, String>? = synchronized(lock) {
        val (_, active) = exactBoundLedger(owner, serverSessionId) ?: return@synchronized null
        val state = custody(owner)
        if (state.epoch != active.epoch + 1) return@synchronized null
        val mode = retiredQueue(owner, active.install, active.epoch) ?: return@synchronized null
        if (mode !in setOf("keep", "discard")) fail(AdmissionError.CORRUPT)
        scope(active) to mode
    }

    internal fun canExplicitlyStartLogoutSuccessor(old: LogoutAdmissionBinding, nextEpoch: Long, nextServerSession: String): Boolean = synchronized(lock) {
        checkInput(old.owner, nextEpoch)
        if (old.epoch + 1 != nextEpoch || !hex64.matches(nextServerSession)) return@synchronized false
        val newDevice = readDeviceId() ?: return@synchronized false
        if (newDevice == old.device || bindingFor(old.owner, newDevice) != nextServerSession) return@synchronized false
        val doc = loadDoc() ?: return@synchronized false
        doc.active == null && doc.archivedLogouts.size < MAX_SCOPES && custody(old.owner).epoch == nextEpoch && logoutTerminal(old)
    }

    /** Unregistered native transition. The host must independently check the
     * exact protected old credential terminal, cleared original operation and
     * newly confirmed explicit enrollment before supplying this proof. There
     * is no path, wrapping namespace, or create permission in the proof. */
    internal fun stageExplicitLogoutSuccessor(old: LogoutAdmissionBinding, nextEpoch: Long, nextServerSession: String,
        verifyExplicitEnrollment: () -> Boolean): Boolean = synchronized(lock) {
        checkInput(old.owner, nextEpoch)
        if (!validInstallId(old.install) || !validInstallId(old.incarnation) || old.epoch + 1 != nextEpoch ||
            !hex64.matches(nextServerSession)) return@synchronized false
        val newDevice = readDeviceId() ?: return@synchronized false
        if (newDevice == old.device || bindingFor(old.owner, newDevice) != nextServerSession) return@synchronized false
        if (install() != old.install) return@synchronized false
        val doc = loadDoc() ?: return@synchronized false
        checkCanary(doc, false)
        val key = workspaceScopeKey(old.owner, old.install)
        if (doc.active != null && doc.active != key) return@synchronized false
        val prior = doc.scopes.singleOrNull { it.key == key } ?: return@synchronized false
        val oldSession = bindingFor(old.owner, old.device)
        val archived = doc.archivedLogouts.singleOrNull { it.key == key && it.epoch == old.epoch &&
            it.session == oldSession && it.incarnation == old.incarnation }
        if (archived != null) return@synchronized prior.epoch == nextEpoch && prior.successorSession == nextServerSession
        if (doc.active != null || doc.archivedLogouts.size >= MAX_SCOPES || !prior.logoutComplete || !prior.logoutDenied ||
            prior.epoch != old.epoch || prior.sessionBinding != oldSession || prior.logoutIncarnation != old.incarnation) return@synchronized false
        custodyOk(old.owner, nextEpoch)
        if (!verifyExplicitEnrollment()) return@synchronized false
        val fresh = newLogoutIncarnation()
        val replacement = LedgerScope(key, old.owner, old.install, nextEpoch, false,
            successorNamespaceToken = fresh, successorSession = nextServerSession)
        if (replacement.physicalKey == prior.physicalKey || doc.scopes.any { it.physicalKey == replacement.physicalKey } ||
            doc.archivedLogouts.any { it.physicalKey == replacement.physicalKey }) fail(AdmissionError.UNAVAILABLE)
        doc.archivedLogouts.add(ArchivedLogout(key, old.epoch, oldSession, old.incarnation, prior.physicalKey))
        doc.scopes[doc.scopes.indexOf(prior)] = replacement
        saveDoc(doc)
        val checked = loadDoc() ?: fail(AdmissionError.UNAVAILABLE)
        if (checked.active != null || checked.scopes.singleOrNull { it.key == key }?.physicalKey != replacement.physicalKey ||
            checked.archivedLogouts.lastOrNull()?.incarnation != old.incarnation) fail(AdmissionError.UNAVAILABLE)
        true
    }

    private fun exactBoundLedger(owner: String, serverSessionId: String): Pair<AdmissionDoc, LedgerScope>? {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return null
        checkCanary(d, false)
        val key = workspaceScopeKey(owner, install())
        val active = d.scopes.firstOrNull { it.key == key && it.ready } ?: return null
        if (d.active != key || !hex64.matches(serverSessionId) ||
            active.sessionBinding != serverSessionId || sessionBinding(owner) != serverSessionId) fail(AdmissionError.SESSION_MISMATCH)
        return d to active
    }

    /** Read-only predecessor for an authenticated SQLCipher epoch transition.
     * Even a known owner cannot infer this from an epoch mismatch alone. */
    fun prepareRollover(owner: String, next: Long, serverSessionId: String): Pair<WorkspaceScope, String>? = synchronized(lock) {
        checkInput(owner, next)
        val (_, prior) = exactBoundLedger(owner, serverSessionId) ?: return@synchronized null
        if (prior.epoch == next) return@synchronized null
        custodyOk(owner, next)
        if (prior.epoch + 1 != next) fail(AdmissionError.EPOCH_MISMATCH)
        val mode = confirmedSuccessor(owner, prior.install, prior.epoch, next) ?: fail(AdmissionError.EPOCH_MISMATCH)
        if (mode !in setOf("keep", "discard")) fail(AdmissionError.CORRUPT)
        scope(prior) to mode
    }

    /** Publishes only after the authenticated caller committed and verified the
     * exact SQLCipher transition from [previous] to [next]. Rechecks native
     * proof; no create permission, no changed paths, no retired cache exposed. */
    fun finishRollover(owner: String, previous: Long, next: Long, serverSessionId: String): WorkspaceScope = synchronized(lock) {
        checkInput(owner, next)
        val (doc, prior) = exactBoundLedger(owner, serverSessionId) ?: fail(AdmissionError.NOT_ADMITTED)
        custodyOk(owner, next)
        if (prior.epoch == next && previous + 1 == next) return@synchronized scope(prior)
        if (prior.epoch != previous || previous + 1 != next || confirmedSuccessor(owner, prior.install, previous, next) == null) fail(AdmissionError.EPOCH_MISMATCH)
        publishEpoch(doc, prior, next, serverSessionId)
    }

    private fun publishEpoch(doc: AdmissionDoc, prior: LedgerScope, next: Long, sessionId: String): WorkspaceScope {
        val replacement = LedgerScope(prior.key, prior.owner, prior.install, next, true, true, prior.sessionBinding,
            successorNamespaceToken = prior.successorNamespaceToken, successorSession = prior.successorSession)
        doc.scopes[doc.scopes.indexOf(prior)] = replacement
        saveDoc(doc)
        val (_, checked) = exactBoundLedger(prior.owner, sessionId) ?: fail(AdmissionError.NOT_ADMITTED)
        if (scope(checked) != scope(replacement)) fail(AdmissionError.UNAVAILABLE)
        return scope(checked)
    }

    private fun automaticReason(reason: String): String {
        if (reason !in setOf("revoked", "generation_changed", "key_lost")) fail(AdmissionError.CORRUPT)
        return reason
    }

    /** Proof only. An automatic record never grants access to the old cache
     * or dispatch authority for its encrypted queue. */
    fun automaticRecovery(owner: String, sessionId: String): Pair<WorkspaceScope, String>? = synchronized(lock) {
        val (_, old) = exactBoundLedger(owner, sessionId) ?: return@synchronized null
        if (custody(owner).epoch != old.epoch + 1) return@synchronized null
        val reason = automaticPredecessor(owner, old.install, old.epoch) ?: return@synchronized null
        scope(old) to automaticReason(reason)
    }

    /** Separate post-passkey proof. There is no automatic Keep/Discard. */
    fun prepareAutomaticRecovery(owner: String, next: Long, sessionId: String): Pair<WorkspaceScope, String>? = synchronized(lock) {
        checkInput(owner, next)
        val (_, old) = exactBoundLedger(owner, sessionId) ?: return@synchronized null
        if (old.epoch == next) return@synchronized null
        custodyOk(owner, next)
        if (old.epoch + 1 != next) fail(AdmissionError.EPOCH_MISMATCH)
        val reason = automaticSuccessor(owner, old.install, old.epoch, next) ?: fail(AdmissionError.EPOCH_MISMATCH)
        scope(old) to automaticReason(reason)
    }

    /** Publishes the one exact successor after existing SQLCipher committed
     * an automatic transition. Neither this nor a restart issues create. */
    fun finishAutomaticRecovery(owner: String, previous: Long, next: Long, reason: String, sessionId: String): WorkspaceScope = synchronized(lock) {
        checkInput(owner, next)
        if (previous !in 0 until CUSTODY_MAX_SAFE_INT || previous + 1 != next) fail(AdmissionError.EPOCH_MISMATCH)
        val (doc, old) = exactBoundLedger(owner, sessionId) ?: fail(AdmissionError.NOT_ADMITTED)
        custodyOk(owner, next)
        if (automaticSuccessor(owner, old.install, previous, next) != automaticReason(reason)) fail(AdmissionError.EPOCH_MISMATCH)
        if (old.epoch == next) return@synchronized scope(old)
        if (old.epoch != previous) fail(AdmissionError.EPOCH_MISMATCH)
        publishEpoch(doc, old, next, sessionId)
    }

    /** Exact active pointer for ordinary sign-out. A null binding attests no
     * active pointer, independent of whether other retained scopes exist. */
    internal fun captureColdSignOutSelection(device: String, expectedOwner: String?, expectedScope: Triple<String, Long, String>?): LogoutAdmissionBinding? = synchronized(lock) {
        if (readDeviceId() != device) fail(AdmissionError.SESSION_MISMATCH)
        val d = loadDoc()
        if (d != null) checkCanary(d, false)
        val active = d?.active?.let { key -> d.scopes.single { it.key == key } }
        if (active == null) {
            if (expectedScope != null) fail(AdmissionError.NOT_ADMITTED)
            return@synchronized null
        }
        if ((expectedOwner != null && active.owner != expectedOwner) ||
            (expectedScope != null && expectedScope != Triple(active.install, active.epoch, workspaceNamespace(active.physicalKey)))) {
            fail(AdmissionError.SESSION_MISMATCH)
        }
        captureLogoutBinding(active.owner, active.install, active.epoch, device)
    }

    /** Ordinary sign-out keeps files, keys and scope rows. Only a match under
     * the native admission lock can release its original cold pointer. */
    internal fun releaseColdSignOutSelection(device: String, expected: LogoutAdmissionBinding?): Boolean = synchronized(lock) {
        if (readDeviceId() != device) return@synchronized false
        val d = loadDoc()
        if (d != null) checkCanary(d, false)
        if (expected == null) return@synchronized d?.active == null
        if (d == null || expected.device != device || !matchesCapturedLogout(expected)) return@synchronized false
        val key = workspaceScopeKey(expected.owner, expected.install)
        val old = d.scopes.single { it.key == key }
        d.active = null
        old.sessionBinding = null
        old.logoutIncarnation = null
        saveDoc(d)
        val published = loadDoc() ?: return@synchronized false
        published.active == null && published.scopes.any {
            it.key == key && it.epoch == expected.epoch &&
                it.physicalKey == old.physicalKey && it.sessionBinding == null && it.logoutIncarnation == null
        }
    }

    /** Logout, opt-out or owner switch: durably removes ONLY the cold selection when [owner] is the active one. Never touches the scope, canary, key or database. True when it changed. */
    fun invalidate(owner: String): Boolean = synchronized(lock) {
        if (!validCustodyId(owner)) fail(AdmissionError.INVALID_INPUT)
        val d = loadDoc() ?: return false
        val a = d.active?.let { k -> d.scopes.first { it.key == k } } ?: return false
        if (a.owner != owner) return false
        d.active = null
        a.sessionBinding = null
        a.logoutIncarnation = null
        saveDoc(d)
        true
    }
}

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

/** Independent same-process check after both trusted writer drains. No
 * open is permitted after the durable denial and writer fence. Checks only
 * the exact OS-owned workspace paths, including still-open removed files.
 * It does not attest files open in another process or lock new opens itself. */
internal fun noOpenWorkspaceDescriptors(database: java.io.File,
    descriptors: java.nio.file.Path = java.io.File("/proc/self/fd").toPath()): Boolean {
    return try {
        if (!database.isAbsolute) return false
        val dir = database.parentFile?.canonicalFile ?: return false
        val names = setOf(database.name, "${database.name}-wal", "${database.name}-shm", "${database.name}-journal")
        repeat(2) {
            java.nio.file.Files.newDirectoryStream(descriptors).use { listing ->
                for (fd in listing) {
                    val link = try { java.nio.file.Files.readSymbolicLink(fd).toString() }
                        catch (_: java.nio.file.NoSuchFileException) { continue } // this descriptor closed after enumeration
                    val target = java.io.File(link.removeSuffix(" (deleted)"))
                    if (target.isAbsolute && target.name in names && target.parentFile?.canonicalFile == dir) return false
                }
            }
        }
        true
    } catch (_: Exception) { false }
}

/** Caller holds native admission serialization and verified durable denial.
 * All recognized sidecars are checked before any removal. Ambiguity throws;
 * no recursive deletion, symlink following, or neighbouring namespace I/O. */
private fun removeScopedDatabaseFiles(database: java.io.File, key: String, syncDirectory: DirSync) {
    val noFollow = java.nio.file.LinkOption.NOFOLLOW_LINKS
    require(database.isAbsolute && database.name == "$key.db")
    val dir = database.parentFile ?: throw java.io.IOException("workspace directory unavailable")
    val parent = dir.toPath()
    if (!java.nio.file.Files.isDirectory(parent, noFollow)) throw java.io.IOException("workspace directory unavailable")
    val paths = listOf("", "-journal", "-wal", "-shm").map { parent.resolve(database.name + it) }
    fun existsRegular(path: java.nio.file.Path): Boolean {
        val attrs = try {
            java.nio.file.Files.readAttributes(path, java.nio.file.attribute.BasicFileAttributes::class.java, noFollow)
        } catch (_: java.nio.file.NoSuchFileException) { return false }
        if (!attrs.isRegularFile) throw java.io.IOException("workspace file ambiguous")
        return true
    }
    val present = paths.filter(::existsRegular)
    present.forEach { path -> if (existsRegular(path)) java.nio.file.Files.delete(path) }
    // Confirm directory persistence even on retry after an interrupted delete.
    syncDirectory.sync(dir)
    if (paths.any { !java.nio.file.Files.notExists(it, noFollow) }) throw java.io.IOException("workspace removal not verified")
}
