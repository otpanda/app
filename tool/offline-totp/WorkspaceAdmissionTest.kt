package org.otpanda.totp

// JVM logic tests for WorkspaceAdmissionCore and its channel against in-memory fakes. NOT device file-system, durability, backup or uninstall evidence.
private fun chk(c: Boolean, m: String = "check failed") { if (!c) throw IllegalStateException(m) }
private class Docs : AdmissionDocs {
    var text: String? = null; var readDown = false; var writeDown = false; var forceDown = false; var writes = 0
    override fun read(): String? { if (readDown) throw java.io.IOException("down"); return text }
    var unsettled = false; var settledConfirms = 0
    override fun readSettled(): String? { if (unsettled) throw java.io.IOException("unsettled"); return read() }
    override fun confirmSettled(text: String) {
        settledConfirms++
        if (forceDown || readSettled() != text) throw java.io.IOException("unconfirmed")
    }
    override fun write(text: String) { if (writeDown) throw java.io.IOException("down"); this.text = text; writes++; confirmPublished(text) }
    override fun confirmPublished(text: String) {
        if (forceDown || read() != text) throw java.io.IOException("unconfirmed")
    }
}
private class Canary : InstallIdStore {
    var id: String? = null; var readDown = false; var createDown = false; var creates = 0
    override fun read(): String? { if (readDown) throw InstallIdFailure(InstallIdFailure.Kind.UNREADABLE); return id }
    override fun createIfAbsent(candidate: String): Pair<String, Boolean> {
        if (createDown) throw InstallIdFailure(InstallIdFailure.Kind.UNAVAILABLE)
        id?.let { return it to false }; id = candidate; creates++; return candidate to true
    }
}
private class Install : InstallIdStore {
    var id: String? = "I".repeat(22); var down = false
    override fun read(): String? { if (down) throw InstallIdFailure(InstallIdFailure.Kind.UNREADABLE); return id }
    override fun createIfAbsent(candidate: String): Pair<String, Boolean> = throw UnsupportedOperationException()
}
private class Rig {
    val docs = Docs(); val canary = Canary(); val install = Install()
    var localDevice: String? = null
    var disposableFiles: java.io.File? = null
    var queue: String? = null
    var successor: String? = null
    var autoPrevious: String? = null; var autoNext: String? = null
    val owners = HashMap<String, CustodyOwnerState>(); var ownersDown = false; var prepareDown = false; var prepared = 0; var n = 0
    fun core() = WorkspaceAdmissionCore(docs, canary, install,
        { o -> if (ownersDown) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE); owners[o] ?: CustodyOwnerState(0, true) },
        { k -> disposableFiles?.resolve("$k.db")?.absolutePath ?: "/data/noBackup/otpanda-workspace-v1/$k.db" },
        { "C${(++n).toString().padStart(21, '0')}" },
        { if (prepareDown) throw java.io.IOException("down"); prepared++ }, { localDevice }, { _, _, _ -> queue }, { _, _, _, _ -> successor },
        { _, _, _ -> autoPrevious }, { _, _, _, _ -> autoNext },
        { o -> if (ownersDown) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE); owners[o] ?: CustodyOwnerState(0, true) })
}
private fun err(w: () -> Any?): AdmissionError? = try { w(); null } catch (e: AdmissionFailure) { e.error }
private fun want(e: AdmissionError, w: () -> Any?) { val got = err(w); chk(got == e, "expected $e got $got") }
private fun unavailable(c: WorkspaceAdmissionCore, e: AdmissionError) { val r = c.discover(); chk(r is DiscoverResult.Unavailable && r.reason == e, "discover expected unavailable $e got $r") }

