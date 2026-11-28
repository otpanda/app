package org.otpanda.totp

// JVM logic tests for the persisted initial-create attempt (reserve, recover, mark key complete) against in-memory fakes. NOT device file-system, keystore, durability or crash evidence, and the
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
private fun err(w: () -> Any?): AdmissionError? = try { w(); null } catch (e: AdmissionFailure) { e.error }
private fun want(e: AdmissionError, w: () -> Any?) { val g = err(w); chk(g == e, "expected $e got $g") }
private val A = "owner-a"; private val B = "owner-b"
private fun receipt(a: CreateAttempt) = KeyReadbackReceipt(a.id, a.scope.owner, a.scope.install, a.scope.epoch, a.scope.namespace)

fun main() {
    run {
        val r=Rig();val c=r.core();val scope=c.admit(A,0).scope
        val before=r.docs.text;val writes=r.docs.writes
        chk(c.selectedScope(A)==scope&&r.docs.text==before&&r.docs.writes==writes)
        want(AdmissionError.NOT_ADMITTED){c.selectedScope(B)}
        r.install.id="J".repeat(22);want(AdmissionError.INSTALL_CHANGED){c.selectedScope(A)};r.install.id="I".repeat(22)
        r.owners[A]=CustodyOwnerState(1,true);want(AdmissionError.EPOCH_MISMATCH){c.selectedScope(A)}
        r.owners[A]=CustodyOwnerState(0,false);want(AdmissionError.DISABLED){c.selectedScope(A)};r.owners.clear()
        val canary=r.canary.id;r.canary.id=null;want(AdmissionError.AMBIGUOUS){c.selectedScope(A)};r.canary.id=canary
        c.captureRetirement(A);want(AdmissionError.NOT_ADMITTED){c.selectedScope(A)}
    }
    // 1. reserve is durable before any effect, idempotent across restarts, and the scope cannot be confirmed without a readback receipt
    run {
        val r = Rig(); var c = r.core(); val a = c.admit(A, 0); chk(a.createAllowed)
        chk(c.createPhase(A, a.scope.namespace) == CreatePhase.NONE)
        val t = c.reserveCreate(A, a.scope.namespace); chk(t.scope == a.scope && t.id == createAttemptId(workspaceScopeKey(A, a.scope.install), 0))
        chk(r.docs.text!!.startsWith("otpanda-workspace-admission-v2") && r.docs.text!!.contains(" reserved\n"))
        c = r.core(); chk(c.reserveCreate(A, a.scope.namespace).id == t.id && c.createPhase(A, a.scope.namespace) == CreatePhase.RESERVED, "a retry after a restart names the same attempt")
        val w = r.docs.writes; chk(c.reserveCreate(A, a.scope.namespace).id == t.id && r.docs.writes == w, "a repeat writes nothing")
        want(AdmissionError.CREATE_INCOMPLETE) { c.confirm(A, 0) }
        val d = c.discover(); chk(d is DiscoverResult.Unavailable && d.reason == AdmissionError.NOT_ADMITTED)
        want(AdmissionError.NOT_ADMITTED) { c.reserveCreate(B, a.scope.namespace) }
        want(AdmissionError.NOT_ADMITTED) { c.reserveCreate(A, "ws-" + "0".repeat(48)) }
        want(AdmissionError.INVALID_INPUT) { c.reserveCreate(A, "ws-short") }
        // the receipt completes exactly this attempt; confirm then makes it ready and the ledger returns to the plain form
        c.markKeyComplete(receipt(t)); chk(c.createPhase(A, t.scope.namespace) == CreatePhase.KEY_COMPLETE && r.docs.text!!.contains(" keycomplete\n"))
        chk(c.markKeyComplete(receipt(t)).id == t.id, "idempotent")
        want(AdmissionError.CREATE_COMPLETE) { c.reserveCreate(A, t.scope.namespace) }
        want(AdmissionError.CREATE_COMPLETE) { r.core().reserveCreate(A, t.scope.namespace) }
        chk(c.confirm(A, 0) == a.scope && r.docs.text!!.startsWith("otpanda-workspace-admission-v2\n") && !r.docs.text!!.contains(" keycomplete") && !r.docs.text!!.contains(" reserved") && r.docs.text!!.contains(" ready\n"))
        want(AdmissionError.CREATE_COMPLETE) { c.reserveCreate(A, t.scope.namespace) }
        chk(c.markKeyComplete(receipt(t)).id == t.id && c.createPhase(A, t.scope.namespace) == CreatePhase.KEY_COMPLETE, "replay after ready is a no-op")
    }
    // 2. receipts must name the exact derived attempt, install, epoch, namespace and owner; an unreserved scope takes none; a refused receipt changes nothing
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0)
        val un = KeyReadbackReceipt(createAttemptId(workspaceScopeKey(A, a.scope.install), 0), A, a.scope.install, 0, a.scope.namespace)
        want(AdmissionError.RECEIPT_MISMATCH) { c.markKeyComplete(un) } // not reserved
        val t = c.reserveCreate(A, a.scope.namespace); val snap = r.docs.text
        val bad = listOf(
            { KeyReadbackReceipt("0".repeat(64), A, t.scope.install, 0, t.scope.namespace) }, { KeyReadbackReceipt(t.id, A, "J".repeat(22), 0, t.scope.namespace) },
            { KeyReadbackReceipt(t.id, A, t.scope.install, 5, t.scope.namespace) },
        )
        for (b in bad) want(AdmissionError.RECEIPT_MISMATCH) { c.markKeyComplete(b()) }
        want(AdmissionError.NOT_ADMITTED) { c.markKeyComplete(KeyReadbackReceipt(t.id, B, t.scope.install, 0, t.scope.namespace)) }
        want(AdmissionError.NOT_ADMITTED) { c.markKeyComplete(KeyReadbackReceipt(t.id, A, t.scope.install, 0, "ws-" + "1".repeat(48))) }
        chk(r.docs.text == snap && c.createPhase(A, t.scope.namespace) == CreatePhase.RESERVED, "refused receipts change nothing")
    }
    // 3. preconditions at reserve: active scope, enabled owner at the scope epoch, same install, no retirement, a durable write
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0); val ns = a.scope.namespace
        c.invalidate(A); want(AdmissionError.NOT_ADMITTED) { c.reserveCreate(A, ns) }; c.admit(A, 0)
        r.owners[A] = CustodyOwnerState(1, true); want(AdmissionError.EPOCH_MISMATCH) { c.reserveCreate(A, ns) }
        r.owners[A] = CustodyOwnerState(0, false); want(AdmissionError.DISABLED) { c.reserveCreate(A, ns) }
        r.owners[A] = CustodyOwnerState(0, true); r.install.id = "K".repeat(22); want(AdmissionError.INSTALL_CHANGED) { c.reserveCreate(A, ns) }; r.install.id = "I".repeat(22)
        r.docs.writeDown = true; want(AdmissionError.UNAVAILABLE) { c.reserveCreate(A, ns) }; r.docs.writeDown = false
        chk(c.createPhase(A, ns) == CreatePhase.NONE, "a failed write reserved nothing"); chk(c.reserveCreate(A, ns).scope == a.scope)
        r.docs.writeDown = true; val t = c.reserveCreate(A, ns); want(AdmissionError.UNAVAILABLE) { c.markKeyComplete(receipt(t)) }; r.docs.writeDown = false
        chk(c.createPhase(A, ns) == CreatePhase.RESERVED); c.markKeyComplete(receipt(t))
    }
    // 4. crash and recovery model: the effect lands, the mark is lost; retry reads the same attempt and the existing blob, never a second key
    run {
        val r = Rig(); var c = r.core(); val a = c.admit(A, 0); val blobs = HashMap<String, String>()
        val t = c.reserveCreate(A, a.scope.namespace); blobs[t.scope.namespace] = "K1" // key created, process dies before markKeyComplete
        c = r.core(); val t2 = c.reserveCreate(A, a.scope.namespace); chk(t2.id == t.id)
        chk(blobs[t2.scope.namespace] == "K1" && c.createPhase(A, t2.scope.namespace) == CreatePhase.RESERVED) // adapter reads it back, never replaces
        c.markKeyComplete(receipt(t2)); chk(c.confirm(A, 0) == a.scope)
        // a definitely-absent key before completion may be retried on the SAME namespace and attempt
        val r2 = Rig(); val c2 = r2.core(); val b = c2.admit(A, 0); val u = c2.reserveCreate(A, b.scope.namespace); val u2 = r2.core().reserveCreate(A, b.scope.namespace)
        chk(u.id == u2.id && u.scope.namespace == u2.scope.namespace)
        // once complete, a later missing key is never recreated: the ledger refuses a second reservation
        c2.markKeyComplete(receipt(u)); blobs.clear(); want(AdmissionError.CREATE_COMPLETE) { r2.core().reserveCreate(A, b.scope.namespace) }
    }
    // 5. retirement: an open retirement blocks reserve and receipt, a retired scope takes neither, and the next epoch gets a different attempt identity
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0); val t = c.reserveCreate(A, a.scope.namespace)
        val i = c.captureRetirement(A)!!
        want(AdmissionError.RETIREMENT_OWED) { c.reserveCreate(A, t.scope.namespace) }; want(AdmissionError.RETIREMENT_OWED) { c.markKeyComplete(receipt(t)) }
        val fx = object : RetirementEffects {
            override val capable = true
            override fun stagedPreflight(intent: RetirementIntent) = EffectResult.Done(StagedPreflightReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch, StagedPreflightVerdict.NONE_VERIFIED))
            override fun purgeCustody(intent: RetirementIntent): EffectResult<CustodyPurgeReceipt> { r.owners[A] = CustodyOwnerState(intent.oldEpoch + 1, true); return EffectResult.Done(CustodyPurgeReceipt(intent.id, intent.owner, intent.oldEpoch, intent.oldEpoch + 1)) }
            override fun syncKeyAbsent(intent: RetirementIntent) = EffectResult.Done(SyncKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldEpoch))
            override fun workspaceKeyAbsent(intent: RetirementIntent) = EffectResult.Done(WorkspaceKeyAbsentReceipt(intent.id, intent.owner, intent.install, intent.oldScope.namespace))
            override fun filesCleaned(intent: RetirementIntent) = EffectResult.Done(FilesCleanedReceipt(intent.id, intent.oldScope.path))
        }
        chk(WorkspaceRetirementDriver(c, fx).resume(A) is RetirementProgress.Complete && i.id.isNotEmpty())
        want(AdmissionError.NOT_ADMITTED) { c.reserveCreate(A, t.scope.namespace) }; want(AdmissionError.NOT_ADMITTED) { c.markKeyComplete(receipt(t)) }
        val n = c.admit(A, 1); chk(n.scope.namespace != t.scope.namespace)
        val t1 = c.reserveCreate(A, n.scope.namespace); chk(t1.id != t.id && t1.scope == n.scope)
    }
    // 6. strict decode: the new states exist only in a v2 document, and a document that disagrees is refused and never rewritten
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0); c.reserveCreate(A, a.scope.namespace); val good = r.docs.text!!
        for (b in listOf(good.replace("admission-v2", "admission-v1"), good.replace(" reserved", " reservedx"), good.replace(" reserved", " keycomplet"))) {
            r.docs.text = b; val cc = r.core(); want(AdmissionError.CORRUPT) { cc.reserveCreate(A, a.scope.namespace) }; chk(r.docs.text == b, "never rewritten")
        }
        r.docs.text = good; chk(r.core().createPhase(A, a.scope.namespace) == CreatePhase.RESERVED)
    }
    println("PASS workspace create-attempt ledger tests (JVM fakes; not device keystore, file-system or crash evidence)")
}
