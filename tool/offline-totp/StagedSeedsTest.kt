package org.otpanda.totp

import java.io.File

// Logic tests (in-process) and SIGKILL tests (child JVM process, real fsync'd files) for StagedSeedVault. Fakes: file keyring and file doc store.
// NOT Android Keystore, AtomicFile, device lock, uninstall or backup evidence.
private fun chk(c: Boolean, m: String = "check failed") { if (!c) throw IllegalStateException(m) }
private fun err(w: () -> Any?): StagedError? = try { w(); null } catch (e: StagedFailure) { e.error }
private fun want(e: StagedError, m: String = "", w: () -> Any?) { val g = err(w); chk(g == e, "$m expected $e got $g") }
private val SC = StagedScope("owner-a", "install-1", 0)
private fun want2(err: CustodyError, f: () -> Unit) { try { f() } catch (e: CustodyFailure) { chk(e.error == err, "wrong custody error ${e.error}"); return }; error("expected $err") }
private fun item(tag: String, alg: TotpCalculator.Algorithm = TotpCalculator.Algorithm.SHA1) = StagedItemIn(seedBytes(tag), alg, 6, 30)

private class Env(val root: File = java.nio.file.Files.createTempDirectory("staged").toFile()) {
    val ring = FileKeyring(File(root, "keys")); val docs = FileDocStore(File(root, "docs"))
    val adm = FakeAdmission(); val pins = FakePins()
    fun vault() = StagedSeedVault(ring, docs, adm, pins)
    val v = vault()
    fun docFile(o: String = "owner-a", i: String = "install-1") = File(File(root, "docs"), stagedDocKey(o, i) + ".doc")
    fun staged(tag: String = "A", id: String = "A"): AuthToken { val a = v.authority("owner-a", "install-1")!!; v.stage(SC, id, "n-$id", DIG, listOf(item(tag)), a); return a }
    fun readSeed(vv: StagedSeedVault, a: AuthToken, id: String = "A"): String {
        val m = vv.list("owner-a", "install-1").first { it.stagingId == id }
        return vv.withSeeds(SC, id, m.revision, a) { _, p -> String(p[0].seed) }
    }
}

