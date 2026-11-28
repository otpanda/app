package org.otpanda.totp

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

// Native staged-seed vault and sign-out lifecycle (JVM logic over a sealer and a durable document store).
// Holds seeds that the server has not confirmed yet (offline-created or imported). They are NEVER in NativeSeedCustodyCore, so a snapshot
// reconcile or ordinary purgeOwner cannot touch them. Seeds are AES-GCM sealed by a per-owner+install wrapping key that lives in the platform
// key vault (AndroidStagedSealer: Android Keystore). There is no seed getter: plaintext exists only inside withSeeds/handoff callbacks and is zeroed after.
// One strict document per owner+install, replaced atomically. Every mutation is a compare-and-set on a batch revision AND an authority token
// (owner, install, epoch, native generation) checked inside the same lock as the write. Not wired into the app. No device evidence here.

enum class StagedState { STAGED, SENDING, UNKNOWN, SAVED, ABORTED }

fun legalStagedTransition(from: StagedState, to: StagedState) = when (from to to) {
    StagedState.STAGED to StagedState.SENDING, StagedState.SENDING to StagedState.STAGED, StagedState.SENDING to StagedState.UNKNOWN,
    StagedState.SENDING to StagedState.SAVED, StagedState.SENDING to StagedState.ABORTED, StagedState.UNKNOWN to StagedState.SAVED,
    StagedState.UNKNOWN to StagedState.ABORTED, StagedState.ABORTED to StagedState.STAGED, StagedState.SAVED to StagedState.SAVED -> true
    else -> false
}

/** ACTIVE: normal. CAPTURED: sign-out began, every opener and writer is denied, nothing chosen yet. KEPT: user chose keep; sealed, same-owner unlock only.
 * DISCARDING: user chose discard; denied for good, the wrapping key is being (or has been) destroyed.
 * DISCARDED: key destroyed and every ciphertext cleared; the record stays only to carry the remote-logout-owed intent until [confirmLogout]. */
enum class StagedLife { ACTIVE, CAPTURED, KEPT, DISCARDING, DISCARDED }

enum class StagedError { INTENT_NOT_PINNED, UNAVAILABLE, LOCKED, TAMPER, NOT_FOUND, CONFLICT, NOT_CURRENT, INVALID_INPUT }
class StagedFailure(val error: StagedError) : Exception(error.name)

class SealerException(val kind: Kind) : Exception(kind.name) { enum class Kind { LOCKED, MISSING, UNAVAILABLE } }

/** Platform wrapping-key vault. No raw key read. [seal]/[open] are AES-GCM with the AAD authenticated. Real: AndroidStagedSealer. */
interface StagedSealer {
    fun ensureKey(alias: String)
    fun hasKey(alias: String): Boolean
    fun aliases(): Set<String>
    fun seal(alias: String, aad: ByteArray, plain: ByteArray): ByteArray
    fun open(alias: String, aad: ByteArray, sealed: ByteArray): ByteArray
    /** Idempotent: deleting an absent key succeeds. Throws SealerException(UNAVAILABLE) when it cannot be confirmed. */
    fun deleteKey(alias: String)
}

/** One opaque text document per key. write is an atomic replace; a failed write leaves the previous document. keys() must throw when unlistable. */
interface StagedDocStore {
    fun read(key: String): String?
    fun write(key: String, text: String)
    fun delete(key: String)
    fun keys(): Set<String>
}

/** TEST SEAM: called at named points inside multi-step operations so a child process can be killed there. Production passes NONE. */
fun interface StagedHooks { fun at(point: String); companion object { val NONE = StagedHooks { } } }

data class StagedScope(val owner: String, val install: String, val epoch: Long) { override fun toString() = "StagedScope(redacted)" }
data class AuthToken(val scope: StagedScope, val generation: Long) { override fun toString() = "AuthToken(redacted)" }
data class StagedMeta(
    val stagingId: String, val scope: StagedScope, val nonce: String, val itemCount: Int, val payloadDigest: String,
    val state: StagedState, val revision: Long, val entryIds: List<String>, val receiptVerified: Boolean,
)
class StagedItemIn(val seed: ByteArray, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int)
/** Valid only inside the callback. The vault zeroes [seed] afterwards. */
class StagedPlain(val seed: ByteArray, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int) { override fun toString() = "StagedPlain(redacted)" }

/** Sign-out capture. [unsynced] counts held keys (all batch states) at [revision]. */
data class SignOutCapture(val owner: String, val install: String, val intentId: String, val generation: Long, val revision: Long, val unsynced: Int)
data class ReadableReport(val held: HeldSummary, val inventory: Boolean)
data class HeldSummary(val life: StagedLife, val batches: Int, val keys: Int)
data class DiscardOutcome(val cleanupComplete: Boolean)

/** Native admission: true only while this owner+install is the signed-in, admitted session RIGHT NOW. Evaluated inside the vault lock on every authority, capture,
 * reopen and mutation. The real implementation is the native session/admission source (NOT a raw identity string supplied by Dart). No implementation exists in this slice. */
/** Durable, external (workspace-admission ledger) record of whether this owner+install may create, has begun, or has completed creation of its staged record. Owned by the ledger, not the vault doc,
 * so deleting the doc cannot make the vault look new. NOT_PERMITTED: the ledger never granted creation (also: no ledger). ALLOWED: granted by a fresh admission, nothing created. RESERVED: creation began.
 * COMPLETE: the record and its authenticated inventory were created and read back; a missing record is then never recreated. */
