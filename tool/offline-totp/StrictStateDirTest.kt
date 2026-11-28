package org.otpanda.totp

import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.InputStream
import java.nio.file.Files

// JVM tests of the presence/durability contract against a fake that models legacy AtomicFile (base + .bak recovery). NOT Android file-system evidence.
private fun must(ok: Boolean, what: String) { if (!ok) throw AssertionError("FAIL $what"); println("ok $what") }
private fun uncertain(what: String, f: () -> Any?) {
    try { f(); throw AssertionError("FAIL $what: no throw") } catch (_: StateStoreUncertain) { println("ok $what") }
}
private val K = "a".repeat(64)

private open class FakeIo : StateAtomicIo {
    var denyRead = false
    var corruptWrite = false
    var failFinish = false
    override fun openRead(file: File): InputStream {
        if (denyRead) throw FileNotFoundException("EACCES")
        val bak = File(file.path + ".bak")
        if (bak.exists()) { file.delete(); bak.renameTo(file) }
        return FileInputStream(file)
    }
    override fun write(file: File, bytes: ByteArray) {
        val bak = File(file.path + ".bak")
        if (file.exists() && !bak.exists()) file.renameTo(bak) else if (bak.exists()) file.delete()
        try {
            file.writeBytes(if (corruptWrite) bytes + 1 else bytes)
            if (failFinish) throw java.io.IOException("finish")
            bak.delete()
        } catch (e: Exception) { file.delete(); bak.renameTo(file); throw e }
    }
}

