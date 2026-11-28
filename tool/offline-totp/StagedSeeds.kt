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
data class HeldSummary(val life: StagedLife, val batches: Int, val keys: Int)
data class DiscardOutcome(val cleanupComplete: Boolean)

/** Native admission: true only while this owner+install is the signed-in, admitted session RIGHT NOW. Evaluated inside the vault lock on every authority, capture,
 * reopen and mutation. The real implementation is the native session/admission source (NOT a raw identity string supplied by Dart). No implementation exists in this slice. */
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
    val batches = LinkedHashMap<String, Batch>()
    val alias get() = KEY_PREFIX + sha("$keyNonce\n$owner\n$install".toByteArray(Charsets.UTF_8))
    fun keys() = batches.values.sumOf { it.count }

    fun encode(): String = buildString {
        append(DOC_HEADER).append('\n').append("owner ").append(enc(owner)).append('\n').append("install ").append(enc(install)).append('\n')
        append("keynonce ").append(keyNonce).append('\n').append("life ").append(life.name).append('\n')
        append("gen ").append(generation).append('\n').append("rev ").append(rev).append('\n').append("capture ").append(intent).append(' ').append(captureRev).append('\n').append("logout ").append(if (logouts.isEmpty()) "-" else logouts.joinToString(",")).append('\n')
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
            val itemsOf = HashMap<String, MutableList<Item>>()
            val order = ArrayList<List<String>>()
            for (n in 9 until lines.size - 2) {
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
) {
    private val lock = Any()
    private val random = SecureRandom()
    private fun fail(e: StagedError): Nothing = throw StagedFailure(e)
    private fun ids(vararg s: String) { if (!s.all(::validCustodyId)) fail(StagedError.INVALID_INPUT) }
    private fun nonce(): String = ByteArray(16).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it) }

    private fun load(owner: String, install: String): Doc? = try {
        store.read(stagedDocKey(owner, install))?.let { Doc.decode(it, owner, install) }
    } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
    private fun save(d: Doc) {
        d.rev++
        try { store.write(stagedDocKey(d.owner, d.install), d.encode()) } catch (_: Exception) { d.rev--; fail(StagedError.UNAVAILABLE) }
    }
    private fun aad(d: Doc, b: Batch, i: Item) = listOf("otpanda-staged-seed-v1", d.owner, d.install, b.id, "${b.epoch}", "${i.idx}", i.algorithm.name, "${i.digits}", "${i.period}")
        .joinToString("\u0000").toByteArray(Charsets.UTF_8)
    private fun meta(d: Doc, b: Batch) = StagedMeta(b.id, StagedScope(d.owner, d.install, b.epoch), b.nonce, b.count, b.digest, b.state, b.rev, b.entryIds, b.verified)

    /** Issues a token only while this owner+install is ACTIVE. Creates the (empty) record on first use. null when captured, kept or discarding. */
    fun authority(owner: String, install: String): AuthToken? = synchronized(lock) {
        ids(owner, install)
        if (!admission.isCurrent(owner, install)) return null
        var d = load(owner, install)
        if (d == null) { d = Doc(owner, install, nonce()); save(d) }
        // A new admitted session after a discard starts a fresh record with a fresh wrapping key. An owed logout intent of the OLD session is preserved untouched.
        if (d.life == StagedLife.DISCARDED) { d.keyNonce = nonce(); d.life = StagedLife.ACTIVE; d.generation++; save(d) }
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
        if (d == null) { d = Doc(owner, install, nonce()); save(d) }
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
        if (d.life == StagedLife.DISCARDED && d.logouts.size == 1) { try { store.delete(stagedDocKey(owner, install)) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } }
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