// StagedInitPhase lives in WorkspaceAdmission.kt: the ledger owns the phase, so the ledger compiles without the vault.
interface StagedInitAnchor {
    fun phase(owner: String, install: String): StagedInitPhase
    /** ALLOWED -> RESERVED (idempotent for RESERVED). Refused for NOT_PERMITTED and COMPLETE. */
    fun reserve(owner: String, install: String)
    /** RESERVED -> COMPLETE (idempotent for COMPLETE). */
    fun complete(owner: String, install: String)
    /** (committed, pending) SHA-256 hex of the staged document as the ledger last recorded it. null/null: never recorded (pre-anchor) or no grant. Reads only. */
    fun docState(owner: String, install: String): Pair<String?, String?>
    /** Durably announces the digest of the document about to be written. Throws on any failure: the write must then not happen. */
    fun prepareDoc(owner: String, install: String, digest: String)
    /** Marks the digest written. Only the announced pending (or the already committed) digest is accepted. */
    fun commitDoc(owner: String, install: String, digest: String)
}
enum class ReservedRecovery { NOT_RESERVED, COMPLETED_FROM_RECORD, CREATED_UNDER_RESERVATION }
fun interface AdmissionCheck { fun isCurrent(owner: String, install: String): Boolean }

/** Native session journal: true only when [intent] is already durably pinned there to the EXACT credential to revoke for this owner+install, and cannot be overwritten or
 * garbage-collected until confirmLogout. Checked before any commit writes. No implementation exists in this slice. */
fun interface LogoutIntentPins { fun isPinned(owner: String, install: String, intent: String): Boolean }

/** One serialized custody transaction supplied by the integrator. Must be idempotent (a retry after a crash finds the entries already committed
 * and still returns true) and must verify every binding itself. Returns true only when custody durably holds every item bound to the server entry ids. */
fun interface CustodySink { fun commitAll(scope: StagedScope, stagingId: String, entryIds: List<String>, items: List<StagedPlain>): Boolean }

