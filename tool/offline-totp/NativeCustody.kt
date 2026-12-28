package org.otpanda.totp

import java.security.MessageDigest
import java.util.Base64

// Native seed custody v2: the Kotlin side of the Dart NativeSeedCustody contract (owner, entry, seed version, local epoch, version floors,
// minimum-accepted versions, snapshots, disable/enable, durable metadata). Pure JVM logic over KeyVault (platform key vault) and OwnerStateStore
// (durable non-secret metadata). No seed is ever stored or returned: the seed becomes a non-exportable vault key whose alias is the SHA-256 of the
// canonical AAD, so the key's identity is bound to owner, entry, version, algorithm, digits, period and epoch (see custodyAad). Not wired into the app.
//
// Protection is reported, not required: Android Keystore hardware is HARDWARE_HMAC, a software-backed Keystore key is OS_ENCRYPTED (user decision
// 2026-11-26 17:32: OS-encrypted software custody is allowed, no plaintext fallback). If the vault refuses, nothing is stored.

const val CUSTODY_MAX_SAFE_INT = 9007199254740991L
private const val ALIAS_PREFIX = "otpanda.totp.v2."
private const val STATE_HEADER = "otpanda-custody-state-v2"
private const val MAX_SNAPSHOT_ENTRIES = 5000 // tentative, same as the Dart contract

enum class CustodyError {
    UNAVAILABLE, LOCKED, MISSING_KEY, NOT_FOUND, TAMPER, VERSION_CONFLICT, STALE_EPOCH, EPOCH_MISMATCH, DENIED, DISABLED,
    STALE_SNAPSHOT, INVALID_SNAPSHOT, INVALID_INPUT, METADATA_UNAVAILABLE,
}

/** Carries only the error kind: never a seed, code, account id or platform message. */
class CustodyFailure(val error: CustodyError) : Exception(error.name)

enum class Protection { HARDWARE_HMAC, HARDWARE_WRAPPED, OS_ENCRYPTED, UNAVAILABLE }
data class Capability(val protection: Protection, val reason: String?)
data class CustodyOwnerState(val epoch: Long, val enabled: Boolean)
internal data class LogoutAdmissionBinding(val owner: String, val install: String, val epoch: Long, val device: String, val incarnation: String)
internal fun validLogoutIncarnation(value: String) = Regex("[A-Za-z0-9_-]{22,64}").matches(value)

data class Snapshot(
    val epoch: Long, val revision: Long, val complete: Boolean,
    val versions: Map<String, Long>, val tombstones: Map<String, Long> = emptyMap(),
    /** Entries the server lists as unsupported or metadata-pending. A complete snapshot does not remove them by absence from [versions]. A tombstone still does. */
    val preserve: Set<String> = emptySet(),
) {
    /** SHA-256 over the canonical full statement (epoch, revision, complete, sorted versions, tombstones, preserve). Equal ids and values give an equal identity. */
    fun identity(): String {
        val t = buildString {
            append("e ").append(epoch).append("\nr ").append(revision).append("\nc ").append(if (complete) 1 else 0).append('\n')
            for ((e, v) in versions.toSortedMap()) append("v ").append(enc(e)).append(' ').append(v).append('\n')
            for ((e, v) in tombstones.toSortedMap()) append("t ").append(enc(e)).append(' ').append(v).append('\n')
            for (e in preserve.sorted()) append("p ").append(enc(e)).append('\n')
        }
        return java.security.MessageDigest.getInstance("SHA-256").digest(t.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }
}

data class ReconcileOutcome(
    val removed: List<String>, val superseded: List<String>, val needsProvision: List<String>, val pendingPurge: List<String>,
)

/** One live entry's non-secret metadata. No seed, no key alias. [floor] and [minAccept] are the entry's persisted version marks for the current epoch. */
data class CatalogEntry(
    val entry: String, val version: Long, val epoch: Long, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int, val level: String,
    val floor: Long, val minAccept: Long,
)
/** Durable read-only catalog of one owner: the local preference (enabled is the default until an explicit opt-out) plus live entries and entries whose physical delete is pending. */
data class CustodyCatalog(val epoch: Long, val enabled: Boolean, val entries: List<CatalogEntry>, val pendingPurge: List<String>)

/** Outcome of an ordinary sign-out or owner-switch purge. It never changes the opt-out preference. */
data class PurgeOutcome(val purged: Boolean, val epoch: Long)

/** [denied] is always true once the call returns. [purged] is false while a physical delete is still pending. */
data class ClearOutcome(val purged: Boolean) { val denied: Boolean get() = true }

/** Durable non-secret metadata, one opaque text document per owner key. read/write/keys may throw IOException: custody then fails closed. */
interface OwnerStateStore {
    fun read(key: String): String?
    fun readSettled(key: String): String? { throw java.io.IOException("settled custody read unsupported") }
    /** Atomic replace. A failed write must leave the previous document intact. */
    fun write(key: String, text: String)
    /** Used only by confirmed logout; ordinary metadata writes are unchanged. */
    fun writeLogoutChecked(key: String, text: String) { throw java.io.IOException("checked logout unsupported") }
    fun confirmLogoutChecked(key: String, text: String) { throw java.io.IOException("checked logout unsupported") }
    /** Every stored key. An unlistable store must throw, never return an empty set. */
    fun keys(): Set<String>
}

/** Shared file presence checks for custodial stores. Only an observed
 * NoSuchFileException is absence. Directory entries include recoverable
 * AtomicFile records; an unresolved staging-only file blocks maintenance. */
internal object CustodyStateFiles {
    private val noFollow = java.nio.file.LinkOption.NOFOLLOW_LINKS
    private val record = Regex("^([0-9a-f]{64})\\.state(?:\\.bak|\\.new)?$")
    private val staged = Regex("^[0-9a-f]{64}-.*\\.staged$")
    private fun attributes(path: java.nio.file.Path): java.nio.file.attribute.BasicFileAttributes? = try {
        java.nio.file.Files.readAttributes(path, java.nio.file.attribute.BasicFileAttributes::class.java, noFollow)
    } catch (_: java.nio.file.NoSuchFileException) { null }

    fun keys(dir: java.io.File): Set<String> {
        val path = dir.toPath()
        val attrs = attributes(path) ?: return emptySet()
        if (!attrs.isDirectory) throw java.io.IOException("State directory unavailable")
        return java.nio.file.Files.newDirectoryStream(path).use { entries ->
            val owners = linkedSetOf<String>()
            for (entry in entries) {
                val name = entry.fileName.toString()
                if (staged.matches(name)) throw java.io.IOException("Unsettled custody state")
                val key = record.matchEntire(name)?.groupValues?.get(1) ?: continue
                if (attributes(entry)?.isRegularFile != true) throw java.io.IOException("Unreadable custody record")
                owners.add(key)
            }
            owners
        }
    }

    /** Speculative reads never open AtomicFile. Refuse every unsettled sibling,
     * even beside a readable primary. No backup restore or stale-stage cleanup. */
    fun readSettled(dir: java.io.File, key: String, maxBytes: Int): String? {
        require(Regex("[0-9a-f]{64}").matches(key))
        return readSettledAtomicPrimary(dir, "$key.state", maxBytes, "$key-*.staged")?.let {
            Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(it)).toString()
        }
    }

    /** Shared by the custody stores and the staging admission/journal readers.
     * Product custody calls run on one native worker; the protected logout cell
     * uses its own common lock. The second observation is an extra fail-closed
     * check, not a lock or protection against code running as the app UID. */
    fun readSettledAtomicPrimary(dir: java.io.File, name: String, maxBytes: Int, staged: String? = null): ByteArray? {
        val parent = dir.toPath()
        val path = parent.resolve(name)
        fun observe(): java.nio.file.attribute.BasicFileAttributes? {
            val d = attributes(parent) ?: return null
            if (!d.isDirectory) throw java.io.IOException("State directory unavailable")
            if (attributes(parent.resolve("$name.bak")) != null || attributes(parent.resolve("$name.new")) != null) {
                throw java.io.IOException("Unsettled state")
            }
            if (staged != null) java.nio.file.Files.newDirectoryStream(parent, staged).use {
                if (it.iterator().hasNext()) throw java.io.IOException("Unsettled state")
            }
            return attributes(path)
        }
        val before = observe() ?: return null
        if (!before.isRegularFile || before.size() > maxBytes) throw java.io.IOException("Unreadable state")
        val bytes = java.nio.file.Files.newInputStream(path, noFollow).use { readBounded(it, maxBytes + 1) }
        val after = observe()
        if (after == null || !after.isRegularFile || before.fileKey() != after.fileKey() ||
            before.lastModifiedTime() != after.lastModifiedTime() || before.size() != after.size() ||
            bytes.size.toLong() != after.size() || bytes.size > maxBytes) throw java.io.IOException("State changed while reading")
        return bytes
    }

    /** False only when every canonical candidate is proven absent. A lone
     * unfinished .new contains no confirmed AtomicFile publication. A .bak
     * is recoverable by AtomicFile and must be handed to its read method. */
    fun shouldRead(dir: java.io.File, key: String): Boolean {
        require(Regex("[0-9a-f]{64}").matches(key))
        val d = dir.toPath()
        val attrs = attributes(d) ?: return false
        if (!attrs.isDirectory) throw java.io.IOException("State directory unavailable")
        val names = listOf("$key.state", "$key.state.bak", "$key.state.new")
        val siblings = names.map { attributes(d.resolve(it)) }
        if (siblings.any { it != null && !it.isRegularFile }) throw java.io.IOException("Unreadable custody record")
        java.nio.file.Files.newDirectoryStream(d, "$key-*.staged").use {
            if (it.iterator().hasNext()) throw java.io.IOException("Unsettled custody state")
        }
        if (siblings.all { it == null }) return false
        if (siblings[0] == null && siblings[1] == null) throw java.io.IOException("Unsettled custody state")
        return true
    }
}

