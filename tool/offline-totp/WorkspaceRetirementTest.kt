package org.otpanda.totp

// JVM logic tests for the admission retirement ledger and driver against in-memory fakes. NOT device file-system, keystore, durability or crash evidence, and the
// fake effects only model adapters that do not exist yet.
private fun chk(c: Boolean, m: String = "check failed") { if (!c) throw IllegalStateException(m) }
private class Docs : AdmissionDocs {
    var text: String? = null; var readDown = false; var writeDown = false; var writes = 0
    override fun read(): String? { if (readDown) throw java.io.IOException("down"); return text }
    override fun write(text: String) { if (writeDown) throw java.io.IOException("down"); this.text = text; writes++ }
}
private class Canary : InstallIdStore {
    var id: String? = null
    override fun read(): String? = id
    override fun createIfAbsent(candidate: String): Pair<String, Boolean> { id?.let { return it to false }; id = candidate; return candidate to true }
}
private class Install : InstallIdStore {
    var id: String? = "I".repeat(22)
    override fun read(): String? = id
    override fun createIfAbsent(candidate: String): Pair<String, Boolean> = throw UnsupportedOperationException()
}
private class Rig {
    val docs = Docs(); val canary = Canary(); val install = Install()
    val owners = HashMap<String, CustodyOwnerState>(); var n = 0
    fun core() = WorkspaceAdmissionCore(docs, canary, install, { o -> owners[o] ?: CustodyOwnerState(0, true) },
        { k -> "/data/noBackup/otpanda-workspace-v1/$k.db" }, { "C${(++n).toString().padStart(21, '0')}" })
}
/** Models adapters by exact intent identity. [keys] holds one workspace key per namespace, a sync key per owner and an independent staged key per owner. */
private class FX(val r: Rig) : RetirementEffects {
    override var capable = true
    val keys = HashSet<String>(); val files = HashSet<String>(); val calls = ArrayList<String>(); val seen = ArrayList<String>()
    var failAt: String? = null; var failKind = EffectFailure.UNAVAILABLE; var verdict = StagedPreflightVerdict.NONE_VERIFIED
    private fun gate(step: String, i: RetirementIntent): EffectFailure? { calls.add(step); seen.add(i.id + "|" + i.oldScope.namespace + "|" + i.oldEpoch); return if (failAt == step) failKind else null }
    override fun stagedPreflight(intent: RetirementIntent): EffectResult<StagedPreflightReceipt> {
        gate("preflight", intent)?.let { return EffectResult.Failed(it) }
        return EffectResult.Done(StagedPreflightReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch, verdict))
    }
    override fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt> {
        gate("purge", intent)?.let { return EffectResult.Failed(it) }
        val cur = r.owners[intent.owner]?.epoch ?: 0L
        val eff = if (cur > intent.oldEpoch) cur else intent.oldEpoch + 1
        r.owners[intent.owner] = CustodyOwnerState(eff, r.owners[intent.owner]?.enabled ?: true)
        return EffectResult.Done(CustodyPurgeReceipt(intent.id, intent.owner, intent.oldEpoch, eff))
    }
    override fun syncKeyAbsent(intent: RetirementIntent): EffectResult<SyncKeyAbsentReceipt> {
        gate("sync", intent)?.let { return EffectResult.Failed(it) }
        keys.remove("sync:${intent.owner}"); return EffectResult.Done(SyncKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch))
    }
    override fun workspaceKeyAbsent(intent: RetirementIntent): EffectResult<WorkspaceKeyAbsentReceipt> {
        gate("wskey", intent)?.let { return EffectResult.Failed(it) }
        keys.remove("ws:${intent.oldScope.namespace}"); return EffectResult.Done(WorkspaceKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldScope.namespace))
    }
    override fun filesCleaned(intent: RetirementIntent): EffectResult<FilesCleanedReceipt> {
        gate("files", intent)?.let { return EffectResult.Failed(it) }
        files.remove(intent.oldScope.path); return EffectResult.Done(FilesCleanedReceipt(intent.id, intent.oldScope.path))
    }
}
private val STEPS = listOf("preflight", "purge", "sync", "wskey", "files")
private fun err(w: () -> Any?): AdmissionError? = try { w(); null } catch (e: AdmissionFailure) { e.error }
private fun want(e: AdmissionError, w: () -> Any?) { val got = err(w); chk(got == e, "expected $e got $got") }
private fun unavailable(c: WorkspaceAdmissionCore, e: AdmissionError) { val x = c.discover(); chk(x is DiscoverResult.Unavailable && x.reason == e, "discover expected $e got $x") }
private val NONE = StagedPreflightVerdict.NONE_VERIFIED
private const val A = "owner-a"
private const val B = "owner-b"