private fun inProcess() {
    // 1. stage, list, read back; no plaintext seed in any file; seeds zeroed after the callback
    run {
        val e = Env(); val a = e.staged()
        val l = e.v.list("owner-a", "install-1"); chk(l.size == 1 && l[0].state == StagedState.STAGED && l[0].revision == 0L && l[0].itemCount == 1)
        var kept: ByteArray? = null
        e.v.withSeeds(SC, "A", 0, a) { _, p -> kept = p[0].seed; chk(String(p[0].seed) == String(seedBytes("A"))) }
        chk(kept!!.all { it == 0.toByte() }, "zeroed after use")
        for (f in e.root.walkTopDown().filter { it.isFile }) chk(!String(f.readBytes(), Charsets.ISO_8859_1).contains("SEED-A"), "plaintext in ${f.name}")
        chk(e.v.held("owner-a", "install-1") == HeldSummary(StagedLife.ACTIVE, 1, 1))
        want(StagedError.CONFLICT) { e.v.stage(SC, "A", "n", DIG, listOf(item("A")), a) }
        want(StagedError.INVALID_INPUT) { e.v.stage(SC, "Z", "n", "zz", listOf(item("A")), a) }
        want(StagedError.INVALID_INPUT) { e.v.stage(SC, "Z", "n", DIG, listOf(StagedItemIn(ByteArray(3), TotpCalculator.Algorithm.SHA1, 6, 30)), a) }
        chk(e.v.list("owner-a", "install-1").size == 1)
    }
    // 2. CAS and legal edges; scope and epoch bind the batch
    run {
        val e = Env(); val a = e.staged()
        want(StagedError.CONFLICT) { e.v.transition(SC, "A", 5, StagedState.SENDING, a) }
        want(StagedError.CONFLICT) { e.v.transition(SC, "A", 0, StagedState.SAVED, a, entryIds = listOf("s")) }
        var m = e.v.transition(SC, "A", 0, StagedState.SENDING, a)
        want(StagedError.CONFLICT, "stale revision") { e.v.transition(SC, "A", 0, StagedState.UNKNOWN, a) }
        m = e.v.transition(SC, "A", m.revision, StagedState.UNKNOWN, a)
        want(StagedError.NOT_FOUND) { e.v.transition(StagedScope("owner-a", "install-1", 1), "A", m.revision, StagedState.ABORTED, a) }
        want(StagedError.INVALID_INPUT) { e.v.transition(SC, "A", m.revision, StagedState.SAVED, a, entryIds = listOf("s1", "s2")) }
        m = e.v.transition(SC, "A", m.revision, StagedState.ABORTED, a)
        m = e.v.transition(SC, "A", m.revision, StagedState.STAGED, a, newNonce = "fresh")
        chk(m.nonce == "fresh" && m.state == StagedState.STAGED)
        want(StagedError.NOT_CURRENT, "other owner token") { e.v.transition(StagedScope("owner-b", "install-1", 0), "A", m.revision, StagedState.SENDING, a) }
    }
    // 3. capture fences every old token and denies every operation; nothing is written by a denied call
    run {
        val e = Env(); val a = e.staged()
        val c = e.v.capture("owner-a", "install-1")
        chk(c.unsynced == 1 && e.v.capture("owner-a", "install-1") == c, "idempotent capture")
        val before = e.docFile().readText()
        want(StagedError.NOT_CURRENT) { e.v.stage(SC, "B", "n", DIG, listOf(item("B")), a) }
        want(StagedError.NOT_CURRENT) { e.v.transition(SC, "A", 0, StagedState.SENDING, a) }
        want(StagedError.NOT_CURRENT) { e.v.withSeeds(SC, "A", 0, a) { _, _ -> 1 } }
        want(StagedError.NOT_CURRENT) { e.v.remove(SC, "A", 0, a) }
        want(StagedError.NOT_CURRENT) { e.v.handoff(SC, "A", 0, a) { _, _, _, _ -> true } }
        chk(e.v.authority("owner-a", "install-1") == null && e.v.held("owner-a", "install-1")!!.life == StagedLife.CAPTURED)
        chk(e.docFile().readText() == before, "denied calls wrote nothing")
        // cancel: new generation; the pre-capture token stays dead
        e.v.cancel(c)
        want(StagedError.NOT_CURRENT, "old token after cancel") { e.v.withSeeds(SC, "A", 0, a) { _, _ -> 1 } }
        val a2 = e.v.authority("owner-a", "install-1")!!; chk(e.readSeed(e.v, a2) == String(seedBytes("A")))
        want(StagedError.NOT_CURRENT, "cancelled capture reused") { e.v.commitKeep(c, "intent-1") }
        want(StagedError.NOT_CURRENT) { e.v.commitDiscard(c, "intent-1") }
        // a new batch staged after cancel means a fresh capture shows the new count
        e.v.stage(SC, "B", "n2", DIG, listOf(item("B")), a2)
        chk(e.v.capture("owner-a", "install-1").unsynced == 2)
    }
    // 4. keep: sealed, denied, same owner+install only; survives restart; different account never sees or deletes it
    run {
        val e = Env(); e.staged(); val c = e.v.capture("owner-a", "install-1"); e.v.commitKeep(c, "intent-1")
        chk(e.v.logoutOwed("owner-a", "install-1") == "intent-1")
        chk(e.v.authority("owner-a", "install-1") == null && e.v.held("owner-a", "install-1")!!.life == StagedLife.KEPT)
        val restarted = e.vault()
        chk(restarted.authority("owner-a", "install-1") == null)
        chk(restarted.list("owner-b", "install-1").isEmpty() && restarted.list("owner-a", "install-2").isEmpty())
        val b = restarted.authority("owner-b", "install-1")!!
        restarted.stage(StagedScope("owner-b", "install-1", 0), "B1", "nb", DIG, listOf(item("OTHER")), b)
        restarted.capture("owner-b", "install-1").also { restarted.commitDiscard(it, "intent-b") } // another account's discard
        chk(restarted.held("owner-a", "install-1")!!.life == StagedLife.KEPT && restarted.list("owner-a", "install-1").size == 1, "other account's discard left kept record")
        chk(e.ring.aliases().size == 1, "only the kept owner's key remains")
        want(StagedError.NOT_CURRENT) { restarted.transition(SC, "A", 0, StagedState.SENDING, AuthToken(SC, 1)) }
        // same owner and install reopens: key untouched, seed readable, new generation, old tokens dead
        chk(restarted.logoutOwed("owner-a", "install-1") == "intent-1", "owed intent survives restart")
        // the same verified owner may reopen while the OLD session's revocation is still owed; the owed intent is left exactly as recorded
        val a2 = restarted.reopen("owner-a", "install-1")!!
        chk(restarted.logoutOwed("owner-a", "install-1") == "intent-1" && restarted.held("owner-a", "install-1")!!.life == StagedLife.ACTIVE)
        chk(!restarted.confirmLogout("owner-a", "install-1", "other") && restarted.logoutOwed("owner-a", "install-1") == "intent-1")
        chk(e.readSeed(restarted, a2) == String(seedBytes("A")))
        want(StagedError.NOT_CURRENT) { restarted.withSeeds(SC, "A", 0, AuthToken(a2.scope, a2.generation - 1)) { _, _ -> 1 } }
        chk(restarted.held("owner-a", "install-1")!!.life == StagedLife.ACTIVE)
        chk(restarted.confirmLogout("owner-a", "install-1", "intent-1") && restarted.logoutOwed("owner-a", "install-1") == null && restarted.held("owner-a", "install-1")!!.life == StagedLife.ACTIVE)
        chk(e.readSeed(restarted, restarted.authority("owner-a", "install-1")!!) == String(seedBytes("A")), "confirming the old revocation does not touch retained data")
    }
    // 5. discard: deny + logout intent in one write, then key, then ciphertext; failures keep it denied and retryable; nothing recoverable afterwards
    run {
        val e = Env(); e.staged(); val c = e.v.capture("owner-a", "install-1")
        e.ring.deleteDown = true
        chk(!e.v.commitDiscard(c, "intent-1").cleanupComplete)
        chk(e.v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDING && e.v.authority("owner-a", "install-1") == null && e.docFile().exists() && e.v.logoutOwed("owner-a", "install-1") == "intent-1")
        chk(e.vault().recover() == 0 && e.v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDING, "recover cannot finish while key delete fails")
        want(StagedError.CONFLICT) { e.v.confirmLogout("owner-a", "install-1", "intent-1") }
        e.ring.deleteDown = false
        chk(e.vault().reopen("owner-a", "install-1") == null, "discarding is finished, never reopened")
        chk(e.ring.aliases().isEmpty() && e.v.held("owner-a", "install-1") == HeldSummary(StagedLife.DISCARDED, 0, 0))
        chk(!String(e.docFile().readBytes(), Charsets.ISO_8859_1).contains("item "), "no ciphertext left")
        chk(e.v.list("owner-a", "install-1").isEmpty() && e.v.logoutOwed("owner-a", "install-1") == "intent-1")
        chk(!e.v.confirmLogout("owner-a", "install-1", "wrong") && e.v.confirmLogout("owner-a", "install-1", "intent-1") && !e.docFile().exists())
        // doc write failing after the key is gone: no seed can be decrypted; a restart finishes the clear
        val f = Env(); f.staged()
        val fv = StagedSeedVault(f.ring, f.docs, FakeAdmission(), FakePins()) { p -> if (p == "discard.afterKeyDelete") f.docs.writeDown = true }
        chk(!fv.commitDiscard(fv.capture("owner-a", "install-1"), "intent-1").cleanupComplete && f.ring.aliases().isEmpty() && f.v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDING)
        f.docs.writeDown = false; chk(f.vault().recover() == 1 && f.v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDED)
        // after the logout is confirmed a new staging starts a fresh record with a fresh wrapping key
        val g = Env(); g.staged(); g.v.commitDiscard(g.v.capture("owner-a", "install-1"), "intent-1")
        chk(g.v.authority("owner-a", "install-1") != null, "a new admitted session starts fresh even while the old revocation is owed")
        g.staged("N", "N"); chk(g.ring.aliases().size == 1 && g.v.list("owner-a", "install-1").map { it.stagingId } == listOf("N") && g.v.logoutOwed("owner-a", "install-1") == "intent-1")
        // a second sign-out while the first revocation is still owed QUEUES its intent; neither overwrites or blocks the other
        g.v.commitKeep(g.v.capture("owner-a", "install-1"), "intent-2")
        chk(g.v.owedIntents("owner-a", "install-1") == listOf("intent-1", "intent-2") && g.v.held("owner-a", "install-1")!!.life == StagedLife.KEPT)
        chk(g.vault().owedIntents("owner-a", "install-1") == listOf("intent-1", "intent-2"), "queue survives restart")
        g.v.reopen("owner-a", "install-1")!!
        chk(g.v.confirmLogout("owner-a", "install-1", "intent-2") && g.v.owedIntents("owner-a", "install-1") == listOf("intent-1") && !g.v.confirmLogout("owner-a", "install-1", "intent-2"))
        g.v.cancel(g.v.capture("owner-a", "install-1"))
        chk(g.v.confirmLogout("owner-a", "install-1", "intent-1") && g.v.owedIntents("owner-a", "install-1").isEmpty() && g.v.held("owner-a", "install-1")!!.life == StagedLife.ACTIVE && g.v.list("owner-a", "install-1").size == 1)
        // a discarded record carries a queue and is removed only when the LAST intent is confirmed
        val q = Env(); q.staged(); q.v.commitDiscard(q.v.capture("owner-a", "install-1"), "intent-1")
        chk(q.v.authority("owner-a", "install-1") != null); q.v.commitDiscard(q.v.capture("owner-a", "install-1"), "intent-2")
        chk(q.v.owedIntents("owner-a", "install-1") == listOf("intent-1", "intent-2") && q.docFile().exists())
        chk(q.v.confirmLogout("owner-a", "install-1", "intent-1") && q.docFile().exists() && q.v.confirmLogout("owner-a", "install-1", "intent-2") && !q.docFile().exists())
        // a sign-out with nothing staged still records the owed intent durably
        val h = Env(); val c0 = h.v.capture("owner-a", "install-1"); chk(c0.unsynced == 0)
        h.v.commitDiscard(c0, "intent-0"); chk(h.vault().logoutOwed("owner-a", "install-1") == "intent-0")
    }
    // 5b. one write: a refused or failed commit leaves the record CAPTURED with no disposition and no owed intent
    run {
        val e = Env(); e.staged(); val c = e.v.capture("owner-a", "install-1")
        want(StagedError.INVALID_INPUT) { e.v.commitKeep(c, "bad intent!") }
        want(StagedError.INVALID_INPUT) { e.v.commitDiscard(c, "") }
        e.docs.writeDown = true
        want(StagedError.UNAVAILABLE) { e.v.commitKeep(c, "intent-1") }
        want(StagedError.UNAVAILABLE) { e.v.commitDiscard(c, "intent-1") }
        e.docs.writeDown = false
        chk(e.v.held("owner-a", "install-1")!!.life == StagedLife.CAPTURED && e.v.logoutOwed("owner-a", "install-1") == null && e.ring.aliases().size == 1, "nothing half-committed, key untouched")
        e.v.commitKeep(c, "intent-1"); chk(e.v.held("owner-a", "install-1")!!.life == StagedLife.KEPT && e.v.logoutOwed("owner-a", "install-1") == "intent-1")
    }
    // 6. tamper and key loss are reported, never guessed around
    run {
        val e = Env(); val a = e.staged(); e.staged("B", "B")
        val text = e.docFile().readText().split('\n').toMutableList()
        val ai = text.indexOfFirst { it.startsWith("item ") && it.split(' ')[1] == java.util.Base64.getUrlEncoder().withoutPadding().encodeToString("A".toByteArray()) }
        val bi = text.indexOfFirst { it.startsWith("item ") && it.split(' ')[1] == java.util.Base64.getUrlEncoder().withoutPadding().encodeToString("B".toByteArray()) }
        val pa = text[ai].split(' ').toMutableList(); val pb = text[bi].split(' ').toMutableList()
        val ctA = pa[6]; pa[6] = pb[6]; pb[6] = ctA; text[ai] = pa.joinToString(" "); text[bi] = pb.joinToString(" ")
        e.docFile().writeText(text.joinToString("\n"))
        want(StagedError.TAMPER, "swapped ciphertext") { e.readSeed(e.vault(), a, "A") }
        val f = Env(); val a2 = f.staged(); f.ring.aliases().forEach { f.ring.deleteKey(it) }
        want(StagedError.TAMPER, "key gone") { f.readSeed(f.vault(), a2) }
        val g = Env(); val a3 = g.staged(); g.ring.locked = true
        want(StagedError.LOCKED) { g.readSeed(g.vault(), a3) }
        // a non-canonical or corrupted record is unreadable, not empty
        val h = Env(); h.staged(); h.docFile().writeText(h.docFile().readText() + "x")
        want(StagedError.UNAVAILABLE) { h.vault().list("owner-a", "install-1") }
        want(StagedError.UNAVAILABLE) { h.vault().authority("owner-a", "install-1") }
        h.ring.ensureKey("otpanda.staged.v1." + "0".repeat(64))
        want(StagedError.UNAVAILABLE) { h.vault().recover() }
        chk(h.ring.aliases().size == 2, "recover deleted nothing while a record was unreadable")
    }
    // 7. handoff into custody: only SAVED with a verified receipt; sink must confirm; retry is safe
    run {
        val e = Env(); var a = e.staged()
        var calls = 0; var seen = ""
        val ok = CustodySink { sc, sid, ids, items -> calls++; seen = ids.joinToString() + String(items[0].seed); true }
        want(StagedError.CONFLICT) { e.v.handoff(SC, "A", 9, a, ok) }
        chk(!e.v.handoff(SC, "A", 0, a, ok) && calls == 0, "unsent never handed off")
        var m = e.v.transition(SC, "A", 0, StagedState.SENDING, a)
        m = e.v.transition(SC, "A", m.revision, StagedState.SAVED, a, entryIds = listOf("srv-1"), receiptVerified = false)
        chk(!e.v.handoff(SC, "A", m.revision, a, ok) && calls == 0, "unverified receipt keeps the seed")
        m = e.v.transition(SC, "A", m.revision, StagedState.SAVED, a, receiptVerified = true)
        chk(!e.v.handoff(SC, "A", m.revision, a) { _, _, _, _ -> false } && e.v.list("owner-a", "install-1").size == 1, "sink refusal keeps the seed")
        var threw = false; try { e.v.handoff(SC, "A", m.revision, a) { _, _, _, _ -> error("boom") } } catch (_: IllegalStateException) { threw = true }; chk(threw)
        chk(e.v.list("owner-a", "install-1").size == 1, "sink failure keeps the seed")
        chk(e.v.handoff(SC, "A", m.revision, a, ok) && calls == 1 && seen == "srv-1" + String(seedBytes("A")))
        chk(e.v.list("owner-a", "install-1").isEmpty())
    }
    // 8. unreadable or unwritable store: no partial state, fail closed
    run {
        val e = Env(); val a = e.staged(); val doc = e.docFile().readText()
        e.docs.writeDown = true
        want(StagedError.UNAVAILABLE) { e.v.stage(SC, "B", "n", DIG, listOf(item("B")), a) }
        want(StagedError.UNAVAILABLE) { e.v.transition(SC, "A", 0, StagedState.SENDING, a) }
        e.docs.writeDown = false; chk(e.docFile().readText() == doc, "failed writes left the record unchanged")
        chk(e.v.list("owner-a", "install-1").size == 1)
        e.docs.readDown = true; want(StagedError.UNAVAILABLE) { e.v.list("owner-a", "install-1") }
    }
    // 9. native admission binds every authority, mutation, capture and reopen; a lost admission writes nothing
    run {
        val e = Env(); val a = e.staged(); val before = e.docFile().readText()
        e.adm.current = false
        chk(e.v.authority("owner-a", "install-1") == null)
        want(StagedError.NOT_CURRENT) { e.v.stage(SC, "B", "n", DIG, listOf(item("B")), a) }
        want(StagedError.NOT_CURRENT) { e.v.withSeeds(SC, "A", 0, a) { _, _ -> 1 } }
        want(StagedError.NOT_CURRENT) { e.v.capture("owner-a", "install-1") }
        want(StagedError.NOT_CURRENT) { e.v.reopen("owner-a", "install-1") }
        chk(e.docFile().readText() == before, "nothing written without admission")
        e.adm.current = true; chk(e.readSeed(e.v, a) == String(seedBytes("A")))
    }
    // 10. the logout intent must already be pinned in the session journal; a refused commit changes nothing
    run {
        val e = Env(); e.staged(); val c = e.v.capture("owner-a", "install-1"); e.pins.all = false
        val before = e.docFile().readText()
        want(StagedError.INTENT_NOT_PINNED) { e.v.commitKeep(c, "intent-1") }
        want(StagedError.INTENT_NOT_PINNED) { e.v.commitDiscard(c, "intent-1") }
        chk(e.docFile().readText() == before && e.ring.aliases().size == 1)
        e.pins.pinned.add("intent-1"); e.v.commitKeep(c, "intent-1"); chk(e.v.logoutOwed("owner-a", "install-1") == "intent-1")
    }
    // 11. recovery with interrupted-replace file states: a backup-only record is still a record (its key is never swept); an ambiguous listing aborts the sweep
    run {
        val e = Env(); e.staged(); val bak = File(e.docFile().path + ".bak"); chk(e.docFile().renameTo(bak))
        chk(e.vault().recover() == 0 && e.ring.aliases().size == 1, "backup-only record kept its key")
        chk(e.vault().list("owner-a", "install-1").size == 1 && e.docFile().exists(), "read recovered the backup")
        val f = Env(); f.staged(); val orphan = "otpanda.staged.v1." + "1".repeat(64); f.ring.ensureKey(orphan); f.docs.ghosts.add("2".repeat(64))
        want(StagedError.UNAVAILABLE, "listed but unreadable key") { f.vault().recover() }
        chk(f.ring.aliases().size == 2, "ambiguity: nothing swept")
        f.docs.ghosts.clear(); f.vault().recover(); chk(f.ring.aliases().size == 1 && orphan !in f.ring.aliases(), "unreferenced key swept once unambiguous")
    }
    // 12. receipt handoff into the REAL NativeSeedCustodyCore through durable import-receipt markers (JVM fakes underneath, not Keystore)
    run {
        fun saved(e: Env, tags: List<String>, ids: List<String>): Triple<AuthToken, StagedMeta, StagedSeedVault> {
            val a = e.v.authority("owner-a", "install-1")!!
            e.v.stage(SC, "A", "n-A", DIG, tags.map { item(it) }, a)
            var m = e.v.transition(SC, "A", 0, StagedState.SENDING, a)
            m = e.v.transition(SC, "A", m.revision, StagedState.SAVED, a, entryIds = ids, receiptVerified = true)
            return Triple(a, m, e.v)
        }
        val alg = TotpCalculator.Algorithm.SHA1
        // a) two-item batch: markers and records land, then the staged copy goes
        val vault = MemVault(); val ostore = MemOwnerStore(); val core = NativeSeedCustodyCore(vault, ostore)
        val e = Env(); val (a, m, v) = saved(e, listOf("A", "B"), listOf("srv-1", "srv-2"))
        val sink = NativeCustodySink(core, "rcpt-1", listOf(7L, 8L), 0L)
        chk(v.handoff(SC, "A", m.revision, a, sink) && v.list("owner-a", "install-1").isEmpty() && vault.keys.size == 2)
        chk(core.readCatalog("owner-a").entries.map { "${it.entry}:${it.version}" }.sorted() == listOf("srv-1:7", "srv-2:8"))
        chk(ostore.docs.values.single().lines().count { it.startsWith("rcpt ") } == 2 && !ostore.docs.values.single().contains("SEED"), "two markers, no seed material in metadata")
        // b) retry after the staged copy would still exist (crash after sink): markers confirm the SAME seed, nothing re-imported
        val e2 = Env(); val (a2, m2, v2) = saved(e2, listOf("A", "B"), listOf("srv-1", "srv-2"))
        val keysBefore = vault.keys.toMap()
        chk(v2.handoff(SC, "A", m2.revision, a2, sink) && vault.keys.keys == keysBefore.keys && vault.keys.all { (k, x) -> keysBefore[k] === x }, "confirmed, not replaced")
        // c) the same ids with a DIFFERENT seed: exact check fails, staging kept, custody untouched
        val e3 = Env(); val (a3, m3, v3) = saved(e3, listOf("A", "X"), listOf("srv-1", "srv-2"))
        chk(!v3.handoff(SC, "A", m3.revision, a3, sink) && v3.list("owner-a", "install-1").size == 1 && vault.keys.all { (k, x) -> keysBefore[k] === x }, "different seed is unknown")
        // d) a different receipt id for the same scope is unknown
        val e4 = Env(); val (a4, m4, v4) = saved(e4, listOf("A", "B"), listOf("srv-1", "srv-2"))
        chk(!v4.handoff(SC, "A", m4.revision, a4, NativeCustodySink(core, "rcpt-2", listOf(7L, 8L), 0L)) && v4.list("owner-a", "install-1").size == 1)
        // e) a record with NO marker (e.g. provisioned some other way) is unknown even with equal seed, and nothing is replaced
        val core2 = NativeSeedCustodyCore(MemVault(), MemOwnerStore())
        core2.provision("owner-a", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0)
        val e5 = Env(); val (a5, m5, v5) = saved(e5, listOf("A"), listOf("srv-1"))
        chk(!v5.handoff(SC, "A", m5.revision, a5, NativeCustodySink(core2, "rcpt-1", listOf(7L), 0L)) && v5.list("owner-a", "install-1").size == 1, "markerless record is unknown")
        // f) partial batch: item 0 already imported with its marker, item 1 missing: pass 1 verifies item 0, pass 2 completes item 1, then staging is removed
        val vf = MemVault(); val cf = NativeSeedCustodyCore(vf, MemOwnerStore())
        chk(cf.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0) == NativeSeedCustodyCore.ReceiptState.CREATED)
        val e6 = Env(); val (a6, m6, v6) = saved(e6, listOf("A", "B"), listOf("srv-1", "srv-2"))
        chk(v6.handoff(SC, "A", m6.revision, a6, NativeCustodySink(cf, "rcpt-1", listOf(7L, 8L), 0L)) && vf.keys.size == 2 && v6.list("owner-a", "install-1").isEmpty())
        // g) partial batch whose existing item 0 is WRONG: nothing is created for item 1 (verification precedes any write)
        val vg = MemVault(); val cg = NativeSeedCustodyCore(vg, MemOwnerStore())
        cg.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("Z"), 0)
        val e7 = Env(); val (a7, m7, v7) = saved(e7, listOf("A", "B"), listOf("srv-1", "srv-2"))
        chk(!v7.handoff(SC, "A", m7.revision, a7, NativeCustodySink(cg, "rcpt-1", listOf(7L, 8L), 0L)) && vg.keys.size == 1 && v7.list("owner-a", "install-1").size == 1, "no write after a failed verification pass")
        // h) a retired (deleted) record: marker is gone with it, a re-import is refused by the version floor, staging kept
        val vh = MemVault(); val ch = NativeSeedCustodyCore(vh, MemOwnerStore())
        ch.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0); ch.delete("owner-a", "srv-1", 7)
        val e8 = Env(); val (a8, m8, v8) = saved(e8, listOf("A"), listOf("srv-1"))
        chk(!v8.handoff(SC, "A", m8.revision, a8, NativeCustodySink(ch, "rcpt-1", listOf(7L), 0L)) && v8.list("owner-a", "install-1").size == 1 && vh.keys.isEmpty())
        // i) the metadata write fails after the vault key was created: key removed, no marker; the retry then succeeds
        val vi = MemVault(); var failWrite = true
        val si = object : OwnerStateStore { val d = HashMap<String, String>(); override fun read(key: String) = d[key]; override fun keys() = d.keys.toSet()
            override fun write(key: String, text: String) { if (failWrite) throw java.io.IOException("x"); d[key] = text } }
        val ci = NativeSeedCustodyCore(vi, si)
        want2(CustodyError.METADATA_UNAVAILABLE) { ci.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0) }
        chk(vi.keys.isEmpty() && si.d.isEmpty()); failWrite = false
        chk(ci.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0) == NativeSeedCustodyCore.ReceiptState.CREATED)
        // j) an orphan key left by a crash between key import and the metadata write is replaced by the retry (alias is deterministic)
        val vj = MemVault(); val cj = NativeSeedCustodyCore(vj, MemOwnerStore())
        vj.importSeed(custodyAlias("owner-a", "srv-1", 7, alg, 6, 30, 0), seedBytes("Q"), alg)
        chk(cj.importReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0) == NativeSeedCustodyCore.ReceiptState.CREATED && vj.keys.size == 1)
        chk(cj.checkReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("A"), 0) == NativeSeedCustodyCore.ReceiptState.CONFIRMED)
        chk(cj.checkReceipt("owner-a", "install-1", "A", 0, "rcpt-1", "srv-1", 7, alg, 6, 30, seedBytes("Q"), 0) == NativeSeedCustodyCore.ReceiptState.MISMATCH)
    }
    println("PASS in-process logic (fake keyring/doc store, not Keystore)")
}