private val badId = Regex("[\\u0000-\\u001f\\u007f]")
fun validCustodyId(s: String) = s.isNotEmpty() && s.length <= 128 && !badId.containsMatchIn(s)

/** Same bytes as the Dart custodyAad: length-prefixed (4-byte big-endian) UTF-8 fields. */
fun custodyAad(owner: String, entry: String, version: Long, algorithm: TotpCalculator.Algorithm, digits: Int, period: Int, epoch: Long): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    fun field(text: String) {
        val b = text.toByteArray(Charsets.UTF_8)
        out.write(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte()))
        out.write(b)
    }
    field("otpanda-native-seed-record-v1"); field(owner); field(entry); field("$version")
    field(algorithm.name.lowercase()); field("$digits"); field("$period"); field("$epoch")
    return out.toByteArray()
}

private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }
private fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
fun custodyAlias(owner: String, entry: String, version: Long, algorithm: TotpCalculator.Algorithm, digits: Int, period: Int, epoch: Long) =
    ALIAS_PREFIX + hex(sha256(custodyAad(owner, entry, version, algorithm, digits, period, epoch)))
fun ownerKey(owner: String) = hex(sha256(owner.toByteArray(Charsets.UTF_8)))

private val b64e = Base64.getUrlEncoder().withoutPadding()
private val b64d = Base64.getUrlDecoder()
private fun enc(s: String) = b64e.encodeToString(s.toByteArray(Charsets.UTF_8))
private fun dec(s: String) = String(b64d.decode(s), Charsets.UTF_8)

internal class Rec(val entry: String, val version: Long, val epoch: Long, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int, val level: String, val alias: String)
internal data class Pend(val entry: String, val alias: String)
internal class Marks(var floor: Long = 0, var denyUp: Long = 0, var minAccept: Long = 0)

/** All durable state of one owner. Records here are LIVE only: a denied record moves to [pending] in the same write, so a live record is always usable. */
internal class OwnerState(val owner: String) {
    var epoch = 0L
    var disabled = false
    var snapEpoch = -1L // -1: none applied
    var snapRevision = 0L
    var snapIdentity = "" // empty: written before identities existed, so an equal revision is never replayed
    val records = LinkedHashMap<String, Rec>()
    /**
     * A whole-set pull in progress: keys already imported, nothing visible yet. It is durable so a later
     * batch in the same pull sees the earlier ones, and it carries the snapshot it was read from, so a
     * snapshot that moves discards it instead of committing a set that was never whole. Records here are
     * NOT live: no read path, no code generation, no catalog, no ready.
     */
    val staged = LinkedHashMap<String, Rec>()
    var stageRevision = -1L // -1: no pull staged
    var stageGeneration = -1L
    val marks = HashMap<String, Marks>()
    val pending = ArrayList<Pend>()
    var logoutEpoch: Long? = null
    var logoutToken: String? = null
    val logoutAliases = sortedSetOf<String>()