private fun ready(r: Rig, o: String = A, epoch: Long = 0): Pair<WorkspaceAdmissionCore, WorkspaceScope> {
    val c = r.core(); val a = c.admit(o, epoch); c.confirm(o, epoch); return c to a.scope
}

fun main() {
    // 1. a v1 document stays v1 until retirement; capture migrates it to v2 keeping the scope, canary and state
    run {
        val r = Rig(); val (c, s) = ready(r)
        chk(r.docs.text!!.startsWith("otpanda-workspace-admission-v2\n") && !r.docs.text!!.contains("intent "))
        val before = r.docs.text!!; val canary = r.canary.id
        val i = c.captureRetirement(A)!!
        chk(i.step == RetireStep.CAPTURED && i.oldEpoch == 0L && i.oldScope == s && i.effectiveEpoch == -1L)
        val t = r.docs.text!!; chk(t.startsWith("otpanda-workspace-admission-v2\n") && t.contains("canary $canary") && t.contains("active none") && t.contains("scope ${workspaceScopeKey(A, s.install)} ") && t.contains(" ready\n"))
        chk(before != t && r.canary.id == canary)
        unavailable(c, AdmissionError.RETIREMENT_OWED)
        chk(c.openRetirement(A) != null && c.openRetirement(B) == null)
    }
    // 2. capture persists the denial whatever the preflight says; destruction needs a separately committed preflight bound to the intent
    run {
        val r = Rig(); val (c, _) = ready(r); val fx = FX(r); val d = WorkspaceRetirementDriver(c, fx)
        val i1 = c.captureRetirement(A)!!; val w = r.docs.writes
        chk(c.discover().let { it is DiscoverResult.Unavailable && it.reason == AdmissionError.RETIREMENT_OWED } && r.docs.text!!.contains("active none"), "denied at capture")
        chk(c.captureRetirement(A)!!.id == i1.id && r.docs.writes == w, "dedupe writes nothing")
        for (v in listOf(StagedPreflightVerdict.NEEDS_DECISION, StagedPreflightVerdict.UNVERIFIED)) {
            fx.verdict = v; val p = d.resume(A); chk(p is RetirementProgress.PreflightHeld && p.verdict == v && fx.calls.last() == "preflight" && fx.calls.none { it == "purge" }, "$p")
            chk(c.openRetirement(A)!!.step == RetireStep.CAPTURED && r.owners[A] == null, "nothing destructive, still denied")
            want(AdmissionError.RETIREMENT_OWED) { c.admit(A, 0) }
            want(AdmissionError.PREFLIGHT_NOT_VERIFIED) { c.commitPreflight(i1.id, StagedPreflightReceipt(i1.id, A, i1.install, 0, v)) }
        }
        // receipts are bound to the intent
        want(AdmissionError.RECEIPT_MISMATCH) { c.commitPreflight(i1.id, StagedPreflightReceipt("0".repeat(64), A, i1.install, 0, StagedPreflightVerdict.NONE_VERIFIED)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.commitPreflight(i1.id, StagedPreflightReceipt(i1.id, A, i1.install, 9, StagedPreflightVerdict.NONE_VERIFIED)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(i1.id, CustodyPurgeReceipt(i1.id, A, 0, 1)) } // purge before the preflight commit
        fx.verdict = StagedPreflightVerdict.NONE_VERIFIED; chk(d.resume(A) is RetirementProgress.Complete)
        chk(c.commitPreflight(i1.id, StagedPreflightReceipt(i1.id, A, i1.install, 0, StagedPreflightVerdict.UNVERIFIED)).step == RetireStep.RETIRED, "a replay of a committed step is a no-op")
        chk(c.captureRetirement(B) == null)
        val e = Rig(); chk(e.core().captureRetirement(A) == null && e.docs.text == null && e.canary.id == null, "fresh install: nothing created")
        val e2 = Rig(); e2.canary.id = "X".repeat(30); want(AdmissionError.AMBIGUOUS) { e2.core().captureRetirement(A) }
    }
    // 3. owed retirement denies admit, confirm and discover for that owner, including after a restart; another owner is unaffected
    run {
        val r = Rig(); val (c, _) = ready(r); c.invalidate(A); c.captureRetirement(A)
        val c2 = r.core() // restart
        want(AdmissionError.RETIREMENT_OWED) { c2.admit(A, 0) }; want(AdmissionError.RETIREMENT_OWED) { c2.confirm(A, 0) }; unavailable(c2, AdmissionError.RETIREMENT_OWED)
        val b = c2.admit(B, 0); chk(b.createAllowed, "second owner is isolated from A's retirement"); chk(c2.openRetirement(A)!!.step == RetireStep.CAPTURED)
    }
    // 4. full retirement through receipts; the same owner later gets a NEW namespace and path at the new epoch; the old scope stays a terminal record
    run {
        val r = Rig(); val (c, s) = ready(r); val fx = FX(r); val d = WorkspaceRetirementDriver(c, fx)
        fx.keys += setOf("ws:${s.namespace}", "sync:$A", "staged:$A"); fx.files += s.path
        c.captureRetirement(A)
        val p = d.resume(A); chk(p is RetirementProgress.Complete && p.intent.step == RetireStep.RETIRED && p.intent.effectiveEpoch == 1L, "$p")
        chk(fx.calls == STEPS && "ws:${s.namespace}" !in fx.keys && "sync:$A" !in fx.keys && s.path !in fx.files)
        chk("staged:$A" in fx.keys, "an independently keyed staged record is untouched")
        chk(c.openRetirement(A) == null && d.resume(A) == null && fx.calls.size == 5, "terminal: nothing is run again")
        chk(r.docs.text!!.contains("scope ${workspaceScopeKey(A, s.install)} ") && r.docs.text!!.contains(" 0 retired\n"))
        chk(c.discover() === DiscoverResult.Absent)
        want(AdmissionError.EPOCH_MISMATCH) { c.admit(A, 0) }
        val n1 = c.admit(A, 1)
        chk(n1.createAllowed && n1.scope.epoch == 1L && n1.scope.namespace != s.namespace && n1.scope.path != s.path && n1.scope.owner == A && n1.scope.install == s.install)
        chk(n1.scope.namespace == workspaceNamespace(workspaceScopeKeyV2(A, s.install, 1)))
        chk(!c.admit(A, 1).createAllowed && c.confirm(A, 1) == n1.scope)
        val dr = c.discover(); chk(dr is DiscoverResult.Ready && dr.scope == n1.scope)
        // retire again: another epoch, another key, both earlier scopes remain
        c.captureRetirement(A); chk((d.resume(A) as RetirementProgress.Complete).intent.effectiveEpoch == 2L)
        val n2 = c.admit(A, 2); chk(n2.createAllowed && n2.scope.namespace != n1.scope.namespace && n2.scope.namespace != s.namespace)
        chk(Regex("scope [0-9a-f]{64} ").findAll(r.docs.text!!).count() == 3)
        // restart: the retired record is not re-armed or reused from the ledger
        val c2 = r.core(); want(AdmissionError.EPOCH_MISMATCH) { c2.admit(A, 1) }; chk(c2.admit(A, 2).scope == n2.scope && !c2.admit(A, 2).createAllowed)
    }
    // 5. the default adapter set is unavailable: nothing runs, the intent stays owed and admission stays denied
    run {
        val r = Rig(); val (c, _) = ready(r); c.captureRetirement(A); val d = WorkspaceRetirementDriver(c)
        val p = d.resume(A); chk(p is RetirementProgress.Owed && p.next == RetireStep.PREFLIGHT_COMMITTED && p.kind == EffectFailure.UNAVAILABLE, "$p")
        want(AdmissionError.RETIREMENT_OWED) { c.admit(A, 0) }; chk(r.owners[A] == null)
        val fx = FX(r); fx.capable = false; val p2 = WorkspaceRetirementDriver(c, fx).resume(A); chk(p2 is RetirementProgress.Owed && fx.calls.isEmpty(), "an incapable adapter is never called")
    }
    // 6. each failure kind at each step leaves the intent owed at the right step; earlier effects are not repeated; retry completes
    run {
        for (step in STEPS) for (kind in EffectFailure.values()) {
            val r = Rig(); val (c, s) = ready(r); val fx = FX(r); val d = WorkspaceRetirementDriver(c, fx)
            fx.keys += "ws:${s.namespace}"; c.captureRetirement(A)
            fx.failAt = step; fx.failKind = kind
            val p = d.resume(A); chk(p is RetirementProgress.Owed && p.kind == kind && p.next == RetireStep.values()[STEPS.indexOf(step) + 1], "$step $kind $p")
            if (step == "wskey") chk("ws:${s.namespace}" in fx.keys, "a failed delete is not absence")
            want(AdmissionError.RETIREMENT_OWED) { c.admit(A, 0) }; want(AdmissionError.RETIREMENT_OWED) { c.admit(A, 1) }
            val before = fx.calls.toList(); fx.failAt = null
            chk(d.resume(A) is RetirementProgress.Complete)
            val after = fx.calls.drop(before.size)
            chk(after == STEPS.dropWhile { it != step }, "resume starts at the owed step: $after")
            chk(r.owners[A]!!.epoch == 1L, "the custody epoch advanced once")
        }
    }
    // 7. a crash between an effect and its marker replays the effect idempotently; the epoch is not advanced twice
    run {
        val r = Rig(); val (c, s) = ready(r); val fx = FX(r); val d = WorkspaceRetirementDriver(c, fx)
        val i0 = c.captureRetirement(A)!!; c.commitPreflight(i0.id, (fx.stagedPreflight(i0) as EffectResult.Done).receipt); r.docs.writeDown = true
        val p = d.resume(A); chk(p is RetirementProgress.Refused && p.error == AdmissionError.UNAVAILABLE, "$p")
        chk(r.owners[A]!!.epoch == 1L && c.let { r.docs.writeDown = false; it.openRetirement(A)!!.step == RetireStep.PREFLIGHT_COMMITTED })
        chk(d.resume(A) is RetirementProgress.Complete); chk(r.owners[A]!!.epoch == 1L && fx.calls.count { it == "purge" } == 2)
        chk(c.admit(A, 1).scope.epoch == 1L)
        // the same crash at the final write: files done, retirement not recorded, resume completes
        val r2 = Rig(); val (c2, _) = ready(r2); val fx2 = FX(r2); val d2 = WorkspaceRetirementDriver(c2, fx2); c2.captureRetirement(A)
        val w = Thread { }; w.start(); w.join()
        val id = c2.openRetirement(A)!!.id; val ii = c2.openRetirement(A)!!
        c2.commitPreflight(id, (fx2.stagedPreflight(ii) as EffectResult.Done).receipt)
        c2.recordCustodyPurge(id, (fx2.purgeCustody(ii) as EffectResult.Done).receipt)
        c2.recordSyncKeyAbsent(id, (fx2.syncKeyAbsent(ii) as EffectResult.Done).receipt)
        c2.recordWorkspaceKeyAbsent(id, (fx2.workspaceKeyAbsent(ii) as EffectResult.Done).receipt)
        c2.recordFilesCleaned(id, (fx2.filesCleaned(ii) as EffectResult.Done).receipt)
        chk(c2.openRetirement(A)!!.step == RetireStep.FILES_CLEANED); want(AdmissionError.RETIREMENT_OWED) { c2.admit(A, 1) }
        chk((d2.resume(A) as RetirementProgress.Complete).intent.step == RetireStep.RETIRED)
        chk(c2.recordFilesCleaned(id, (fx2.filesCleaned(ii) as EffectResult.Done).receipt).step == RetireStep.RETIRED, "a replay of an earlier step is a no-op")
        chk(fx2.seen.toSet().size == 1, "every effect saw the same immutable intent, namespace and epoch")
    }
    // 8. receipts must name the captured intent, identity and order; a refused receipt changes nothing
    run {
        val r = Rig(); val (c, s) = ready(r); val i = c.captureRetirement(A)!!; val id = i.id; val I = s.install; val Z = "0".repeat(64)
        val snap = r.docs.text
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, 1)) } // out of order
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordSyncKeyAbsent(id, SyncKeyAbsentReceipt(id, A, I, 0)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordFilesCleaned(id, FilesCleanedReceipt(id, s.path)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.completeRetirement(id) }
        chk(r.docs.text == snap)
        c.commitPreflight(id, StagedPreflightReceipt(id, A, I, 0, StagedPreflightVerdict.NONE_VERIFIED)); val snap2 = r.docs.text
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(Z, A, 0, 1)) } // another intent's receipt
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, B, 0, 1)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 5, 6)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, 0)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, CUSTODY_MAX_SAFE_INT)) }
        want(AdmissionError.NOT_ADMITTED) { c.recordCustodyPurge(Z, CustodyPurgeReceipt(Z, A, 0, 1)) }
        chk(r.docs.text == snap2)
        c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, 3))
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, 4)) } // the epoch advances once
        chk(c.recordCustodyPurge(id, CustodyPurgeReceipt(id, A, 0, 3)).effectiveEpoch == 3L)
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordSyncKeyAbsent(id, SyncKeyAbsentReceipt(Z, A, I, 0)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordSyncKeyAbsent(id, SyncKeyAbsentReceipt(id, A, "J".repeat(22), 0)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordSyncKeyAbsent(id, SyncKeyAbsentReceipt(id, A, I, 1)) }
        c.recordSyncKeyAbsent(id, SyncKeyAbsentReceipt(id, A, I, 0))
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordWorkspaceKeyAbsent(id, WorkspaceKeyAbsentReceipt(Z, A, I, s.namespace)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordWorkspaceKeyAbsent(id, WorkspaceKeyAbsentReceipt(id, A, I, "ws-" + "0".repeat(48))) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordWorkspaceKeyAbsent(id, WorkspaceKeyAbsentReceipt(id, B, I, s.namespace)) }
        c.recordWorkspaceKeyAbsent(id, WorkspaceKeyAbsentReceipt(id, A, I, s.namespace))
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordFilesCleaned(id, FilesCleanedReceipt(Z, s.path)) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.recordFilesCleaned(id, FilesCleanedReceipt(id, "/data/other.db")) }
        want(AdmissionError.RECEIPT_MISMATCH) { c.completeRetirement(id) }
        chk(c.openRetirement(A)!!.step == RetireStep.WORKSPACE_KEY_ABSENT)
        c.recordFilesCleaned(id, FilesCleanedReceipt(id, s.path)); chk(c.completeRetirement(id).step == RetireStep.RETIRED)
        want(AdmissionError.EPOCH_MISMATCH) { c.admit(A, 0) }
        r.owners[A] = CustodyOwnerState(3, true); chk(c.admit(A, 3).createAllowed)
    }
    // 9. unreadable or corrupt ledgers refuse and are never reset; strict decode of identity and transitions
    run {
        val r = Rig(); val (c, s) = ready(r); c.captureRetirement(A); val d = WorkspaceRetirementDriver(c, FX(r)); val good = r.docs.text!!
        r.docs.readDown = true; val p = d.resume(A); chk(p is RetirementProgress.Refused && p.error == AdmissionError.UNAVAILABLE); want(AdmissionError.UNAVAILABLE) { c.openRetirement(A) }; r.docs.readDown = false
        val key = workspaceScopeKey(A, s.install); val intentLine = good.lines().first { it.startsWith("intent ") }; val id = intentLine.split(' ')[1]
        val bad = listOf(
            good.replace("intent $id", "intent ${"1".repeat(64)}"),                 // id not derived from the identity
            good.replace(" captured ", " bogus "), good.replace(" captured -1\n", " captured 4\n"), good.replace(" captured -1\n", " custody_purged -1\n"),
            good.replace(" 0 captured", " 7 captured"),                              // epoch differs from the scope
            good.replace("active none", "active $key"),                              // open intent but scope active
            good.replace(" ready\n", " retired\n"),                                  // retired scope without a retired intent
            good.replace(" captured -1\n", " retired 1\n"),                           // retired intent, live scope
            good + intentLine + "\n",                                                // duplicate intent
            good.replace("otpanda-workspace-admission-v2", "otpanda-workspace-admission-v1"),
            good + "intent short\n", good.replace(" captured -1\n", " captured -1 remote-owed\n"), // the ledger holds no remote state
            good.replace(Regex("scope ([0-9a-f]{64}) "), "scope ${"2".repeat(64)} "),
        )
        for (b in bad) {
            r.docs.text = b; val rc = r.core()
            val pr = WorkspaceRetirementDriver(rc, FX(r)).resume(A); chk(pr is RetirementProgress.Refused && pr.error == AdmissionError.CORRUPT, "$pr for bad#${bad.indexOf(b)}")
            want(AdmissionError.CORRUPT) { rc.admit(A, 0) }; want(AdmissionError.CORRUPT) { rc.captureRetirement(A) }; chk(r.docs.text == b, "never rewritten")
        }
        r.docs.text = good; chk(r.core().openRetirement(A) != null)
    }
    // 10. concurrent captures converge on one intent and one write
    run {
        val r = Rig(); val (c, _) = ready(r); val w = r.docs.writes; val out = java.util.concurrent.ConcurrentLinkedQueue<String>()
        val ts = (1..8).map { Thread { out.add(c.captureRetirement(A)!!.id) }.also { it.start() } }; ts.forEach { it.join() }
        chk(out.toSet().size == 1 && r.docs.writes == w + 1, "one intent, one write")
        val r2 = Rig(); val (c2, _) = ready(r2); val fx = FX(r2); val d = WorkspaceRetirementDriver(c2, fx); c2.captureRetirement(A)
        val res = java.util.concurrent.ConcurrentLinkedQueue<Any?>(); val t2 = (1..6).map { Thread { res.add(d.resume(A) ?: "none") }.also { it.start() } }; t2.forEach { it.join() }
        chk(res.count { it is RetirementProgress.Complete } == 1 && res.count { it == "none" } == 5 && fx.calls == STEPS && r2.owners[A]!!.epoch == 1L)
    }
    // 11. the ledger holds no remote logout state; a retired intent keeps its identity and a later same-owner admission never waits on anything remote
    run {
        val r = Rig(); val (c, _) = ready(r); c.captureRetirement(A)
        chk(!r.docs.text!!.contains("remote") && r.docs.text!!.lines().first { it.startsWith("intent ") }.split(' ').size == 8)
        WorkspaceRetirementDriver(c, FX(r)).resume(A)
        chk(!r.docs.text!!.contains("remote") && c.admit(A, 1).createAllowed)
    }
    // 12. second owner stays unchanged and isolated; install change blocks capture
    run {
        val r = Rig(); val (c, sa) = ready(r); c.invalidate(A); val b = c.admit(B, 0); c.confirm(B, 0)
        chk(c.discover().let { it is DiscoverResult.Ready && it.scope == b.scope })
        c.invalidate(B); c.admit(A, 0); c.captureRetirement(A)
        unavailable(c, AdmissionError.RETIREMENT_OWED)
        val fx = FX(r); chk(WorkspaceRetirementDriver(c, fx).resume(A) is RetirementProgress.Complete)
        chk(r.owners[B] == null && fx.calls.none { it.contains("owner-b") }, "B custody not touched")
        chk(c.admit(B, 0).scope == b.scope && !c.admit(B, 0).createAllowed)
        r.install.id = "J".repeat(22); want(AdmissionError.INSTALL_CHANGED) { c.captureRetirement(B) }
    }
    // 13. a retired scope is never re-armed from missing files, a lost document or a lost canary
    run {
        val r = Rig(); val (c, _) = ready(r); c.captureRetirement(A); WorkspaceRetirementDriver(c, FX(r)).resume(A)
        val doc = r.docs.text; val can = r.canary.id
        r.docs.text = null; want(AdmissionError.AMBIGUOUS) { r.core().admit(A, 1) }; unavailable(r.core(), AdmissionError.AMBIGUOUS); chk(r.docs.text == null)
        r.docs.text = doc; r.canary.id = null; want(AdmissionError.AMBIGUOUS) { r.core().admit(A, 1) }
        r.canary.id = can; chk(r.core().admit(A, 1).createAllowed)
    }
    // 14. a failed capture write leaves the selection and no intent
    run {
        val r = Rig(); val (c, _) = ready(r); r.docs.writeDown = true; want(AdmissionError.UNAVAILABLE) { c.captureRetirement(A) }; r.docs.writeDown = false
        chk(c.openRetirement(A) == null && c.discover() is DiscoverResult.Ready)
    }
    println("PASS workspace retirement ledger and driver tests (JVM fakes; not device file-system, keystore or crash evidence)")
}
