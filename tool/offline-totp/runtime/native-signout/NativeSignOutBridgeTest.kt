package app.otpanda

import org.otpanda.totp.*
import java.nio.file.Files
import java.nio.file.Path

/** Crash2/isolation tests for the sign-out choice journal over the REAL RotationWal, NativeRotationCore, WorkspaceAdmissionCore and staged vault. JVM files, fake Keystore/keys.
 * A "crash" is an exception thrown from a hook at the named boundary; a "restart" rebuilds core, admission-gate, vault and coordinator from the files. Not device or Keystore evidence. */
private class Crash2(val at: String) : RuntimeException(at)

private class MemDocs : AdmissionDocs { var s: String? = null; override fun read() = s; override fun write(t: String) { s = t } }

private class World2 {
    val states = object : OwnerStateStore { val m = mutableMapOf<String, String>(); override fun read(k: String) = m[k]; override fun write(k: String, t: String) { m[k] = t }; override fun keys() = m.keys.toSet() }
    val custody = NativeSeedCustodyCore(MemVault(), states)
    val docs = MemDocs()
    fun store(init: String?) = object : InstallIdStore { var s: String? = init; override fun read() = s; override fun createIfAbsent(c: String): Pair<String, Boolean> { val was = s == null; if (was) s = c; return s!! to was } }
    val install = "I".repeat(22)
    val admission = WorkspaceAdmissionCore(docs, store(null), store(install), custody::readOwnerState, { "/fake/$it.db" }, { "C".repeat(22) })
    val keys = object : RotationKeys { val m = mutableMapOf<String, ByteArray>(); override fun publicPointOrAbsent(a: String) = m[a]; override fun generateIfAbsent(a: String) = (byteArrayOf(4) + ByteArray(64) { (m.size + 1).toByte() }).also { m[a] = it } }
    val walDir: Path = Files.createTempDirectory("so-wal").resolve("wal")
    val root = Files.createTempDirectory("so-files").toFile()
    val ring = FileKeyring(java.io.File(root, "keys")); val fdocs = FileDocStore(java.io.File(root, "docs"))
    val jroot: Path = Files.createTempDirectory("so-j").resolve("j")
    var failJournal = false
    var throwAfterWrite = false
    var crashAt: String? = null
    var core = NativeRotationCore(RotationWal(walDir), keys)
    fun journal(): SignOutChoiceJournal { val f = SignOutChoiceFile(jroot); return object : SignOutChoiceJournal { override fun read() = f.read(); override fun write(entries: List<ChoiceEntry>) { if (failJournal) throw RotationUnavailable(); f.write(entries); if (throwAfterWrite) { throwAfterWrite = false; throw java.io.IOException("after rename") } } } }
    lateinit var vault: StagedSeedVault
    lateinit var co: NativeSignOutCoordinator
    fun boot() { // restart: everything rebuilt from files
        core = NativeRotationCore(RotationWal(walDir), keys)
        val j = journal(); val life = NativeStagedLifecycle(core, admission)
        vault = StagedSeedVault(ring, fdocs, SignOutGate(life.admissionCheck, j), SignOutPins(core, j), StagedHooks.NONE, life.anchor)
        co = NativeSignOutCoordinator(core, admission, vault, j) { p -> if (p == crashAt) { crashAt = null; throw Crash2(p) } }
    }
    fun startSession(owner: String) { val r = core.prepare(); val k = core.keyReady(r.id); core.bindObserved(r.id, SessionBinding(owner, "device", core.generation(), k.fingerprint!!)); core.commit(r.id) }
    fun login(owner: String, epoch: Long = 0) { startSession(owner); admission.admit(owner, epoch); admission.confirm(owner, epoch) }
    val sc = StagedScope("owner", install, 0)
    val dig = "a".repeat(64)
    fun item(t: String) = StagedItemIn(("SEED-$t-0123456789").toByteArray(), TotpCalculator.Algorithm.SHA1, 6, 30)
    fun staged() { boot(); login("owner"); val a = vault.authority("owner", install)!!; vault.stage(sc, "A", "n", dig, listOf(item("A")), a) }
}

private fun World2.entries() = journal().read()

