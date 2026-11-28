package app.otpanda

import org.otpanda.totp.*
import java.io.*
import java.nio.channels.FileChannel
import java.nio.file.*

enum class SignOutChoice { KEEP, DISCARD }
/** PREPARED: choice journaled, nothing else mutated. WAL_DONE: native lifecycle capture is durable. COMMITTED: staging disposition is durable too (remote logout may run now). */
enum class ChoiceState { PREPARED, WAL_DONE, COMMITTED }

/** Immutable except [state]. The id equals the WAL CAPTURED row id, so the journal, the WAL and the staged owed-intent queue all name one intent. */
data class ChoiceEntry(
    val id: String, val owner: String, val install: String, val oldRowId: String, val oldGeneration: Long,
    val stagingCaptureId: String, val stagingGeneration: Long, val stagingRevision: Long, val unsynced: Int,
    val choice: SignOutChoice, val state: ChoiceState,
    /** Journal-owned remote-logout challenge for THIS old credential. Written once (both or neither), only for a COMMITTED entry; retained across restarts so a lost 204 can be retried with the exact same request. */
    val logoutNonce: String? = null, val logoutExpiresAt: Long? = null,
)

interface SignOutChoiceJournal {
    /** The whole durable list. Unreadable or non-canonical state throws (never an empty list). */
    fun read(): List<ChoiceEntry>
    /** Atomic replace. A failed write must leave the previous list intact. */
    fun write(entries: List<ChoiceEntry>)
}

/** Strict, fsynced atomic file (tmp, force, ATOMIC_MOVE, directory fsync) in a private noBackup directory. JVM nio, like NativeOuterIntentFile. No secrets: ids, owner, install, choice, state. */
class SignOutChoiceFile(private val root: Path, private val hook: (String) -> Unit = {}) : SignOutChoiceJournal {
    private val file get() = root.resolve("signout-choice")
    override fun read(): List<ChoiceEntry> {
        if (Files.notExists(root, LinkOption.NOFOLLOW_LINKS)) return emptyList()
        if (Files.isSymbolicLink(root) || !Files.isDirectory(root, LinkOption.NOFOLLOW_LINKS)) throw RotationUnavailable()
        if (Files.notExists(file, LinkOption.NOFOLLOW_LINKS)) return emptyList()
        if (!Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS) || Files.size(file) > 1_000_000) throw RotationUnavailable()
        try {
            DataInputStream(ByteArrayInputStream(Files.readAllBytes(file))).use { d ->
                val ver = d.readUTF(); require(ver == "otpanda.signout-choice.v1" || ver == "otpanda.signout-choice.v2")
                val n = d.readInt(); require(n in 0..MAX)
                val out = ArrayList<ChoiceEntry>()
                repeat(n) {
                    val b = ChoiceEntry(d.readUTF(), d.readUTF(), d.readUTF(), d.readUTF(), d.readLong(), d.readUTF(), d.readLong(), d.readLong(), d.readInt(),
                        SignOutChoice.valueOf(d.readUTF()), ChoiceState.valueOf(d.readUTF()))
                    val e = if (ver == "otpanda.signout-choice.v1") b else { val nn = d.readUTF().ifEmpty { null }; val x = d.readLong(); b.copy(logoutNonce = nn, logoutExpiresAt = if (nn == null) null else x) }
                    validate(e); out.add(e)
                }
                require(d.read() == -1 && out.map { it.id }.toSet().size == out.size)
                return out
            }
        } catch (e: Exception) { throw RotationUnavailable(e) }
    }
    override fun write(entries: List<ChoiceEntry>) {
        require(entries.size <= MAX); entries.forEach(::validate)
        if (Files.notExists(root, LinkOption.NOFOLLOW_LINKS)) { try { Files.createDirectory(root) } catch (_: FileAlreadyExistsException) {} }
        if (Files.isSymbolicLink(root) || !Files.isDirectory(root, LinkOption.NOFOLLOW_LINKS)) throw RotationUnavailable()
        val tmp = Files.createTempFile(root, "signout-", ".part")
        try {
            DataOutputStream(Files.newOutputStream(tmp)).use { d ->
                d.writeUTF("otpanda.signout-choice.v2"); d.writeInt(entries.size)
                for (e in entries) { d.writeUTF(e.id); d.writeUTF(e.owner); d.writeUTF(e.install); d.writeUTF(e.oldRowId); d.writeLong(e.oldGeneration); d.writeUTF(e.stagingCaptureId)
                    d.writeLong(e.stagingGeneration); d.writeLong(e.stagingRevision); d.writeInt(e.unsynced); d.writeUTF(e.choice.name); d.writeUTF(e.state.name); d.writeUTF(e.logoutNonce ?: ""); d.writeLong(e.logoutExpiresAt ?: 0L) }
            }
            FileChannel.open(tmp, StandardOpenOption.WRITE).use { it.force(true) }
            hook("journal.afterTemp") // crash tests only
            Files.move(tmp, file, StandardCopyOption.ATOMIC_MOVE)
            FileChannel.open(root, StandardOpenOption.READ).use { it.force(true) }
            hook("journal.afterMove") // crash tests only
            if (read() != entries) throw RotationUnavailable()
        } finally { Files.deleteIfExists(tmp) }
    }
    private fun validate(e: ChoiceEntry) {
        require(e.id == retireCaptureId(e.oldRowId, e.oldGeneration))
        require(validCustodyId(e.owner) && validCustodyId(e.install) && e.stagingCaptureId.matches(Regex("[A-Za-z0-9_-]{1,256}")))
        require((e.logoutNonce == null) == (e.logoutExpiresAt == null))
        if (e.logoutNonce != null) require(e.state == ChoiceState.COMMITTED && Regex("otpda_[A-Za-z0-9_-]{55}").matches(e.logoutNonce) && e.logoutExpiresAt!! in 0..9007199254740991L)
        require(e.oldGeneration >= 0 && e.stagingGeneration >= 0 && e.stagingRevision >= 0 && e.unsynced >= 0)
    }
    private companion object { const val MAX = 64 }
}