private val b64e = Base64.getUrlEncoder().withoutPadding()
private val b64d = Base64.getUrlDecoder()
private fun enc(s: String) = b64e.encodeToString(s.toByteArray(Charsets.UTF_8))
private fun dec(s: String) = String(b64d.decode(s), Charsets.UTF_8)
private fun sha(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
private const val DOC_HEADER = "otpanda-staged-v1"
private const val KEY_PREFIX = "otpanda.staged.v1."
private const val MAX_DOC = 1_048_576
private const val MAX_BATCH_ITEMS = 50
private const val MAX_BATCHES = 32
private val INTENT = Regex("[A-Za-z0-9_-]{1,256}")
fun stagedDocKey(owner: String, install: String) = sha("$DOC_HEADER\n$owner\n$install".toByteArray(Charsets.UTF_8))

private class Batch(
    val id: String, val epoch: Long, var nonce: String, val count: Int, val digest: String, var state: StagedState, var rev: Long,
    var entryIds: List<String>, var verified: Boolean, val items: List<Item>,
)
private class Item(val idx: Int, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int, val sealed: ByteArray)

private class Doc(val owner: String, val install: String, var keyNonce: String) {
    var life = StagedLife.ACTIVE
    var generation = 1L
    var rev = 1L
    var intent = "-"
    var captureRev = 0L
    /** Owed remote-logout intents, oldest first: an immutable queue keyed by intent id (never one overwritten slot). */
    val logouts = ArrayList<String>()
    /** Authenticated inventory manifest (sealed under the wrapping key, bound to owner, install and key nonce). null: legacy or discarded record, proves nothing. */
    var inv: String? = null
    /** Set only for a record created now or restarted after a discard: the next save seals a manifest. Never set for a loaded record without a verified one. */
    var fresh = false
    val batches = LinkedHashMap<String, Batch>()
    val alias get() = KEY_PREFIX + sha("$keyNonce\n$owner\n$install".toByteArray(Charsets.UTF_8))
    fun keys() = batches.values.sumOf { it.count }

    fun encode(): String = buildString {
        append(DOC_HEADER).append('\n').append("owner ").append(enc(owner)).append('\n').append("install ").append(enc(install)).append('\n')
        append("keynonce ").append(keyNonce).append('\n').append("life ").append(life.name).append('\n')
        append("gen ").append(generation).append('\n').append("rev ").append(rev).append('\n').append("capture ").append(intent).append(' ').append(captureRev).append('\n').append("logout ").append(if (logouts.isEmpty()) "-" else logouts.joinToString(",")).append('\n')
        inv?.let { append("inventory ").append(it).append('\n') }
        for (b in batches.values) {
            append("batch ").append(enc(b.id)).append(' ').append(b.epoch).append(' ').append(enc(b.nonce)).append(' ').append(b.count).append(' ')
                .append(b.digest).append(' ').append(b.state.name).append(' ').append(b.rev).append(' ').append(if (b.verified) 1 else 0).append(' ')
                .append(if (b.entryIds.isEmpty()) "-" else b.entryIds.joinToString(",") { enc(it) }).append('\n')
            for (i in b.items) append("item ").append(enc(b.id)).append(' ').append(i.idx).append(' ').append(i.algorithm.name).append(' ')
                .append(i.digits).append(' ').append(i.period).append(' ').append(b64e.encodeToString(i.sealed)).append('\n')
        }
        append("end\n")
    }

    companion object {
        fun decode(text: String, owner: String, install: String): Doc {
            require(text.length <= MAX_DOC)
            val lines = text.split('\n')
            require(lines.size >= 10 && lines.last().isEmpty() && lines[lines.size - 2] == "end" && lines[0] == DOC_HEADER)
            fun field(i: Int, name: String): String { require(lines[i].startsWith("$name ")); return lines[i].substring(name.length + 1) }
            require(dec(field(1, "owner")) == owner && dec(field(2, "install")) == install)
            val nonce = field(3, "keynonce"); require(nonce.matches(Regex("[0-9a-f]{32}")))
            val d = Doc(owner, install, nonce)
            d.life = StagedLife.entries.first { it.name == field(4, "life") }
            d.generation = field(5, "gen").toLong(); d.rev = field(6, "rev").toLong()
            require(d.generation in 1 until CUSTODY_MAX_SAFE_INT && d.rev in 1 until CUSTODY_MAX_SAFE_INT)
            val cap = field(7, "capture").split(' '); require(cap.size == 2 && (cap[0] == "-" || cap[0].matches(Regex("[0-9a-f]{32}"))))
            d.intent = cap[0]; d.captureRev = cap[1].toLong()
            field(8, "logout").let { v -> if (v != "-") { v.split(',').forEach { require(it.matches(INTENT)) }; d.logouts.addAll(v.split(',')); require(d.logouts.toSet().size == d.logouts.size) } }
            var first = 9
            if (lines[9].startsWith("inventory ")) { d.inv = lines[9].substring(10); require(d.inv!!.matches(Regex("[A-Za-z0-9+/=_-]{16,4096}"))); first = 10 }
            val itemsOf = HashMap<String, MutableList<Item>>()
            val order = ArrayList<List<String>>()
            for (n in first until lines.size - 2) {
                val p = lines[n].split(' ')
                when (p[0]) {
                    "batch" -> { require(p.size == 10); order.add(p) }
                    "item" -> { require(p.size == 7)
                        itemsOf.getOrPut(dec(p[1])) { ArrayList() }.add(Item(p[2].toInt(), TotpCalculator.Algorithm.entries.first { it.name == p[3] }, p[4].toInt(), p[5].toInt(), b64d.decode(p[6]))) }
                    else -> throw IllegalArgumentException("line")
                }
            }
            for (p in order) {
                val id = dec(p[1]); val items = itemsOf.remove(id) ?: ArrayList()
                val count = p[4].toInt()
                require(validCustodyId(id) && count in 1..MAX_BATCH_ITEMS && items.size == count && items.map { it.idx } == (0 until count).toList())
                require(p[5].matches(Regex("[0-9a-f]{64}")) && p[8] in listOf("0", "1"))
                val ids = if (p[9] == "-") emptyList() else p[9].split(',').map(::dec)
                val b = Batch(id, p[2].toLong(), dec(p[3]), count, p[5], StagedState.entries.first { it.name == p[6] }, p[7].toLong(), ids, p[8] == "1", items.sortedBy { it.idx })
                require(b.epoch in 0 until CUSTODY_MAX_SAFE_INT && b.rev in 0 until CUSTODY_MAX_SAFE_INT && validCustodyId(b.nonce))
                require(d.batches.put(id, b) == null)
            }
            require(itemsOf.isEmpty() && d.batches.size <= MAX_BATCHES)
            require(d.encode() == text) { "not canonical" }
            return d
        }
    }
}

class StagedSeedVault(
    private val sealer: StagedSealer, private val store: StagedDocStore, private val admission: AdmissionCheck, private val pins: LogoutIntentPins,
    private val hooks: StagedHooks = StagedHooks.NONE,
    private val anchor: StagedInitAnchor? = null,
) {
    /** Anchor-less construction (unit tests of the vault alone). Production builds through NativeSignOutAssembly, which always passes the ledger anchor. */
    constructor(sealer: StagedSealer, store: StagedDocStore, admission: AdmissionCheck, pins: LogoutIntentPins, hooks: StagedHooks) : this(sealer, store, admission, pins, hooks, null)
    private val lock = Any()
    private val random = SecureRandom()
    private fun fail(e: StagedError): Nothing = throw StagedFailure(e)
    private fun ids(vararg s: String) { if (!s.all(::validCustodyId)) fail(StagedError.INVALID_INPUT) }
    private fun nonce(): String = ByteArray(16).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it) }

    private fun phase(owner: String, install: String): StagedInitPhase? = try { anchor?.phase(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
    /** Reads the record and cross-checks it against the EXTERNAL ledger anchor. COMPLETE and no record: TAMPER (never "new", never recreated by an ordinary session). A live record without a manifest
     * under RESERVED/COMPLETE, or a manifest the ledger never granted, is TAMPER. A present manifest must authenticate and match the record. */
    private fun load(owner: String, install: String): Doc? {
        val text = try { store.read(stagedDocKey(owner, install)) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        val ph = phase(owner, install)
        checkDigest(owner, install, text, ph)
        val d = try { text?.let { Doc.decode(it, owner, install) } } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        if (d == null) { if (ph == StagedInitPhase.COMPLETE && !committedAbsence(owner, install)) fail(StagedError.TAMPER); return null }
        if (ph != null) {
            val live = d.life == StagedLife.ACTIVE || d.life == StagedLife.CAPTURED || d.life == StagedLife.KEPT
            if (live && d.inv == null && (ph == StagedInitPhase.RESERVED || ph == StagedInitPhase.COMPLETE)) fail(StagedError.TAMPER)
            if (d.inv != null && (ph == StagedInitPhase.NOT_PERMITTED || ph == StagedInitPhase.ALLOWED)) fail(StagedError.TAMPER)
        }
        verifyInv(d)
        return d
    }
    /** True ONLY for an intentional, authenticated deletion: the ledger's committed digest is exactly "absent" (written by the vault's own delete, e.g. a final DISCARD logout ack) with no pending write.
     * A missing document under any other anchor state (a digest, a pending digest, no digest) is still TAMPER, and a document that reappears after "absent" fails [checkDigest]. This is not a
     * missing-COMPLETE bypass, and it never lets an ordinary session recreate the record: creation still needs a fresh admission grant (initializeAtAdmission refuses COMPLETE). */
    private fun committedAbsence(owner: String, install: String): Boolean {
        if (anchor == null) return false
        val (committed, pending) = try { anchor.docState(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        return committed == "absent" && pending == null
    }
    private fun textDigest(t: String) = sha(t.toByteArray(Charsets.UTF_8))
    /** The document must be the one the ledger recorded: the committed digest, or the announced pending one (crash after the write, before the commit: then the commit is completed). A copy that
     * matches neither (rolled back to an older valid document, replaced, or resurrected after deletion) is TAMPER. A grant with no recorded digest at all is a pre-anchor grant: adopted once. */
    private fun checkDigest(owner: String, install: String, text: String?, ph: StagedInitPhase?) {
        if (anchor == null || ph == null || ph == StagedInitPhase.NOT_PERMITTED) return
        val (committed, pending) = try { anchor.docState(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        if (text == null) { if (committed != null && committed != "absent" && pending == null) fail(StagedError.TAMPER); return } // deleted behind the vault's back (a pending digest is a crashed write that may not have landed)
        val dg = textDigest(text)
        try {
            when {
                dg == committed -> {}
                dg == pending -> anchor.commitDoc(owner, install, dg)
                committed == null && pending == null -> {} // pre-anchor record: the next save records it
                else -> fail(StagedError.TAMPER)
            }
        } catch (e: StagedFailure) { throw e } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
    }
    /** Only from authority/capture: a record that carries a verified manifest while the ledger still says RESERVED (crash between the doc write and the ledger mark) is completed. */
    private fun heal(d: Doc) {
        if (anchor != null && d.inv != null && phase(d.owner, d.install) == StagedInitPhase.RESERVED) { try { anchor.complete(d.owner, d.install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } }
    }
    private fun invPlain(d: Doc) = buildString {
        append("life ${d.life.name} gen ${d.generation} cap ${d.intent} ${d.captureRev} logouts ${if (d.logouts.isEmpty()) "-" else d.logouts.joinToString(",")}\n")
        for (b in d.batches.values) append("b ${b.id} ${b.epoch} ${b.count} ${b.digest} ${b.state.name} ${b.rev} ${b.verified} ${b.items.joinToString(",") { sha(it.sealed) }}\n")
    }
    private fun invAad(d: Doc) = "otpanda-staged-inventory-v1\u0000${d.owner}\u0000${d.install}\u0000${d.keyNonce}".toByteArray(Charsets.UTF_8)
    /** The sealed payload is the SHA-256 of the canonical inventory (fixed 64 bytes whatever the vault size), so the stored manifest stays bounded at the maximum legal vault. */
    private fun invDigest(d: Doc) = sha(invPlain(d).toByteArray(Charsets.UTF_8)).toByteArray(Charsets.UTF_8)
    private fun sealInv(d: Doc) {
        try { sealer.ensureKey(d.alias); d.inv = b64e.encodeToString(sealer.seal(d.alias, invAad(d), invDigest(d))) }
        catch (e: SealerException) { fail(if (e.kind == SealerException.Kind.LOCKED) StagedError.LOCKED else StagedError.UNAVAILABLE) }
    }
    /** A present manifest must authenticate under the record's own key and equal the record's current inventory. Missing key, wrong key, edited rows, edited logout queue or edited life all fail. */
    private fun verifyInv(d: Doc) {
        val inv = d.inv ?: return
        try {
            val plain = sealer.open(d.alias, invAad(d), b64d.decode(inv))
            val same = java.security.MessageDigest.isEqual(plain, invDigest(d)); plain.fill(0)
            if (!same) fail(StagedError.TAMPER)
        } catch (e: StagedFailure) { throw e
        } catch (e: SealerException) { fail(when (e.kind) { SealerException.Kind.LOCKED -> StagedError.LOCKED; SealerException.Kind.MISSING -> StagedError.TAMPER; else -> StagedError.UNAVAILABLE })
        } catch (_: Exception) { fail(StagedError.TAMPER) }
    }
    /** New record: the key and the authenticated initialized-empty manifest are made together, then one atomic doc write. A crash before the write leaves a key and no record: never proof of empty. */
    private fun create(owner: String, install: String): Doc {
        if (anchor != null) {
            when (phase(owner, install)) {
                StagedInitPhase.ALLOWED -> try { anchor.reserve(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
                StagedInitPhase.RESERVED -> {} // an earlier creation did not finish and no record exists: retry the same creation
                StagedInitPhase.COMPLETE -> fail(StagedError.TAMPER)
                else -> fail(StagedError.NOT_CURRENT) // the ledger never granted creation (no fresh admission): never created from an ordinary session
            }
        }
        return createReserved(owner, install)
    }
    /** Body of creation, valid only under an existing ledger RESERVED. The first key namespace of an owner+install is a pure function of the identity, so a retry after a crash between the key and the
     * record finds and reuses the SAME key, and never mints a second namespace (a later DISCARDED rebirth uses a random nonce, as before). */
    private fun createReserved(owner: String, install: String): Doc {
        val d = Doc(owner, install, sha("otpanda.staged.init-nonce.v1\n$owner\n$install".toByteArray(Charsets.UTF_8)).take(32)); d.fresh = true
        try { sealer.ensureKey(d.alias) } catch (e: SealerException) { fail(if (e.kind == SealerException.Kind.LOCKED) StagedError.LOCKED else StagedError.UNAVAILABLE) }
        hooks.at("init.afterKey")
        save(d)
        hooks.at("init.afterDoc")
        if (anchor != null) { load(owner, install) ?: fail(StagedError.UNAVAILABLE); try { anchor.complete(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } } // read back, then mark
        return d
    }
    private fun save(d: Doc) {
        if (d.life == StagedLife.DISCARDING || d.life == StagedLife.DISCARDED) { d.inv = null; d.fresh = false } else if (d.inv != null || d.fresh) { sealInv(d); d.fresh = false }
        d.rev++
        val text = d.encode()
        val anch = anchor?.takeIf { phase(d.owner, d.install).let { p -> p != null && p != StagedInitPhase.NOT_PERMITTED } }
        try { anch?.prepareDoc(d.owner, d.install, textDigest(text)) } catch (_: Exception) { d.rev--; fail(StagedError.UNAVAILABLE) } // nothing written yet
        hooks.at("save.afterPrepare")
        try { store.write(stagedDocKey(d.owner, d.install), text) } catch (_: Exception) { d.rev--; fail(StagedError.UNAVAILABLE) }
        hooks.at("save.afterWrite")
        try { anch?.commitDoc(d.owner, d.install, textDigest(text)) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } // unknown outcome: the doc is written, the next load commits the pending digest
    }
    private fun aad(d: Doc, b: Batch, i: Item) = listOf("otpanda-staged-seed-v1", d.owner, d.install, b.id, "${b.epoch}", "${i.idx}", i.algorithm.name, "${i.digits}", "${i.period}")
        .joinToString("\u0000").toByteArray(Charsets.UTF_8)
    private fun meta(d: Doc, b: Batch) = StagedMeta(b.id, StagedScope(d.owner, d.install, b.epoch), b.nonce, b.count, b.digest, b.state, b.rev, b.entryIds, b.verified)

    /** Issues a token only while this owner+install is ACTIVE. Creates the (empty) record on first use. null when captured, kept or discarding. */
    fun authority(owner: String, install: String): AuthToken? = synchronized(lock) {
        ids(owner, install)
        if (!admission.isCurrent(owner, install)) return null
        var d = load(owner, install)
        if (d == null) d = create(owner, install) else heal(d)
        // A new admitted session after a discard starts a fresh record with a fresh wrapping key. An owed logout intent of the OLD session is preserved untouched.
        if (d.life == StagedLife.DISCARDED) { d.keyNonce = nonce(); d.life = StagedLife.ACTIVE; d.generation++; d.fresh = true; try { sealer.ensureKey(d.alias) } catch (e: SealerException) { fail(if (e.kind == SealerException.Kind.LOCKED) StagedError.LOCKED else StagedError.UNAVAILABLE) }; save(d) }
        if (d.life != StagedLife.ACTIVE) null else AuthToken(StagedScope(owner, install, 0), d.generation)
    }

    private fun active(scope: StagedScope, a: AuthToken): Doc {
        ids(scope.owner, scope.install)
        if (!admission.isCurrent(scope.owner, scope.install)) fail(StagedError.NOT_CURRENT)
        if (a.scope.owner != scope.owner || a.scope.install != scope.install) fail(StagedError.NOT_CURRENT)
        val d = load(scope.owner, scope.install) ?: fail(StagedError.NOT_CURRENT)
        if (d.life != StagedLife.ACTIVE || d.generation != a.generation) fail(StagedError.NOT_CURRENT)
        return d
    }

    fun stage(scope: StagedScope, stagingId: String, nonceText: String, payloadDigest: String, items: List<StagedItemIn>, a: AuthToken) = synchronized(lock) {
        try {
            ids(stagingId, nonceText)
            if (items.isEmpty() || items.size > MAX_BATCH_ITEMS || !payloadDigest.matches(Regex("[0-9a-f]{64}")) || scope.epoch < 0 || scope.epoch >= CUSTODY_MAX_SAFE_INT) fail(StagedError.INVALID_INPUT)
            if (items.any { it.digits !in 6..8 || it.period !in 1..86400 || it.seed.size !in LocalSeedCustody.MIN_SEED..LocalSeedCustody.MAX_SEED }) fail(StagedError.INVALID_INPUT)
            val d = active(scope, a)
            if (d.batches.containsKey(stagingId)) fail(StagedError.CONFLICT)
            if (d.batches.size >= MAX_BATCHES) fail(StagedError.CONFLICT)
            try { sealer.ensureKey(d.alias) } catch (e: SealerException) { fail(if (e.kind == SealerException.Kind.LOCKED) StagedError.LOCKED else StagedError.UNAVAILABLE) }
            hooks.at("stage.afterKey")
            val b = Batch(stagingId, scope.epoch, nonceText, items.size, payloadDigest, StagedState.STAGED, 0, emptyList(), false, emptyList())
            val sealedItems = items.mapIndexed { n, it ->
                val shell = Item(n, it.algorithm, it.digits, it.period, ByteArray(0))
                val ct = try { sealer.seal(d.alias, aad(d, b, shell), it.seed) } catch (e: SealerException) { fail(if (e.kind == SealerException.Kind.LOCKED) StagedError.LOCKED else StagedError.UNAVAILABLE) }
                Item(n, it.algorithm, it.digits, it.period, ct)
            }
            val full = Batch(stagingId, scope.epoch, nonceText, items.size, payloadDigest, StagedState.STAGED, 0, emptyList(), false, sealedItems)
            d.batches[stagingId] = full
            save(d) // seeds and meta land together or not at all
            hooks.at("stage.afterDoc")
        } finally { items.forEach { it.seed.fill(0) } }
    }

    /** Non-secret rows for this owner+install across all epochs and lifecycle states. Throws when the record cannot be trusted: never read a throw as "nothing held". */
    fun list(owner: String, install: String): List<StagedMeta> = synchronized(lock) {
        ids(owner, install); val d = load(owner, install) ?: return emptyList()
        d.batches.values.map { meta(d, it) }
    }

    /** Read-only integrity probe for retirement preflight. load() already authenticated a present manifest against the record. Then EVERY sealed item of every row is opened under its
     * wrapping key and AAD and zeroed at once. [ReadableReport.inventory] is true only when an authenticated manifest is present (false: legacy or discarded record, proves nothing).
     * null: no record. TAMPER: manifest, row or key failed. LOCKED/UNAVAILABLE: cannot tell. Never creates, repairs, deletes or changes a record or key. */
    fun verifyReadable(owner: String, install: String): ReadableReport? = synchronized(lock) {
        ids(owner, install); val d = load(owner, install) ?: return null
        for (b in d.batches.values) openAll(d, b).forEach { it.seed.fill(0) }
        ReadableReport(HeldSummary(d.life, d.batches.size, d.keys()), d.inv != null && (anchor == null || phase(owner, install) == StagedInitPhase.COMPLETE))
    }

    /** Crash recovery of a ledger RESERVED creation. Needs NO session and creates no staging, no login and no new key namespace: the exact ledger reservation is the only authority, and it is read, never
     * asserted. COMPLETED_FROM_RECORD: a record with an authenticated manifest exists (crash after the doc, before the ledger mark): the ledger is completed. CREATED_UNDER_RESERVATION: no record
     * (crash before the doc, with or without the key): the same deterministic key is reused and the empty record is created and read back. An empty record is true proof of none here because staging needs
     * the record and the reservation precedes it. NOT_RESERVED: nothing to do (no ledger, never granted, only ALLOWED, or already COMPLETE). A record that cannot be trusted throws TAMPER. Idempotent. */
    fun recoverReserved(owner: String, install: String): ReservedRecovery = synchronized(lock) {
        ids(owner, install)
        if (anchor == null || phase(owner, install) != StagedInitPhase.RESERVED) return ReservedRecovery.NOT_RESERVED
        val d = load(owner, install)
        if (d == null) { createReserved(owner, install); return ReservedRecovery.CREATED_UNDER_RESERVATION }
        if (d.inv == null) fail(StagedError.TAMPER)
        heal(d)
        if (phase(owner, install) != StagedInitPhase.COMPLETE) fail(StagedError.UNAVAILABLE)
        ReservedRecovery.COMPLETED_FROM_RECORD
    }

    /** Called after a fresh workspace admission, before any staging. With an anchor it creates the record only while the external ledger grants it (see [StagedInitAnchor]); otherwise it refuses. Idempotent. Needs the admitted session. */
    fun initializeAtAdmission(owner: String, install: String) { authority(owner, install) }

    fun held(owner: String, install: String): HeldSummary? = synchronized(lock) {
        ids(owner, install); val d = load(owner, install) ?: return null
        HeldSummary(d.life, d.batches.size, d.keys())
    }

    fun transition(scope: StagedScope, stagingId: String, expectedRevision: Long, next: StagedState, a: AuthToken, entryIds: List<String>? = null, newNonce: String? = null, receiptVerified: Boolean? = null): StagedMeta = synchronized(lock) {
        val d = active(scope, a)
        val b = d.batches[stagingId]?.takeIf { it.epoch == scope.epoch } ?: fail(StagedError.NOT_FOUND)
        if (b.rev != expectedRevision) fail(StagedError.CONFLICT)
        if (!legalStagedTransition(b.state, next)) fail(StagedError.CONFLICT)
        if (newNonce != null) { ids(newNonce); if (!(b.state == StagedState.ABORTED && next == StagedState.STAGED)) fail(StagedError.CONFLICT); b.nonce = newNonce }
        if (entryIds != null) { if (next != StagedState.SAVED || entryIds.size != b.count || entryIds.toSet().size != b.count || !entryIds.all(::validCustodyId)) fail(StagedError.INVALID_INPUT); b.entryIds = entryIds }
        if (next == StagedState.SAVED && b.entryIds.isEmpty()) fail(StagedError.INVALID_INPUT)
        if (receiptVerified != null) b.verified = receiptVerified
        b.state = next; b.rev++
        save(d)
        meta(d, b)
    }

    fun <T> withSeeds(scope: StagedScope, stagingId: String, expectedRevision: Long, a: AuthToken, use: (StagedMeta, List<StagedPlain>) -> T): T = synchronized(lock) {
        val d = active(scope, a)
        val b = d.batches[stagingId]?.takeIf { it.epoch == scope.epoch } ?: fail(StagedError.NOT_FOUND)
        if (b.rev != expectedRevision) fail(StagedError.CONFLICT)
        val plain = openAll(d, b)
        try { use(meta(d, b), plain) } finally { plain.forEach { it.seed.fill(0) } }
    }

    private fun openAll(d: Doc, b: Batch): List<StagedPlain> {
        val out = ArrayList<StagedPlain>()
        try {
            for (i in b.items) {
                val seed = try { sealer.open(d.alias, aad(d, b, i), i.sealed) } catch (e: SealerException) {
                    fail(when (e.kind) { SealerException.Kind.LOCKED -> StagedError.LOCKED; SealerException.Kind.MISSING -> StagedError.TAMPER; else -> StagedError.UNAVAILABLE })
                } catch (_: Exception) { fail(StagedError.TAMPER) }
                out.add(StagedPlain(seed, i.algorithm, i.digits, i.period))
            }
        } catch (e: Exception) { out.forEach { it.seed.fill(0) }; throw e }
        return out
    }

    fun remove(scope: StagedScope, stagingId: String, expectedRevision: Long, a: AuthToken) = synchronized(lock) {
        val d = active(scope, a)
        val b = d.batches[stagingId]?.takeIf { it.epoch == scope.epoch } ?: fail(StagedError.NOT_FOUND)
        if (b.rev != expectedRevision) fail(StagedError.CONFLICT)
        d.batches.remove(stagingId); save(d)
    }

    /** Server-confirmed batch moves into custody. Requires SAVED with a verified receipt. The sink commits every item idempotently; only after it returns true is the
     * staged record removed. A crash between leaves the batch SAVED and the retry runs the sink again. Anything unverified keeps the seeds. */
    fun handoff(scope: StagedScope, stagingId: String, expectedRevision: Long, a: AuthToken, sink: CustodySink): Boolean = synchronized(lock) {
        val d = active(scope, a)
        val b = d.batches[stagingId]?.takeIf { it.epoch == scope.epoch } ?: fail(StagedError.NOT_FOUND)
        if (b.rev != expectedRevision) fail(StagedError.CONFLICT)
        if (b.state != StagedState.SAVED || !b.verified || b.entryIds.size != b.count) return false
        val plain = openAll(d, b)
        val ok = try { sink.commitAll(StagedScope(d.owner, d.install, b.epoch), stagingId, b.entryIds, plain) } finally { plain.forEach { it.seed.fill(0) } }
        if (!ok) return false
        hooks.at("handoff.afterSink")
        d.batches.remove(stagingId); save(d)
        true
    }

    // ---- sign-out lifecycle ----

    /** Step 1. Persists CAPTURED and a new generation before returning, so every older token, in-flight stage and opener is refused from now on.
     * Idempotent for an already captured record (same intent). Refused while kept or discarding. */
    fun capture(owner: String, install: String): SignOutCapture = synchronized(lock) {
        ids(owner, install)
        if (!admission.isCurrent(owner, install)) fail(StagedError.NOT_CURRENT)
        var d = load(owner, install)
        if (d == null) d = create(owner, install) else heal(d)
        when (d.life) {
            StagedLife.ACTIVE -> { d.life = StagedLife.CAPTURED; d.generation++; d.intent = nonce(); d.captureRev = d.rev + 1; save(d) }
            StagedLife.CAPTURED -> {}
            else -> fail(StagedError.NOT_CURRENT)
        }
        hooks.at("capture.afterDoc")
        SignOutCapture(owner, install, d.intent, d.generation, d.captureRev, d.keys())
    }

    private fun captured(c: SignOutCapture): Doc {
        ids(c.owner, c.install)
        val d = load(c.owner, c.install) ?: fail(StagedError.NOT_CURRENT)
        if (d.life != StagedLife.CAPTURED || d.intent != c.intentId || d.generation != c.generation) fail(StagedError.NOT_CURRENT)
        if (d.captureRev != c.revision) fail(StagedError.CONFLICT)
        return d
    }

    /** Runs [f] while holding the vault lock, only if [c] is EXACTLY the current CAPTURED state (owner, install, intent, generation, revision and unsynced count). Otherwise fails
     * before [f] with NOT_CURRENT (cancelled, replaced, wrong generation or intent) or CONFLICT (revision or unsynced count differ). A cancel, commit or capture cannot interleave with [f];
     * callers that take another lock inside [f] must always take the vault lock first. */
    fun <T> whileCaptured(c: SignOutCapture, f: () -> T): T = synchronized(lock) {
        val d = captured(c)
        if (d.keys() != c.unsynced) fail(StagedError.CONFLICT)
        f()
    }

    /** Cancel: back to ACTIVE under a new generation, so tokens from before the capture stay dead. The caller asks authority() again. Needs the session still admitted: once a sign-out
     * choice is journaled the admission gate denies it, so cancel is impossible from then on even when called on the vault directly. */
    fun cancel(c: SignOutCapture) = synchronized(lock) {
        ids(c.owner, c.install)
        if (!admission.isCurrent(c.owner, c.install)) fail(StagedError.NOT_CURRENT)
        val d = captured(c); d.life = StagedLife.ACTIVE; d.generation++; d.intent = "-"; d.captureRev = 0; save(d)
    }

    /** Keep: nothing is deleted. In ONE durable document write this records the disposition (KEPT, so local signed-out) AND the exact remote-logout-owed intent.
     * There is no crash point between them: after a crash either the record is still CAPTURED (nothing chosen, nothing owed) or it is KEPT with the intent. [logoutIntent] is an
     * opaque non-secret handle the session lane resolves to the exact credential to revoke (never the credential itself). The record stays sealed and denied until the same owner
     * and install reopen it after the remote logout is confirmed. */
    fun commitKeep(c: SignOutCapture, logoutIntent: String) = synchronized(lock) {
        if (!logoutIntent.matches(INTENT)) fail(StagedError.INVALID_INPUT)
        val d = captured(c); requireIntent(d, logoutIntent)
        d.life = StagedLife.KEPT; if (logoutIntent !in d.logouts) d.logouts.add(logoutIntent); save(d); hooks.at("keep.afterDoc")
    }

    /** Discard: ONE durable write records DISCARDING (denied for good) AND the logout-owed intent, then destroys the wrapping key (crypto-erase), then clears every ciphertext, leaving
     * DISCARDED with only the intent. Returns cleanupComplete=false when a step could not be confirmed; [recover] and [reopen] retry. */
    fun commitDiscard(c: SignOutCapture, logoutIntent: String): DiscardOutcome = synchronized(lock) {
        if (!logoutIntent.matches(INTENT)) fail(StagedError.INVALID_INPUT)
        val d = captured(c); requireIntent(d, logoutIntent)
        d.life = StagedLife.DISCARDING; if (logoutIntent !in d.logouts) d.logouts.add(logoutIntent); save(d)
        hooks.at("discard.afterDeny")
        finishDiscard(d)
    }

    /** Before any commit write: the intent must be pinned in the session journal. Older still-owed intents stay in the queue untouched; each is confirmed on its own. */
    private fun requireIntent(d: Doc, intent: String) {
        if (!pins.isPinned(d.owner, d.install, intent)) fail(StagedError.INTENT_NOT_PINNED)
    }

    private fun finishDiscard(d: Doc): DiscardOutcome {
        try { sealer.deleteKey(d.alias) } catch (_: Exception) { return DiscardOutcome(false) }
        hooks.at("discard.afterKeyDelete")
        d.batches.clear(); d.life = StagedLife.DISCARDED
        try { save(d) } catch (_: Exception) { return DiscardOutcome(false) }
        return DiscardOutcome(true)
    }

    /** The exact intent still owed to the server for this owner+install, or null. Read-only. */
    fun logoutOwed(owner: String, install: String): String? = owedIntents(owner, install).firstOrNull()

    /** Every owed intent, oldest first. Read-only. */
    fun owedIntents(owner: String, install: String): List<String> = synchronized(lock) {
        ids(owner, install); load(owner, install)?.logouts?.toList() ?: emptyList()
    }

    /** The session lane calls this only after the server confirmed that exact revocation. Clears the intent; a DISCARDED record is then removed. false when [intent] is not the owed one. */
    fun confirmLogout(owner: String, install: String, intent: String): Boolean = synchronized(lock) {
        ids(owner, install); val d = load(owner, install) ?: return false
        if (intent !in d.logouts) return false
        if (d.life == StagedLife.DISCARDING) fail(StagedError.CONFLICT)
        if (d.life == StagedLife.DISCARDED && d.logouts.size == 1) {
            val anch = anchor?.takeIf { phase(owner, install).let { p -> p != null && p != StagedInitPhase.NOT_PERMITTED } }
            try { anch?.prepareDoc(owner, install, "absent"); store.delete(stagedDocKey(owner, install)); anch?.commitDoc(owner, install, "absent") } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        }
        else { d.logouts.remove(intent); save(d) }
        true
    }

    /** Same verified, currently admitted owner and install only. KEPT or CAPTURED (crash before a choice) becomes ACTIVE under a new generation. The wrapping key is untouched,
     * so kept seeds stay readable. An owed remote-logout intent of the old session does NOT block this and is left exactly as recorded (the new session is never the one revoked).
     * DISCARDING is finished, never reopened. Returns null when nothing retained is held (use [authority] to start staging). */
    fun reopen(owner: String, install: String): AuthToken? = synchronized(lock) {
        ids(owner, install)
        if (!admission.isCurrent(owner, install)) fail(StagedError.NOT_CURRENT)
        val d = load(owner, install) ?: return null
        when (d.life) {
            StagedLife.ACTIVE -> AuthToken(StagedScope(owner, install, 0), d.generation)
            StagedLife.KEPT, StagedLife.CAPTURED -> {
                d.life = StagedLife.ACTIVE; d.generation++; d.intent = "-"; d.captureRev = 0; save(d); hooks.at("reopen.afterDoc"); AuthToken(StagedScope(owner, install, 0), d.generation)
            }
            StagedLife.DISCARDING -> { finishDiscard(d); null }
            StagedLife.DISCARDED -> null
        }
    }

    /** Startup: finishes every DISCARDING record and removes wrapping keys no record references. Aborts the key sweep (deleting nothing) when any record is unreadable. */
    fun recover(): Int = synchronized(lock) {
        var finished = 0
        val referenced = HashSet<String>()
        val keys = try { store.keys() } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        for (k in keys) {
            val text = try { store.read(k) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } ?: fail(StagedError.UNAVAILABLE) // a listed key that reads as absent is ambiguous: abort, sweep nothing
            val (o, i) = try { val l = text.split('\n'); dec(l[1].removePrefix("owner ")) to dec(l[2].removePrefix("install ")) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
            val d = try { Doc.decode(text, o, i).also { require(stagedDocKey(o, i) == k) } } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
            if (d.life == StagedLife.DISCARDING) { if (finishDiscard(d).cleanupComplete) finished++ else referenced.add(d.alias) } else if (d.life != StagedLife.DISCARDED) referenced.add(d.alias)
        }
        val orphans = try { sealer.aliases().filter { it.startsWith(KEY_PREFIX) && it !in referenced } } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        orphans.forEach { runCatching { sealer.deleteKey(it) } }
        finished
    }
}

/** Custody sink over [NativeSeedCustodyCore] import-receipt markers for ONE verified server receipt. [receiptId], [versions] (server seed versions in entry order) and [epoch]
 * come from that receipt (an interface this slice does not have). Success means EVERY item has an exact durable marker whose vault key was confirmed against the staged seed by
 * a full-width keyed commitment check. Pass 1 checks every item without writing; any mismatch, unknown or unavailable state returns false before anything is created. Pass 2 imports
 * the missing items (an interrupted earlier attempt resumes), then pass 3 re-confirms every item. A record with no marker, a different receipt, a retired record or a different
 * seed is "unknown": false, staged seed kept, nothing replaced or deleted. Two OTP codes are never used as proof. */
class NativeCustodySink(private val core: NativeSeedCustodyCore, private val receiptId: String, private val versions: List<Long>, private val epoch: Long) : CustodySink {
    override fun commitAll(scope: StagedScope, stagingId: String, entryIds: List<String>, items: List<StagedPlain>): Boolean {
        if (versions.size != items.size || entryIds.size != items.size || items.isEmpty()) return false
        fun check(n: Int) = core.checkReceipt(scope.owner, scope.install, stagingId, n, receiptId, entryIds[n], versions[n], items[n].algorithm, items[n].digits, items[n].period, items[n].seed.copyOf(), epoch)
        try {
            val first = items.indices.map { check(it) }
            if (first.any { it != NativeSeedCustodyCore.ReceiptState.ABSENT && it != NativeSeedCustodyCore.ReceiptState.CONFIRMED }) return false
            for (n in items.indices) if (first[n] == NativeSeedCustodyCore.ReceiptState.ABSENT) {
                val r = core.importReceipt(scope.owner, scope.install, stagingId, n, receiptId, entryIds[n], versions[n], items[n].algorithm, items[n].digits, items[n].period, items[n].seed.copyOf(), epoch)
                if (r != NativeSeedCustodyCore.ReceiptState.CREATED && r != NativeSeedCustodyCore.ReceiptState.CONFIRMED) return false
            }
            return items.indices.all { check(it) == NativeSeedCustodyCore.ReceiptState.CONFIRMED }
        } catch (_: CustodyFailure) { return false }
    }
}