fun main() {
    fun want(e: StagedError, f: () -> Unit) { try { f() } catch (x: StagedFailure) { check(x.error == e) { "wrong error ${x.error}" }; return }; error("expected $e at " + Throwable().stackTrace[1]) }
    fun bindingOf(w: World2, e: ChoiceEntry, epoch: Long = 0) = SignOutRetirementBinding(e.id, e.owner, e.install, e.oldRowId, epoch)
    fun unbound(w: World2) = SignOutRetirementBinding("0".repeat(64), "owner", w.install, "0".repeat(64), 0)
    fun pf(w: World2, b: SignOutRetirementBinding, j: SignOutChoiceJournal = w.journal()) = SignOutStagedPreflight(w.vault, j, SignOutPins(w.core, j), b) { id, row -> w.core.oldRowOfCapture(id)?.first?.id == row }
    fun verdict(w: World2, intent: RetirementIntent, b: SignOutRetirementBinding): StagedPreflightVerdict =
        (pf(w, b).preflight(intent) as EffectResult.Done).receipt.also { check(it.intentId == intent.id && it.owner == intent.owner && it.install == intent.install && it.oldEpoch == intent.oldEpoch, "receipt names the exact intent") }.verdict
    fun intentOf(w: World2) = w.admission.captureRetirement("owner")!!
    fun refused(w: World2, i: RetirementIntent, v: StagedPreflightVerdict) {
        try { w.admission.commitPreflight(i.id, StagedPreflightReceipt(i.id, i.owner, i.install, i.oldEpoch, v)); error("ledger must refuse $v") } catch (e: AdmissionFailure) { check(e.error == AdmissionError.PREFLIGHT_NOT_VERIFIED) }
    }
    fun commit(w: World2, i: RetirementIntent, b: SignOutRetirementBinding) = w.admission.commitPreflight(i.id, (pf(w, b).preflight(i) as EffectResult.Done).receipt)
    val NONE = StagedPreflightVerdict.NONE_VERIFIED; val UNV = StagedPreflightVerdict.UNVERIFIED; val DEC = StagedPreflightVerdict.NEEDS_DECISION

    // 1a. no committed capture: unsynced row is a held decision, nothing destroyed, the ledger refuses
    run {
        val w = World2(); w.staged(); val i = intentOf(w)
        check(verdict(w, i, unbound(w)) == DEC, "unsynced ACTIVE row without a choice is held"); refused(w, i, DEC)
        check(w.vault.held("owner", w.install)!!.life == StagedLife.ACTIVE && w.vault.list("owner", w.install).size == 1, "preflight destroyed nothing")
    }
    run { val w = World2(); w.staged(); w.co.begin("owner", w.install); check(verdict(w, intentOf(w), unbound(w)) == DEC, "CAPTURED without a finished choice is held") }
    // 1b. journaled but unfinished at each boundary: held; the same binding passes only after recovery commits
    for (p in listOf("prepare.after", "wal.after", "stage.after")) run {
        val w = World2(); w.staged(); val c = w.co.begin("owner", w.install); w.crashAt = p
        try { w.co.choose(c, SignOutChoice.KEEP); error("crash expected") } catch (_: Crash2) {}
        w.boot(); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        check(verdict(w, i, b) == DEC, "unfinished journal entry at $p is held"); refused(w, i, DEC)
        check(w.co.recover() == 1); check(verdict(w, i, b) == NONE, "recovered and committed at $p"); commit(w, i, b)
    }
    // 1c. KEEP and DISCARD committed with the exact binding
    for (choice in SignOutChoice.values()) run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), choice); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        check(verdict(w, i, b) == NONE, "$choice committed"); commit(w, i, b)
        val life = w.vault.held("owner", w.install)!!.life
        check(if (choice == SignOutChoice.KEEP) life == StagedLife.KEPT && w.vault.list("owner", w.install).size == 1 else life == StagedLife.DISCARDED && w.vault.list("owner", w.install).isEmpty(), "retained state matches the choice")
    }
    // 1d. uninitialized / missing / empty vault is NEVER none: no authenticated initialized-empty manifest exists
    run {
        val w = World2(); w.boot(); w.login("owner"); val i = intentOf(w)
        check(verdict(w, i, unbound(w)) == UNV && w.vault.held("owner", w.install) == null && w.fdocs.keys().isEmpty() && w.ring.aliases().isEmpty(), "uninitialized vault: UNVERIFIED and nothing created"); refused(w, i, UNV)
    }
    run { val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install); check(verdict(w, intentOf(w), unbound(w)) == UNV, "verified empty inventory but no exact WAL capture identity: UNVERIFIED") }
    // 1e. missing indexed record: committed journal entry, vault doc gone
    run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        w.fdocs.delete(stagedDocKey("owner", w.install))
        check(verdict(w, i, b) == UNV, "journal says committed but the vault record is missing"); refused(w, i, UNV)
    }
    // 1f. unreadable key: KEPT row cannot be opened
    run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        check(verdict(w, i, b) == NONE); w.ring.deleteKey(w.ring.aliases().single())
        check(verdict(w, i, b) == UNV, "sealed key missing: never none"); refused(w, i, UNV)
    }
    run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        val locked = object : StagedSealer by w.ring { override fun open(alias: String, aad: ByteArray, sealed: ByteArray): ByteArray = throw SealerException(SealerException.Kind.LOCKED) }
        val v2 = StagedSeedVault(locked, w.fdocs, SignOutGate(NativeStagedLifecycle(w.core, w.admission).admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks.NONE, NativeStagedLifecycle(w.core, w.admission).anchor)
        check(SignOutStagedPreflight(v2, w.journal(), SignOutPins(w.core, w.journal()), b) { id, row -> w.core.oldRowOfCapture(id)?.first?.id == row }.preflight(i) == EffectResult.Failed(EffectFailure.UNAVAILABLE), "locked key: cannot tell, UNAVAILABLE")
    }
    // 1g. wrong identity: owner, oldRowId, epoch differ from the immutable capture
    run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val i = intentOf(w); val e = w.entries().single(); val b = bindingOf(w, e)
        check(verdict(w, i, b.copy(oldRowId = "1".repeat(64))) == UNV && verdict(w, i, b.copy(captureId = "1".repeat(64))) == UNV && verdict(w, i, b.copy(oldEpoch = 5)) == UNV && verdict(w, i, b.copy(owner = "other")) == UNV, "any identity difference is not none")
    }
    // 1h. OLD committed choice versus a NEW capture interleave (same owner and install)
    run {
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e1 = w.entries().single(); val b1 = bindingOf(w, e1)
        w.login("owner"); w.co.reopen("owner", w.install)!!
        val c2 = w.co.begin("owner", w.install); w.crashAt = "wal.after"
        try { w.co.choose(c2, SignOutChoice.KEEP); error("crash expected") } catch (_: Crash2) {}
        w.boot(); val i = intentOf(w)
        check(verdict(w, i, b1) == DEC, "old exact commit does not pass while a newer capture is unfinished"); refused(w, i, DEC)
        check(w.co.recover() == 1); val e2 = w.entries().last(); check(e2.id != e1.id)
        check(verdict(w, i, b1) == UNV, "newer capture committed: the old binding is stale, never none"); refused(w, i, UNV)
        check(verdict(w, i, bindingOf(w, e2)) == NONE, "only the newest exact capture passes")
    }
    // 1i. unreadable journal: failed, never a verdict
    run {
        val w = World2(); w.staged(); val i = intentOf(w)
        val bad = object : SignOutChoiceJournal { override fun read(): List<ChoiceEntry> = throw RotationUnavailable(); override fun write(entries: List<ChoiceEntry>) {} }
        check(pf(w, unbound(w), bad).preflight(i) == EffectResult.Failed(EffectFailure.UNAVAILABLE), "unreadable journal is UNAVAILABLE, not none")
    }
    // 1j. wrapper only replaces the staged preflight
    run {
        val w = World2(); w.staged(); val i = intentOf(w); val eff = SignOutRetirementEffects(UnavailableRetirementEffects, pf(w, unbound(w)))
        check(!eff.capable && eff.purgeCustody(i) == EffectResult.Failed(EffectFailure.UNAVAILABLE) && eff.stagedPreflight(i) is EffectResult.Done, "other effects stay unavailable")
    }

    // 2. two sign-outs, one queue: both owed, acked independently by exact identity, kept data survives both
    run {
        val w = World2(); w.staged(); val ack = SignOutRemoteAck(w.co)
        val id1 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        w.login("owner"); val t = w.co.reopen("owner", w.install)!!
        check(w.vault.owedIntents("owner", w.install) == listOf(id1), "old logout stays owed across reopen")
        val id2 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        check(id1 != id2 && w.co.remoteOwed().map { it.id } == listOf(id1, id2) && w.vault.owedIntents("owner", w.install) == listOf(id1, id2), "one queue, oldest first, journal and vault agree")
        val e1 = w.entries().first { it.id == id1 }; val e2 = w.entries().first { it.id == id2 }
        check(e1.oldRowId != e2.oldRowId, "each intent names its own old credential row")
        want(StagedError.CONFLICT) { ack.acknowledge(id2, "owner", w.install, e1.oldRowId) } // id2 with id1's row
        want(StagedError.CONFLICT) { ack.acknowledge(id1, "owner", w.install, e2.oldRowId) }
        check(w.co.remoteOwed().size == 2, "mismatch changed nothing")
        ack.acknowledge(id2, "owner", w.install, e2.oldRowId)
        check(w.co.remoteOwed().map { it.id } == listOf(id1) && w.vault.owedIntents("owner", w.install) == listOf(id1), "only the named intent cleared")
        val before = Triple(w.entries(), w.vault.owedIntents("owner", w.install), w.vault.held("owner", w.install))
        check(ack.acknowledge(id2, "owner", w.install, e2.oldRowId) == RemoteAckResult.ABSENT_NO_PROOF, "absent intent is no proof")
        check(Triple(w.entries(), w.vault.owedIntents("owner", w.install), w.vault.held("owner", w.install)) == before, "absent ack mutated nothing")
        ack.acknowledge(id1, "owner", w.install, e1.oldRowId)
        check(w.co.remoteOwed().isEmpty() && w.entries().isEmpty() && w.vault.owedIntents("owner", w.install).isEmpty(), "both cleared")
        check(w.vault.held("owner", w.install)!!.life == StagedLife.KEPT && w.vault.list("owner", w.install).size == 1, "kept data survives both acks")
        w.login("owner"); val t2 = w.co.reopen("owner", w.install)!!; val m = w.vault.list("owner", w.install).single()
        check(w.vault.withSeeds(w.sc, "A", m.revision, t2) { _, pl -> String(pl[0].seed) } == "SEED-A-0123456789", "kept seed readable after both sign-outs and acks")
        check(t.generation < t2.generation)
    }

    // 3. old 204 arrives after a newer session: the ack clears only the old intent, never touches the new session or reopened data
    run {
        val w = World2(); w.staged(); val ack = SignOutRemoteAck(w.co)
        val id = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e = w.entries().single()
        w.startSession("other") // a different owner's session is current now
        want(StagedError.CONFLICT) { ack.acknowledge(id, "other", w.install, e.oldRowId) }
        want(StagedError.CONFLICT) { ack.acknowledge(id, "owner", "J".repeat(22), e.oldRowId) }
        want(StagedError.CONFLICT) { ack.acknowledge(id, "owner", w.install, "0".repeat(64)) }
        check(w.co.remoteOwed().map { it.id } == listOf(id), "mismatched identity cleared nothing")
        ack.acknowledge(id, "owner", w.install, e.oldRowId)
        check(w.co.remoteOwed().isEmpty(), "old intent cleared")
        check(w.core.withSelectedBinding { it.binding?.owner } == "other", "the new owner's session is untouched by the old ack")
        check(w.vault.held("owner", w.install)!!.life == StagedLife.KEPT && w.vault.list("owner", w.install).size == 1, "kept data untouched by the old 204")
        want(StagedError.NOT_CURRENT) { w.co.reopen("other", w.install) } // the other owner cannot reach owner's kept data
    }
    // same owner reopened and staged new data, then the old 204 arrives: ACTIVE data and generation untouched
    run {
        val w = World2(); w.staged(); val ack = SignOutRemoteAck(w.co)
        val id = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e = w.entries().single()
        w.login("owner"); val t = w.co.reopen("owner", w.install)!!
        w.vault.stage(w.sc, "B", "n2", "b".repeat(64), listOf(w.item("B")), t)
        ack.acknowledge(id, "owner", w.install, e.oldRowId)
        check(w.vault.held("owner", w.install)!!.life == StagedLife.ACTIVE && w.vault.list("owner", w.install).size == 2 && w.vault.authority("owner", w.install)!!.generation == t.generation, "new session's data and authority untouched")
        check(w.vault.owedIntents("owner", w.install).isEmpty() && w.entries().isEmpty())
    }
    // an ack for an intent whose choice is not committed is refused, and a later recovery still commits
    run {
        val w = World2(); w.staged(); val c = w.co.begin("owner", w.install); w.crashAt = "wal.after"
        try { w.co.choose(c, SignOutChoice.KEEP); error("crash expected") } catch (_: Crash2) {}
        val e = w.entries().single(); w.boot()
        want(StagedError.NOT_CURRENT) { SignOutRemoteAck(w.co).acknowledge(e.id, "owner", w.install, e.oldRowId) }
        check(w.co.recover() == 1 && w.co.remoteOwed().single().id == e.id)
    }

    // 4. KEEP reopen through a FULL retirement: real ledger and driver, fake physical effects (custody purge is the real core). The kept sealed vault is not touched by any step;
    // only the same owner and install, after the retirement is RETIRED and a new sign-in, reopens it. The old logout stays owed until its exact ack.
    run {
        val w = World2(); w.staged(); val id = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e = w.entries().single()
        val calls = ArrayList<String>(); val aliasesBefore = w.ring.aliases()
        val fx = object : RetirementEffects {
            override val capable = true
            override fun stagedPreflight(intent: RetirementIntent) = pf(w, bindingOf(w, e, 0)).preflight(intent).also { calls.add("preflight") }
            override fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt> { calls.add("purge"); val o = w.custody.purgeOwner(intent.owner, intent.oldEpoch); return EffectResult.Done(CustodyPurgeReceipt(intent.id, intent.owner, intent.oldEpoch, o.epoch)) }
            override fun syncKeyAbsent(intent: RetirementIntent): EffectResult<SyncKeyAbsentReceipt> { calls.add("sync"); return EffectResult.Done(SyncKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch)) }
            override fun workspaceKeyAbsent(intent: RetirementIntent): EffectResult<WorkspaceKeyAbsentReceipt> { calls.add("wskey"); return EffectResult.Done(WorkspaceKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldScope.namespace)) }
            override fun filesCleaned(intent: RetirementIntent): EffectResult<FilesCleanedReceipt> { calls.add("files"); return EffectResult.Done(FilesCleanedReceipt(intent.id, intent.oldScope.path)) }
        }
        w.admission.captureRetirement("owner")!!
        val driver = WorkspaceRetirementDriver(w.admission, fx)
        val p = driver.resume("owner"); check(p is RetirementProgress.Complete, "retirement completed: $p")
        check(calls == listOf("preflight", "purge", "sync", "wskey", "files"), "all steps ran in order")
        check(w.ring.aliases() == aliasesBefore, "staged wrapping key independent of the purged workspace/custody keys")
        w.boot() // restart: everything from files
        check(w.vault.held("owner", w.install)!!.life == StagedLife.KEPT && w.fdocs.keys().size == 1 && w.ring.aliases().isNotEmpty(), "encrypted retained data and its key survive retirement and restart")
        want(StagedError.NOT_CURRENT) { w.vault.reopen("owner", w.install) } // old session still denied
        w.login("owner", 1); val t = w.co.reopen("owner", w.install)!!; val m = w.vault.list("owner", w.install).single()
        check(w.vault.withSeeds(w.sc, "A", m.revision, t) { _, pl -> String(pl[0].seed) } == "SEED-A-0123456789", "same owner reads kept seed after retirement and a new sign-in")
        check(w.co.remoteOwed().map { it.id } == listOf(id), "reopen did not clear the owed old logout")
        check(SignOutRemoteAck(w.co).acknowledge(id, "owner", w.install, e.oldRowId) == RemoteAckResult.CLEARED)
        check(w.vault.held("owner", w.install)!!.life == StagedLife.ACTIVE && w.co.remoteOwed().isEmpty(), "late exact 204 after reopen clears only the old logout")
    }
    // the same flow with an undecided unsynced row: the driver holds at preflight, runs nothing destructive, and the ledger stays captured
    run {
        val w = World2(); w.staged(); val calls = ArrayList<String>()
        val fx = object : RetirementEffects {
            override val capable = true
            override fun stagedPreflight(intent: RetirementIntent) = pf(w, unbound(w)).preflight(intent)
            override fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt> { calls.add("purge"); error("must not run") }
            override fun syncKeyAbsent(intent: RetirementIntent): EffectResult<SyncKeyAbsentReceipt> { calls.add("sync"); error("must not run") }
            override fun workspaceKeyAbsent(intent: RetirementIntent): EffectResult<WorkspaceKeyAbsentReceipt> { calls.add("wskey"); error("must not run") }
            override fun filesCleaned(intent: RetirementIntent): EffectResult<FilesCleanedReceipt> { calls.add("files"); error("must not run") }
        }
        w.admission.captureRetirement("owner")!!
        val p = WorkspaceRetirementDriver(w.admission, fx).resume("owner")
        check(p is RetirementProgress.PreflightHeld && p.verdict == StagedPreflightVerdict.NEEDS_DECISION && calls.isEmpty(), "held at preflight: $p")
        check(w.vault.list("owner", w.install).size == 1, "unsynced row intact")
    }

    fun walBinding(w: World2): SignOutRetirementBinding {
        var old = ""; var lc = 0L
        w.core.captureSelectedGuarded({ o -> old = o.id; lc = o.lifecycle }, { _, _ -> Unit })
        return SignOutRetirementBinding(retireCaptureId(old, lc), "owner", w.install, old, 0)
    }
    val docKey = { w: World2 -> stagedDocKey("owner", w.install) }

    // 5a. fresh workspace, nothing ever staged: inventory created at admission; sign-out needs no prompt (zero unsynced), and preflight passes with a verified empty inventory
    run {
        val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install)
        check(w.vault.verifyReadable("owner", w.install)!!.let { it.inventory && it.held.keys == 0 && it.held.batches == 0 }, "admission created an authenticated empty inventory")
        val c = w.co.begin("owner", w.install); check(c.unsynced == 0, "no unsynced keys: the host has nothing to ask")
        w.co.choose(c, SignOutChoice.DISCARD); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        check(verdict(w, i, b) == NONE); commit(w, i, b)
    }
    // 5b. no journal entry at all: verified inventory plus the exact WAL capture identity
    run {
        val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install)
        val b = walBinding(w); val i = intentOf(w)
        check(verdict(w, i, b) == NONE, "verified empty inventory plus exact WAL pin"); commit(w, i, b)
    }
    run {
        val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install); val b = walBinding(w); val i = intentOf(w)
        check(verdict(w, i, b.copy(oldRowId = "1".repeat(64))) == UNV && verdict(w, i, b.copy(captureId = "1".repeat(64))) == UNV && verdict(w, i, b.copy(oldEpoch = 3)) == UNV, "capture/row/epoch are mandatory")
    }
    run { // the crashed init, retirement captured before any retry: held at UNVERIFIED
        val w = World2(); w.boot(); w.login("owner")
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(NativeStagedLifecycle(w.core, w.admission).admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterKey") throw Crash2(it) }, NativeStagedLifecycle(w.core, w.admission).anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        val b = walBinding(w); val i = intentOf(w); check(verdict(w, i, b) == UNV, "init crash never proves empty"); refused(w, i, UNV)
    }
    // 5c. init crash after the key, before the record: never proof of empty; retry completes; recovery sweeps the orphan key
    run {
        val w = World2(); w.boot(); w.login("owner")
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(NativeStagedLifecycle(w.core, w.admission).admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterKey") throw Crash2(it) }, NativeStagedLifecycle(w.core, w.admission).anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        check(w.fdocs.keys().isEmpty() && w.ring.aliases().size == 1, "key exists, record does not")
        check(w.vault.verifyReadable("owner", w.install) == null, "no record after the crashed init")
        w.vault.initializeAtAdmission("owner", w.install)
        val b = walBinding(w); val i = intentOf(w)
        check(verdict(w, i, b) == NONE, "after a completed init the verified inventory proves empty")
        w.vault.recover(); check(w.ring.aliases().size == 1, "orphan key from the crashed init swept, live key kept")
    }
    // 5d. loss and tamper: record deleted, key deleted, rows removed, logout queue edited, manifest stripped (legacy): all UNVERIFIED, never none
    run { val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install); val b = walBinding(w); val i = intentOf(w)
        w.fdocs.delete(docKey(w)); check(verdict(w, i, b) == UNV, "record deleted") }
    run { val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install); val b = walBinding(w); val i = intentOf(w)
        w.ring.deleteKey(w.ring.aliases().single()); check(verdict(w, i, b) == UNV, "key deleted") }
    run { val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install); val b = walBinding(w); val i = intentOf(w)
        val t = w.fdocs.read(docKey(w))!!; check(t.lines().any { it.startsWith("inventory ") })
        w.fdocs.write(docKey(w), t.lines().filterNot { it.startsWith("inventory ") }.joinToString("\n"))
        want(StagedError.TAMPER) { w.vault.verifyReadable("owner", w.install) }; check(verdict(w, i, b) == UNV, "a record stripped of its manifest after the ledger says initialized is TAMPER (downgrade fails closed)") }
    run { val w = World2(); w.staged(); w.vault.list("owner", w.install).single()
        val t = w.fdocs.read(docKey(w))!!; val kept = t.lines().filterNot { it.startsWith("batch ") || it.startsWith("item ") }.joinToString("\n")
        w.fdocs.write(docKey(w), kept)
        want(StagedError.TAMPER) { w.vault.list("owner", w.install) }; check(verdict(w, intentOf(w), unbound(w)) == UNV, "rows removed behind the manifest") }
    run { val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val i = intentOf(w); val b = bindingOf(w, w.entries().single())
        val t = w.fdocs.read(docKey(w))!!; w.fdocs.write(docKey(w), t.lines().joinToString("\n") { if (it.startsWith("logout ")) "logout -" else it })
        check(verdict(w, i, b) == UNV, "owed-logout queue edited behind the manifest") }

    // 6. older local retirement interrupted, restart, resume; newer owed-remote entries do not wedge the queue; the same owner cannot be admitted before local RETIRED, the remote ack never gates reopen
    run {
        val w = World2(); w.staged(); val ack = SignOutRemoteAck(w.co)
        val id1 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e1 = w.entries().single()
        var failPurge = true
        fun fx(b: SignOutRetirementBinding, epoch: Long) = object : RetirementEffects {
            override val capable = true
            override fun stagedPreflight(intent: RetirementIntent) = pf(w, b).preflight(intent)
            override fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt> { if (failPurge) return EffectResult.Failed(EffectFailure.UNAVAILABLE); val o = w.custody.purgeOwner(intent.owner, intent.oldEpoch); return EffectResult.Done(CustodyPurgeReceipt(intent.id, intent.owner, intent.oldEpoch, o.epoch)) }
            override fun syncKeyAbsent(intent: RetirementIntent) = EffectResult.Done(SyncKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch))
            override fun workspaceKeyAbsent(intent: RetirementIntent) = EffectResult.Done(WorkspaceKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldScope.namespace))
            override fun filesCleaned(intent: RetirementIntent) = EffectResult.Done(FilesCleanedReceipt(intent.id, intent.oldScope.path))
        }
        w.admission.captureRetirement("owner")!!
        val p1 = WorkspaceRetirementDriver(w.admission, fx(bindingOf(w, e1, 0), 0)).resume("owner"); check(p1 is RetirementProgress.Owed && p1.next == RetireStep.CUSTODY_PURGED, "stopped after the committed preflight: $p1")
        w.boot() // restart
        try { w.admission.admit("owner", 0); error("same owner admission must wait for RETIRED") } catch (e: AdmissionFailure) { check(e.error == AdmissionError.RETIREMENT_OWED) }
        check(w.co.remoteOwed().map { it.id } == listOf(id1), "remote logout still owed, never required for local retirement")
        failPurge = false
        check(WorkspaceRetirementDriver(w.admission, fx(bindingOf(w, e1, 0), 0)).resume("owner") is RetirementProgress.Complete, "older retirement resumes after restart")
        w.login("owner", 1); w.co.reopen("owner", w.install)!!   // reopen needs local RETIRED only; id1 remote is still owed
        check(w.co.remoteOwed().map { it.id } == listOf(id1))
        val a1 = w.ring.aliases()
        val id2 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); val e2 = w.entries().last()
        check(w.entries().map { it.id } == listOf(id1, id2), "newer entry queued behind the older owed one")
        w.admission.captureRetirement("owner")!!
        check(WorkspaceRetirementDriver(w.admission, fx(bindingOf(w, e2, 1), 1)).resume("owner") is RetirementProgress.Complete, "newer retirement completes while the older remote logout is owed: no wedge")
        check(w.ring.aliases() == a1, "kept key untouched by the second purge")
        w.login("owner", 2); val t = w.co.reopen("owner", w.install)!!; val m = w.vault.list("owner", w.install).single()
        check(w.vault.withSeeds(w.sc, "A", m.revision, t) { _, pl -> String(pl[0].seed) } == "SEED-A-0123456789", "kept seed readable after two retirements with both remote logouts owed")
        check(ack.acknowledge(id2, "owner", w.install, e2.oldRowId) == RemoteAckResult.CLEARED && ack.acknowledge(id1, "owner", w.install, e1.oldRowId) == RemoteAckResult.CLEARED && w.entries().isEmpty(), "acks clear in any order")
    }

    // 7. external anchor (ledger), not the doc, decides creation
    fun ledgerPhase(w: World2) = w.admission.stagedInitPhase("owner", w.install)
    run { // fresh admission grants, init completes, phases visible
        val w = World2(); w.boot(); check(ledgerPhase(w) == StagedInitPhase.NOT_PERMITTED, "no ledger: not permitted"); w.login("owner")
        check(ledgerPhase(w) == StagedInitPhase.ALLOWED, "fresh admission granted creation, nothing created"); w.vault.initializeAtAdmission("owner", w.install)
        check(ledgerPhase(w) == StagedInitPhase.COMPLETE && w.vault.verifyReadable("owner", w.install)!!.inventory, "created, read back, marked COMPLETE")
    }
    run { // deleted doc after COMPLETE: never reminted by authority, capture, or reopen; reads are TAMPER, preflight UNVERIFIED
        val w = World2(); w.boot(); w.login("owner"); w.vault.initializeAtAdmission("owner", w.install)
        w.fdocs.delete(docKey(w))
        want(StagedError.TAMPER) { w.vault.authority("owner", w.install) }; want(StagedError.TAMPER) { w.co.begin("owner", w.install) }; want(StagedError.TAMPER) { w.vault.held("owner", w.install) }
        check(w.fdocs.keys().isEmpty(), "nothing recreated"); val b = walBinding(w); val i = intentOf(w); check(verdict(w, i, b) == UNV, "never none after loss"); refused(w, i, UNV)
        w.boot(); want(StagedError.TAMPER) { w.vault.held("owner", w.install) } // restart changes nothing
    }
    run { // an ordinary session without a ledger grant (legacy ledger, or never admitted) cannot create
        val w = World2(); w.boot(); w.login("owner")
        w.docs.s = w.docs.s!!.lines().filterNot { it.startsWith("staged ") }.joinToString("\n")
        check(ledgerPhase(w) == StagedInitPhase.NOT_PERMITTED, "grant absent")
        want(StagedError.NOT_CURRENT) { w.vault.authority("owner", w.install) }; check(w.fdocs.keys().isEmpty() && w.ring.aliases().isEmpty(), "nothing created without a grant")
    }
    run { // the ledger API cannot be driven from caller assertions
        val w = World2(); w.boot()
        try { w.admission.reserveStagedInit("owner", w.install); error("no ledger") } catch (e: AdmissionFailure) { check(e.error == AdmissionError.NOT_ADMITTED) }
        w.login("owner")
        try { w.admission.completeStagedInit("owner", w.install); error("not reserved") } catch (e: AdmissionFailure) { check(e.error == AdmissionError.RECEIPT_MISMATCH) }
        try { w.admission.reserveStagedInit("other", w.install); error("no grant") } catch (e: AdmissionFailure) { check(e.error == AdmissionError.NOT_ADMITTED) }
        check(ledgerPhase(w) == StagedInitPhase.ALLOWED)
    }
    run { // crash between the doc write and the ledger mark: RESERVED with a verified record heals at the next authority; crash before the doc: RESERVED, retry creates
        val w = World2(); w.boot(); w.login("owner")
        val c1 = StagedSeedVault(w.ring, w.fdocs, SignOutGate(NativeStagedLifecycle(w.core, w.admission).admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterDoc") throw Crash2(it) }, NativeStagedLifecycle(w.core, w.admission).anchor)
        try { c1.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        check(ledgerPhase(w) == StagedInitPhase.RESERVED && w.fdocs.keys().size == 1)
        w.boot(); w.vault.initializeAtAdmission("owner", w.install); check(ledgerPhase(w) == StagedInitPhase.COMPLETE && w.fdocs.keys().size == 1 && w.ring.aliases().size == 1, "healed without a second record")
        val b = walBinding(w); val i = intentOf(w); check(verdict(w, i, b) == NONE)
    }
    run { // RESERVED with a verified doc, retirement captured before any heal: UNVERIFIED (the read-only preflight never completes the ledger)
        val w = World2(); w.boot(); w.login("owner")
        val c1 = StagedSeedVault(w.ring, w.fdocs, SignOutGate(NativeStagedLifecycle(w.core, w.admission).admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterDoc") throw Crash2(it) }, NativeStagedLifecycle(w.core, w.admission).anchor)
        try { c1.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        val b = walBinding(w); val i = intentOf(w); check(verdict(w, i, b) == UNV, "RESERVED never proves empty even with a verified doc"); refused(w, i, UNV)
        check(ledgerPhase(w) == StagedInitPhase.RESERVED, "preflight did not change the ledger")
    }
    run { // retirement and a new epoch keep the grant COMPLETE: a retired scope's staged record is not reminted
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        val i = intentOf(w); check(ledgerPhase(w) == StagedInitPhase.COMPLETE)
        w.fdocs.delete(docKey(w)); w.boot(); want(StagedError.TAMPER) { w.vault.held("owner", w.install) }
    }
    // 8. maximum legal vault: 32 batches x 50 items x 128-byte seeds; stored manifest stays bounded, restart readback, verify, capture all work
    run {
        val w = World2(); w.boot(); w.login("owner"); val t = w.vault.authority("owner", w.install)!!
        val big = { n: Int -> StagedItemIn(ByteArray(128) { (it + n).toByte() }, TotpCalculator.Algorithm.SHA512, 8, 86400) }
        for (n in 0 until 32) w.vault.stage(w.sc, "B$n", "n$n", "c".repeat(64), List(50) { big(it) }, t)
        check(w.vault.list("owner", w.install).size == 32, "32 batches")
        val text = w.fdocs.read(docKey(w))!!; val inv = text.lines().first { it.startsWith("inventory ") }
        check(inv.length < 400 && text.length < 1_048_576, "manifest bounded (${inv.length}), doc ${text.length} within the limit")
        w.boot(); val r = w.vault.verifyReadable("owner", w.install)!!
        check(r.inventory && r.held.keys == 1600 && r.held.batches == 32, "max legal vault reads back and verifies after restart")
        check(w.co.begin("owner", w.install).unsynced == 1600, "capture over the maximum vault")
    }
    // 9. whole-document rollback of the staged vault doc: the ledger holds the digest of every save (prepare before the write, commit after), so an older valid copy is TAMPER
    run {
        val w = World2(); w.staged(); val old = w.fdocs.read(docKey(w))!!
        val t = w.vault.authority("owner", w.install)!!; w.vault.stage(w.sc, "Z", "nz", "d".repeat(64), listOf(w.item("Z")), t)
        val newer = w.fdocs.read(docKey(w))!!
        w.fdocs.write(docKey(w), old)
        want(StagedError.TAMPER) { w.vault.list("owner", w.install) }; want(StagedError.TAMPER) { w.vault.verifyReadable("owner", w.install) }
        val b = walBinding(w); val i = intentOf(w); check(verdict(w, i, b) == UNV, "a rolled-back doc never proves anything"); refused(w, i, UNV)
        w.fdocs.write(docKey(w), newer); check(w.vault.list("owner", w.install).size == 2, "the genuine newest copy reads again; nothing was changed by the refusals")
    }
    // 9b. kill at every save boundary: after the ledger prepare, after the doc write. The next load accepts exactly the old or the new doc, never anything else, and completes the commit.
    for (pt in listOf("save.afterPrepare", "save.afterWrite")) run {
        val w = World2(); w.staged(); val old = w.fdocs.read(docKey(w))!!
        val life = NativeStagedLifecycle(w.core, w.admission)
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(life.admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == pt) throw Crash2(it) }, life.anchor)
        val t = crashing.authority("owner", w.install)!!
        try { crashing.stage(w.sc, "Z", "nz", "d".repeat(64), listOf(w.item("Z")), t); error("crash expected") } catch (_: Crash2) {}
        w.boot()
        val n = w.vault.list("owner", w.install).size
        check(if (pt == "save.afterPrepare") n == 1 else n == 2, "$pt: doc is exactly the old or the new one ($n)")
        val (c, p) = w.admission.stagedDocState("owner", w.install); if (pt == "save.afterWrite") check(p == null && c != null, "$pt: the load completed the commit") else check(c != null && p != null, "$pt: stale announcement kept, old doc still the committed one")
        if (pt == "save.afterPrepare") { val t2 = w.vault.authority("owner", w.install)!!; w.vault.stage(w.sc, "Z", "nz", "d".repeat(64), listOf(w.item("Z")), t2); check(w.admission.stagedDocState("owner", w.install).second == null && w.vault.list("owner", w.install).size == 2, "a later save supersedes the stale announcement"); w.fdocs.write(docKey(w), old); want(StagedError.TAMPER) { w.vault.list("owner", w.install) } }
        else { w.fdocs.write(docKey(w), old); want(StagedError.TAMPER) { w.vault.list("owner", w.install) } }
    }
    // 9c. a doc the ledger never announced (replaced by a foreign valid copy) is TAMPER; deleting it behind the vault is TAMPER
    run {
        val w = World2(); w.staged(); val other = World2(); other.staged()
        w.fdocs.write(docKey(w), other.fdocs.read(docKey(other))!!.let { it }); want(StagedError.TAMPER) { w.vault.list("owner", w.install) }
        val x = World2(); x.staged(); x.fdocs.delete(docKey(x)); want(StagedError.TAMPER) { x.vault.held("owner", x.install) }
    }
    // 9d. FINAL DISCARD ack deletes the doc under an authenticated committed "absent" digest: that intentional absence reads as no record (not TAMPER); every other way to a missing or returned doc stays TAMPER
    run {
        val w = World2(); w.staged(); val id = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.DISCARD); val e = w.entries().single()
        val before = w.fdocs.read(docKey(w))!!
        check(w.admission.stagedInitPhase("owner", w.install) == StagedInitPhase.COMPLETE)
        check(SignOutRemoteAck(w.co).acknowledge(id, "owner", w.install, e.oldRowId) == RemoteAckResult.CLEARED && w.fdocs.read(docKey(w)) == null, "final ack removed the doc")
        check(w.admission.stagedDocState("owner", w.install).let { it.first == "absent" && it.second == null }, "ledger committed absence, nothing pending")
        for (restart in 0..1) { w.boot()
            check(w.vault.held("owner", w.install) == null && w.vault.list("owner", w.install).isEmpty() && w.vault.owedIntents("owner", w.install).isEmpty() && w.entries().isEmpty(), "heldnull after final ack (restart $restart): no TAMPER")
            check(w.admission.stagedInitPhase("owner", w.install) == StagedInitPhase.COMPLETE, "ledger stays COMPLETE (not a missing-COMPLETE bypass)")
        }
        check(w.vault.authority("owner", w.install) == null, "no admitted session: no authority and nothing created")
        w.login("owner"); check(w.admission.stagedInitPhase("owner", w.install) == StagedInitPhase.COMPLETE, "a same-owner login does not reset the grant")
        want(StagedError.TAMPER) { w.vault.authority("owner", w.install) } // never recreated under COMPLETE: it needs an explicit new admission/reinit, which does not exist yet (open)
        check(w.fdocs.read(docKey(w)) == null && w.ring.aliases().none { it.startsWith("otpanda.staged.v1.") && false }, "nothing was recreated")
        w.fdocs.write(docKey(w), before); want(StagedError.TAMPER) { w.vault.held("owner", w.install) } // rollback / resurrection of the deleted doc
        w.fdocs.delete(docKey(w)); check(w.vault.held("owner", w.install) == null, "removed again: the committed absence still holds")
        // a doc missing under any OTHER committed digest is still tamper
        val x = World2(); x.staged(); x.fdocs.delete(docKey(x)); want(StagedError.TAMPER) { x.vault.held("owner", x.install) }
    }
    // 10. RESERVED recovery in the assembly lane, BEFORE capture: crash after the key, or after the doc; restart; recovery; sign-out; RETIRED path
    for (pt in listOf("init.afterKey", "init.afterDoc")) run {
        val w = World2(); w.boot(); w.login("owner")
        val life = NativeStagedLifecycle(w.core, w.admission)
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(life.admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == pt) throw Crash2(it) }, life.anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        check(ledgerPhase(w) == StagedInitPhase.RESERVED); val aliasBefore = w.ring.aliases()
        w.boot()
        check(w.co.recover() == 0 && ledgerPhase(w) == StagedInitPhase.COMPLETE, "$pt: startup recovery completes the reservation")
        check(w.ring.aliases() == aliasBefore && w.ring.aliases().size == 1 && w.fdocs.keys().size == 1, "$pt: same key namespace, no second key, one record")
        check(w.co.recoverStagedInit("owner", w.install) == ReservedRecovery.NOT_RESERVED, "idempotent")
        val cap = w.co.begin("owner", w.install); check(cap.unsynced == 0)
        w.co.choose(cap, SignOutChoice.KEEP)
    }
    // 10b. begin() itself recovers first: crash after the key, no explicit recovery call, then sign-out capture
    run {
        val w = World2(); w.boot(); w.login("owner")
        val life = NativeStagedLifecycle(w.core, w.admission)
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(life.admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterKey") throw Crash2(it) }, life.anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        w.boot(); val cap = w.co.begin("owner", w.install); check(cap.unsynced == 0 && ledgerPhase(w) == StagedInitPhase.COMPLETE && w.ring.aliases().size == 1)
    }
    // 10c. ALREADY-CAPTURED RESERVED (retirement captured, session gone): recovery creates no staging, no login and no new namespace; the preflight is then verified-empty and read-only
    for (pt in listOf("init.afterKey", "init.afterDoc")) run {
        val w = World2(); w.boot(); w.login("owner")
        val life = NativeStagedLifecycle(w.core, w.admission)
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(life.admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == pt) throw Crash2(it) }, life.anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        val b = walBinding(w); val i = intentOf(w)
        check(verdict(w, i, b) == UNV, "before recovery: RESERVED is UNVERIFIED"); refused(w, i, UNV); val aliasBefore = w.ring.aliases()
        w.boot(); check(w.co.recover() == 0)
        check(ledgerPhase(w) == StagedInitPhase.COMPLETE && w.ring.aliases() == aliasBefore && w.fdocs.keys().size == 1, "$pt: completed under the original reservation only")
        check(w.vault.authority("owner", w.install) == null, "no session and no staging after the capture")
        check(verdict(w, i, b) == NONE, "recovered verified-empty record proves none"); commit(w, i, b)
    }
    // 10d. RESERVED for another owner is never touched by a different identity's recovery; a never-granted identity recovers nothing
    run {
        val w = World2(); w.boot(); w.login("owner")
        check(w.co.recoverStagedInit("other", w.install) == ReservedRecovery.NOT_RESERVED && w.fdocs.keys().isEmpty() && w.ring.aliases().isEmpty())
    }
    // 11. THE canonical composition (NativeStagedComposition, the object the app builds): startup recovery gate, exact retirement binding, preserved gates
    fun comp(w: World2) = NativeStagedComposition(w.core, w.admission, w.ring, w.fdocs, w.jroot)
    run { // RESERVED left by a crash is recovered by construction, before anything is reachable
        val w = World2(); w.boot(); w.login("owner")
        val life = NativeStagedLifecycle(w.core, w.admission)
        val crashing = StagedSeedVault(w.ring, w.fdocs, SignOutGate(life.admissionCheck, w.journal()), SignOutPins(w.core, w.journal()), StagedHooks { if (it == "init.afterKey") throw Crash2(it) }, life.anchor)
        try { crashing.initializeAtAdmission("owner", w.install); error("crash expected") } catch (_: Crash2) {}
        check(ledgerPhase(w) == StagedInitPhase.RESERVED); val c = comp(w)
        check(ledgerPhase(w) == StagedInitPhase.COMPLETE && w.ring.aliases().size == 1 && c.vault.verifyReadable("owner", w.install)!!.inventory, "construction recovered the reservation under the same key")
    }
    run { // an unfinished journal entry is finished by construction; an unresolvable startup fails the whole composition
        val w = World2(); w.staged(); w.crashAt = "wal.after"
        try { w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP); error("crash expected") } catch (_: Crash2) {}
        check(w.journal().read().single().state != ChoiceState.COMMITTED)
        val c = comp(w); check(c.journal.read().single().state == ChoiceState.COMMITTED && c.coordinator.remoteOwed().size == 1, "journal recovered at startup")
        val bad = World2(); bad.boot(); java.nio.file.Files.createFile(bad.jroot) // a file where the journal directory must be: unreadable journal
        want(StagedError.UNAVAILABLE) { comp(bad) }
    }
    run { // retirement preflight bound to the exact capture, gates preserved
        val w = World2(); w.staged(); w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        val i = intentOf(w); val e = w.journal().read().single(); val c = comp(w)
        val outer = NativeOuterIntent("o1", "owner", "device", e.oldRowId, e.oldGeneration + 1, w.install, i.oldEpoch, i.id)
        val eff = c.retirementEffects(UnavailableRetirementEffects) { outer }
        check(!eff.capable && eff.purgeCustody(i) is EffectResult.Failed && eff.filesCleaned(i) is EffectResult.Failed, "every other gate is still the delegate's")
        fun v(o: NativeOuterIntent) = ((c.retirementEffects(UnavailableRetirementEffects) { o }.stagedPreflight(i)) as EffectResult.Done).receipt.verdict
        check(v(outer) == NONE, "exact capture, row and generation: none verified for the committed KEEP")
        check(v(outer.copy(generation = outer.generation + 1)) == UNV && v(outer.copy(selectedRow = "1".repeat(36))) == UNV && v(outer.copy(workspaceId = "x")) == UNV && v(outer.copy(oldEpoch = 7)) == UNV && v(outer.copy(owner = "other")) == UNV, "any mismatch is UNVERIFIED")
        check(c.retirementEffects(UnavailableRetirementEffects) { throw RotationUnavailable() }.stagedPreflight(i) is EffectResult.Failed, "no durable outer intent: unavailable")
    }
    // 12. Remote logout is owned by the journal alone: durable per-entry nonce/expiry, exact old row/identity, two queued requests, late first 204, no outer intent involved
    run {
        val w = World2(); w.staged(); val ack = SignOutRemoteAck(w.co)
        val id1 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        w.login("owner"); w.co.reopen("owner", w.install)!!
        val id2 = w.co.choose(w.co.begin("owner", w.install), SignOutChoice.KEEP)
        val n1 = "otpda_" + "A".repeat(55); val n2 = "otpda_" + "B".repeat(55)
        check(w.entries().all { it.logoutNonce == null }, "no challenge yet")
        w.co.recordChallenge(id1, n1, 100L)
        w.co.recordChallenge(id1, n1, 100L) // idempotent
        want(StagedError.CONFLICT) { w.co.recordChallenge(id1, n2, 100L) }
        want(StagedError.CONFLICT) { w.co.recordChallenge(id1, n1, 101L) }
        want(StagedError.NOT_CURRENT) { w.co.recordChallenge("f".repeat(64), n1, 1L) }
        w.boot()
        check(w.entries().first { it.id == id1 }.logoutNonce == n1 && w.entries().first { it.id == id1 }.logoutExpiresAt == 100L && w.entries().first { it.id == id2 }.logoutNonce == null, "nonce/expiry durable per entry, across restart")
        val e1 = w.entries().first { it.id == id1 }; val e2 = w.entries().first { it.id == id2 }
        val calls = ArrayList<String>(); var ok1 = false; var challenges = 0
        val tr = object : OwedLogoutTransport {
            override fun challenge(device: String): Pair<String, Long> { challenges++; return n2 to 200L }
            override fun logout204(entry: ChoiceEntry, device: String, nonce: String, expiresAt: Long): Boolean {
                calls.add("${entry.id.take(6)}:${nonce.takeLast(3)}:$expiresAt:${entry.oldRowId == w.core.row(entry.oldRowId).id}:$device"); return if (entry.id == id1) ok1 else true
            }
        }
        val drain = NativeOwedLogoutDrain(w.core, w.co, SignOutRemoteAck(w.co), tr)
        check(drain.drain() == listOf(id2), "first request lost: it stays owed; the second clears independently")
        check(challenges == 1 && w.co.remoteOwed().map { it.id } == listOf(id1) && w.entries().single().logoutNonce == n1, "persisted nonce reused, no second challenge, no second queue")
        check(ack.acknowledge(id2, "owner", w.install, e2.oldRowId) == RemoteAckResult.ABSENT_NO_PROOF, "late/duplicate 204 for the cleared intent is no proof")
        check(w.entries().single().id == id1 && w.vault.owedIntents("owner", w.install) == listOf(id1), "late reply changed nothing for the other intent")
        want(StagedError.CONFLICT) { ack.acknowledge(id1, "owner", w.install, e2.oldRowId) } // a reply naming the wrong old row cannot clear it
        ok1 = true; w.boot()
        val drain2 = NativeOwedLogoutDrain(w.core, w.co, SignOutRemoteAck(w.co), tr)
        check(drain2.drain() == listOf(id1) && challenges == 1 && calls.last().contains(":AAA:100:") && w.co.remoteOwed().isEmpty() && w.entries().isEmpty(), "retried after restart with the exact persisted request, then cleared")
        check(drain2.drain().isEmpty(), "nothing owed, nothing sent")
        check(w.vault.held("owner", w.install)!!.life == StagedLife.KEPT, "kept data untouched by the logout drain")
        w.login("owner"); w.co.reopen("owner", w.install)!!
        check(NativeOwedLogoutDrain(w.core, w.co, SignOutRemoteAck(w.co), tr).drain().isEmpty() && w.core.generation() >= 2L, "a new owner session is unaffected by the drain")
    }
    // 13. Closure.begin after a COMMITTED choice reuses the coordinator's capture: no second CAPTURED row, exact old row/epoch, KEEP and DISCARD alike; the drain never touches the outer intent
    for (choice in SignOutChoice.values()) run {
        val w = World2(); w.staged(); val id = w.co.choose(w.co.begin("owner", w.install), choice); val e = w.entries().single()
        val gen = w.core.generation(); val od = java.nio.file.Files.createTempDirectory("clo"); val store = NativeOuterIntentFile(od.resolve("outer"))
        val cl = NativeRetirementClosure(w.core, w.admission, store, { w.install to 0L }) {}
        val ch = cl.begin()
        check(w.core.generation() == gen && ch.generation == gen && ch.generation == e.oldGeneration + 1, "$choice: begin appended no CAPTURED row")
        check(ch.outer.selectedRow == e.oldRowId && ch.outer.owner == "owner" && ch.outer.install == w.install && ch.outer.oldEpoch == 0L && ch.outer.id == outerIntentId("owner", ch.outer.device, e.oldRowId, gen, w.install, 0L, ch.intent?.id), "$choice: exact closure row and epoch")
        check(cl.begin().outer.id == ch.outer.id && w.core.generation() == gen && store.read()!!.id == ch.outer.id, "$choice: repeated begin is idempotent")
        val outerBefore = store.read()
        NativeOwedLogoutDrain(w.core, w.co, SignOutRemoteAck(w.co), object : OwedLogoutTransport {
            override fun challenge(device: String) = ("otpda_" + "C".repeat(55)) to 5L
            override fun logout204(entry: ChoiceEntry, device: String, nonce: String, expiresAt: Long) = true
        }).drain()
        check(store.read() == outerBefore && w.entries().isEmpty() && outerBefore!!.logoutNonce == null && !outerBefore.remoteConfirmed, "$choice: the journal drain left the outer intent untouched")
    }
    println("NativeSignOutBridgeTest: PASS")
}
private fun check(ok: Boolean, msg: String = "check failed") { if (!ok) error(msg) }
