package org.otpanda.totp

import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec

// JVM logic tests for the exact custody retirement (capture/resume/readback/retained receipt) against in-memory fakes. NOT Keystore, hardware, uninstall or power-loss evidence. Synthetic seeds only.
private class RVault : KeyVault {
    val keys = HashMap<String, SecretKeySpec>()
    var deleteIgnored = false      // delete returns normally but the key stays (a lying vault)
    var deleteThrows = false
    var containsDown = false
    var deletes = 0; var contains = 0
    override fun containsAlias(alias: String): Boolean { contains++; if (containsDown) throw VaultException(VaultException.Kind.UNAVAILABLE, "c"); return alias in keys }
    override fun aliases(): Set<String> = keys.keys.toSet()
    override fun importSeed(alias: String, seed: ByteArray, algorithm: TotpCalculator.Algorithm): ProtectionReport { keys[alias] = SecretKeySpec(seed.copyOf(), algorithm.jcaName); return ProtectionReport(true, "secure_hardware") }
    override fun key(alias: String): SecretKey? = keys[alias]
    override fun delete(alias: String) { deletes++; if (deleteThrows) throw VaultException(VaultException.Kind.UNAVAILABLE, "d"); if (!deleteIgnored) keys.remove(alias) }
}
private class RStore : OwnerStateStore {
    val docs = HashMap<String, String>()
    var failWriteAt = -1; var writes = 0
    override fun read(key: String) = docs[key]
    override fun write(key: String, text: String) { writes++; if (writes == failWriteAt) throw java.io.IOException("w"); docs[key] = text }
    override fun keys() = docs.keys.toSet()
}
private val ID1 = "a".repeat(64); private val ID2 = "b".repeat(64)
private fun seed() = "12345678901234567890".toByteArray()
private fun rerr(work: () -> Any?): CustodyError? = try { work(); null } catch (e: CustodyFailure) { e.error }
private fun rwant(e: CustodyError, what: String, work: () -> Any?) { val g = rerr(work); check(g == e) { "FAIL $what: expected $e got $g" }; println("ok $what") }
private fun rok(c: Boolean, what: String) { check(c) { "FAIL $what" }; println("ok $what") }
private class REnv { val v = RVault(); val s = RStore(); var c = NativeSeedCustodyCore(v, s); fun restart() { c = NativeSeedCustodyCore(v, s) }
    fun prov(o: String = "o", e: String = "e", ver: Long = 1, ep: Long = 0) = c.provision(o, e, ver, TotpCalculator.Algorithm.SHA1, 8, 30, seed(), ep)
    fun doc() = s.docs.values.single() }

