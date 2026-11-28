package org.otpanda.totp

import android.content.Context
import android.os.Build
import android.util.AtomicFile
import java.io.File

// DEBUG/TEST ONLY. Crash and reopen qualification of the staged-seed vault on a REAL Android Keystore (AES-GCM wrapping keys, HMAC custody keys) and the REAL
// android.util.AtomicFile stores, inside the debug fixture APK (own package, own UID, own Keystore namespace). SYNTHETIC seeds only. "Kill" phases end their own process with
// Process.killProcess (SIGKILL) at a named point; the next phase is a fresh process that must find a consistent state. UNRUN until a CI emulator executes it.
// STILL NOT COVERED: power loss or OS crash (a process kill leaves the page cache intact, so durability after fsync is not exercised), device lock/unlock and screen-lock changes,
// key invalidation, uninstall and backup/restore, hardware-backed behavior on a physical device, multi-process access, and the real session journal/admission/pin adapters
// (admission and pins here are always-true fakes, and say so). The emulator is not a secure element: "level" lines report what the platform says and make no claim.
class FixtureStaged(private val ctx: Context, private val out: (String) -> Unit) {
    private val sealer = AndroidStagedSealer()
    private val realDocs = StagedDocFileStore(ctx)
    private val custodyVault = AndroidSeedVault()
    private val custody = NativeSeedCustodyCore(custodyVault, OwnerStateFileStore(ctx))
    private val sc = StagedScope("fxst", "fxinst", 0)
    private val dir get() = File(ctx.noBackupFilesDir, "otpanda-staged-v1")
    var oks = 0; private set
    private fun say(line: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $line")
    private fun need(ok: Boolean, what: String) { if (!ok) { say("FAIL $what"); throw FixtureFailure(what) }; oks++; say("ok $what") }
    private fun seed(tag: String) = ("SEED-$tag-").padEnd(20, 'x').toByteArray()
    private fun item(tag: String) = StagedItemIn(seed(tag), TotpCalculator.Algorithm.SHA1, 6, 30)
    private val digest = "a".repeat(64)
    private fun staged() = sealer.aliases().filter { it.startsWith("otpanda.staged.v1.") }
    private fun kill(point: String): Nothing { say("KILLING $point"); android.os.Process.killProcess(android.os.Process.myPid()); Thread.sleep(60_000); throw FixtureFailure("survived kill") }
    private fun vault(armed: String? = null, store: StagedDocStore = realDocs) =
        StagedSeedVault(sealer, store, FakeAdmission(), FakePins()) { p -> if (p == armed) kill(p) }
    private fun readSeed(v: StagedSeedVault, a: AuthToken, id: String = "A"): String {
        val m = v.list(sc.owner, sc.install).first { it.stagingId == id }
        return v.withSeeds(sc, id, m.revision, a) { _, p -> String(p[0].seed) }
    }
    private fun names() = (dir.list() ?: emptyArray()).sorted().joinToString(",") { it.replace(Regex("[0-9a-f]{64}"), "K") }
    private fun wipe() {
        for (a in staged()) sealer.deleteKey(a)
        for (a in custodyVault.aliases().filter { it.startsWith("otpanda.totp.v2.") }) custodyVault.delete(a)
        dir.deleteRecursively(); File(ctx.noBackupFilesDir, "otpanda-custody-v2").deleteRecursively()
    }
    /** Writes the new record through the real AtomicFile but dies halfway, before finishWrite. */
    private inner class TornStore(private val armed: Boolean) : StagedDocStore by realDocs {
        override fun write(key: String, text: String) {
            if (!armed) return realDocs.write(key, text)
            check(dir.isDirectory || dir.mkdirs())
            val a = AtomicFile(File(dir, "$key.doc")); val s = a.startWrite()
            val b = text.toByteArray(Charsets.UTF_8); s.write(b, 0, b.size / 2); s.flush(); kill("torn")
        }
    }

    fun run(phase: String) {
        when {
        phase == "st-env" -> {
            say("env fingerprint=${Build.FINGERPRINT.replace(' ', '_')}")
            need(ctx.noBackupFilesDir.path.contains("no_backup"), "staged files live under noBackupFilesDir")
        }
        phase == "st-roundtrip" -> {
            val a = "otpanda.staged.v1." + "9".repeat(64)
            sealer.ensureKey(a); need(sealer.hasKey(a) && a in sealer.aliases(), "Keystore AES key created and listed")
            val aad = "aad".toByteArray(); val plain = seed("R")
            val sealed = sealer.seal(a, aad, plain)
            need(sealed.size == 12 + plain.size + 16 && !String(sealed, Charsets.ISO_8859_1).contains("SEED-R"), "sealed is IV + ciphertext + tag with no plaintext")
            need(sealer.open(a, aad, sealed).contentEquals(plain), "open returns the plaintext")
            need(runCatching { sealer.open(a, "other".toByteArray(), sealed) }.isFailure, "a different AAD is refused")
            val bad = sealed.copyOf().also { it[20] = (it[20].toInt() xor 1).toByte() }
            need(runCatching { sealer.open(a, aad, bad) }.isFailure, "a flipped ciphertext bit is refused")
            val level = try {
                val k = java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(a, null) as javax.crypto.SecretKey
                val info = javax.crypto.SecretKeyFactory.getInstance(k.algorithm, "AndroidKeyStore").getKeySpec(k, android.security.keystore.KeyInfo::class.java) as android.security.keystore.KeyInfo
                @Suppress("DEPRECATION") if (info.isInsideSecureHardware) "secure_hardware" else "software"
            } catch (e: Exception) { "unknown" }
            say("RESULT st-sealer-level=$level")
            sealer.deleteKey(a); need(!sealer.hasKey(a), "delete removes the key")
            need(runCatching { sealer.open(a, aad, sealed) }.exceptionOrNull().let { it is SealerException && it.kind == SealerException.Kind.MISSING }, "open after delete is MISSING")
        }
        phase == "st-fresh" -> {
            wipe(); need(staged().isEmpty() && !dir.exists(), "clean slate")
            val v = vault(); val a = v.authority(sc.owner, sc.install)!!
            v.stage(sc, "A", "n-A", digest, listOf(item("A")), a)
            need(staged().size == 1 && dir.exists(), "one wrapping key and one record after staging")
            need(readSeed(v, a) == String(seed("A")), "the staged seed reads back")
            say("RESULT files=${names()}")
        }
        phase == "st-restart" -> {
            val v = vault(); val a = v.authority(sc.owner, sc.install)!!
            need(v.list(sc.owner, sc.install).map { it.stagingId } == listOf("A"), "the record survived the process restart")
            need(readSeed(v, a) == String(seed("A")), "the seed decrypts with the Keystore key after restart")
            need(staged().size == 1, "exactly one wrapping key")
        }
        phase.startsWith("st-kill-") -> {
            val point = phase.removePrefix("st-kill-")
            val v = vault(if (point == "torn") null else point, if (point == "torn") TornStore(true) else realDocs)
            val a = v.authority(sc.owner, sc.install)!!
            when {
                point == "torn" || point.startsWith("stage.") -> v.stage(sc, "B", "n-B", digest, listOf(item("B")), a)
                point == "capture.afterDoc" -> v.capture(sc.owner, sc.install)
                point == "keep.afterDoc" -> v.commitKeep(v.capture(sc.owner, sc.install), "intent-1")
                point.startsWith("discard.") -> v.commitDiscard(v.capture(sc.owner, sc.install), "intent-1")
                point == "handoff.afterSink" -> {
                    var m = v.transition(sc, "A", 0, StagedState.SENDING, a)
                    m = v.transition(sc, "A", m.revision, StagedState.SAVED, a, entryIds = listOf("srv-1"), receiptVerified = true)
                    v.handoff(sc, "A", m.revision, a, NativeCustodySink(custody, "rcpt-1", listOf(7L), 0L))
                }
                else -> throw FixtureFailure("unknown kill point")
            }
            say("FAIL kill point $point never fired"); throw FixtureFailure("kill point not reached")
        }
        phase.startsWith("st-after-") -> {
            val point = phase.removePrefix("st-after-")
            say("RESULT files-after-$point=${names()}")
            val v = vault()
            when {
                point == "torn" || point == "stage.afterKey" || point == "stage.afterDoc" -> {
                    val a = v.authority(sc.owner, sc.install)!!
                    need(readSeed(v, a, "A") == String(seed("A")), "A is intact and decrypts")
                    val ids = v.list(sc.owner, sc.install).map { it.stagingId }
                    need(ids == listOf("A") || ids == listOf("A", "B"), "the record holds A, or A and the completed B, never a partial B")
                    if ("B" in ids) need(readSeed(v, a, "B") == String(seed("B")), "a completed B decrypts")
                    else need(v.list(sc.owner, sc.install).none { it.stagingId == "B" }, "an uncommitted B has no metadata")
                    v.recover(); need(staged().size == 1, "after recover exactly one wrapping key remains")
                    need(readSeed(v, v.authority(sc.owner, sc.install)!!, "A") == String(seed("A")), "A still decrypts after recover")
                }
                point == "capture.afterDoc" -> {
                    need(v.held(sc.owner, sc.install)!!.life == StagedLife.CAPTURED, "captured state is durable")
                    need(v.authority(sc.owner, sc.install) == null, "a captured record issues no authority")
                    v.commitKeep(v.capture(sc.owner, sc.install), "intent-1")
                    val t = v.reopen(sc.owner, sc.install)!!
                    need(readSeed(v, t) == String(seed("A")), "keep then reopen returns the seed")
                    need(v.logoutOwed(sc.owner, sc.install) == "intent-1", "capture recovery preserves the exact owed logout")
                }
                point == "keep.afterDoc" -> {
                    need(v.held(sc.owner, sc.install)!!.life == StagedLife.KEPT && v.logoutOwed(sc.owner, sc.install) == "intent-1", "KEPT and the logout intent are durable together")
                    need(v.authority(sc.owner, sc.install) == null, "a kept record issues no authority until reopened")
                    val t = v.reopen(sc.owner, sc.install)!!
                    need(v.logoutOwed(sc.owner, sc.install) == "intent-1" && readSeed(v, t) == String(seed("A")), "reopen with the old logout still owed keeps the intent and the data")
                    need(v.confirmLogout(sc.owner, sc.install, "intent-1") && v.logoutOwed(sc.owner, sc.install) == null, "confirm clears the owed intent")
                    need(readSeed(v, v.authority(sc.owner, sc.install)!!) == String(seed("A")), "retained seed untouched by confirm")
                }
                point == "discard.afterDeny" || point == "discard.afterKeyDelete" -> {
                    need(v.logoutOwed(sc.owner, sc.install) == "intent-1", "discard intent is durable")
                    need(v.authority(sc.owner, sc.install) == null || v.held(sc.owner, sc.install)!!.life == StagedLife.ACTIVE, "no authority over the discarded data")
                    v.recover()
                    need(staged().isEmpty(), "recover finishes the discard: no wrapping key left")
                    need(v.list(sc.owner, sc.install).isEmpty(), "nothing is listable after the discard")
                    need(v.logoutOwed(sc.owner, sc.install) == "intent-1", "the owed logout survives the discard")
                    val raw = (dir.listFiles() ?: emptyArray()).filter { it.isFile }.map { String(it.readBytes(), Charsets.ISO_8859_1) }
                    need(raw.none { it.contains("SEED-A") }, "no plaintext seed in any file")
                }
                point == "handoff.afterSink" -> {
                    val a = v.authority(sc.owner, sc.install)!!
                    val m = v.list(sc.owner, sc.install).single()
                    need(m.state == StagedState.SAVED, "the batch is still staged after a crash past the sink")
                    need(custody.checkReceipt(sc.owner, sc.install, "A", 0, "rcpt-1", "srv-1", 7, TotpCalculator.Algorithm.SHA1, 6, 30, seed("A"), 0) == NativeSeedCustodyCore.ReceiptState.CONFIRMED, "the durable marker confirms the exact seed in the real Keystore key")
                    need(custody.checkReceipt(sc.owner, sc.install, "A", 0, "rcpt-1", "srv-1", 7, TotpCalculator.Algorithm.SHA1, 6, 30, seed("Z"), 0) == NativeSeedCustodyCore.ReceiptState.MISMATCH, "a different seed does not confirm")
                    val key = javax.crypto.spec.SecretKeySpec(seed("A"), "HmacSHA1")
                    need(custody.generate(sc.owner, "srv-1", 7, 59) == TotpCalculator.generate(key, 59, TotpCalculator.Algorithm.SHA1, 6, 30).code, "the custody key produces the expected code")
                    val before = custodyVault.aliases().filter { it.startsWith("otpanda.totp.v2.") }
                    need(v.handoff(sc, "A", m.revision, a, NativeCustodySink(custody, "rcpt-1", listOf(7L), 0L)), "the retry confirms and completes")
                    need(v.list(sc.owner, sc.install).isEmpty() && custodyVault.aliases().filter { it.startsWith("otpanda.totp.v2.") } == before && before.size == 1, "staging removed, custody key unchanged")
                }
                else -> throw FixtureFailure("unknown after point")
            }
        }
        phase == "st-handoff-mismatch" -> {
            val v = vault(); val a = v.authority(sc.owner, sc.install)!!
            var m = v.transition(sc, "A", 0, StagedState.SENDING, a)
            m = v.transition(sc, "A", m.revision, StagedState.SAVED, a, entryIds = listOf("srv-1"), receiptVerified = true)
            need(v.handoff(sc, "A", m.revision, a, NativeCustodySink(custody, "rcpt-1", listOf(7L), 0L)), "first handoff creates the marker and key")
            val code = custody.generate(sc.owner, "srv-1", 7, 59)
            v.stage(sc, "B", "n-B", digest, listOf(item("X")), a)
            var n = v.transition(sc, "B", 0, StagedState.SENDING, a)
            n = v.transition(sc, "B", n.revision, StagedState.SAVED, a, entryIds = listOf("srv-1"), receiptVerified = true)
            need(!v.handoff(sc, "B", n.revision, a, NativeCustodySink(custody, "rcpt-1", listOf(7L), 0L)), "a different batch for the same entry and version is unknown")
            need(v.list(sc.owner, sc.install).map { it.stagingId } == listOf("B"), "its staged seed is kept")
            need(custody.generate(sc.owner, "srv-1", 7, 59) == code, "custody was not replaced")
            need(custody.checkReceipt(sc.owner, sc.install, "B", 0, "rcpt-1", "srv-1", 7, TotpCalculator.Algorithm.SHA1, 6, 30, seed("X"), 0) == NativeSeedCustodyCore.ReceiptState.MISMATCH, "unknown batch cannot obtain exact receipt confirmation")
        }
        phase == "st-cleanup" -> {
            wipe(); need(staged().isEmpty() && custodyVault.aliases().none { it.startsWith("otpanda.totp.v2.") }, "no fixture key remains in the Keystore")
            need(!dir.exists(), "no staged file remains")
        }
        else -> { say("FAIL unknown phase $phase"); throw FixtureFailure("unknown phase") }
        }
        say("END phase=$phase oks=$oks")
    }
}
