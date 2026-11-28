package org.otpanda.totp

import android.content.Context
import android.os.Build
import java.io.File
import java.security.KeyStore

// DEBUG/TEST ONLY. Phases for the exact custody retirement (captureRetirement / resumeRetirement) on the REAL AndroidSeedVault (Android Keystore) and the real strict state store, in a
// fixture-only directory and fixture-only owners (never the production custody directory). Each phase is a fresh instrumentation process, so restart phases read what an earlier process wrote.
// SYNTHETIC seeds only. Proves behavior of this emulator image only; says nothing about power loss or hardware level. UNRUN until the manual emulator workflow executes it.
// Explicit limits it demonstrates rather than hides: an interrupted-provision orphan key is NOT part of a capture, and an owner that was never seen has nothing to delete.
class FixtureCustodyRetire(private val ctx: Context, private val out: (String) -> Unit) {
    private val dir get() = File(ctx.noBackupFilesDir, "fx-custody-retire")
    private val owner = "fx-cr-owner"
    private val unseen = "fx-cr-unseen"
    private val id1 = "c".repeat(64)
    private val id2 = "d".repeat(64)
    private val sha1 = TotpCalculator.Algorithm.SHA1
    private fun core() = NativeSeedCustodyCore(AndroidSeedVault(), OwnerStateFileStore(dir, AndroidAtomicStateIo, AndroidStateDirSync))
    private fun alias(entry: String, version: Long, epoch: Long) = custodyAlias(owner, entry, version, sha1, 8, 30, epoch)
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun seed() = "12345678901234567890".toByteArray()
    private fun prov(c: NativeSeedCustodyCore, entry: String, epoch: Long) = c.provision(owner, entry, 1, sha1, 8, 30, seed(), epoch)
    private fun errOf(f: () -> Any?): CustodyError? = try { f(); null } catch (e: CustodyFailure) { e.error }
    var oks = 0; private set
    private fun say(line: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $line")
    private fun need(ok: Boolean, what: String) { if (!ok) { say("FAIL $what"); throw FixtureFailure(what) }; oks++; say("ok $what") }
    private fun wipe() { dir.deleteRecursively(); val k = ks(); for (a in k.aliases().toList()) if (a.startsWith("otpanda.totp.v2.") && a in tracked()) k.deleteEntry(a) }
    private fun tracked() = listOf(alias("e1", 1, 0), alias("e2", 1, 0), alias("n1", 1, 1), alias("e1", 1, 1)).toSet() + orphanAlias()
    private fun orphanAlias() = custodyAlias(owner, "orphan", 1, sha1, 8, 30, 0)

    fun run(phase: String) {
        when (phase) {
        "cr-provision" -> {
            wipe()
            val c = core(); prov(c, "e1", 0); prov(c, "e2", 0)
            need(ks().containsAlias(alias("e1", 1, 0)) && ks().containsAlias(alias("e2", 1, 0)), "two real Keystore keys exist for the fixture owner")
            need(c.generate(owner, "e1", 1, 59) == "94287082", "real Keystore HMAC key generates the RFC code")
        }
        "cr-capture" -> {
            val c = core()
            val st = c.captureRetirement(owner, id1, 0)
            need(st.phase == "open" && st.remaining == 2 && st.effectiveEpoch == 1L, "capture recorded exactly two aliases and epoch 1")
            need(ks().containsAlias(alias("e1", 1, 0)) && ks().containsAlias(alias("e2", 1, 0)), "capture deleted nothing physical")
            need(errOf { c.generate(owner, "e1", 1, 59) } == CustodyError.NOT_FOUND || errOf { c.generate(owner, "e1", 1, 59) } == CustodyError.DENIED, "captured key is denied while it still physically exists")
            need(c.retirementOpen(owner), "retirement is open")
            prov(c, "n1", 1)   // a key created AFTER the capture, at the new epoch
            need(ks().containsAlias(alias("n1", 1, 1)), "post-capture key exists and is not part of the capture")
        }
        "cr-restart" -> {
            val c = core()
            need(c.retirementOpen(owner), "open retirement survived a process restart")
            need(ks().containsAlias(alias("e1", 1, 0)), "captured key still physically present before resume")
            val p = c.resumeRetirement(owner, id1)
            need(p.intentId == id1 && p.capturedEpoch == 0L && p.effectiveEpoch == 1L, "resume returned the exact proof")
            val k = ks()
            need(!k.containsAlias(alias("e1", 1, 0)) && !k.containsAlias(alias("e2", 1, 0)), "fresh Keystore instance reads both captured aliases absent")
            need(k.containsAlias(alias("n1", 1, 1)) && c.generate(owner, "n1", 1, 59) == "94287082", "the post-capture newer-epoch key was not touched and still works")
        }
        "cr-replay" -> {
            val c = core()
            val p = c.resumeRetirement(owner, id1)
            need(p.capturedEpoch == 0L && p.effectiveEpoch == 1L && !c.retirementOpen(owner), "completed receipt survived another restart and replays")
            need(errOf { c.resumeRetirement(owner, id2) } == CustodyError.INVALID_INPUT, "unknown intent is never absence")
            val u = c.captureRetirement(unseen, id1, 0)
            need(u.phase == "absent" && u.remaining == 0, "LIMIT: an owner never seen has nothing captured and completes at once (proves no history)")
            need(c.resumeRetirement(unseen, id1).capturedEpoch == 0L, "unseen owner proof carries no claim about earlier keys")
        }
        "cr-orphan" -> {
            val c = core(); val v = AndroidSeedVault()
            v.importSeed(orphanAlias(), seed(), sha1)   // an interrupted provision: key present, no state document references it
            need(ks().containsAlias(orphanAlias()), "fixture created an unreferenced orphan key")
            c.captureRetirement(owner, id2, 1)
            val before = ks().containsAlias(orphanAlias())
            c.resumeRetirement(owner, id2)
            need(before && ks().containsAlias(orphanAlias()), "LIMIT: an interrupted-provision orphan is NOT covered by the retirement proof")
            need(orphanAlias() in c.sweepOrphans(), "only the separate sweep removes an unreferenced orphan")
            need(!ks().containsAlias(orphanAlias()), "orphan gone after the sweep")
        }
        "cr-cleanup" -> {
            wipe()
            val k = ks()
            need(tracked().none { k.containsAlias(it) } && !dir.exists(), "fixture directory and aliases removed")
        }
        else -> { say("FAIL unknown phase $phase"); throw FixtureFailure("unknown phase") }
        }
        say("END phase=$phase oks=$oks")
    }
}