    fun marksOf(entry: String) = marks.getOrPut(entry) { Marks() }
    fun deny(entry: String, version: Long) {
        val m = marksOf(entry)
        if (version > m.denyUp) m.denyUp = version
        if (version > m.floor) m.floor = version
    }
    fun retire(rec: Rec) { records.remove(rec.entry); pending.add(Pend(rec.entry, rec.alias)) }
    /** Drops a staged pull: its keys go to the deferred-delete list, and nothing ever becomes visible. */
    fun discardStaged() {
        for (r in staged.values) if (pending.none { it.alias == r.alias }) pending.add(Pend(r.entry, r.alias))
        staged.clear(); stageRevision = -1; stageGeneration = -1
    }
    /** A local epoch rise: epoch-scoped marks start over and every record from an older epoch is denied. */
    fun advance(to: Long) {
        if (to <= epoch) return
        epoch = to
        marks.clear()
        for (r in records.values.filter { it.epoch < to }) retire(r)
    }

    fun encode(): String = buildString {
        append(STATE_HEADER).append('\n').append("owner ").append(enc(owner)).append('\n')
        append("epoch ").append(epoch).append('\n').append("disabled ").append(if (disabled) 1 else 0).append('\n')
        append(if (snapEpoch < 0) "snap none\n" else "snap $snapEpoch $snapRevision" + (if (snapIdentity.isEmpty()) "" else " $snapIdentity") + "\n")
        for ((e, m) in marks.toSortedMap()) if (m.floor > 0 || m.denyUp > 0 || m.minAccept > 0)
            append("mark ${enc(e)} ${m.floor} ${m.denyUp} ${m.minAccept}\n")
        for ((e, r) in records.toSortedMap()) append("rec ${enc(e)} ${r.version} ${r.epoch} ${r.algorithm.name} ${r.digits} ${r.period} ${r.level} ${r.alias}\n")
        if (staged.isNotEmpty()) {
            append("stage-tag ").append(stageRevision).append(' ').append(stageGeneration).append('\n')
            for ((e, r) in staged.toSortedMap()) append("stage ${enc(e)} ${r.version} ${r.epoch} ${r.algorithm.name} ${r.digits} ${r.period} ${r.level} ${r.alias}\n")
        }
        for (p in pending.sortedWith(compareBy({ it.entry }, { it.alias }))) append("pend ${enc(p.entry)} ${p.alias}\n")
        logoutToken?.let { append("logout $logoutEpoch $it\n") }
        for (alias in logoutAliases) append("logout-alias $alias\n")
        append("end\n")
    }

    companion object {
        /** Strict: exact grammar, canonical re-encoding, owner must match. Anything else is unusable (custody fails closed), never partially read. */
        fun decode(text: String, expectedOwner: String): OwnerState {
            require(text.length <= 1_048_576)
            val lines = text.split('\n')
            require(lines.size >= 7 && lines.last().isEmpty() && lines[lines.size - 2] == "end" && lines[0] == STATE_HEADER)
            val owner = lines[1].removePrefix("owner ").also { require(lines[1].startsWith("owner ")) }.let(::dec)
            require(owner == expectedOwner && validCustodyId(owner))
            val s = OwnerState(owner)
            s.epoch = lines[2].removePrefix("epoch ").also { require(lines[2].startsWith("epoch ")) }.toLong()
            require(s.epoch in 0 until CUSTODY_MAX_SAFE_INT)
            require(lines[3] == "disabled 0" || lines[3] == "disabled 1"); s.disabled = lines[3] == "disabled 1"
            if (lines[4] != "snap none") {
                val p = lines[4].split(' '); require((p.size == 3 || p.size == 4) && p[0] == "snap")
                if (p.size == 4) { require(p[3].matches(Regex("[0-9a-f]{64}"))); s.snapIdentity = p[3] }
                s.snapEpoch = p[1].toLong(); s.snapRevision = p[2].toLong()
                require(s.snapEpoch in 0 until CUSTODY_MAX_SAFE_INT && s.snapRevision in 1..CUSTODY_MAX_SAFE_INT)
            }
            for (i in 5 until lines.size - 2) {
                val p = lines[i].split(' ')
                when (p[0]) {
                    "mark" -> { require(p.size == 5); val m = Marks(p[2].toLong(), p[3].toLong(), p[4].toLong())
                        require(m.floor in 0..CUSTODY_MAX_SAFE_INT && m.denyUp in 0..CUSTODY_MAX_SAFE_INT && m.minAccept in 0..CUSTODY_MAX_SAFE_INT)
                        require(s.marks.put(dec(p[1]), m) == null) }
                    "rec" -> { require(p.size == 9); val e = dec(p[1])
                        val alg = TotpCalculator.Algorithm.entries.first { it.name == p[4] }
                        val r = Rec(e, p[2].toLong(), p[3].toLong(), alg, p[5].toInt(), p[6].toInt(), p[7], p[8])
                        require(validCustodyId(e) && r.version in 1..CUSTODY_MAX_SAFE_INT && r.epoch in 0 until CUSTODY_MAX_SAFE_INT)
                        require(r.digits in 6..10 && r.period in 1..86400 && r.level.matches(Regex("[a-z0-9_-]{1,32}")) && r.alias.matches(Regex("$ALIAS_PREFIX[0-9a-f]{64}")))
                        require(s.records.put(e, r) == null) }
                    "stage-tag" -> {
                        require(p.size == 3 && s.staged.isEmpty() && s.stageRevision < 0)
                        s.stageRevision = p[1].toLong(); s.stageGeneration = p[2].toLong()
                        require(s.stageRevision in 1..CUSTODY_MAX_SAFE_INT && s.stageGeneration in 0 until CUSTODY_MAX_SAFE_INT)
                    }
                    "stage" -> { require(p.size == 9 && s.stageRevision >= 0)
                        val e = dec(p[1])
                        val alg = TotpCalculator.Algorithm.entries.first { it.name == p[4] }
                        val r = Rec(e, p[2].toLong(), p[3].toLong(), alg, p[5].toInt(), p[6].toInt(), p[7], p[8])
                        require(validCustodyId(e) && r.version in 1..CUSTODY_MAX_SAFE_INT && r.epoch in 0 until CUSTODY_MAX_SAFE_INT)
                        require(r.digits in 6..10 && r.period in 1..86400 && r.level.matches(Regex("[a-z0-9_-]{1,32}")) && r.alias.matches(Regex("$ALIAS_PREFIX[0-9a-f]{64}")))
                        require(s.staged.put(e, r) == null) } // the same entry may be live at an older version: that is an update
                    "pend" -> { require(p.size == 3); val e = dec(p[1]); require(validCustodyId(e) && p[2].matches(Regex("$ALIAS_PREFIX[0-9a-f]{64}"))); s.pending.add(Pend(e, p[2])) }
                    "logout" -> {
                        require(p.size == 3 && s.logoutToken == null && validLogoutIncarnation(p[2]))
                        val old = p[1].toLong(); require(old in 0 until s.epoch)
                        s.logoutEpoch = old; s.logoutToken = p[2]
                    }
                    "logout-alias" -> {
                        require(p.size == 2 && s.logoutToken != null && p[1].matches(Regex("$ALIAS_PREFIX[0-9a-f]{64}")))
                        require(s.logoutAliases.add(p[1]) && s.records.values.none { it.alias == p[1] })
                    }
                    else -> throw IllegalArgumentException("line")
                }
            }
            require(s.encode() == text) { "not canonical" }
            return s
        }
    }
}