fun main() {
    val root = Files.createTempDirectory("strict").toFile()
    fun mk(name: String, max: Int = 64, io: FakeIo = FakeIo(), sync: StateDirSync = StateDirSync { }): Pair<StrictStateDir, File> {
        val d = File(root, name); return StrictStateDir(d, max, io, sync) to d
    }
    // absence
    mk("none").let { (s, _) -> must(s.read(K) == null, "missing directory is absence"); must(s.keys().isEmpty(), "missing directory has no keys") }
    mk("empty").let { (s, d) -> d.mkdirs(); must(s.read(K) == null, "empty directory is absence") }
    // read/write round trip with durability calls
    run {
        val calls = mutableListOf<String>()
        val (s, d) = mk("rt") { calls.add(it.name) }
        s.write(K, "hello")
        must(s.read(K) == "hello", "write then read")
        must(calls == listOf("rt", root.name, "rt"), "new directory: dir and parent fsynced, then dir after rename ($calls)")
        calls.clear(); s.write(K, "again")
        must(calls == listOf("rt"), "existing directory: only directory fsync after write")
        must(s.keys() == setOf(K), "keys lists written key")
    }
    // uncertainty is never null
    run {
        val io = FakeIo(); val (s, d) = mk("perm", io = io); s.write(K, "x")
        io.denyRead = true; uncertain("FileNotFoundException with file present is uncertain") { s.read(K) }
    }
    run { val (s, d) = mk("dirinway"); File(d, "$K.state").mkdirs(); uncertain("directory at target is uncertain") { s.read(K) } }
    run {
        val (s, d) = mk("link"); d.mkdirs(); val real = File(root, "real.txt"); real.writeText("x")
        Files.createSymbolicLink(File(d, "$K.state").toPath(), real.toPath()); uncertain("symlink at target is uncertain") { s.read(K) }
    }
    run { val (s, d) = mk("onlynew"); d.mkdirs(); File(d, "$K.state.new").writeText("partial"); uncertain("sidecar without base is uncertain, not null") { s.read(K) } }
    run { val (s, d) = mk("file-dir"); d.writeText("not a dir"); uncertain("directory path is a file: read") { s.read(K) }; uncertain("directory path is a file: keys") { s.keys() }; uncertain("directory path is a file: write") { s.write(K, "x") } }
    run {
        val d = File(root, "symdir"); val real = File(root, "realdir"); real.mkdirs(); Files.createSymbolicLink(d.toPath(), real.toPath())
        val s = StrictStateDir(d, 64, FakeIo(), StateDirSync { })
        uncertain("symlinked directory: read") { s.read(K) }; uncertain("symlinked directory: write") { s.write(K, "x") }; uncertain("symlinked directory: keys") { s.keys() }
    }
    // symlink validation happens BEFORE the platform read (readable target behind the link must not be returned)
    run {
        val d = File(root, "lnkdir"); val real = File(root, "lnkreal"); real.mkdirs(); File(real, "$K.state").writeText("secret")
        Files.createSymbolicLink(d.toPath(), real.toPath())
        val reads = mutableListOf<String>()
        val io = object : FakeIo() { override fun openRead(file: File): InputStream { reads.add(file.name); return super.openRead(file) } }
        val s = StrictStateDir(d, 64, io, StateDirSync { })
        uncertain("symlinked state dir with readable target is not read") { s.read(K) }
        must(reads.isEmpty(), "platform read never ran through the symlinked directory")
    }
    run {
        val (_, d) = mk("bakln"); d.mkdirs(); val outside = File(root, "outside.txt"); outside.writeText("outside")
        Files.createSymbolicLink(File(d, "$K.state.bak").toPath(), outside.toPath())
        val reads = mutableListOf<String>()
        val io = object : FakeIo() { override fun openRead(file: File): InputStream { reads.add(file.name); return super.openRead(file) } }
        val s = StrictStateDir(d, 64, io, StateDirSync { })
        uncertain(".bak symlink is refused before recovery") { s.read(K) }
        must(reads.isEmpty() && outside.readText() == "outside" && Files.isSymbolicLink(File(d, "$K.state.bak").toPath()), "no recovery rename or read happened")
        uncertain(".bak symlink is refused for write") { s.write(K, "x") }
        File(d, "$K.state.new").mkdirs(); File(d, "$K.state.bak").delete()
        uncertain("directory sidecar is refused") { s.read(K) }
    }
    // AtomicFile backup recovery preserved
    run {
        val (s, d) = mk("bak"); d.mkdirs(); File(d, "$K.state.bak").writeText("old")
        must(s.keys() == setOf(K), "backup-only key is listed")
        must(s.read(K) == "old", "backup is recovered by the platform read path")
    }
    // oversize and encoding
    run {
        val (s, d) = mk("size", max = 4)
        try { s.write(K, "12345"); throw AssertionError("FAIL oversize write accepted") } catch (_: IllegalArgumentException) { println("ok oversize write refused") }
        must(!File(d, "$K.state").exists(), "oversize write left nothing")
        d.mkdirs(); File(d, "$K.state").writeText("12345"); uncertain("oversize document read is uncertain") { s.read(K) }
        File(d, "$K.state").writeBytes(byteArrayOf(0xff.toByte())); uncertain("malformed UTF-8 is uncertain, not replaced") { s.read(K) }
    }
    // write failures are uncertain and keep the previous document
    run {
        val io = FakeIo(); val (s, d) = mk("fail", io = io); s.write(K, "one")
        io.failFinish = true; uncertain("failed finish is uncertain") { s.write(K, "two") }
        io.failFinish = false; must(s.read(K) == "one", "failed write keeps previous document")
    }
    run {
        val io = FakeIo(); val (s, _) = mk("readback", io = io); io.corruptWrite = true
        uncertain("readback mismatch is uncertain") { s.write(K, "abc") }
    }
    run {
        var fail = false; val (s, _) = mk("sync", sync = StateDirSync { if (fail) throw java.io.IOException("fsync") })
        s.write(K, "one"); fail = true
        uncertain("directory fsync failure is uncertain") { s.write(K, "two") }
        fail = false; must(s.read(K) == "two", "after a failed directory fsync the state is observable, not assumed old")
    }
    run {
        val (s, d) = mk("keys"); d.mkdirs(); File(d, "$K.state").writeText("x"); File(d, "other.txt").writeText("y"); File(d, "${"b".repeat(64)}.state.new").writeText("z")
        must(s.keys() == setOf(K, "b".repeat(64)), "keys: states and known sidecars, unrelated names ignored")
        File(d, "${"c".repeat(64)}.state.weird").writeText("z"); uncertain("unknown sidecar suffix is uncertain") { s.keys() }
    }
    root.deleteRecursively()
    println("PASS StrictStateDir")
}