fun main() {
    // capture is deny-first, exact, and keeps the opt-out; resume deletes with fresh readback and returns the proof; replay does not touch the vault
    REnv().let { t ->
        t.prov(e = "e1"); t.prov(e = "e2"); t.v.deleteThrows = true; t.prov(e = "e1", ver = 2); t.v.deleteThrows = false // e1 v1 is retired but its delete failed: owed at capture
        val aliasesBefore = t.v.keys.keys.toSet(); rok(aliasesBefore.size == 3, "three keys exist: two live, one owed")
        val st = t.c.captureRetirement("o", ID1, 0)
        rok(st == CustodyRetirementStatus(ID1, 0, 1, "open", 3), "capture records the exact set and the effective epoch")
        rok(t.v.keys.keys == aliasesBefore, "capture deletes nothing physical")
        rwant(CustodyError.NOT_FOUND, "captured entries are denied immediately") { t.c.generate("o", "e2", 1, 59) }
        rok(t.c.readOwnerState("o") == CustodyOwnerState(1, true), "epoch advanced past the captured epoch, preference untouched")
        rok(t.c.readCatalog("o").entries.isEmpty() && t.c.readCatalog("o").pendingPurge == listOf("e1", "e2"), "catalog shows owed entries without aliases")
        rok(t.doc().startsWith("otpanda-custody-state-v3\n") && !t.doc().contains("e1") , "state doc is v3 and holds no plaintext entry id")
        rwant(CustodyError.ERASE_INCOMPLETE, "ordinary purge refused while the retirement is open") { t.c.purgeOwner("o", 1) }
        rwant(CustodyError.ERASE_INCOMPLETE, "opt-out clear refused while the retirement is open") { t.c.clearOwner("o", 1) }
        rwant(CustodyError.ERASE_INCOMPLETE, "a different intent is refused while one is open") { t.c.captureRetirement("o", ID2, 1) }
        rok(t.c.captureRetirement("o", ID1, 0) == st, "capture is idempotent for the same id and epoch")
        rwant(CustodyError.INVALID_INPUT, "same id with another epoch is refused") { t.c.captureRetirement("o", ID1, 1) }
        rok(t.c.purgePending().isEmpty() && t.v.keys.keys == aliasesBefore, "generic purge does not touch captured refs")
        rok(t.c.sweepOrphans().isEmpty(), "sweep treats captured refs as referenced")
        t.prov(ep = 1, e = "n1"); val newAlias = t.v.keys.keys.first { it !in aliasesBefore }
        val proof = t.c.resumeRetirement("o", ID1)
        rok(proof.intentId == ID1 && proof.owner == "o" && proof.capturedEpoch == 0L && proof.effectiveEpoch == 1L, "resume returns the exact proof")
        rok(t.v.keys.keys == setOf(newAlias), "exactly the captured aliases were deleted; a later key is untouched")
        val d = t.v.deletes; val c0 = t.v.contains
        val again = t.c.resumeRetirement("o", ID1)
        rok(again.effectiveEpoch == 1L && t.v.deletes == d && t.v.contains == c0, "replay after completion returns the same proof without touching the vault")
        t.restart(); rok(t.c.resumeRetirement("o", ID1).capturedEpoch == 0L, "the receipt survives a restart")
        rok(t.c.generate("o", "n1", 1, 59) == "94287082", "newer-epoch key still works")
        rwant(CustodyError.INVALID_INPUT, "unknown intent is never absence") { t.c.resumeRetirement("o", ID2) }
        rok(t.c.captureRetirement("o", ID2, 1).phase == "open", "a new intent may follow a completed one")
    }
    REnv().let { t ->
        rwant(CustodyError.INVALID_INPUT, "no capture for this id") { t.c.resumeRetirement("fresh", ID1) }
        val s = t.c.captureRetirement("fresh", ID1, 0)
        rok(s.phase == "absent" && s.remaining == 0 && s.effectiveEpoch == 1L, "unseen owner: nothing owed, completes at once")
        rok(t.c.resumeRetirement("fresh", ID1).effectiveEpoch == 1L, "proof for an owner with nothing to delete")
    }
    REnv().let { t ->
        t.prov(); t.c.clearOwner("o", 0)
        rok(!t.c.readOwnerState("o").enabled && t.c.readOwnerState("o").epoch == 1L, "precondition: explicit opt-out at epoch 1")
        t.prov(o = "p"); t.c.captureRetirement("p", ID1, 0); t.c.resumeRetirement("p", ID1)
        t.c.enableOwner("o", 1); t.prov(ep = 1); val live = t.v.keys.keys.toSet()
        t.c.clearOwner("o", 1) // opt-out again at epoch 2
        t.c.enableOwner("o", 2); t.prov(ep = 2, e = "z")
        t.c.captureRetirement("o", ID2, 1)
        rok(t.c.readOwnerState("o").epoch == 2L, "capture never lowers the epoch")
        rok(t.c.generate("o", "z", 1, 59) == "94287082", "a record of a newer epoch than the captured one stays live")
        rok(t.c.resumeRetirement("o", ID2).effectiveEpoch == 2L, "effective epoch is the existing newer epoch")
        rok(t.c.generate("o", "z", 1, 59) == "94287082", "newer-epoch key survived the retirement")
    }
    REnv().let { t ->
        t.prov(); t.c.clearOwner("o", 0); t.c.enableOwner("o", 1); t.c.clearOwner("o", 1)
        rok(!t.c.readOwnerState("o").enabled, "owner opted out")
        t.c.captureRetirement("o", ID1, 2); t.c.resumeRetirement("o", ID1)
        rok(!t.c.readOwnerState("o").enabled && t.c.readOwnerState("o").epoch == 3L, "retirement kept the explicit opt-out")
    }
    // physical failures never complete
    REnv().let { t ->
        t.prov(); t.prov(e = "f"); t.c.captureRetirement("o", ID1, 0)
        t.v.deleteIgnored = true
        rwant(CustodyError.ERASE_INCOMPLETE, "a delete that leaves the key is not completion") { t.c.resumeRetirement("o", ID1) }
        rok(t.c.retirementOpen("o") && t.v.keys.size == 2, "still open with both refs kept")
        t.v.deleteIgnored = false; t.v.deleteThrows = true; t.v.containsDown = true
        rwant(CustodyError.UNAVAILABLE, "an unreadable vault is unavailable, not absence") { t.c.resumeRetirement("o", ID1) }
        t.v.containsDown = false
        rwant(CustodyError.ERASE_INCOMPLETE, "delete throwing but key present is incomplete") { t.c.resumeRetirement("o", ID1) }
        t.v.deleteThrows = false; t.v.keys.remove(t.v.keys.keys.first()) // one vanished by itself: still needs the other deleted
        rok(t.c.resumeRetirement("o", ID1).capturedEpoch == 0L && t.v.keys.isEmpty(), "retry completes once the vault cooperates")
    }
    // persistence failures
    REnv().let { t ->
        t.prov(); val before = t.s.docs.toMap(); t.s.failWriteAt = t.s.writes + 1
        rwant(CustodyError.METADATA_UNAVAILABLE, "failed capture commit is an error") { t.c.captureRetirement("o", ID1, 0) }
        rok(t.s.docs == before, "failed capture changed nothing durable")
        rwant(CustodyError.DENIED, "owner stays denied in this process after an uncommitted capture") { t.c.generate("o", "e", 1, 59) }
        rwant(CustodyError.DENIED, "no provision either") { t.prov(ver = 2) }
        rok(t.c.captureRetirement("o", ID1, 0).phase == "open", "the same id commits on retry")
        rwant(CustodyError.NOT_FOUND, "denied after commit") { t.c.generate("o", "e", 1, 59) }
    }
    REnv().let { t ->
        t.prov(); t.c.captureRetirement("o", ID1, 0); t.s.failWriteAt = t.s.writes + 1
        rwant(CustodyError.METADATA_UNAVAILABLE, "a failed completion save is never completion") { t.c.resumeRetirement("o", ID1) }
        rok(t.v.keys.isEmpty() && t.c.retirementOpen("o"), "keys are gone but the record stays open")
        rok(t.c.resumeRetirement("o", ID1).effectiveEpoch == 1L, "retry persists completion and returns the proof")
    }
    REnv().let { t ->
        t.prov(); t.c.captureRetirement("o", ID1, 0); t.v.keys.clear() // crash after the physical delete, before any save
        t.restart(); rok(t.c.retirementOpen("o"), "restart: still open from the durable record")
        rok(t.c.resumeRetirement("o", ID1).capturedEpoch == 0L, "restart resumes and completes from the durable record")
    }
    // corruption fails closed
    REnv().let { t ->
        t.prov(); t.c.captureRetirement("o", ID1, 0)
        val k = t.s.docs.keys.single(); val good = t.s.docs[k]!!
        t.s.docs[k] = good.replace(" open\n", " absent\n"); rwant(CustodyError.METADATA_UNAVAILABLE, "absent with refs is unusable") { t.c.resumeRetirement("o", ID1) }
        t.s.docs[k] = good.replace("custody-state-v3", "custody-state-v2"); rwant(CustodyError.METADATA_UNAVAILABLE, "retire record under a v2 header is unusable") { t.c.resumeRetirement("o", ID1) }
        t.s.docs[k] = good.replace(" 0 1 open", " 1 1 open"); rwant(CustodyError.METADATA_UNAVAILABLE, "effective epoch not above captured is unusable") { t.c.resumeRetirement("o", ID1) }
        t.s.docs[k] = good.replace(ID1, "z".repeat(64)); rwant(CustodyError.METADATA_UNAVAILABLE, "malformed intent id is unusable") { t.c.resumeRetirement("o", ID1) }
        t.s.docs[k] = good; rok(t.c.resumeRetirement("o", ID1).capturedEpoch == 0L, "intact document still works")
    }
    // scope: an owed alias of a NEWER epoch is never part of an old-epoch retirement; an owed alias of unknown epoch refuses the capture
    REnv().let { t ->
        t.c.purgeOwner("o", 0); t.prov(e = "newer", ep = 1)
        val newer = t.v.keys.keys.single()
        t.v.deleteThrows = true; t.c.delete("o", "newer", 1); t.v.deleteThrows = false
        rok(t.v.keys.keys == setOf(newer), "precondition: epoch 1 key is owed (delete failed)")
        val st = t.c.captureRetirement("o", ID1, 0)
        rok(st.remaining == 0 && st.phase == "absent", "capture of epoch 0 does not include the newer-epoch owed alias")
        t.c.resumeRetirement("o", ID1)
        rok(t.v.keys.keys == setOf(newer), "resume leaves the newer-epoch owed alias alone")
        rok(t.c.readCatalog("o").pendingPurge == listOf("newer"), "it stays owed under the ordinary purge")
        rok(t.c.purgePending().isEmpty() && t.v.keys.isEmpty(), "only the ordinary purge removes it")
    }
    REnv().let { t ->
        t.prov(); t.v.deleteThrows = true; t.c.delete("o", "e", 1); t.v.deleteThrows = false
        val k = t.s.docs.keys.single(); val d = t.s.docs[k]!!
        rok(Regex("pend \\S+ \\S+ 0\n").containsMatchIn(d), "owed alias records its epoch")
        t.s.docs[k] = d.replace(Regex("(pend \\S+ \\S+) 0\n"), "$1\n") // a legacy document without the epoch
        val before = t.s.docs[k]
        rwant(CustodyError.SCOPE_UNPROVABLE, "an owed alias of unknown epoch refuses the capture") { t.c.captureRetirement("o", ID1, 0) }
        rok(t.s.docs[k] == before && !t.c.retirementOpen("o"), "refusal changed nothing and set no hold")
        rok(t.c.purgePending().isEmpty(), "ordinary purge clears the legacy owed alias")
        rok(t.c.captureRetirement("o", ID1, 0).phase == "absent", "capture then succeeds")
    }
    rwant(CustodyError.INVALID_INPUT, "bad intent id is refused") { REnv().c.captureRetirement("o", "short", 0) }
    rwant(CustodyError.EPOCH_MISMATCH, "capture above the owner epoch is refused") { REnv().let { it.prov(); it.c.captureRetirement("o", ID1, 5) } }
    println("PASS NativeCustodyRetirementTest (JVM fakes only)")
}