/** The most entries one pull request may carry (the api's MAX_PULL). A vault larger than this is pulled as several batches and published once,
 * so this bounds a request and never an account. */
const val MAX_PULL_ENTRIES = 100

class NativeSeedCustodyCore(private val vault: KeyVault, private val store: OwnerStateStore) {
    private val lock = Any()

    private fun fail(e: CustodyError): Nothing = throw CustodyFailure(e)
    private fun load(owner: String, settledOnly: Boolean = false): OwnerState = try {
        val key = ownerKey(owner)
        val text = if (settledOnly) store.readSettled(key) else store.read(key)
        text?.let { OwnerState.decode(it, owner) } ?: OwnerState(owner)
    } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
    private fun save(state: OwnerState) {
        try { store.write(ownerKey(state.owner), state.encode()) } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
    }
    private fun checkEpoch(e: Long) { if (e < 0 || e >= CUSTODY_MAX_SAFE_INT) fail(CustodyError.INVALID_INPUT) }
    private fun checkVersion(v: Long) { if (v < 1 || v > CUSTODY_MAX_SAFE_INT) fail(CustodyError.INVALID_INPUT) }
    private fun checkIds(vararg ids: String) { if (!ids.all(::validCustodyId)) fail(CustodyError.INVALID_INPUT) }

    /** Tries every pending physical delete; the logical state is already saved. Returns true when none is left. A failed save here only leaves
     * already-deleted aliases pending, which is harmless (deleting an absent alias succeeds). */
    private fun purge(state: OwnerState): Boolean {
        var changed = false
        for (p in state.pending.toList()) {
            // Explicit logout may have published a visible but unconfirmed
            // record. Only its checked, receipt-scoped path may remove these.
            if (p.alias in state.logoutAliases) continue
            val ok = try { vault.delete(p.alias); true } catch (_: Exception) { false }
            if (ok) { state.pending.remove(p); changed = true }
        }
        if (changed) runCatching { save(state) }
        return state.pending.isEmpty()
    }

    /** The protection level the vault reported when the live record was stored (e.g. secure_hardware, software), or null. No secrets. */
    fun levelOf(owner: String, entry: String): String? = synchronized(lock) { checkIds(owner, entry); load(owner).records[entry]?.level }

    /** Read-only local opt-out metadata. Does not authorize sync or create keys. */
    fun readOwnerState(owner: String): CustodyOwnerState = readOwnerState(owner, false)
    internal fun readSettledOwnerState(owner: String): CustodyOwnerState = readOwnerState(owner, true)

    private fun readOwnerState(owner: String, settledOnly: Boolean): CustodyOwnerState = synchronized(lock) {
        checkIds(owner)
        val state = load(owner, settledOnly)
        CustodyOwnerState(state.epoch, !state.disabled)
    }

    fun capability(): Capability = try {
        val r = vault.probe()
        Capability(if (r.insideSecureHardware) Protection.HARDWARE_HMAC else Protection.OS_ENCRYPTED, null)
    } catch (e: VaultException) { Capability(Protection.UNAVAILABLE, "vault_" + e.kind.name.lowercase()) }

    fun provision(owner: String, entry: String, seedVersion: Long, algorithm: TotpCalculator.Algorithm, digits: Int, period: Int, seed: ByteArray, epoch: Long) =
        synchronized(lock) {
            try {
                checkIds(owner, entry); checkVersion(seedVersion); checkEpoch(epoch)
                if (digits !in 6..10 || period !in 1..86400 || seed.size !in LocalSeedCustody.MIN_SEED..LocalSeedCustody.MAX_SEED) fail(CustodyError.INVALID_INPUT)
                val state = load(owner)
                if (state.disabled) fail(CustodyError.DISABLED)
                if (epoch < state.epoch) fail(CustodyError.STALE_EPOCH)
                if (epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH) // only local lifecycle transitions advance the epoch
                val m = state.marks[entry]
                if (m != null && (seedVersion <= m.floor || seedVersion < m.minAccept)) fail(CustodyError.VERSION_CONFLICT)
                val old = state.records[entry]
                if (old != null && seedVersion <= old.version) fail(CustodyError.VERSION_CONFLICT)
                val alias = custodyAlias(owner, entry, seedVersion, algorithm, digits, period, epoch)
                try { if (vault.containsAlias(alias)) vault.delete(alias) } catch (_: VaultException) { fail(CustodyError.UNAVAILABLE) }
                val report = try { vault.importSeed(alias, seed, algorithm) } catch (e: VaultException) {
                    runCatching { vault.delete(alias) }
                    fail(when (e.kind) { VaultException.Kind.LOCKED -> CustodyError.LOCKED; VaultException.Kind.UNSUPPORTED_SEED -> CustodyError.INVALID_INPUT; else -> CustodyError.UNAVAILABLE })
                }
                if (old != null) state.retire(old)
                state.records[entry] = Rec(entry, seedVersion, epoch, algorithm, digits, period, report.level, alias)
                state.marksOf(entry).floor = seedVersion
                try { save(state) } catch (e: CustodyFailure) { runCatching { vault.delete(alias) }; throw e }
                purge(state)
                Unit
            } finally { seed.fill(0) }
        }

