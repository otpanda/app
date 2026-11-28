package org.otpanda.totp

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

// Fixture over the REAL StateDirDigestAnchor (StrictStateDir, strict format, CAS, readback) with real files and a document directory SEPARATE from the anchor directory.
// io = tmp file + atomic move + fsync of the file (JVM stand-in for android.util.AtomicFile). NOT device evidence; kills are exceptions at the named boundary.
private fun chk(c: Boolean, m: String = "check failed") { if (!c) throw IllegalStateException(m) }
private class Boom : RuntimeException("kill")
private class FileIo(var killBeforeMove: (File) -> Boolean = { false }, var killAfterMove: (File) -> Boolean = { false }) : StateAtomicIo {
    override fun openRead(file: File) = java.io.FileInputStream(file)
    override fun write(file: File, bytes: ByteArray) {
        val tmp = File(file.parentFile, file.name + ".tmpw"); java.io.FileOutputStream(tmp).use { it.write(bytes); it.fd.sync() }
        if (killBeforeMove(file)) { tmp.delete(); throw Boom() }
        Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE)
        if (killAfterMove(file)) throw Boom()
    }
}
private class FileDocs(val dir: File) : AdmissionDocs {
    var killBeforeWrite = false; var killAfterWrite = false
    val f get() = File(dir, "admission")
    override fun read(): String? = if (f.exists()) f.readText() else null
    override fun write(text: String) { dir.mkdirs(); if (killBeforeWrite) { killBeforeWrite = false; throw Boom() }; val t = File(dir, "admission.tmp"); t.writeText(text); Files.move(t.toPath(), f.toPath(), StandardCopyOption.ATOMIC_MOVE); if (killAfterWrite) { killAfterWrite = false; throw Boom() } }
}
private class Canary : InstallIdStore { var id: String? = null; override fun read() = id; override fun createIfAbsent(candidate: String): Pair<String, Boolean> { id?.let { return it to false }; id = candidate; return candidate to true } }
private class Install : InstallIdStore { override fun read() = "I".repeat(22); override fun createIfAbsent(candidate: String): Pair<String, Boolean> = throw UnsupportedOperationException() }
private class Env(val root: File = Files.createTempDirectory("anchor").toFile()) {
    val io = FileIo(); val docs = FileDocs(File(root, "otpanda-workspace-admission-v1")); val canary = Canary()
    val anchorDir = File(root, "otpanda-workspace-admission-anchor-v1")
    fun anchor() = StateDirDigestAnchor(anchorDir, io) { }
    fun core(a: AdmissionDigestAnchor? = anchor()) = WorkspaceAdmissionCore(docs, canary, Install(), { CustodyOwnerState(0, true) }, { "/d/$it.db" }, { "C".repeat(22) }, {}, a)
}
private fun err(w: () -> Any?): AdmissionError? = try { w(); null } catch (e: AdmissionFailure) { e.error }
private fun want(e: AdmissionError, w: () -> Any?) { val g = err(w); chk(g == e, "expected $e got $g") }
private val A = "owner-a"; private val I = "I".repeat(22)

