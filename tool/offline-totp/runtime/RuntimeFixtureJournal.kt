package org.otpanda.totp

import android.content.Context
import android.os.Build
import app.otpanda.*
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

// DEBUG/TEST ONLY. Sign-out CHOICE JOURNAL qualification on a REAL Android Keystore + android.util.AtomicFile (staged vault) and the real java.nio fsync/ATOMIC_MOVE journal file on Android's filesystem,
// composed through NativeSignOutAssembly with the real RotationWal / NativeRotationCore (real Keystore EC rotation keys) and WorkspaceAdmissionCore. SYNTHETIC data only. Kill phases end their own
// process with Process.killProcess (SIGKILL) at a named journal boundary; the next phase is a fresh process. UNRUN until a CI emulator executes it.
// NOT COVERED: power loss (a process kill keeps the page cache), device lock/unlock, key invalidation, uninstall/backup, hardware-backed behavior, multi-process access, the HTTP owed-logout confirmation,
// a retirement driven to RETIRED, and AtomicFile for the JOURNAL (it uses java.nio, by design). Admission, canary, anchor, staged docs, sealer and journal are the production Android classes via nativeStagedCompositionAndroid; only the install id store is a fixture file. The anchor/ownership guarantee is doc replacement with an intact anchor, per process.
private fun fxAtomic(f: File, text: String) { f.parentFile!!.mkdirs(); val t = File(f.parentFile, f.name + ".tmp"); t.writeText(text); Files.move(t.toPath(), f.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING) }
private class FxInstall(val f: File, init: String?) : InstallIdStore {
    init { if (init != null && !f.exists()) fxAtomic(f, init) }
    override fun read() = if (f.exists()) f.readText() else null
    override fun createIfAbsent(c: String): Pair<String, Boolean> { if (f.exists()) return f.readText() to false; fxAtomic(f, c); return c to true }
}
/** Real AndroidKeyStore EC P-256 signing keys under the native session aliases. Never deletes or replaces (the fixture wipe deletes aliases itself). */
private class FxRotationKeys : RotationKeys {
    private fun ks() = java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun pad(n: java.math.BigInteger): ByteArray { val b = n.toByteArray().dropWhile { it == 0.toByte() }.toByteArray(); require(b.size <= 32); return ByteArray(32 - b.size) + b }
    override fun publicPointOrAbsent(alias: String): ByteArray? {
        require(alias.matches(Regex("otpanda-session-[a-f0-9-]{36}")))
        val s = ks(); if (!s.containsAlias(alias)) return null
        val k = s.getCertificate(alias).publicKey as java.security.interfaces.ECPublicKey
        return byteArrayOf(4) + pad(k.w.affineX) + pad(k.w.affineY)
    }
    override fun generateIfAbsent(alias: String): ByteArray {
        publicPointOrAbsent(alias)?.let { return it }
        val g = java.security.KeyPairGenerator.getInstance(android.security.keystore.KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
        g.initialize(android.security.keystore.KeyGenParameterSpec.Builder(alias, android.security.keystore.KeyProperties.PURPOSE_SIGN).setAlgorithmParameterSpec(java.security.spec.ECGenParameterSpec("secp256r1"))
            .setDigests(android.security.keystore.KeyProperties.DIGEST_SHA256).setUserAuthenticationRequired(false).build())
        g.generateKeyPair(); return publicPointOrAbsent(alias) ?: throw RotationUnavailable()
    }
    fun deleteAll() { val s = ks(); s.aliases().toList().filter { it.startsWith("otpanda-session-") }.forEach { s.deleteEntry(it) } }
}

class FixtureJournal(private val ctx: Context, private val out: (String) -> Unit) {
    private val root get() = File(ctx.noBackupFilesDir, "otpanda-signout-fx")
    private val install = "I".repeat(22)
    private val sealer = AndroidStagedSealer()
    private val rotKeys = FxRotationKeys()
    private val custodyVault = AndroidSeedVault()
    private val sc = StagedScope("owner", install, 0)
    private val digest = "a".repeat(64)
    var oks = 0; private set
    private fun say(line: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $line")
    private fun need(ok: Boolean, what: String) { if (!ok) { say("FAIL $what"); throw FixtureFailure(what) }; oks++; say("ok $what") }
    private fun staged() = sealer.aliases().filter { it.startsWith("otpanda.staged.v1.") }
    private fun err(f: () -> Any?): String = try { f().toString() } catch (e: StagedFailure) { "ERR_" + e.error.name } catch (e: Exception) { "EXC_" + e.javaClass.simpleName }
    private fun kill(label: String): Nothing { say("KILLING $label"); android.os.Process.killProcess(android.os.Process.myPid()); Thread.sleep(60_000); throw FixtureFailure("survived kill") }

    private inner class Stack(armed: String?, label: String) {
        private var count = 0
        private val hook: (String) -> Unit = { p -> if (armed != null && p == armed.substringBefore('#') && ++count == armed.substringAfter('#', "1").toInt()) kill(label) }
        // CANONICAL production path: the real Android admission core (AtomicFile docs, noBackup canary, strict anchor store) and nativeStagedCompositionAndroid.
        // The only fixture stand-in is the install id store (fixed id; production uses AndroidInstallIdStore). Each Stack models a process start.
        init { AdmissionOwnership.releaseForRestartSimulation(ctx.noBackupFilesDir) }
        val custody = NativeSeedCustodyCore(custodyVault, OwnerStateFileStore(ctx))
        val admission = androidWorkspaceAdmissionCore(ctx, FxInstall(File(root, "install"), install), custody::readOwnerState)
        val core = NativeRotationCore(RotationWal(File(root, "wal").toPath()), rotKeys)
        val comp = nativeStagedCompositionAndroid(ctx, core, admission, journalHook = hook, coordinatorHook = hook)
        val journal = comp.journal; val asm = comp.signout
        val co = asm.coordinator; val vault = asm.vault
        fun session(owner: String) { val r = core.prepare(); val k = core.keyReady(r.id); core.bindObserved(r.id, SessionBinding(owner, "device", core.generation(), k.fingerprint!!)); core.commit(r.id) }
        fun login(owner: String) { session(owner); admission.admit(owner, 0); admission.confirm(owner, 0) }
        fun seed(v: StagedSeedVault, t: AuthToken): String { val m = v.list("owner", install).first { it.stagingId == "A" }; return v.withSeeds(sc, "A", m.revision, t) { _, p -> String(p[0].seed) } }
    }
    private fun wipe() {
        for (a in staged()) sealer.deleteKey(a)
        rotKeys.deleteAll(); root.deleteRecursively()
        for (a in custodyVault.aliases().filter { it.startsWith("otpanda.totp.v2.") }) custodyVault.delete(a)
        for (d in listOf("otpanda-staged-v1","otpanda-workspace-admission-v1","otpanda-workspace-admission-anchor-v1","otpanda-workspace-canary-v1","otpanda-workspace-v1","otpanda-signout-choice-v1")) File(ctx.noBackupFilesDir, d).deleteRecursively(); AdmissionOwnership.releaseForRestartSimulation(ctx.noBackupFilesDir); File(ctx.noBackupFilesDir, "otpanda-custody-v2").deleteRecursively()
    }
    private val seedText = "SEED-A-0123456789"
    private fun freshSetup(s: Stack) {
        s.login("owner"); val a = s.vault.authority("owner", install)!!
        s.vault.stage(sc, "A", "n", digest, listOf(StagedItemIn(seedText.toByteArray(), TotpCalculator.Algorithm.SHA1, 6, 30)), a)
    }
    private fun split(phase: String, prefix: String): Pair<String, String> { val r = phase.removePrefix(prefix); val c = r.substringBefore('-'); return c to r.substringAfter('-').replace(Regex("_(\\d)$"), "#$1") }

    fun run(phase: String) {
        when {
        phase == "sj-env" -> { say("env fingerprint=${Build.FINGERPRINT.replace(' ', '_')}"); need(ctx.noBackupFilesDir.path.contains("no_backup"), "journal and state live under noBackupFilesDir") }
        phase == "sj-fresh" -> {
            wipe(); need(staged().isEmpty() && !root.exists(), "clean slate")
            val s = Stack(null, "-"); freshSetup(s)
            need(staged().size == 1 && s.core.generation() == 0L && s.journal.read().isEmpty(), "one staged key, WAL generation 0, empty journal")
        }
        phase.startsWith("sj-kill-") -> {
            val (choice, pt) = split(phase, "sj-kill-")
            val s = Stack(pt, phase.removePrefix("sj-kill-"))
            val c = s.co.begin("owner", install); s.co.choose(c, SignOutChoice.valueOf(choice))
            say("FAIL kill point $pt never fired"); throw FixtureFailure("kill point not reached")
        }
        phase.startsWith("sj-after-") -> {
            val (choice, pt) = split(phase, "sj-after-"); val s = Stack(null, "-"); val keep = choice == "KEEP"
            val j = s.journal.read()
            if (pt == "journal.afterTemp#1") {
                need(j.isEmpty(), "killed before the first rename: the journal is still empty")
                need(s.vault.held("owner", install)!!.life == StagedLife.CAPTURED && s.core.generation() == 0L && s.vault.owedIntents("owner", install).isEmpty(), "vault CAPTURED, WAL untouched, nothing owed")
                need(s.co.recover() == 0, "nothing to recover")
                val c = s.co.begin("owner", install); val id = s.co.choose(c, SignOutChoice.valueOf(choice))
                need(s.co.remoteOwed().map { it.id } == listOf(id) && s.core.generation() == 1L, "a retried choice commits normally")
            } else {
                need(j.size == 1 && j[0].choice == SignOutChoice.valueOf(choice), "the choice is durable in the journal")
                val e = j[0]; val state = e.state
                need(err { s.co.cancel(SignOutCapture(e.owner, e.install, e.stagingCaptureId, e.stagingGeneration, e.stagingRevision, e.unsynced)) } == "ERR_CONFLICT", "cancel is refused once journaled")
                if (!keep && state != ChoiceState.COMMITTED) { need(err { s.vault.reopen("owner", install) } == "ERR_NOT_CURRENT" && s.vault.authority("owner", install) == null, "raw vault reopen and authority are denied before recovery") }
                if (state != ChoiceState.COMMITTED) need(s.co.remoteOwed().isEmpty(), "no remote logout is owed before COMMITTED")
                need(s.co.recover() <= 1, "recovery runs")
                val r = s.journal.read().single()
                need(r.state == ChoiceState.COMMITTED && s.core.generation() == 1L, "journal COMMITTED with exactly one WAL capture")
                need(s.vault.owedIntents("owner", install) == listOf(r.id) && s.co.remoteOwed().map { it.id } == listOf(r.id), "journal and vault name the same owed intent")
                need(s.co.recover() == 0, "recovery is idempotent")
                need(s.admission.stagedInitPhase("owner", install) == StagedInitPhase.COMPLETE, "external initialization anchor remains COMPLETE after recovery")
                need(s.core.active() == null, "captured old session is not selected after recovery")
                if (!keep) {
                    need(s.vault.held("owner", install)!!.life == StagedLife.DISCARDED && s.vault.list("owner", install).isEmpty() && staged().isEmpty(), "discarded: record empty and the Keystore wrapping key is gone")
                    val files = (File(ctx.noBackupFilesDir, "otpanda-staged-v1").listFiles() ?: emptyArray()).map { String(it.readBytes(), Charsets.ISO_8859_1) }
                    need(files.none { it.contains("SEED-A") }, "no plaintext seed in any staged file")
                } else {
                    need(s.vault.held("owner", install)!!.life == StagedLife.KEPT && staged().size == 1, "kept: sealed record and its Keystore key remain")
                    s.login("owner"); val t = s.co.reopen("owner", install)!!
                    need(s.seed(s.vault, t) == seedText, "the same owner reopens after a new session and decrypts the kept seed with the Keystore key")
                }
            }
        }
        phase == "sj-q1" -> { wipe(); val s = Stack(null, "-"); freshSetup(s); val c = s.co.begin("owner", install); val i1 = s.co.choose(c, SignOutChoice.KEEP)
            need(s.journal.read().single().id == i1 && s.core.generation() == 1L, "sign-out 1 (KEEP) committed") }
        phase == "sj-q2" -> { val s = Stack(null, "-"); s.login("owner"); val t = s.co.reopen("owner", install)!!
            need(s.seed(s.vault, t) == seedText, "after a NEW session the same owner reads the kept seed (old logout still owed)")
            val c = s.co.begin("owner", install); val i2 = s.co.choose(c, SignOutChoice.DISCARD)
            need(s.vault.held("owner", install)?.life == StagedLife.DISCARDED && s.vault.list("owner", install).isEmpty(), "second sign-out discard leaves no retained seeds while both revocations remain owed")
            val q = s.co.remoteOwed().map { it.id }
            need(q.size == 2 && q[1] == i2 && s.vault.owedIntents("owner", install) == q, "two owed intents queued oldest first, journal and vault agree") }
        phase == "sj-q3" -> { val s = Stack(null, "-"); val q = s.co.remoteOwed().map { it.id }; need(q.size == 2, "both intents survived the restart")
            need(s.admission.captureRetirement("owner")?.step == RetireStep.CAPTURED, "owner retirement is open (retirement owed)")
            need(err { s.admission.selectedScope("owner") } == "EXC_AdmissionFailure", "admission denies the old owner while retirement is owed")
            s.login("newbie"); val gen = s.core.generation()
            need(err { s.admission.selectedScope("newbie").install } == install && s.core.withSelectedBinding { it.binding!!.owner } == "newbie", "a different owner is admitted through the real admission and is the selected session")
            need(s.vault.authority("owner", install) == null && s.vault.authority("newbie", install) != null && s.vault.list("newbie", install).isEmpty(), "old owner denied, new owner can stage and sees none of the old data")
            s.co.confirmRemote(q[1]); s.co.confirmRemote(q[0])
            need(s.core.generation() == gen && s.core.withSelectedBinding { it.binding!!.owner } == "newbie" && err { s.admission.selectedScope("newbie").install } == install, "confirming both old logouts (newest first) never captures or revokes the new session")
            need(s.co.remoteOwed().isEmpty() && s.vault.held("owner", install) == null, "queue empty and the old record is removed with the last confirmation") }
        phase == "sj-cleanup" -> { wipe(); need(staged().isEmpty() && !root.exists(), "no staged key and no fixture state remain"); need(runCatching { java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.aliases().toList().none { it.startsWith("otpanda-session-") } }.getOrDefault(false), "no native session key remains in the Keystore") }
        else -> { say("FAIL unknown phase $phase"); throw FixtureFailure("unknown phase") }
        }
        say("END phase=$phase oks=$oks")
    }
}