    /** One entry of a whole-set publish. The seed array belongs to the caller and is zeroed before this returns, whatever happens. */
    data class ProvisionItem(val entry: String, val seedVersion: Long, val algorithm: TotpCalculator.Algorithm, val digits: Int, val period: Int, val seed: ByteArray)

    /** Provisions every item or none. Keys are imported first; the owner state is written ONCE, after every key exists, so a failure removes the keys this
     * call imported and leaves the stored state exactly as it was - a partial local set cannot exist, and a whole vault costs one metadata write instead of
     * one per entry. Same validation and version rules as [provision], applied to the whole set before the first key is imported. */
    fun provisionAll(owner: String, epoch: Long, items: List<ProvisionItem>): Int = synchronized(lock) {
        try {
            checkIds(owner); checkEpoch(epoch)
            if (items.size > MAX_PULL_ENTRIES) fail(CustodyError.INVALID_INPUT)
            val state = load(owner)
            if (state.disabled) fail(CustodyError.DISABLED)
            if (epoch < state.epoch) fail(CustodyError.STALE_EPOCH)
            if (epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH) // only local lifecycle transitions advance the epoch
            val seen = HashSet<String>(items.size)
            val planned = ArrayList<Pair<ProvisionItem, String>>(items.size)
            for (item in items) {
                checkIds(item.entry); checkVersion(item.seedVersion)
                if (item.digits !in 6..10 || item.period !in 1..86400 || item.seed.size !in LocalSeedCustody.MIN_SEED..LocalSeedCustody.MAX_SEED) fail(CustodyError.INVALID_INPUT)
                if (!seen.add(item.entry)) fail(CustodyError.INVALID_INPUT)
                val m = state.marks[item.entry]
                if (m != null && (item.seedVersion <= m.floor || item.seedVersion < m.minAccept)) fail(CustodyError.VERSION_CONFLICT)
                val old = state.records[item.entry]
                if (old != null && item.seedVersion <= old.version) fail(CustodyError.VERSION_CONFLICT)
                planned.add(item to custodyAlias(owner, item.entry, item.seedVersion, item.algorithm, item.digits, item.period, epoch))
            }
            val imported = ArrayList<Pair<ProvisionItem, Pair<String, String>>>(items.size)
            try {
                for ((item, alias) in planned) {
                    try { if (vault.containsAlias(alias)) vault.delete(alias) } catch (_: VaultException) { fail(CustodyError.UNAVAILABLE) }
                    val report = try { vault.importSeed(alias, item.seed, item.algorithm) } catch (e: VaultException) {
                        runCatching { vault.delete(alias) }
                        fail(when (e.kind) { VaultException.Kind.LOCKED -> CustodyError.LOCKED; VaultException.Kind.UNSUPPORTED_SEED -> CustodyError.INVALID_INPUT; else -> CustodyError.UNAVAILABLE })
                    }
                    imported.add(item to (alias to report.level))
                }
            } catch (t: Throwable) {
                // Nothing was recorded yet, so removing the keys restores the vault exactly as it was.
                for ((_, a) in imported) runCatching { vault.delete(a.first) }
                throw t
            }
            for ((item, a) in imported) {
                val old = state.records[item.entry]
                if (old != null) state.retire(old)
                state.records[item.entry] = Rec(item.entry, item.seedVersion, epoch, item.algorithm, item.digits, item.period, a.second, a.first)
                state.marksOf(item.entry).floor = item.seedVersion
            }
            try { save(state) } catch (t: CustodyFailure) {
                for ((_, a) in imported) runCatching { vault.delete(a.first) }
                throw t
            }
            purge(state)
            items.size
        } finally { for (item in items) item.seed.fill(0) }
    }

    /**
     * Adds one batch to a staged whole-set pull: the keys are imported now, recorded as staged, and no read path can see them until
     * [commitStage]. The set is tagged with the snapshot and the generation it was read from, so a batch from a different snapshot is refused
     * instead of being mixed into a set that was never whole.
     */
    fun provisionStage(owner: String, epoch: Long, revision: Long, generation: Long, items: List<ProvisionItem>): Int = synchronized(lock) {
        try {
            checkIds(owner); checkEpoch(epoch); checkVersion(revision); checkEpoch(generation)
            if (items.size > MAX_PULL_ENTRIES) fail(CustodyError.INVALID_INPUT)
            val state = load(owner)
            if (state.disabled) fail(CustodyError.DISABLED)
            if (epoch < state.epoch) fail(CustodyError.STALE_EPOCH)
            if (epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH)
            if (state.stageRevision >= 0 && (state.stageRevision != revision || state.stageGeneration != generation)) fail(CustodyError.VERSION_CONFLICT)
            val seen = HashSet<String>(items.size)
            val planned = ArrayList<Pair<ProvisionItem, String>>(items.size)
            for (item in items) {
                checkIds(item.entry); checkVersion(item.seedVersion)
                if (item.digits !in 6..10 || item.period !in 1..86400 || item.seed.size !in LocalSeedCustody.MIN_SEED..LocalSeedCustody.MAX_SEED) fail(CustodyError.INVALID_INPUT)
                if (!seen.add(item.entry)) fail(CustodyError.INVALID_INPUT)
                val m = state.marks[item.entry]
                if (m != null && (item.seedVersion <= m.floor || item.seedVersion < m.minAccept)) fail(CustodyError.VERSION_CONFLICT)
                val live = state.records[item.entry]
                if (live != null && item.seedVersion <= live.version) fail(CustodyError.VERSION_CONFLICT)
                val earlier = state.staged[item.entry]
                if (earlier != null && item.seedVersion <= earlier.version) fail(CustodyError.VERSION_CONFLICT)
                planned.add(item to custodyAlias(owner, item.entry, item.seedVersion, item.algorithm, item.digits, item.period, epoch))
            }
            val imported = ArrayList<Pair<ProvisionItem, Pair<String, String>>>(items.size)
            try {
                for ((item, alias) in planned) {
                    try { if (vault.containsAlias(alias)) vault.delete(alias) } catch (_: VaultException) { fail(CustodyError.UNAVAILABLE) }
                    val report = try { vault.importSeed(alias, item.seed, item.algorithm) } catch (e: VaultException) {
                        runCatching { vault.delete(alias) }
                        fail(when (e.kind) { VaultException.Kind.LOCKED -> CustodyError.LOCKED; VaultException.Kind.UNSUPPORTED_SEED -> CustodyError.INVALID_INPUT; else -> CustodyError.UNAVAILABLE })
                    }
                    imported.add(item to (alias to report.level))
                }
            } catch (t: Throwable) {
                for ((_, a) in imported) runCatching { vault.delete(a.first) }
                throw t
            }
            // One write for this batch's staged delta. Nothing becomes visible: staged is not the live set.
            if (state.stageRevision < 0) { state.stageRevision = revision; state.stageGeneration = generation }
            for ((item, a) in imported) {
                state.staged[item.entry]?.let { earlier -> if (pendingNone(state, earlier.alias)) state.pending.add(Pend(earlier.entry, earlier.alias)) }
                state.staged[item.entry] = Rec(item.entry, item.seedVersion, epoch, item.algorithm, item.digits, item.period, a.second, a.first)
            }
            try { save(state) } catch (t: CustodyFailure) {
                for ((_, a) in imported) runCatching { vault.delete(a.first) }
                throw t
            }
            purge(state)
            items.size
        } finally { for (item in items) item.seed.fill(0) }
    }