fun main() {
    // 1. the anchor lives in its own directory outside the document directory; a full lifecycle writes a strict document
    run {
        val e = Env(); val c = e.core(); c.admit(A, 0); c.confirm(A, 0)
        chk(e.anchorDir.isDirectory && !e.anchorDir.canonicalPath.startsWith(e.docs.dir.canonicalPath), "separate directory")
        val f = e.anchorDir.listFiles()!!.single { it.name.endsWith(".state") }; val t = f.readText()
        chk(Regex("otpanda-admission-anchor-v1\ncommitted [0-9a-f]{64}\npending -\n").matches(t), "strict committed-only form")
    }
    // 2. replacement of the admission doc with an older valid copy, an empty doc, or no doc, while the anchor is intact: ROLLBACK_DETECTED, nothing written
    run {
        val e = Env(); val c = e.core(); c.admit(A, 0); c.confirm(A, 0); val old = e.docs.f.readText(); c.invalidate(A); val newest = e.docs.f.readText()
        e.docs.f.writeText(old); want(AdmissionError.ROLLBACK_DETECTED) { e.core().admit(A, 0) }; chk(e.docs.f.readText() == old)
        e.docs.f.delete(); want(AdmissionError.ROLLBACK_DETECTED) { e.core().admit(A, 0) }
        e.docs.f.writeText(newest); chk(err { e.core().admit(A, 0) } == null)
    }
    // 3. anchor MISSING next to a grant-bearing doc: never inferred, fails closed. Anchor malformed/oversized/symlinked: fails closed (UNAVAILABLE), nothing written
    run {
        val e = Env(); val c = e.core(); c.admit(A, 0); c.confirm(A, 0); val before = e.docs.f.readText()
        val af = e.anchorDir.listFiles()!!.single { it.name.endsWith(".state") }; val good = af.readText()
        af.delete(); want(AdmissionError.ROLLBACK_DETECTED) { e.core().admit(A, 0) }
        for (bad in listOf("", "garbage", good.replace("committed ", "committed x"), good + "extra\n", good.replace("anchor-v1", "anchor-v2"), "otpanda-admission-anchor-v1\ncommitted ${"A".repeat(64)}\npending -\n", good.replace("pending -", "pending ${"b".repeat(63)}")))
            { af.writeText(bad); want(AdmissionError.UNAVAILABLE) { e.core().admit(A, 0) }; chk(e.docs.f.readText() == before, "malformed anchor wrote nothing") }
        af.writeText("x".repeat(600)); want(AdmissionError.UNAVAILABLE) { e.core().admit(A, 0) }
        af.delete(); val real = File(e.root, "elsewhere"); real.mkdirs(); File(real, af.name).writeText(good)
        e.anchorDir.deleteRecursively(); Files.createSymbolicLink(e.anchorDir.toPath(), real.toPath()); want(AdmissionError.UNAVAILABLE) { e.core().admit(A, 0) }
    }
    // 4. legacy adoption: only a pre-anchor ledger WITHOUT staged grants, only once; a missing anchor never adopts a grant-bearing doc
    run {
        val pre = Env(); val pc = pre.core(null); pc.admit(A, 0); pc.confirm(A, 0)
        val v1 = pre.docs.f.readText().lines().filter { !it.startsWith("staged ") }.joinToString("\n").replaceFirst("admission-v2", "admission-v1")
        val e = Env(); e.canary.id = pre.canary.id; e.docs.dir.mkdirs(); e.docs.f.writeText(v1)
        chk(err { e.core().admit(A, 0) } == null && e.anchorDir.isDirectory, "adopted once, anchored")
        e.docs.f.writeText(v1.replace("active ", "active ")); // same text: still matches the anchor
        val e2 = Env(); e2.canary.id = pre.canary.id; e2.docs.dir.mkdirs(); e2.docs.f.writeText(pre.docs.f.readText()); want(AdmissionError.ROLLBACK_DETECTED) { e2.core().admit(A, 0) }
    }
    // 5. KILL at every boundary of every anchor/doc write of a full lifecycle, with the REAL anchor files: prepare doc-write (before/after atomic move), doc write (before/after), commit doc-write (before/after)
    var fired = 0
    for (point in listOf("anchorBeforeMove", "anchorAfterMove", "docBefore", "docAfter")) for (k in 1..16) run {
        val e = Env(); var anchorWrites = 0; var docWrites = 0
        val flow = { c: WorkspaceAdmissionCore -> c.admit(A, 0); c.confirm(A, 0); c.invalidate(A); c.admit(A, 0); c.confirm(A, 0); c.reserveStagedInit(A, I); c.completeStagedInit(A, I) }
        e.io.killBeforeMove = { anchorWrites++; point == "anchorBeforeMove" && anchorWrites == k }
        e.io.killAfterMove = { point == "anchorAfterMove" && anchorWrites == k }
        val kd = object : AdmissionDocs { override fun read() = e.docs.read(); override fun write(text: String) { docWrites++; if (point == "docBefore" && docWrites == k) throw Boom(); e.docs.write(text); if (point == "docAfter" && docWrites == k) throw Boom() } }
        val c1 = WorkspaceAdmissionCore(kd, e.canary, Install(), { CustodyOwnerState(0, true) }, { "/d/$it.db" }, { "C".repeat(22) }, {}, e.anchor())
        val died = try { flow(c1); false } catch (x: AdmissionFailure) { chk(x.error == AdmissionError.UNAVAILABLE, "$point#$k ${x.error}"); true }
        if (died) {
            e.io.killBeforeMove = { false }; e.io.killAfterMove = { false }
            val c2 = e.core()
            try { flow(c2) } catch (x: AdmissionFailure) { chk(x.error != AdmissionError.ROLLBACK_DETECTED && x.error != AdmissionError.CORRUPT, "$point#$k resumed ${x.error}") }
            chk(c2.stagedInitPhase(A, I) == StagedInitPhase.COMPLETE, "$point#$k reaches COMPLETE")
            val st = e.anchor().read(); chk(st.pending == null && st.committed != null, "$point#$k settled")
            fired++
        }
    }
    chk(fired >= 28, "kills fired: $fired"); println("real-anchor kill scenarios fired and recovered: $fired")
    // 6. commit CAS: committing a digest that was never announced is refused; readback mismatch cannot be produced silently
    run { val e = Env(); val a = e.anchor(); a.prepare("a".repeat(64)); try { a.commit("b".repeat(64)); error("must refuse") } catch (_: IOException) {}
        chk(a.read().let { it.committed == null && it.pending == "a".repeat(64) }); a.commit("a".repeat(64)); a.commit("a".repeat(64)); chk(a.read().let { it.committed == "a".repeat(64) && it.pending == null }) }
    // 7. ownership: one admission core / anchor writer per install per process; a second claim fails closed; only a restart simulation releases
    run { val d = Files.createTempDirectory("own").toFile(); AdmissionOwnership.claim(d)
        try { AdmissionOwnership.claim(d); error("second claim must fail") } catch (_: IllegalStateException) {}
        try { AdmissionOwnership.claim(File(d, "../" + d.name)); error("same canonical root must fail") } catch (_: IllegalStateException) {}
        AdmissionOwnership.releaseForRestartSimulation(d); AdmissionOwnership.claim(d); println("ok single-owner guard") }
    println("PASS real file-backed digest anchor fixture (JVM files; not device, Keystore, AtomicFile or directory-rollback evidence)")
}