/** The one place that sequences a sign-out choice across the native lifecycle WAL and the staged vault. Not registered; no host calls it.
 *
 * choose(): (1) the choice is journaled, fsynced, under the WAL lock, BEFORE the WAL or the vault change. A failed journal write mutates nothing and the vault stays CAPTURED awaiting a choice.
 * (2) the WAL capture (fsynced deny of the old lifecycle). (3) the vault disposition plus owed intent (one vault document write). (4) COMMITTED. Every step is idempotent and [recover] resumes
 * from whatever step a crash stopped at. The choice is immutable once journaled: a different choice for the same capture is CONFLICT; cancel is refused once an entry exists.
 * Remote logout is allowed only for COMMITTED entries. Reopen first finishes every unfinished entry for that owner and install, so a journaled discard denies retained data at once.
 * LOCK ORDER: this coordinator, then the vault, then the WAL, then admission. Hooks are for crash tests only. */
class NativeSignOutCoordinator internal constructor(
    private val lifecycle: NativeRotationCore,
    private val admission: WorkspaceAdmissionCore,
    private val vault: StagedSeedVault,
    private val journal: SignOutChoiceJournal,
    private val hook: (String) -> Unit = {},
) {
    private val lock = Any()
    private fun fail(e: StagedError): Nothing = throw StagedFailure(e)

    /** Finishes every ledger-RESERVED staged creation (exact reservation only: no staging, no login, no new key namespace). MUST run in the assembly lane before admission, staging or sign-out
     * capture; [begin], [reopen] and [recover] run it themselves. Per-identity failure is kept (the identity stays RESERVED, untouched) and surfaced to the caller as UNAVAILABLE. */
    fun recoverStagedInit(owner: String, install: String): ReservedRecovery = synchronized(lock) { vault.recoverReserved(owner, install) }
    private fun recoverAllReserved(): Boolean {
        var ok = true
        val all = try { admission.reservedStagedInits() } catch (_: Exception) { return false }
        for ((o, i) in all) { try { vault.recoverReserved(o, i) } catch (_: Exception) { ok = false } }
        return ok
    }

    /** Startup gate for the assembly. Finishes every ledger-RESERVED staged creation, then every unfinished journal entry, and THROWS (UNAVAILABLE) if anything is left unresolved or the journal or ledger is
     * unreadable. The assembly builds nothing reachable (no dispatcher, no admit, no capture) until this returns. Unlike [recover], a failure is never swallowed. */
    fun recoverStartup() = synchronized(lock) {
        if (!recoverAllReserved()) fail(StagedError.UNAVAILABLE)
        val open = try { journal.read().filter { it.state != ChoiceState.COMMITTED } } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        for (e in open) { try { resume(e.id) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) } }
    }

    /** Step 0 (session must be current). A RESERVED creation for this identity is recovered first, so a capture after a crash never sees a half-created vault. */
    fun begin(owner: String, install: String): SignOutCapture = synchronized(lock) {
        try { vault.recoverReserved(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        vault.capture(owner, install)
    }

    /** Allowed only before the choice is journaled. */
    fun cancel(c: SignOutCapture) = synchronized(lock) {
        if (journal.read().any { it.stagingCaptureId == c.intentId }) fail(StagedError.CONFLICT)
        vault.cancel(c)
    }

    /** Journals the choice, then finishes. Returns the intent id once COMMITTED. Throws (state stays recoverable) on any failure after the journal write. */
    fun choose(c: SignOutCapture, choice: SignOutChoice): String = synchronized(lock) {
        val existing = journal.read().firstOrNull { it.stagingCaptureId == c.intentId }
        val entry = if (existing != null) {
            if (existing.choice != choice || existing.owner != c.owner || existing.install != c.install || existing.stagingGeneration != c.generation || existing.stagingRevision != c.revision) fail(StagedError.CONFLICT)
            existing
        } else prepare(c, choice)
        hook("prepare.after")
        resume(entry.id)
        entry.id
    }

    /** Validates [c] against the CURRENT vault CAPTURED state and journals the choice, all under the vault lock (vault, then WAL lock): a cancel or recapture cannot interleave, and a stale,
     * cancelled or forged capture is refused before anything is written. An exception from the journal write is ambiguous (the rename may have landed): the journal is read back and the
     * entry is accepted when it is there; if it cannot be read the failure is surfaced and cancel stays refused (reads of an unreadable journal throw). */
    private fun prepare(c: SignOutCapture, choice: SignOutChoice): ChoiceEntry = vault.whileCaptured(c) {
        lifecycle.withSelectedBinding { old ->
            if (old.binding?.owner != c.owner) throw RotationStale()
            if (admission.selectedScope(c.owner).install != c.install) throw RotationStale()
            val list = journal.read()
            if (list.size >= 64) throw RotationUnavailable()
            val e = ChoiceEntry(retireCaptureId(old.id, old.lifecycle), c.owner, c.install, old.id, old.lifecycle, c.intentId, c.generation, c.revision, c.unsynced, choice, ChoiceState.PREPARED)
            if (list.any { it.id == e.id }) throw RotationStale()
            try { journal.write(list + e) } catch (x: Exception) {
                if (journal.read().none { it == e }) throw x // read back: not there, so nothing was committed
            }
            e
        }
    }

    private fun advance(id: String, to: ChoiceState): ChoiceEntry {
        val list = journal.read(); val i = list.indexOfFirst { it.id == id }; if (i < 0) throw RotationUnavailable()
        val cur = list[i]; if (cur.state.ordinal >= to.ordinal) return cur
        val next = cur.copy(state = to); journal.write(list.toMutableList().also { it[i] = next }); return next
    }

    private fun resume(id: String) {
        var e = journal.read().first { it.id == id }
        if (e.state == ChoiceState.PREPARED) {
            if (lifecycle.oldRowOfCapture(e.id) == null) {
                lifecycle.captureSelectedGuarded(
                    { old -> if (old.id != e.oldRowId || old.lifecycle != e.oldGeneration || old.binding?.owner != e.owner) throw RotationStale() },
                    { _, _ -> Unit })
            }
            hook("wal.after")
            e = advance(id, ChoiceState.WAL_DONE)
        }
        if (e.state == ChoiceState.WAL_DONE) {
            if (e.id !in vault.owedIntents(e.owner, e.install)) {
                val c = SignOutCapture(e.owner, e.install, e.stagingCaptureId, e.stagingGeneration, e.stagingRevision, e.unsynced)
                if (e.choice == SignOutChoice.KEEP) vault.commitKeep(c, e.id) else vault.commitDiscard(c, e.id)
            }
            hook("stage.after")
            if (e.choice == SignOutChoice.DISCARD) {
                val life = vault.held(e.owner, e.install)?.life
                if (life != StagedLife.DISCARDED) { vault.recover(); if (vault.held(e.owner, e.install)?.life != StagedLife.DISCARDED) fail(StagedError.UNAVAILABLE) }
            } else if (vault.held(e.owner, e.install)?.life !in setOf(StagedLife.KEPT, StagedLife.ACTIVE)) fail(StagedError.UNAVAILABLE)
            advance(id, ChoiceState.COMMITTED)
        }
    }

    /** Startup: resumes every unfinished entry. Entries that cannot finish stay journaled (and keep denying reopen). */
    fun recover(): Int = synchronized(lock) {
        var done = 0
        recoverAllReserved() // before any entry resumes: a half-created vault is finished under its own reservation first
        for (e in journal.read().filter { it.state != ChoiceState.COMMITTED }) { try { resume(e.id); done++ } catch (_: Exception) { } }
        done
    }

    /** Same owner and install only. Finishes unfinished entries first and fails closed (UNAVAILABLE) if one cannot finish, so a journaled discard can never reopen retained seeds. */
    fun reopen(owner: String, install: String): AuthToken? = synchronized(lock) {
        try { vault.recoverReserved(owner, install) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        for (e in journal.read().filter { it.owner == owner && it.install == install && it.state != ChoiceState.COMMITTED }) {
            try { resume(e.id) } catch (_: Exception) { fail(StagedError.UNAVAILABLE) }
        }
        vault.reopen(owner, install)
    }

    /** Entries whose local sign-out is fully committed: the only ones a remote logout may run for. */
    fun remoteOwed(): List<ChoiceEntry> = synchronized(lock) { journal.read().filter { it.state == ChoiceState.COMMITTED } }

    /** Persists the remote-logout challenge for exactly this COMMITTED entry (journal-owned, no second queue). Write-once: the same value is idempotent, a different one is CONFLICT.
     * Read back after the write; a lost reply is never evidence of non-commit. */
    fun recordChallenge(intent: String, nonce: String, expiresAt: Long): ChoiceEntry = synchronized(lock) {
        val list = journal.read(); val i = list.indexOfFirst { it.id == intent }; if (i < 0) fail(StagedError.NOT_CURRENT)
        val cur = list[i]; if (cur.state != ChoiceState.COMMITTED) fail(StagedError.NOT_CURRENT)
        if (cur.logoutNonce != null) { if (cur.logoutNonce != nonce || cur.logoutExpiresAt != expiresAt) fail(StagedError.CONFLICT); return@synchronized cur }
        val next = cur.copy(logoutNonce = nonce, logoutExpiresAt = expiresAt)
        try { journal.write(list.toMutableList().also { it[i] = next }) } catch (x: Exception) { if (journal.read().none { it == next }) throw x }
        next
    }

    /** After the server confirmed exactly this old-credential revocation. Refused for an unfinished entry. Idempotent. */
    fun confirmRemote(intent: String) = synchronized(lock) {
        val e = journal.read().firstOrNull { it.id == intent } ?: return@synchronized
        if (e.state != ChoiceState.COMMITTED) fail(StagedError.NOT_CURRENT)
        vault.confirmLogout(e.owner, e.install, intent) // false when already cleared by an earlier attempt
        journal.write(journal.read().filter { it.id != intent })
    }
}

/** Admission for the staged vault: the base check AND no unfinished journaled choice for this owner and install. A journaled discard (or keep) that recovery has not finished
 * therefore denies capture, authority, active use and reopen of the retained seeds immediately, even mid-recovery, with no staged-vault change. Journal unreadable = denied. */
class SignOutGate(private val base: AdmissionCheck, private val journal: SignOutChoiceJournal) : AdmissionCheck {
    override fun isCurrent(owner: String, install: String): Boolean = try {
        journal.read().none { it.owner == owner && it.install == install && it.state != ChoiceState.COMMITTED } && base.isCurrent(owner, install)
    } catch (_: Exception) { false }
}

/** Pin for the staged vault: a journaled entry bound to this owner AND install whose WAL CAPTURED row exists and denies exactly the journaled old row. */
class SignOutPins(private val lifecycle: NativeRotationCore, private val journal: SignOutChoiceJournal) : LogoutIntentPins {
    override fun isPinned(owner: String, install: String, intent: String): Boolean = try {
        val e = journal.read().firstOrNull { it.id == intent }
        e != null && e.owner == owner && e.install == install && lifecycle.oldRowOfCapture(intent)?.first?.id == e.oldRowId
    } catch (_: Exception) { false }
}

/** THE way to build the sign-out stack. The staged vault is constructed here, with [SignOutGate] and [SignOutPins] already wrapped around the lifecycle admission check and the journal, so no caller
 * supplies (or can forget) the gate. The coordinator constructor is internal. Host code must not construct StagedSeedVault itself nor call the vault's capture, cancel, commitKeep, commitDiscard,
 * reopen or confirmLogout directly: [native-lifecycle-source-check.sh] fails the build when main sources do (grep level, a convention check, not a type-system guarantee). */
class NativeSignOutAssembly private constructor(val coordinator: NativeSignOutCoordinator, val vault: StagedSeedVault) {
    companion object {
        fun create(lifecycle: NativeRotationCore, admission: WorkspaceAdmissionCore, sealer: StagedSealer, store: StagedDocStore, journal: SignOutChoiceJournal,
                   vaultHooks: StagedHooks = StagedHooks.NONE, hook: (String) -> Unit = {}): NativeSignOutAssembly {
            val life = NativeStagedLifecycle(lifecycle, admission)
            val vault = StagedSeedVault(sealer, store, SignOutGate(life.admissionCheck, journal), SignOutPins(lifecycle, journal), vaultHooks, life.anchor)
            return NativeSignOutAssembly(NativeSignOutCoordinator(lifecycle, admission, vault, journal, hook), vault)
        }
    }
}