    /**
     * Publishes the staged set in ONE state write, so the offline set is the whole pull or it is untouched. A commit for a different snapshot or
     * generation than the one staged is refused: the staged set would not be the set the client read. Committing nothing is allowed and is a no-op,
     * so a pull whose entries were all skipped still finishes cleanly.
     *
     * Nothing is ever recorded as provisioned before it is published: the catalog reads the live set, which this save is what fills, so an
     * interrupted pull leaves custody's needsProvision asking for those entries again. A staged entry whose removal the snapshot already recorded
     * stays removed - a pull never resurrects one - and only its key is dropped.
     */
    fun commitStage(owner: String, epoch: Long, revision: Long, generation: Long): Int = synchronized(lock) {
        checkIds(owner); checkEpoch(epoch); checkVersion(revision); checkEpoch(generation)
        val state = load(owner)
        if (state.disabled) fail(CustodyError.DISABLED)
        if (epoch != state.epoch) fail(if (epoch < state.epoch) CustodyError.STALE_EPOCH else CustodyError.EPOCH_MISMATCH)
        if (state.stageRevision < 0) return@synchronized 0
        if (state.stageRevision != revision || state.stageGeneration != generation) fail(CustodyError.VERSION_CONFLICT)
        var published = 0
        for ((entry, staged) in state.staged) {
            // A removal the snapshot already recorded is never undone by a pull: the entry stays gone and the staged key is dropped.
            if (state.pending.any { it.entry == entry }) {
                if (state.pending.none { it.alias == staged.alias }) state.pending.add(Pend(entry, staged.alias))
                continue
            }
            val live = state.records[entry]
            if (live != null && staged.version <= live.version) fail(CustodyError.VERSION_CONFLICT)
            if (live != null) state.retire(live)
            state.records[entry] = staged
            state.marksOf(entry).floor = staged.version
            published++
        }
        state.staged.clear(); state.stageRevision = -1; state.stageGeneration = -1
        // The one save that makes the pull visible.
        save(state)
        purge(state)
        published
    }

    /** Drops a staged pull and deletes the keys it imported. Nothing was ever visible, so this changes no read path. */
    fun discardStage(owner: String): Boolean = synchronized(lock) {
        checkIds(owner)
        val state = load(owner)
        if (state.stageRevision < 0) return@synchronized false
        state.discardStaged()
        save(state)
        purge(state)
        true
    }

    private fun pendingNone(state: OwnerState, alias: String) = state.pending.none { it.alias == alias }

    fun generate(owner: String, entry: String, seedVersion: Long, unixSeconds: Long): String =
        generate(owner, entry, seedVersion, unixSeconds, null)

    /** Same vault operation, additionally bound to the admitted presentation epoch. */
    internal fun generateColdRenewalDisplay(owner: String, entry: String, seedVersion: Long, unixSeconds: Long, epoch: Long): String =
        generate(owner, entry, seedVersion, unixSeconds, epoch)

    private fun generate(owner: String, entry: String, seedVersion: Long, unixSeconds: Long, epoch: Long?): String = synchronized(lock) {
        checkIds(owner, entry); checkVersion(seedVersion)
        if (epoch != null) checkEpoch(epoch)
        val state = load(owner, settledOnly = epoch != null)
        if (epoch != null && state.epoch != epoch) fail(CustodyError.EPOCH_MISMATCH)
        val rec = state.records[entry]
        if (rec == null) fail(if (state.pending.any { it.entry == entry }) CustodyError.DENIED else CustodyError.NOT_FOUND)
        if (state.disabled) fail(CustodyError.DENIED)
        if (epoch != null && rec.epoch != epoch) fail(CustodyError.EPOCH_MISMATCH)
        if (rec.alias != custodyAlias(owner, entry, rec.version, rec.algorithm, rec.digits, rec.period, rec.epoch)) fail(CustodyError.TAMPER)
        val key = try { vault.key(rec.alias) } catch (e: VaultException) {
            fail(when (e.kind) { VaultException.Kind.LOCKED -> CustodyError.LOCKED; VaultException.Kind.INVALIDATED -> CustodyError.MISSING_KEY; else -> CustodyError.UNAVAILABLE })
        } ?: fail(CustodyError.MISSING_KEY)
        if (key.algorithm != rec.algorithm.jcaName) fail(CustodyError.TAMPER)
        if (rec.version != seedVersion) fail(CustodyError.VERSION_CONFLICT)
        try { TotpCalculator.generate(key, unixSeconds, rec.algorithm, rec.digits, rec.period).code }
        catch (_: IllegalArgumentException) { fail(CustodyError.INVALID_INPUT) }
        catch (e: Exception) {
            fail(when (classifyKeyFailure(e)) { is CodeResult.Locked -> CustodyError.LOCKED; is CodeResult.Invalidated -> CustodyError.MISSING_KEY; else -> CustodyError.UNAVAILABLE })
        }
    }

