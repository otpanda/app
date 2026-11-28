package org.otpanda.totp

// JVM tests: v1/v2 migration fixtures and the external per-save digest anchor of the admission ledger (prepare, write, commit; kill at every boundary).
// Fakes only. NOT device file-system, keystore or process-kill evidence: a "kill" is an exception thrown at the named boundary, then a fresh core over the same stores.
private fun chk(c: Boolean, m: String = "check failed") { if (!c) throw IllegalStateException(m) }
private class Boom : RuntimeException("kill")
private class Docs : AdmissionDocs {
    var text: String? = null; var killBeforeWrite = false; var killAfterWrite = false
    override fun read() = text
    override fun write(text: String) { if (killBeforeWrite) { killBeforeWrite = false; throw Boom() }; this.text = text; if (killAfterWrite) { killAfterWrite = false; throw Boom() } }
}
private class Anchor : AdmissionDigestAnchor {
    var committed: String? = null; var pending: String? = null; var killAfterPrepare = false; var killBeforeCommit = false
    override fun read() = AnchorState(committed, pending)
    override fun prepare(digest: String) { pending = digest; if (killAfterPrepare) { killAfterPrepare = false; throw Boom() } }
    override fun commit(digest: String) { if (killBeforeCommit) { killBeforeCommit = false; throw Boom() }; committed = digest; pending = null }
}
private class Canary : InstallIdStore {
    var id: String? = null
    override fun read() = id
    override fun createIfAbsent(candidate: String): Pair<String, Boolean> { id?.let { return it to false }; id = candidate; return candidate to true }
}
private class Install : InstallIdStore { val id = "I".repeat(22); override fun read() = id; override fun createIfAbsent(candidate: String): Pair<String, Boolean> = throw UnsupportedOperationException() }
private class Rig(val anchor: Anchor? = Anchor()) {
    val docs = Docs(); val canary = Canary(); val install = Install(); var n = 0
    val owners = HashMap<String, CustodyOwnerState>()
    fun core() = WorkspaceAdmissionCore(docs, canary, install, { o -> owners[o] ?: CustodyOwnerState(0, true) }, { k -> "/data/$k.db" }, { "C${(++n).toString().padStart(21, '0')}" }, {}, anchor)
}
private fun err(w: () -> Any?): AdmissionError? = try { w(); null } catch (e: AdmissionFailure) { e.error }
private fun want(e: AdmissionError, w: () -> Any?) { val g = err(w); chk(g == e, "expected $e got $g") }