private fun runChild(root: File, point: String): String {
    val javaBin = ProcessHandle.current().info().command().get()
    val cp = System.getProperty("java.class.path")
    val p = ProcessBuilder(javaBin, "-cp", cp, "org.otpanda.totp.StagedChildKt", root.path, point).redirectErrorStream(true).start()
    val ex = java.util.concurrent.Executors.newSingleThreadExecutor(); val out = ex.submit<String> { p.inputStream.bufferedReader().readLine() ?: "EOF" }
    val line = try { out.get(30, java.util.concurrent.TimeUnit.SECONDS) } catch (e: Exception) { p.destroyForcibly(); throw IllegalStateException("child timeout at $point") }
    ex.shutdownNow()
    chk(line == "READY", "child at $point said $line")
    p.destroyForcibly().waitFor() // SIGKILL on Linux: no shutdown hook, no finally
    return line
}

private fun killTests() {
    fun after(point: String, check: (StagedSeedVault, Env) -> Unit) {
        val e = Env(); runChild(e.root, point)
        val v = e.vault(); check(v, e)
        println("PASS SIGKILL at $point")
    }
    fun seedOf(v: StagedSeedVault, a: AuthToken, id: String, tag: String) { val m = v.list("owner-a", "install-1").first { it.stagingId == id }; chk(v.withSeeds(SC, id, m.revision, a) { _, p -> String(p[0].seed) } == String(seedBytes(tag)), "seed $id") }
    after("stage.afterKey") { v, e ->
        chk(v.list("owner-a", "install-1").map { it.stagingId } == listOf("A"), "batch B never became visible")
        val a = v.authority("owner-a", "install-1")!!; seedOf(v, a, "A", "A")
        chk(e.ring.aliases().size == 1, "stage reuses the record's key, no orphan")
    }
    after("doc.afterTemp") { v, e ->
        chk(v.list("owner-a", "install-1").map { it.stagingId } == listOf("A"), "interrupted replace kept the previous record")
        chk(File(File(e.root, "docs"), stagedDocKey("owner-a", "install-1") + ".tmp").exists(), "stray temp present")
        val a = v.authority("owner-a", "install-1")!!; seedOf(v, a, "A", "A")
        v.stage(SC, "B", "n2", DIG, listOf(item("B")), a); seedOf(v, a, "B", "B") // a later write works over the stray temp
    }
    after("stage.afterDoc") { v, _ -> val a = v.authority("owner-a", "install-1")!!; chk(v.list("owner-a", "install-1").size == 2); seedOf(v, a, "A", "A"); seedOf(v, a, "B", "B") }
    after("capture.afterDoc") { v, _ ->
        chk(v.logoutOwed("owner-a", "install-1") == null)
        chk(v.held("owner-a", "install-1")!!.life == StagedLife.CAPTURED && v.authority("owner-a", "install-1") == null)
        want(StagedError.NOT_CURRENT) { v.stage(SC, "C", "n", DIG, listOf(item("C")), AuthToken(SC, 1)) }
        val c = v.capture("owner-a", "install-1"); chk(c.unsynced == 1)
        val a = v.reopen("owner-a", "install-1")!!; seedOf(v, a, "A", "A") // no choice was made: the same owner gets everything back
    }
    after("keep.afterDoc") { v, _ ->
        chk(v.held("owner-a", "install-1")!!.life == StagedLife.KEPT && v.authority("owner-a", "install-1") == null)
        chk(v.logoutOwed("owner-a", "install-1") == "intent-1", "disposition and owed intent landed together")
        chk(v.list("owner-b", "install-1").isEmpty())
        seedOf(v, v.reopen("owner-a", "install-1")!!, "A", "A") // reopen is allowed while the old revocation is owed
        chk(v.logoutOwed("owner-a", "install-1") == "intent-1" && v.confirmLogout("owner-a", "install-1", "intent-1") && v.logoutOwed("owner-a", "install-1") == null)
    }
    after("reopen.afterDoc") { v, _ ->
        chk(v.logoutOwed("owner-a", "install-1") == null); val a = v.authority("owner-a", "install-1")!!; seedOf(v, a, "A", "A"); chk(v.held("owner-a", "install-1")!!.life == StagedLife.ACTIVE) }
    after("discard.afterDeny") { v, e ->
        chk(v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDING && v.authority("owner-a", "install-1") == null)
        chk(e.ring.aliases().size == 1, "key still present at this point, but every opener is denied")
        chk(v.logoutOwed("owner-a", "install-1") == "intent-1", "owed intent recorded with the denial")
        chk(v.recover() == 1 && e.ring.aliases().isEmpty() && v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDED, "restart finishes the discard")
        chk(v.logoutOwed("owner-a", "install-1") == "intent-1" && v.confirmLogout("owner-a", "install-1", "intent-1") && !e.docFile().exists())
    }
    after("discard.afterKeyDelete") { v, e ->
        chk(e.ring.aliases().isEmpty() && e.docFile().exists(), "key gone, record still listed")
        chk(v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDING && v.logoutOwed("owner-a", "install-1") == "intent-1")
        chk(v.recover() == 1 && v.held("owner-a", "install-1")!!.life == StagedLife.DISCARDED)
        chk(v.list("owner-a", "install-1").isEmpty() && !String(e.docFile().readBytes(), Charsets.ISO_8859_1).contains("item "))
    }
    after("handoff.afterSink") { v, e ->
        val a = v.authority("owner-a", "install-1")!!
        val m = v.list("owner-a", "install-1").single(); chk(m.state == StagedState.SAVED && m.entryIds == listOf("srv-1"))
        var calls = 0
        chk(v.handoff(SC, "A", m.revision, a) { _, _, _, items -> calls++; chk(String(items[0].seed) == String(seedBytes("A"))); true } && calls == 1, "retry reruns the idempotent sink")
        chk(v.list("owner-a", "install-1").isEmpty())
    }
}

fun main() {
    inProcess()
    killTests()
    println("PASS staged-seed vault: logic and SIGKILL tests (JVM fakes; Keystore, device lifecycle and backup/uninstall behavior UNVERIFIED)")
}