fun main() {
    val A = "owner-a"; val B = "owner-b"
    // 1. empty install: absent, nothing created by a read
    run { val r = Rig(); val c = r.core(); chk(c.discover() === DiscoverResult.Absent); chk(r.docs.text == null && r.canary.id == null && r.docs.writes == 0) }
    // 2. first admission, pending is not cold-ready, confirm makes it ready, ready never creates again
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0)
        chk(a.createAllowed && r.canary.id != null && r.docs.text!!.contains("canary ${r.canary.id}") && r.prepared == 1)
        unavailable(c, AdmissionError.NOT_ADMITTED)
        chk(!c.admit(A, 0).createAllowed && c.admit(A, 0).scope == a.scope, "armed pending retry keeps the same scope and NEVER regrants create")
        val s = c.confirm(A, 0); chk(s == a.scope)
        val d = c.discover(); chk(d is DiscoverResult.Ready && d.scope == s)
        chk(!c.admit(A, 0).createAllowed, "ready never gets create permission again")
        chk(c.confirm(A, 0) == s, "confirm idempotent")
        chk(s.namespace.length <= 64 && Regex("[A-Za-z0-9_-]+").matches(s.namespace) && s.path.endsWith(".db") && !s.path.contains(A) && !s.namespace.contains(A))
        chk(s == c.admit(A, 0).scope && s.install == "I".repeat(22) && s.epoch == 0L)
    }
    // 3. crash after the document, before the canary: the next admit completes the SAME scope
    run {
        val r = Rig(); val c = r.core(); r.canary.createDown = true
        want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }
        chk(r.docs.text != null && r.canary.id == null, "document durable, canary not")
        unavailable(c, AdmissionError.AMBIGUOUS)
        r.canary.createDown = false
        val a = c.admit(A, 0); chk(a.createAllowed && r.canary.id != null && r.docs.text!!.contains("canary ${r.canary.id}"))
        chk(c.confirm(A, 0) == a.scope)
    }
    // 4. document write failure on first admission: nothing changes, retry works
    run { val r = Rig(); val c = r.core(); r.docs.writeDown = true; want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }; chk(r.docs.text == null && r.canary.id == null); r.docs.writeDown = false; chk(c.admit(A, 0).createAllowed) }
    // 5. canary without a document is never a fresh install
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); r.docs.text = null
        unavailable(c, AdmissionError.AMBIGUOUS); want(AdmissionError.AMBIGUOUS) { c.admit(A, 0) }; chk(r.docs.text == null, "nothing re-created")
        val r2 = Rig(); r2.canary.id = "X".repeat(30); want(AdmissionError.AMBIGUOUS) { r2.core().admit(A, 0) }
    }
    // 6. ready document with a missing or different canary: ambiguous, never repaired
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); val before = r.docs.text; val id = r.canary.id
        r.canary.id = null; unavailable(c, AdmissionError.AMBIGUOUS); want(AdmissionError.AMBIGUOUS) { c.admit(A, 0) }; chk(r.canary.id == null && r.docs.text == before)
        r.canary.id = "Z".repeat(43); unavailable(c, AdmissionError.AMBIGUOUS); want(AdmissionError.AMBIGUOUS) { c.admit(A, 0) }; chk(r.canary.id == "Z".repeat(43))
        r.canary.id = id; chk(c.discover() is DiscoverResult.Ready)
    }
    // 7. a lost canary after the first admission completed is ambiguous (pending or ready); only a crash before the canary was ever created is completed (test 19)
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); r.canary.id = null
        want(AdmissionError.AMBIGUOUS) { c.admit(A, 0) }; r.canary.id = r.docs.text!!.lines().first { it.startsWith("canary") }.substringAfter(' ').trim()
        c.confirm(A, 0); c.invalidate(A); c.admit(B, 0); r.canary.id = null
        want(AdmissionError.AMBIGUOUS) { c.admit(B, 0) }
    }
    // 8. custody checks: opt-out, epoch change, unreadable custody are never "absent"
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0)
        r.owners[A] = CustodyOwnerState(0, false); unavailable(c, AdmissionError.DISABLED); want(AdmissionError.DISABLED) { c.admit(A, 0) }
        r.owners[A] = CustodyOwnerState(1, true); unavailable(c, AdmissionError.EPOCH_MISMATCH); want(AdmissionError.EPOCH_MISMATCH) { c.admit(A, 0) }; want(AdmissionError.EPOCH_MISMATCH) { c.admit(A, 1) }
        want(AdmissionError.EPOCH_MISMATCH) { c.confirm(A, 0) }
        r.owners[A] = CustodyOwnerState(0, true); r.ownersDown = true; unavailable(c, AdmissionError.UNAVAILABLE); want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }
        r.ownersDown = false; chk(c.discover() is DiscoverResult.Ready)
        val r2 = Rig(); r2.owners[A] = CustodyOwnerState(2, true); want(AdmissionError.EPOCH_MISMATCH) { r2.core().admit(A, 0) }; chk(r2.docs.text == null && r2.canary.id == null, "refused admit creates nothing")
        r2.owners[A] = CustodyOwnerState(2, false); want(AdmissionError.DISABLED) { r2.core().admit(A, 2) }; chk(r2.docs.text == null)
    }
    // 9. install id: missing, changed and unreadable are distinct and never absent
    run {
        val r = Rig(); r.install.id = null; want(AdmissionError.INSTALL_MISSING) { r.core().admit(A, 0) }; chk(r.docs.text == null && r.canary.id == null)
        r.install.id = "I".repeat(22); val c = r.core(); c.admit(A, 0); c.confirm(A, 0)
        r.install.id = "J".repeat(22); unavailable(c, AdmissionError.INSTALL_CHANGED); want(AdmissionError.INSTALL_CHANGED) { c.admit(A, 0) }
        r.install.id = null; unavailable(c, AdmissionError.INSTALL_MISSING)
        r.install.id = "I".repeat(22); r.install.down = true; unavailable(c, AdmissionError.UNAVAILABLE); want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }
    }
    // 10. invalidate: only the active owner's cold selection; scope, canary and a resume survive
    run {
        val r = Rig(); val c = r.core(); chk(!c.invalidate(A)); val a = c.admit(A, 0); c.confirm(A, 0); val canary = r.canary.id
        chk(!c.invalidate(B) && c.discover() is DiscoverResult.Ready, "another owner cannot clear the selection")
        chk(c.invalidate(A)); chk(c.discover() === DiscoverResult.Absent); chk(!c.invalidate(A))
        chk(r.canary.id == canary && r.docs.text!!.contains("scope ${workspaceScopeKey(A, a.scope.install)}"), "scope and canary kept")
        val again = c.admit(A, 0); chk(again.scope == a.scope && !again.createAllowed, "re-admission resumes the SAME ready scope without create permission")
        chk(c.discover() is DiscoverResult.Ready)
        want(AdmissionError.INVALID_INPUT) { c.invalidate("") }
    }
    // 11. owner switch: no guessing among owners, distinct scopes, nothing deleted
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0); c.confirm(A, 0)
        want(AdmissionError.OWNER_CONFLICT) { c.admit(B, 0) }
        chk(c.invalidate(A)); val b = c.admit(B, 0); chk(b.createAllowed && b.scope.namespace != a.scope.namespace && b.scope.path != a.scope.path)
        unavailable(c, AdmissionError.NOT_ADMITTED); c.confirm(B, 0)
        val d = c.discover(); chk(d is DiscoverResult.Ready && d.scope.owner == B)
        want(AdmissionError.NOT_ADMITTED) { c.confirm(A, 0) }
        chk(c.invalidate(B)); val back = c.admit(A, 0); chk(back.scope == a.scope && !back.createAllowed)
    }
    // 12. corrupt or hand-edited documents fail closed and are left untouched
    run {
        val r = Rig(); val c = r.core(); val a = c.admit(A, 0); c.confirm(A, 0); val good = r.docs.text!!
        val key = workspaceScopeKey(A, a.scope.install)
        for (bad in listOf("", "garbage", good.replace("otpanda-workspace-admission-v1", "v2"), good.replace("active $key", "active ${"0".repeat(64)}"), good + good.lines().last { it.startsWith("scope ") } + "\n",
            good.replace("ready", "maybe"), good.replace(" 0 ready", " -1 ready"), good.replace(key, "1".repeat(64)), good + "extra line\n")) {
            r.docs.text = bad; unavailable(c, AdmissionError.CORRUPT); want(AdmissionError.CORRUPT) { c.admit(A, 0) }; want(AdmissionError.CORRUPT) { c.confirm(A, 0) }; want(AdmissionError.CORRUPT) { c.invalidate(A) }; chk(r.docs.text == bad, "bad document untouched")
        }
    }
    // 13. unreadable stores are unavailable, never absent or fresh
    run {
        val r = Rig(); val c = r.core(); r.docs.readDown = true; unavailable(c, AdmissionError.UNAVAILABLE); want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }
        r.docs.readDown = false; r.canary.readDown = true; unavailable(c, AdmissionError.UNAVAILABLE); want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }; chk(r.docs.text == null)
        r.canary.readDown = false; c.admit(A, 0); c.confirm(A, 0); r.canary.readDown = true; unavailable(c, AdmissionError.UNAVAILABLE); r.canary.readDown = false
        r.docs.writeDown = true; want(AdmissionError.UNAVAILABLE) { c.invalidate(A) }; chk(c.discover() is DiscoverResult.Ready, "failed invalidate leaves the selection; caller must retry")
        val r2 = Rig(); r2.prepareDown = true; want(AdmissionError.UNAVAILABLE) { r2.core().admit(A, 0) }
    }
    // 14. pending retry across a failed confirm write: still the same scope with create permission
    run { val r = Rig(); val c = r.core(); c.admit(A, 0); r.docs.writeDown = true; want(AdmissionError.UNAVAILABLE) { c.confirm(A, 0) }; r.docs.writeDown = false; chk(!c.admit(A, 0).createAllowed); c.confirm(A, 0); chk(!c.admit(A, 0).createAllowed) }
    // 15. confirm without admit, invalid inputs, ledger bound
    run {
        val r = Rig(); val c = r.core(); want(AdmissionError.NOT_ADMITTED) { c.confirm(A, 0) }; want(AdmissionError.INVALID_INPUT) { c.admit("", 0) }; want(AdmissionError.INVALID_INPUT) { c.admit("a\u0000b", 0) }
        want(AdmissionError.INVALID_INPUT) { c.admit(A, -1) }; want(AdmissionError.INVALID_INPUT) { c.admit(A, CUSTODY_MAX_SAFE_INT) }; want(AdmissionError.INVALID_INPUT) { c.admit("x".repeat(129), 0) }
        for (i in 0 until 32) { c.admit("o$i", 0); c.confirm("o$i", 0); c.invalidate("o$i") }
        want(AdmissionError.LEDGER_FULL) { c.admit("one-more", 0) }; chk(c.admit("o3", 0).scope.owner == "o3" && !c.admit("o3", 0).createAllowed, "known owners still resume at the bound")
    }
    // 16. derivation is stable and hash-only
    run {
        val k1 = workspaceScopeKey(A, "I".repeat(22)); chk(k1 == workspaceScopeKey(A, "I".repeat(22)) && k1 != workspaceScopeKey(B, "I".repeat(22)) && k1 != workspaceScopeKey(A, "J".repeat(22)))
        chk(workspaceNamespace(k1).length == 51 && workspaceNamespace(k1) == "ws-" + k1.take(48))
        chk(workspaceScopeKey("ab", "I".repeat(22)) != workspaceScopeKey("a", "bI".repeat(11)), "length-prefixed, no concatenation collision")
    }
    // 17. concurrent admissions on one core serialize
    run {
        val r = Rig(); val c = r.core(); val results = java.util.concurrent.ConcurrentLinkedQueue<Any>()
        val ts = (1..8).map { Thread { try { results.add(c.admit(A, 0).scope) } catch (e: AdmissionFailure) { results.add(e.error) } }.also { it.start() } }; ts.forEach { it.join() }
        chk(results.toSet().size == 1 && results.first() is WorkspaceScope && r.canary.creates == 1 && r.docs.writes == 2, "pending write plus one arm write and one canary for 8 callers")
    }
    // 18. channel wire contract
    run {
        val r = Rig(); val h = WorkspaceAdmissionChannelHandler(r.core())
        fun ok(m: String, a: Any?) = (h.handle(m, a) as ChannelReply.Ok).value as Map<*, *>
        fun bad(m: String, a: Any?) { val x = h.handle(m, a); chk(x is ChannelReply.Err && x.code == "INVALID_INPUT", "$m $a -> $x") }
        val abs = ok("discover", emptyMap<String, Any>()); chk(abs == mapOf("status" to "absent", "reason" to null, "scope" to null, "createAllowed" to false), "$abs")
        chk(ok("discover", null)["status"] == "absent")
        bad("discover", mapOf("x" to 1)); bad("admit", null); bad("admit", mapOf("owner" to A)); bad("admit", mapOf("owner" to A, "epoch" to 0.0)); bad("admit", mapOf("owner" to A, "epoch" to "0"))
        bad("admit", mapOf("owner" to 5, "epoch" to 0L)); bad("admit", mapOf("owner" to A, "epoch" to 0, "path" to "/x")); bad("invalidate", mapOf("owner" to A, "x" to 1)); bad("confirm", emptyMap<String, Any>())
        chk(h.handle("nope", emptyMap<String, Any>()) === ChannelReply.NotImplemented)
        val ad = ok("admit", mapOf("owner" to A, "epoch" to 0)); val sc = ad["scope"] as Map<*, *>
        chk(ad["createAllowed"] == true && sc.keys == setOf("owner", "install", "epoch", "namespace", "path") && sc["epoch"] is Long && sc["owner"] == A, "$ad")
        chk(ok("discover", emptyMap<String, Any>()).let { it["status"] == "unavailable" && it["reason"] == "NOT_ADMITTED" && it["createAllowed"] == false })
        chk(ok("confirm", mapOf("owner" to A, "epoch" to 0L))["scope"] == sc)
        val rd = ok("discover", emptyMap<String, Any>()); chk(rd["status"] == "ready" && rd["scope"] == sc && rd["createAllowed"] == false && rd["reason"] == null)
        r.owners[A] = CustodyOwnerState(0, false); chk(ok("discover", emptyMap<String, Any>())["reason"] == "DISABLED")
        val e = h.handle("admit", mapOf("owner" to A, "epoch" to 0L)); chk(e is ChannelReply.Err && e.code == "DISABLED")
        r.owners.clear(); chk(ok("invalidate", mapOf("owner" to A)) == mapOf("invalidated" to true)); chk(ok("invalidate", mapOf("owner" to A)) == mapOf("invalidated" to false))
        chk(!h.toString().contains(A))
    }
    // 19. armed marker: canary deleted after a completed first admit is ambiguous even while pending; a crash between document and canary is still completed
    run {
        val r = Rig(); r.canary.createDown = true; var c = r.core()
        want(AdmissionError.UNAVAILABLE) { c.admit(A, 0) }; chk(r.docs.text != null && r.canary.id == null)
        r.canary.createDown = false; chk(c.admit(A, 0).createAllowed); chk(r.canary.id != null)
        r.canary.id = null
        want(AdmissionError.AMBIGUOUS) { c.admit(A, 0) }; want(AdmissionError.AMBIGUOUS) { c.confirm(A, 0) }; chk(r.canary.id == null)
    }
    // 20. document presence: definite absence versus unreadable, directory, leftover, non-directory parent
    run {
        val root = java.nio.file.Files.createTempDirectory("adm").toFile()
        val d = java.io.File(root, "d")
        chk(admissionDocPresence(d) == DocPresence.ABSENT)
        d.mkdir(); chk(admissionDocPresence(d) == DocPresence.ABSENT)
        java.io.File(d, "admission").mkdir(); chk(admissionDocPresence(d) != DocPresence.ABSENT)
        java.io.File(d, "admission").delete(); java.io.File(d, "admission").writeText("x"); chk(admissionDocPresence(d) == DocPresence.PRESENT)
        java.io.File(d, "admission").delete(); java.io.File(d, "admission.bak").writeText("x"); chk(admissionDocPresence(d) == DocPresence.PRESENT)
        val f = java.io.File(root, "file"); f.writeText("x"); chk(admissionDocPresence(f) == DocPresence.UNKNOWN)
        val u = java.io.File(root, "u"); u.mkdir(); java.io.File(u, "admission").writeText("x")
        if (u.setReadable(false) && u.setExecutable(false) && !java.io.File(u, "admission").exists()) chk(admissionDocPresence(u) != DocPresence.ABSENT, "unsearchable dir must not be absence")
        u.setReadable(true); u.setExecutable(true)
        root.deleteRecursively()
    }
    // 21. create permission is issued exactly once per scope: second owner once, never again before confirm; a crash before any reply is the only re-issue
    run {
        val r = Rig(); val c = r.core(); c.admit(A, 0); c.confirm(A, 0); c.invalidate(A)
        chk(c.admit(B, 0).createAllowed); chk(!c.admit(B, 0).createAllowed); chk(!c.admit(B, 0).createAllowed); chk(c.discover().let { it is DiscoverResult.Unavailable && it.reason == AdmissionError.NOT_ADMITTED })
        chk(!r.docs.text!!.lines().any { it.startsWith("scope") && it.endsWith(" pending") })
        val r2 = Rig(); val c2 = r2.core(); r2.canary.createDown = true; want(AdmissionError.UNAVAILABLE) { c2.admit(A, 0) }; r2.canary.createDown = false
        chk(c2.admit(A, 0).createAllowed); chk(!c2.admit(A, 0).createAllowed)
    }
    // Cold read admission and cold mutation authority are intentionally distinct.
    run {
        val r = Rig(); val c = r.core(); val s = c.admit(A, 0).scope; c.confirm(A, 0)
        val legacy = r.docs.text
        r.localDevice = "device-a"
        chk(c.discover() is DiscoverResult.Ready)
        want(AdmissionError.SESSION_MISMATCH) { c.requireBoundSession(A, s.install, 0) }
        want(AdmissionError.SESSION_MISMATCH) { c.bindSession(A, 0, "a".repeat(64)) }
        chk(r.docs.text == legacy)
        val id = java.security.MessageDigest.getInstance("SHA-256")
            .digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        chk(c.bindSession(A, 0, id) == s)
        val restarted = r.core()
        chk(restarted.requireBoundSession(A, s.install, 0) == s)
        val beforeRenewalBinding = r.docs.text
        val newWorker = r.core()
        val writesBefore = r.docs.writes
        r.docs.forceDown = true
        want(AdmissionError.UNAVAILABLE) { newWorker.requireRenewalBinding(A, s.install, 0, "device-a") }
        chk(r.docs.settledConfirms == 1 && r.docs.writes == writesBefore)
        r.docs.forceDown = false
        chk(newWorker.requireRenewalBinding(A, s.install, 0, "device-a") == s)
        chk(r.docs.settledConfirms == 2 && r.docs.writes == writesBefore)
        r.docs.unsettled = true
        want(AdmissionError.UNAVAILABLE) { newWorker.requireRenewalBinding(A, s.install, 0, "device-a") }
        chk(newWorker.requireBoundSession(A, s.install, 0) == s)
        r.docs.unsettled = false
        chk(restarted.requireRenewalBinding(A, s.install, 0, "device-a") == s)
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireRenewalBinding(A, s.install, 0, "device-b") }
        want(AdmissionError.INSTALL_CHANGED) { restarted.requireRenewalBinding(A, "J".repeat(22), 0, "device-a") }
        r.localDevice = "device-b"
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireRenewalBinding(A, s.install, 0, "device-a") }
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireRenewalBinding(A, s.install, 0, "device-b") }
        r.localDevice = "device-a"
        chk(r.docs.text == beforeRenewalBinding, "renewal comparison never binds or changes the workspace")
        chk(restarted.retiredForUpload(A, id) == null)
        r.owners[A] = CustodyOwnerState(1, false)
        unavailable(restarted, AdmissionError.DISABLED)
        chk(restarted.retiredForUpload(A, id) == null, "custody change does not infer a queue decision")
        r.queue = "discard"
        chk(restarted.retiredForUpload(A, id) == (s to "discard"))
        want(AdmissionError.SESSION_MISMATCH) { restarted.retiredForUpload(A, "e".repeat(64)) }
        r.owners[A] = CustodyOwnerState(2, false)
        chk(restarted.retiredForUpload(A, id) == null, "newer epoch cannot open an older queue without a separate protocol")
        r.owners.clear()
        val bound = r.docs.text
        r.localDevice = "device-b"
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireBoundSession(A, s.install, 0) }
        r.localDevice = null
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireBoundSession(A, s.install, 0) }
        r.localDevice = "device-a"
        want(AdmissionError.INSTALL_CHANGED) { restarted.requireBoundSession(A, "J".repeat(22), 0) }
        want(AdmissionError.NOT_ADMITTED) { restarted.requireBoundSession(A, s.install, 1) }
        want(AdmissionError.NOT_ADMITTED) { restarted.requireBoundSession(B, s.install, 0) }
        r.owners[A] = CustodyOwnerState(1, true)
        want(AdmissionError.EPOCH_MISMATCH) { restarted.requireBoundSession(A, s.install, 0) }
        chk(r.docs.text == bound)
        unavailable(restarted, AdmissionError.EPOCH_MISMATCH)
        want(AdmissionError.EPOCH_MISMATCH) { restarted.prepareRollover(A, 1, id) }
        r.successor = "discard"
        chk(restarted.prepareRollover(A, 1, id) == (s to "discard"))
        chk(r.docs.text == bound, "preparation is read only; cannot admit during the SQLite transition")
        want(AdmissionError.SESSION_MISMATCH) { restarted.finishRollover(A, 0, 1, "d".repeat(64)) }
        want(AdmissionError.EPOCH_MISMATCH) { restarted.finishRollover(A, 1, 1, id) }
        r.docs.forceDown = true
        want(AdmissionError.UNAVAILABLE) { restarted.finishRollover(A, 0, 1, id) }
        chk(r.docs.text != bound, "the new row is visible despite the failed force")
        val uncertain = r.core()
        unavailable(uncertain, AdmissionError.UNAVAILABLE)
        want(AdmissionError.UNAVAILABLE) { uncertain.admit(A, 1) }
        want(AdmissionError.UNAVAILABLE) { uncertain.finishRollover(A, 0, 1, id) }
        val writesAfterRename = r.docs.writes
        r.docs.forceDown = false
        val advanced = uncertain.finishRollover(A, 0, 1, id)
        chk(r.docs.writes == writesAfterRename, "recovery confirms the visible row without rewrite or create")
        chk(uncertain.discover() == DiscoverResult.Ready(advanced))
        chk(!uncertain.admit(A, 1).createAllowed)
        chk(advanced == s.copy(epoch = 1L) && r.core().requireBoundSession(A, s.install, 1) == advanced)
        chk(r.core().finishRollover(A, 0, 1, id) == advanced, "ambiguous reply can be retried")
        chk(r.core().prepareRollover(A, 1, id) == null)
        r.docs.text = bound
        r.owners.clear()
        restarted.invalidate(A); restarted.admit(A, 0); restarted.confirm(A, 0)
        want(AdmissionError.SESSION_MISMATCH) { restarted.requireBoundSession(A, s.install, 0) }
    }
    // Automatic proof is independent of permission to reopen retained work.
    run {
        val r = Rig(); val c = r.core(); r.localDevice = "device-a"
        c.admit(A, 0); val s = c.confirm(A, 0)
        val id = java.security.MessageDigest.getInstance("SHA-256").digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray()).joinToString("") { "%02x".format(it) }
        c.bindSession(A, 0, id)
        chk(c.automaticRecovery(A, id) == null)
        r.owners[A] = CustodyOwnerState(1, false)
        r.autoPrevious = "key_lost"
        chk(c.automaticRecovery(A, id) == (s to "key_lost"))
        chk(c.retiredForUpload(A, id) == null, "automatic proof cannot reopen the old queue")
        want(AdmissionError.DISABLED) { c.prepareAutomaticRecovery(A, 1, id) }
        r.owners[A] = CustodyOwnerState(1, true)
        want(AdmissionError.EPOCH_MISMATCH) { c.prepareAutomaticRecovery(A, 1, id) }
        r.autoNext = "key_lost"
        want(AdmissionError.EPOCH_MISMATCH) { c.prepareRollover(A, 1, id) }
        chk(c.prepareAutomaticRecovery(A, 1, id) == (s to "key_lost"))
        r.localDevice = "device-b"
        want(AdmissionError.SESSION_MISMATCH) { c.automaticRecovery(A, id) }
        want(AdmissionError.SESSION_MISMATCH) { c.finishAutomaticRecovery(A, 0, 1, "key_lost", id) }
        r.localDevice = "device-a"
        want(AdmissionError.EPOCH_MISMATCH) { c.finishAutomaticRecovery(A, 0, 1, "revoked", id) }
        want(AdmissionError.CORRUPT) { c.finishAutomaticRecovery(A, 0, 1, "keep", id) }
        val advanced = c.finishAutomaticRecovery(A, 0, 1, "key_lost", id)
        chk(advanced == s.copy(epoch = 1L) && c.automaticRecovery(A, id) == null)
        chk(r.core().finishAutomaticRecovery(A, 0, 1, "key_lost", id) == advanced)
        chk(!c.admit(A, 1).createAllowed)
    }
    // Ordinary sign-out keeps the stored rows and files. A pending or
    // successor selection cannot be released merely because the owner matches.
    run {
        val r = Rig(); val c = r.core(); r.localDevice = "device-a"
        val id = java.security.MessageDigest.getInstance("SHA-256")
            .digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray())
            .joinToString("") { "%02x".format(it) }
        chk(c.captureColdSignOutSelection("device-a", null, null) == null)
        c.admit(A, 0); val scope = c.confirm(A, 0); c.bindSession(A, 0, id)
        val mounted = Triple(scope.install, scope.epoch, scope.namespace)
        val old = c.captureColdSignOutSelection("device-a", A, mounted)!!
        want(AdmissionError.SESSION_MISMATCH) {
            c.captureColdSignOutSelection("device-a", A, mounted.copy(third = "wrong-namespace"))
        }
        chk(!c.releaseColdSignOutSelection("device-a", null), "absence cannot release a live pointer")
        r.localDevice = "device-b"
        chk(!c.releaseColdSignOutSelection("device-a", old), "replaced registration cannot release the old pointer")
        r.localDevice = "device-a"
        chk(c.releaseColdSignOutSelection("device-a", old))
        chk(r.core().discover() === DiscoverResult.Absent)
        chk(!c.admit(A, 0).createAllowed, "ordinary sign-out must retain original backing storage")
        c.bindSession(A, 0, id)
        val successor = c.captureColdSignOutSelection("device-a", A, mounted)!!
        chk(successor.incarnation != old.incarnation)
        chk(!c.releaseColdSignOutSelection("device-a", old) && c.discover() is DiscoverResult.Ready)
        r.docs.forceDown = true
        want(AdmissionError.UNAVAILABLE) { c.releaseColdSignOutSelection("device-a", successor) }
        r.docs.forceDown = false
        chk(r.core().discover() === DiscoverResult.Absent, "uncertain write is reported, not destructive retry authority")
        chk(c.admit(B, 0).createAllowed, "another owner can mount after the original pointer is released")
    }
    // Capture stays stable across reopen but a new incarnation is not the old binding,
    // even with the same owner/device/epoch and a reused DB namespace.
    run {
        val r = Rig(); val c = r.core(); r.localDevice = "device-a"
        c.admit(A, 0); val scope = c.confirm(A, 0)
        val id = java.security.MessageDigest.getInstance("SHA-256")
            .digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray())
            .joinToString("") { "%02x".format(it) }
        want(AdmissionError.SESSION_MISMATCH) { c.captureLogoutBinding(A, scope.install, 0, "device-a") }
        c.bindSession(A, 0, id)
        val captured = c.captureLogoutBinding(A, scope.install, 0, "device-a")
        chk(r.core().captureLogoutBinding(A, scope.install, 0, "device-a") == captured)
        chk(r.core().matchesCapturedLogout(captured))
        r.localDevice = "device-b"
        chk(!c.matchesCapturedLogout(captured), "must not match when a new registration is current")
        r.localDevice = "device-a"
        r.owners[A] = CustodyOwnerState(1, true)
        chk(!c.matchesCapturedLogout(captured), "a committed custody advance outranks a stale ledger epoch")
        r.owners[A] = CustodyOwnerState(0, true)
        c.invalidate(A)
        chk(!c.matchesCapturedLogout(captured))
        chk(c.admit(A, 0).scope == scope)
        c.bindSession(A, 0, id)
        val successor = r.core().captureLogoutBinding(A, scope.install, 0, "device-a")
        chk(successor.incarnation != captured.incarnation, "stable path is not a durable incarnation")
        chk(!c.matchesCapturedLogout(captured) && c.matchesCapturedLogout(successor))
        chk(!c.denyCapturedLogout(captured), "late confirmation must not deny the successor")
        chk(c.discover() is DiscoverResult.Ready)
        r.docs.forceDown = true
        want(AdmissionError.UNAVAILABLE) { r.core().matchesCapturedLogout(successor) }
        r.docs.forceDown = false
        chk(r.core().denyCapturedLogout(successor), "the exact old scope can be durably denied")
        val restart = r.core()
        chk(restart.discover() === DiscoverResult.Absent)
        chk(restart.denyCapturedLogout(successor), "the exact durable denial settles after restart")
        chk(!restart.denyCapturedLogout(captured), "no other incarnation can claim that denial")
        want(AdmissionError.NOT_ADMITTED) { restart.admit(A, 0) }
        chk(restart.admit(B, 0).createAllowed, "only the old storage namespace is blocked")
    }
    run {
        val dir = java.nio.file.Files.createTempDirectory("otpanda-logout-files-test").toFile()
        try {
            val r = Rig(); r.disposableFiles = dir; val c = r.core()
            r.localDevice = "device-a"; c.admit(A, 0); val scope = c.confirm(A, 0)
            val id = java.security.MessageDigest.getInstance("SHA-256")
                .digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray())
                .joinToString("") { "%02x".format(it) }
            c.bindSession(A, 0, id)
            val captured = c.captureLogoutBinding(A, scope.install, 0, "device-a")
            val db = java.io.File(scope.path)
            val members = listOf("", "-journal", "-wal", "-shm").map { java.io.File(scope.path + it) }
            members.forEach { it.writeText("synthetic old workspace") }
            var dirSyncs = 0
            val sync = DirSync { synced -> chk(synced == dir); dirSyncs++ }
            chk(!c.removeDeniedLogoutDatabase(captured, sync), "no deletion before a durable deny")
            chk(members.all { it.isFile })
            c.invalidate(A); c.admit(A, 0); c.bindSession(A, 0, id)
            val second = c.captureLogoutBinding(A, scope.install, 0, "device-a")
            chk(!c.denyCapturedLogout(captured))
            chk(!c.removeDeniedLogoutDatabase(captured, sync), "the same path can now identify a successor")
            chk(members.all { it.isFile })
            chk(c.denyCapturedLogout(second))
            val other = java.io.File(c.admit(B, 0).scope.path).apply { writeText("unrelated workspace") }
            val odd = members.last()
            chk(odd.delete() && odd.mkdir())
            want(AdmissionError.UNAVAILABLE) { r.core().removeDeniedLogoutDatabase(second, sync) }
            chk(db.isFile && other.isFile, "an ambiguous sidecar prevents any deletion")
            chk(odd.delete())
            val durable = r.core()
            want(AdmissionError.UNAVAILABLE) { durable.removeDeniedLogoutDatabase(second, DirSync { throw java.io.IOException("force failed") }) }
            chk(members.none { it.exists() }, "interrupted directory confirmation may leave files absent")
            chk(durable.removeDeniedLogoutDatabase(second, sync), "restart with missing files still confirms directory state")
            chk(dirSyncs == 1 && other.readText() == "unrelated workspace")
            val keyCalls = mutableListOf<String>()
            chk(!durable.removeDeniedLogoutStorage(captured, sync) { keyCalls.add(it) })
            chk(keyCalls.isEmpty(), "successor namespace must not be passed to key cleanup")
            want(AdmissionError.UNAVAILABLE) {
                durable.removeDeniedLogoutStorage(second, sync) { ns ->
                    keyCalls.add(ns); throw java.io.IOException("alias not yet gone")
                }
            }
            chk(r.core().removeDeniedLogoutStorage(second, sync) { keyCalls.add(it) })
            chk(keyCalls == listOf(scope.namespace, scope.namespace))
            var seedCalls = 0
            chk(!r.core().finishDeniedLogout(second, sync, { keyCalls.add(it) }, { seedCalls++; false }))
            chk(!r.docs.text!!.contains("logout-complete"))
            chk(r.core().finishDeniedLogout(second, sync, { keyCalls.add(it) }, { seedCalls++; true }))
            chk(r.docs.text!!.contains("logout-complete"))
            chk(r.core().finishDeniedLogout(second, sync, { error("already terminal") }, { error("already terminal") }))
            chk(seedCalls == 2)
            want(AdmissionError.OWNER_CONFLICT) { r.core().admit(A, 0) }
            chk(r.core().invalidate(B))
            want(AdmissionError.NOT_ADMITTED) { r.core().admit(A, 0) }
        } finally { dir.deleteRecursively() }
    }
    run {
        val dir = java.nio.file.Files.createTempDirectory("otpanda-logout-successor-test").toFile()
        try {
            fun session(device: String) = java.security.MessageDigest.getInstance("SHA-256")
                .digest("otpanda-session-id-v1\n$A\n$device".toByteArray()).joinToString("") { "%02x".format(it) }
            val r = Rig(); r.disposableFiles = dir; r.localDevice = "device-a"
            val c = r.core(); c.admit(A, 0); val old = c.confirm(A, 0); c.bindSession(A, 0, session("device-a"))
            val exact = c.captureLogoutBinding(A, old.install, 0, "device-a")
            val sync = DirSync { synced -> chk(synced == dir) }
            java.io.File(old.path).writeText("old test file")
            chk(c.denyCapturedLogout(exact))
            r.owners[A] = CustodyOwnerState(1, true); r.localDevice = "device-b"
            chk(!c.stageExplicitLogoutSuccessor(exact, 1, session("device-b")) { error("not terminal") })
            chk(c.finishDeniedLogout(exact, sync, { chk(it == old.namespace) }, { true }))
            chk(!java.io.File(old.path).exists())
            want(AdmissionError.NOT_ADMITTED) { r.core().admit(A, 1) }
            chk(!r.core().stageExplicitLogoutSuccessor(exact, 1, session("device-b")) { false })
            chk(!r.core().stageExplicitLogoutSuccessor(exact, 1, session("device-c")) { error("wrong registration") })
            chk(!r.core().stageExplicitLogoutSuccessor(exact.copy(incarnation = "Z".repeat(33)), 1, session("device-b")) { error("wrong incarnation") })
            chk(r.core().stageExplicitLogoutSuccessor(exact, 1, session("device-b")) { true })
            chk(r.core().discover() === DiscoverResult.Absent)
            val wasCanary = r.canary.id; r.canary.id = null
            want(AdmissionError.AMBIGUOUS) { r.core().admit(A, 1) }
            r.canary.id = wasCanary
            r.localDevice = "device-c"
            want(AdmissionError.SESSION_MISMATCH) { r.core().admit(A, 1) }
            r.localDevice = "device-b"
            val fresh = r.core().admit(A, 1)
            chk(fresh.createAllowed && fresh.scope.path != old.path && fresh.scope.namespace != old.namespace)
            chk(r.core().admit(A, 1).let { !it.createAllowed && it.scope == fresh.scope })
            chk(r.core().stageExplicitLogoutSuccessor(exact, 1, session("device-b")) { false }, "settled staging replay changes nothing")
            chk(r.core().confirm(A, 1) == fresh.scope)
            r.core().bindSession(A, 1, session("device-b"))
            val second = r.core().captureLogoutBinding(A, fresh.scope.install, 1, "device-b")
            val file = java.io.File(fresh.scope.path).apply { writeText("fresh test file") }
            chk(!r.core().removeDeniedLogoutDatabase(exact, sync) && file.exists())
            chk(r.core().denyCapturedLogout(second))
            chk(r.core().finishDeniedLogout(second, sync, { chk(it == fresh.scope.namespace) }, { true }))
            chk(!file.exists())
            r.owners[A] = CustodyOwnerState(2, true); r.localDevice = "device-c"
            chk(r.core().stageExplicitLogoutSuccessor(second, 2, session("device-c")) { true })
            val third = r.core().admit(A, 2)
            chk(third.createAllowed && third.scope.namespace !in setOf(old.namespace, fresh.scope.namespace))
            chk(r.docs.text!!.lines().count { it.startsWith("retired ") } == 2)
        } finally { dir.deleteRecursively() }
    }
    run {
        val dir = java.nio.file.Files.createTempDirectory("otpanda-logout-descriptor-test").toFile()
        try {
            val r = Rig(); r.disposableFiles = dir; r.localDevice = "device-a"
            val c = r.core(); c.admit(A, 0); val old = c.confirm(A, 0)
            val binding = java.security.MessageDigest.getInstance("SHA-256")
                .digest("otpanda-session-id-v1\n$A\ndevice-a".toByteArray()).joinToString("") { "%02x".format(it) }
            c.bindSession(A, 0, binding)
            val exact = c.captureLogoutBinding(A, old.install, 0, "device-a")
            chk(c.denyCapturedLogout(exact))
            val db = java.io.File(old.path).apply { writeText("old database fixture") }
            val wal = java.io.File(old.path + "-wal").apply { writeText("old WAL fixture") }
            val other = java.io.File(dir, "other.db").apply { writeText("separate fixture") }
            val proc = java.io.File("/proc/self/fd")
            chk(!noOpenWorkspaceDescriptors(db, java.io.File(dir, "invalid-inventory").toPath()))
            if (proc.isDirectory) {
                java.io.FileInputStream(other).use { chk(noOpenWorkspaceDescriptors(db)) }
                java.io.FileInputStream(wal).use {
                    chk(!noOpenWorkspaceDescriptors(db))
                    chk(!c.finishDeniedLogout(exact, DirSync {}, { error("wrapping key touched with an open WAL") },
                        verifyWriterClosed = { f -> noOpenWorkspaceDescriptors(f) }, removeAndVerifySeeds = { error("seeds touched with an open WAL") }))
                    chk(db.isFile && wal.isFile)
                }
                java.io.FileInputStream(wal).use {
                    chk(wal.delete())
                    chk(!noOpenWorkspaceDescriptors(db)) // the kernel still reports the deleted open WAL
                }
                chk(c.finishDeniedLogout(exact, DirSync {}, {}, verifyWriterClosed = { noOpenWorkspaceDescriptors(it) }) { true })
                chk(!db.exists() && other.isFile)
            }
        } finally { dir.deleteRecursively() }
    }
    println("PASS workspace admission core and channel tests (JVM fakes; not device file-system evidence)")
}
