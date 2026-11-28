package org.otpanda.totp

import android.content.Context
import android.os.Build
import android.system.Os
import java.io.File

// DEBUG/TEST ONLY. Phases for StrictStateDir on the real Android file system, real android.util.AtomicFile and real directory fsync, in a fixture-only directory
// (never the custody or seed-sync directories). Each phase is a fresh instrumentation process, so v4-restart reads what a previous process wrote. SYNTHETIC text only.
// Proves behavior of this emulator image only; says nothing about power loss. UNRUN until the manual emulator workflow executes it.
class FixtureV4(private val ctx: Context, private val out: (String) -> Unit) {
    private val dir get() = File(ctx.noBackupFilesDir, "fx-v4-state")
    private val k = "d".repeat(64)
    private val k2 = "e".repeat(64)
    private fun store(d: File = dir) = StrictStateDir(d, 1024, AndroidAtomicStateIo, AndroidStateDirSync)
    var oks = 0; private set
    private fun say(line: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $line")
    private fun need(ok: Boolean, what: String) { if (!ok) { say("FAIL $what"); throw FixtureFailure(what) }; oks++; say("ok $what") }
    private fun uncertain(work: () -> Any?): Boolean = try { work(); false } catch (_: StateStoreUncertain) { true }

    fun run(phase: String) {
        when (phase) {
        "v4-store" -> {
            dir.deleteRecursively()
            val s = store()
            need(s.read(k) == null, "missing directory reads as absence")
            need(s.keys().isEmpty(), "missing directory lists no keys")
            s.write(k, "one")
            need(s.read(k) == "one", "write then read on the real file system")
            s.write(k, "two")
            need(s.read(k) == "two", "AtomicFile replace then read")
            need(s.read(k2) == null, "other key in an existing directory is absence")
            need(s.keys() == setOf(k), "keys lists the written key")
            runCatching { AndroidStateDirSync.sync(dir) }.onFailure { say("FAIL directory fsync threw ${it.javaClass.simpleName}"); throw FixtureFailure("fsync") }
            need(true, "directory fsync succeeds on this file system")
            need(s.read(k) == "two", "post-fsync exact state readback")
        }
        "v4-restart" -> {
            val s = store()
            need(s.read(k) == "two", "state survived a process restart")
            need(s.keys() == setOf(k), "keys survived a process restart")
        }
        "v4-faults" -> {
            val s = store()
            need(java.io.File(dir, "$k2.state").mkdirs(), "fixture placed a directory at a state path")
            need(uncertain { s.read(k2) }, "directory in the way is uncertain, not absence")
            File(dir, "$k2.state").delete()
            Os.symlink(File(dir, "$k.state").path, File(dir, "$k2.state").path)
            need(uncertain { s.read(k2) }, "symlink at a state path is uncertain, not absence")
            File(dir, "$k2.state").delete()
            File(dir, "$k2.state.new").writeText("partial")
            need(uncertain { s.read(k2) }, "sidecar without a base is uncertain, not absence")
            File(dir, "$k2.state.new").delete()
            val big = "x".repeat(1025)
            need(runCatching { s.write(k2, big) }.exceptionOrNull() is IllegalArgumentException, "over-size write is refused")
            need(s.read(k2) == null, "refused write left nothing")
            val real = File(ctx.noBackupFilesDir, "fx-v4-real"); real.mkdirs()
            val link = File(ctx.noBackupFilesDir, "fx-v4-link")
            link.delete(); Os.symlink(real.path, link.path)
            need(uncertain { store(link).write(k, "x") }, "symlinked state directory is refused for write")
            need(uncertain { store(link).read(k) }, "symlinked state directory is uncertain for read")
        }
        "v4-cleanup" -> {
            dir.deleteRecursively(); File(ctx.noBackupFilesDir, "fx-v4-link").delete(); File(ctx.noBackupFilesDir, "fx-v4-real").deleteRecursively()
            need(!dir.exists(), "fixture state directory removed")
        }
        else -> { say("FAIL unknown phase $phase"); throw FixtureFailure("unknown phase") }
        }
        say("END phase=$phase oks=$oks")
    }
}