fun main() {
    val A = "owner-a"
    // 1. FRESH FORMAT: a fresh ledger is the staged-grant format (v2 header, one ALLOWED staged line), no v1 header
    run { val r = Rig(null); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); val t = r.docs.text!!
        chk(t.startsWith("otpanda-workspace-admission-v2\n") && t.contains("\nstaged ") && c.stagedInitPhase(A, "I".repeat(22)) == StagedInitPhase.ALLOWED) }
    // 2. LEGACY v1 fixture (no staged lines, v1 header): loads, discovers, keeps working, issues NO creation grant for the old scope, never reserves
    run {
        val r = Rig(null); val c = r.core(); val s = c.admit(A, 0).scope; c.confirm(A, 0)
        val v1 = r.docs.text!!.lines().filter { !it.startsWith("staged ") }.joinToString("\n").replaceFirst("otpanda-workspace-admission-v2", "otpanda-workspace-admission-v1")
        chk(v1.startsWith("otpanda-workspace-admission-v1\n") && !v1.contains("staged "))
        val r2 = Rig(null); r2.canary.id = r.canary.id; r2.docs.text = v1; val c2 = r2.core()
        val d = c2.discover(); chk(d is DiscoverResult.Ready && d.scope == s, "v1 doc discovers the same scope")
        chk(c2.stagedInitPhase(A, s.install) == StagedInitPhase.NOT_PERMITTED, "a legacy scope gets no creation grant")
        want(AdmissionError.NOT_ADMITTED) { c2.reserveStagedInit(A, s.install) }
        chk(c2.admit(A, 0).scope == s && c2.stagedInitPhase(A, s.install) == StagedInitPhase.NOT_PERMITTED, "re-admission of the legacy scope still grants nothing")
        chk(r2.docs.text!!.startsWith("otpanda-workspace-admission-v1\n") || !r2.docs.text!!.contains("staged "), "no grant line appears")
        // a legacy v1 staged-less doc then retires and migrates to v2 keeping canary, scope and state
        val canary = r2.canary.id; val i = c2.captureRetirement(A)!!
        chk(r2.docs.text!!.startsWith("otpanda-workspace-admission-v2\n") && r2.docs.text!!.contains("canary $canary") && i.oldScope == s && !r2.docs.text!!.contains("staged "), "v1 migrates to v2 on retirement, still no grant")
    }
    // 3. LEGACY v2 fixture (retired scope and an intent, grants never existed): decodes, owes retirement, a new scope after retirement is NOT granted creation (retiredBefore)
    run {
        val r = Rig(null); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); c.captureRetirement(A)!!
        val v2 = r.docs.text!!.lines().filter { !it.startsWith("staged ") }.joinToString("\n")
        val r2 = Rig(null); r2.canary.id = r.canary.id; r2.docs.text = v2; val c2 = r2.core()
        chk(c2.stagedInitPhase(A, "I".repeat(22)) == StagedInitPhase.NOT_PERMITTED)
        want(AdmissionError.RETIREMENT_OWED) { c2.admit(A, 0) }
        chk(r2.docs.text == v2, "a refused call changed nothing")
    }
    // 4. 4-field staged lines (pre-anchor grants) decode; the digest fields are optional and strict
    run {
        val r = Rig(null); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); val t = r.docs.text!!
        chk(t.lines().first { it.startsWith("staged ") }.split(' ').size == 4, "no digest fields until a doc digest exists")
        val line = t.lines().first { it.startsWith("staged ") }
        for (bad in listOf("$line xx -", "$line - yy", "$line ${"a".repeat(63)} -")) { r.docs.text = t.replace(line, bad); want(AdmissionError.CORRUPT) { r.core().discover().let { if (it is DiscoverResult.Unavailable) throw AdmissionFailure(it.reason) } } }
        r.docs.text = t.replace(line, "$line ${"a".repeat(64)} -"); chk(r.core().discover() is DiscoverResult.Ready)
    }
    // 5. ANCHOR: rollback to an older valid document, deletion, and replacement are detected and change nothing
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); val old = r.docs.text!!
        chk(c.invalidate(A)); val newest = r.docs.text!!; chk(old != newest)
        r.docs.text = old
        for (f in listOf<() -> Any?>({ r.core().discover().let { if (it is DiscoverResult.Unavailable) throw AdmissionFailure(it.reason) } }, { r.core().admit(A, 0) }, { r.core().confirm(A, 0) }, { r.core().invalidate(A) }, { r.core().stagedInitPhase(A, "I".repeat(22)) }))
            want(AdmissionError.ROLLBACK_DETECTED, f)
        chk(r.docs.text == old, "refusals wrote nothing")
        r.docs.text = null; want(AdmissionError.ROLLBACK_DETECTED) { r.core().admit(A, 0) }
        r.docs.text = newest; chk(err { r.core().admit(A, 0) } == null, "the genuine newest copy is accepted")
    }
    // 6. ANCHOR: a deleted anchor next to a grant-bearing doc fails closed; a grant-less pre-anchor doc is adopted once
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0)
        r.anchor!!.committed = null; r.anchor.pending = null
        want(AdmissionError.ROLLBACK_DETECTED) { r.core().admit(A, 0) }
        val pre = Rig(null); val pc = pre.core(); pc.admit(A, 0); pc.confirm(A, 0)
        val v1 = pre.docs.text!!.lines().filter { !it.startsWith("staged ") }.joinToString("\n").replaceFirst("admission-v2", "admission-v1")
        val r2 = Rig(); r2.canary.id = pre.canary.id; r2.docs.text = v1
        chk(err { r2.core().admit(A, 0) } == null && r2.anchor!!.committed != null && r2.anchor.pending == null, "adopted once, anchored from now on")
    }
    // 7. KILL at every save boundary of every save in a full admission lifecycle: prepare->(kill)->write->(kill)->commit->(kill). After each kill a fresh core over the same stores
    //    must read either the old or the new document, accept it, and finish the whole flow; never ROLLBACK_DETECTED for a genuine crash.
    var kills = 0
    for (point in listOf("afterPrepare", "beforeWrite", "afterWrite", "beforeCommit")) for (k in 1..8) run {
        val r = Rig(); var saves = 0
        val flow = { c: WorkspaceAdmissionCore -> c.admit(A, 0); c.confirm(A, 0); c.invalidate(A); c.admit(A, 0); c.confirm(A, 0); c.reserveStagedInit(A, "I".repeat(22)); c.completeStagedInit(A, "I".repeat(22)) }
        // arm the k-th save to die at [point]
        val armed = object : AdmissionDocs { override fun read() = r.docs.read(); override fun write(text: String) { saves++; if (saves == k) when (point) { "beforeWrite" -> { throw Boom() } } ; r.docs.write(text); if (saves == k && point == "afterWrite") throw Boom() } }
        val an = object : AdmissionDigestAnchor { var p = 0; var cm = 0
            override fun read() = r.anchor!!.read()
            override fun prepare(digest: String) { r.anchor!!.prepare(digest); p++; if (p == k && point == "afterPrepare") throw Boom() }
            override fun commit(digest: String) { cm++; if (cm == k && point == "beforeCommit") throw Boom(); r.anchor!!.commit(digest) } }
        val c1 = WorkspaceAdmissionCore(armed, r.canary, r.install, { CustodyOwnerState(0, true) }, { "/data/$it.db" }, { "C".repeat(22) }, {}, an)
        val died = try { flow(c1); false } catch (_: AdmissionFailure) { true } // the kill surfaces as UNAVAILABLE (unknown outcome) and the process would be gone
        if (died) {
            val c2 = WorkspaceAdmissionCore(r.docs, r.canary, r.install, { CustodyOwnerState(0, true) }, { "/data/$it.db" }, { "C".repeat(22) }, {}, r.anchor)
            val s = try { c2.discover() } catch (e: AdmissionFailure) { chk(e.error != AdmissionError.ROLLBACK_DETECTED, "$point#$k genuine crash read as rollback"); null }
            chk(!(s is DiscoverResult.Unavailable && s.reason == AdmissionError.ROLLBACK_DETECTED), "$point#$k discover")
            // finish the whole lifecycle on the recovered stores
            try { flow(c2) } catch (e: AdmissionFailure) { chk(e.error != AdmissionError.ROLLBACK_DETECTED && e.error != AdmissionError.CORRUPT, "$point#$k resumed flow: ${e.error}") }
            // after resuming, the anchor and doc agree and an old copy is refused
            chk(c2.stagedInitPhase(A, "I".repeat(22)) == StagedInitPhase.COMPLETE, "$point#$k lifecycle reached COMPLETE")
            val st = r.anchor!!.read(); chk(st.pending == null && st.committed != null, "$point#$k anchor settled")
            val before = r.docs.text!!; r.docs.text = before + "# tamper\n"; want(AdmissionError.ROLLBACK_DETECTED) { r.core().stagedInitPhase(A, "I".repeat(22)) }; r.docs.text = before
            kills++
        }
    }
    chk(kills >= 28, "kill scenarios that actually fired: $kills")
    println("kill scenarios fired and recovered: $kills")
    // 8. a kill in the middle of the very first save (no document yet): prepare announced, nothing written, then a fresh core starts cleanly
    run { val r = Rig(); r.anchor!!.killAfterPrepare = true; want(AdmissionError.UNAVAILABLE) { r.core().admit(A, 0) }; chk(r.docs.text == null && r.anchor.committed == null)
        chk(err { r.core().admit(A, 0) } == null && r.anchor.committed != null, "first save after a pre-write kill works") }
    // 9. kill after the first write, before commit: the doc exists, the pending digest matches, the next load commits it
    run { val r = Rig(); r.anchor!!.killBeforeCommit = true; want(AdmissionError.UNAVAILABLE) { r.core().admit(A, 0) }; chk(r.docs.text != null && r.anchor.committed == null && r.anchor.pending != null)
        chk(err { r.core().admit(A, 0) } == null && r.anchor.pending == null, "pending completed on the next load") }
    println("PASS workspace v1/v2 migration fixtures and per-save digest anchor tests (JVM fakes; not device or process-kill evidence)")
}