    data class BatchRequest(val entry: String, val seedVersion: Long, val unixSeconds: Long)
    /** One batch item: exactly one of code and error is set; a failed item never fails the rest. Order matches the request. */
    data class BatchCode(val entry: String, val unixSeconds: Long, val code: String?, val error: String?)

    /** Many codes in one channel round trip; each item has exactly generate's semantics, captured per item. */
    fun generateBatch(owner: String, items: List<BatchRequest>): List<BatchCode> = synchronized(lock) {
        if (items.size > 4096) fail(CustodyError.INVALID_INPUT)
        items.map { req ->
            try { BatchCode(req.entry, req.unixSeconds, generate(owner, req.entry, req.seedVersion, req.unixSeconds), null) }
            catch (f: CustodyFailure) { BatchCode(req.entry, req.unixSeconds, null, f.error.name) }
        }
    }

    /** Deletes the entry up to [seedVersion] (required). Records the floor even without a record, so an in-flight provision at or below it cannot resurrect. */
    fun delete(owner: String, entry: String, seedVersion: Long) = synchronized(lock) {
        checkIds(owner, entry); checkVersion(seedVersion)
        val state = load(owner)
        state.deny(entry, seedVersion)
        state.records[entry]?.let { if (it.version <= seedVersion) state.retire(it) }
        save(state)
        purge(state)
        Unit
    }

    fun clearOwner(owner: String, epoch: Long): ClearOutcome = synchronized(lock) {
        checkIds(owner); checkEpoch(epoch)
        val state = load(owner)
        if (epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH) // same bound as purgeOwner
        if (epoch + 1 > state.epoch) { state.disabled = true; state.advance(epoch + 1) }
        state.discardStaged() // a pull begun under the old key can never commit
        for (r in state.records.values.filter { it.epoch <= epoch }) state.retire(r) // never a newer epoch
        save(state)
        val before = state.pending.size
        purge(state)
        ClearOutcome(purged = state.pending.isEmpty() || before == 0)
    }

    /** Ordinary sign-out or owner switch: removes this owner's local keys and denies every older epoch, but is NOT an opt-out. The persisted preference
     * (default enabled, or an explicit opt-out) is left exactly as it was, so a later sign-in needs no enableOwner and an explicit opt-out is not lost.
     * Contrast [clearOwner], which is the persistent opt-out. Same epoch rule: provisions after this call must use the returned owner epoch. */
    fun purgeOwner(owner: String, epoch: Long): PurgeOutcome = synchronized(lock) {
        checkIds(owner); checkEpoch(epoch)
        val state = load(owner)
        if (epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH) // a caller cannot burn the epoch ahead of the real owner state
        state.advance(epoch + 1) // no-op when the owner is already past it
        state.discardStaged() // a pull begun under the old key can never commit
        for (r in state.records.values.filter { it.epoch <= epoch }) state.retire(r) // never a newer epoch
        save(state)
        val before = state.pending.size
        purge(state)
        PurgeOutcome(purged = state.pending.isEmpty() || before == 0, epoch = state.epoch)
    }

    /** Read-only preflight before any database/wrapping erase. It grants no
     * authority over already owed legacy aliases. Start a new retirement
     * only when existing maintenance has settled those aliases independently. */
    internal fun canStartLogoutEpoch(owner: String, expected: Long, incarnation: String): Boolean = synchronized(lock) {
        checkIds(owner); checkEpoch(expected); checkEpoch(expected + 1)
        if (!validLogoutIncarnation(incarnation)) fail(CustodyError.INVALID_INPUT)
        val state = load(owner)
        if (state.logoutToken == incarnation && state.logoutEpoch == expected) {
            try { store.confirmLogoutChecked(ownerKey(owner), state.encode()) }
            catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
            return@synchronized true
        }
        state.epoch == expected && state.pending.isEmpty() && state.logoutAliases.isEmpty() &&
            state.records.values.none { it.epoch > expected }
    }

    /** Receipt-scoped seed retirement, native-host only; never reassigns a
     * new epoch or sweeps a newer alias on a delayed retry. Legacy unidentified
     * pending removals must settle through their existing owner worker first.
     * The caller must already hold and verify the exact native admission denial. */
    internal fun purgeConfirmedLogoutEpoch(owner: String, expected: Long, incarnation: String): Boolean = synchronized(lock) {
        checkIds(owner); checkEpoch(expected); checkEpoch(expected + 1)
        if (!validLogoutIncarnation(incarnation)) fail(CustodyError.INVALID_INPUT)
        val key = ownerKey(owner)
        val state = load(owner)
        fun checkedWrite() {
            try {
                val text = state.encode()
                store.writeLogoutChecked(key, text)
                if (store.read(key) != text) fail(CustodyError.METADATA_UNAVAILABLE)
            } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
        }
        if (state.logoutToken != incarnation || state.logoutEpoch != expected) {
            if (state.epoch != expected || state.pending.isNotEmpty() || state.logoutAliases.isNotEmpty() ||
                state.records.values.any { it.epoch > expected }) return@synchronized false
            state.logoutEpoch = expected
            state.logoutToken = incarnation
            state.logoutAliases.addAll(state.records.values.map { it.alias })
            state.advance(expected + 1)
            checkedWrite()
        } else {
            // A prior atomic write may have become visible before its fsync
            // was acknowledged. Confirm it before invoking any key deletion.
            try { store.confirmLogoutChecked(key, state.encode()) }
            catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
        }
        for (alias in state.logoutAliases.toList()) {
            val gone = try {
                vault.delete(alias)
                !vault.containsAlias(alias)
            } catch (_: Exception) { false }
            if (gone) {
                state.logoutAliases.remove(alias)
                state.pending.removeAll { it.alias == alias }
            }
        }
        checkedWrite()
        state.logoutAliases.isEmpty()
    }

    /** Durable read-only per-entry metadata and version marks, for restart. Does not touch the vault, create keys, mutate state or authorize sync.
     * Unreadable or non-canonical state fails closed with METADATA_UNAVAILABLE. */
    fun readCatalog(owner: String): CustodyCatalog = readCatalog(owner, null)
    internal fun readColdRenewalCatalog(owner: String, epoch: Long): CustodyCatalog = readCatalog(owner, epoch)

    private fun readCatalog(owner: String, epoch: Long?): CustodyCatalog = synchronized(lock) {
        checkIds(owner)
        if (epoch != null) checkEpoch(epoch)
        val state = load(owner, settledOnly = epoch != null)
        if (epoch != null && state.epoch != epoch) fail(CustodyError.EPOCH_MISMATCH)
        CustodyCatalog(
            state.epoch, !state.disabled,
            if (state.disabled) emptyList() else state.records.toSortedMap().values.map { r -> // an opted-out owner exposes no entries, even if a delete is pending
                val m = state.marks[r.entry]
                CatalogEntry(r.entry, r.version, r.epoch, r.algorithm, r.digits, r.period, r.level, m?.floor ?: 0L, m?.minAccept ?: 0L)
            },
            state.pending.map { it.entry }.distinct().sorted(),
        )
    }

    fun enableOwner(owner: String, epoch: Long) = synchronized(lock) {
        checkIds(owner); checkEpoch(epoch)
        val state = load(owner)
        if (epoch < state.epoch) fail(CustodyError.STALE_EPOCH)
        state.advance(epoch)
        state.disabled = false
        save(state)
        purge(state)
        Unit
    }

    /** Retries every pending physical delete. Returns the still-pending `owner/entry` identifiers. */
    fun purgePending(): List<String> = synchronized(lock) {
        val keys = try { store.keys() } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
        val left = ArrayList<String>()
        val states = try { keys.map { k ->
            val text = store.read(k) ?: throw java.io.IOException("Listed custody record unavailable")
            OwnerState.decode(text, ownerOf(text, k))
        } } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
        for (state in states) {
            val owner = state.owner
            purge(state)
            state.pending.mapTo(left) { "$owner/${it.entry}" }
        }
        left.sorted()
    }

    private fun ownerOf(text: String, key: String): String {
        val owner = dec(text.split('\n')[1].removePrefix("owner "))
        require(ownerKey(owner) == key)
        return owner
    }

    fun reconcile(owner: String, s: Snapshot): ReconcileOutcome = synchronized(lock) {
        checkIds(owner)
        fun bad(): Nothing = fail(CustodyError.INVALID_SNAPSHOT)
        if (s.epoch < 0 || s.epoch >= CUSTODY_MAX_SAFE_INT || s.revision < 1 || s.revision > CUSTODY_MAX_SAFE_INT ||
            s.versions.size > MAX_SNAPSHOT_ENTRIES || s.tombstones.size > MAX_SNAPSHOT_ENTRIES) bad()
        for (m in listOf(s.versions, s.tombstones)) for ((e, v) in m) if (!validCustodyId(e) || v < 1 || v > CUSTODY_MAX_SAFE_INT) bad()
        if (s.preserve.size > MAX_SNAPSHOT_ENTRIES || s.preserve.any { !validCustodyId(it) || s.versions.containsKey(it) }) bad()
        for ((e, v) in s.versions) { val t = s.tombstones[e]; if (t != null && v <= t) bad() }
        val state = load(owner)
        if (state.disabled) fail(CustodyError.DISABLED)
        if (s.epoch < state.epoch) fail(CustodyError.STALE_EPOCH)
        if (s.epoch > state.epoch) fail(CustodyError.EPOCH_MISMATCH)
        val identity = s.identity()
        // Equal (epoch, revision) is replayed only when the durably recorded full statement is identical. Lower, or equal with a different or unknown identity, is stale.
        val replay = state.snapEpoch == s.epoch && s.revision == state.snapRevision && state.snapIdentity.isNotEmpty() && state.snapIdentity == identity
        if (state.snapEpoch >= 0 && !replay && (s.epoch < state.snapEpoch || (s.epoch == state.snapEpoch && s.revision <= state.snapRevision))) fail(CustodyError.STALE_SNAPSHOT)
        state.snapEpoch = s.epoch; state.snapRevision = s.revision; state.snapIdentity = identity
        for ((e, v) in s.versions) { val m = state.marksOf(e); if (v > m.minAccept) m.minAccept = v }
        val removed = ArrayList<String>(); val superseded = ArrayList<String>()
        for (r in state.records.values.toList()) {
            val t = s.tombstones[r.entry]
            val gone = (t != null && r.version <= t) || (s.complete && !s.versions.containsKey(r.entry) && r.entry !in s.preserve && t == null)
            val listed = s.versions[r.entry]
            if (gone) { state.deny(r.entry, r.version); removed.add(r.entry); state.retire(r) }
            else if (listed != null && listed > r.version) { state.deny(r.entry, r.version); superseded.add(r.entry); state.retire(r) }
        }
        for ((e, t) in s.tombstones) state.deny(e, t)
        val need = s.versions.entries.filter { (e, v) -> v > maxOf(state.records[e]?.version ?: 0L, state.marks[e]?.floor ?: 0L) }.map { it.key }
        save(state)
        purge(state)
        ReconcileOutcome(removed.sorted(), superseded.sorted(), need.sorted(), state.pending.map { it.entry }.distinct().sorted())
    }

    /** Removes v2 keys that no state document references (interrupted provision). Aborts without deleting anything if any state is unreadable.
     * [provisionAll] deletes every key it imported when it fails, so an orphan needs a process death between the import and the state save. Nothing
     * sweeps those automatically: this runs only on the unreadable-state recovery path, so a death there leaves the alias until the next sweep. It is
     * harmless - an unreferenced alias can never generate a code, and the next provision for that entry and version deletes it before importing. */
    fun sweepOrphans(): Set<String> = synchronized(lock) {
        val referenced = HashSet<String>()
        try {
            for (k in store.keys()) {
                val text = store.read(k) ?: throw java.io.IOException("Listed custody record unavailable")
                val st = OwnerState.decode(text, ownerOf(text, k))
                st.records.values.mapTo(referenced) { it.alias }; st.pending.mapTo(referenced) { it.alias }
                st.staged.values.mapTo(referenced) { it.alias }
                referenced.addAll(st.logoutAliases)
            }
        } catch (_: Exception) { fail(CustodyError.METADATA_UNAVAILABLE) }
        val orphans = try { vault.aliases().filter { it.startsWith(ALIAS_PREFIX) && it !in referenced }.toSet() } catch (_: VaultException) { fail(CustodyError.UNAVAILABLE) }
        orphans.forEach { runCatching { vault.delete(it) } }
        orphans
    }
}
