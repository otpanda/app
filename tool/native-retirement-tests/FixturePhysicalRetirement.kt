package app.otpanda

import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import android.system.Os
import java.io.File
import java.security.KeyStore
import java.nio.file.Files
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*

/** TEST ONLY, never product mounted. Synthetic files and keys in a disposable fixture UID.
 * This exercises the physical helper with a test closure gate, NOT the real root close handshake,
 * SQLite/SQLCipher closure, power loss, hardware backing, or whole-retirement completion.
 * Each phase must run in a fresh instrumentation process. */
internal class FixturePhysicalRetirement(context: Context, private val out: (String) -> Unit) {
    private val base = File(context.noBackupFilesDir, "fx-physical-retirement")
    private val isolated = object : ContextWrapper(context) {
        override fun getApplicationContext(): Context = this
        override fun getNoBackupFilesDir(): File = base
    }
    private val owner = "fx-physical-owner"
    private val install = "c".repeat(64)
    private val key = workspaceScopeKey(owner, install)
    private val otherKey = workspaceScopeKeyV2(owner, install, 1)
    private val ns = workspaceNamespace(key)
    private val otherNs = workspaceNamespace(otherKey)
    private val root get() = File(base, "otpanda-workspace-v1")
    private val db get() = File(root, "$key.db")
    private val otherDb get() = File(root, "$otherKey.db")
    private val blob get() = File(base, "otpanda-wrapping-key-v1/$ns.key")
    private val scope get() = WorkspaceScope(owner, install, 0, ns, db.path)
    private val intent get() = RetirementIntent("d".repeat(64), owner, install, scope, 0, RetireStep.SYNC_KEY_ABSENT, 1)
    private val wrapping get() = androidWrappingKeyCore(isolated)
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun alias(n: String) = "otpanda.wrapkey.v1.$n"
    private var closed = false
    private val gate = object : NativeWorkspaceClosure {
        override fun requireClosed(intent: RetirementIntent) { if (!closed) throw RotationUnavailable() }
    }
    private val physical get() = AndroidWorkspaceRetirement(isolated, wrapping, gate)
    private fun targets() = listOf("", "-wal", "-shm", "-journal").map { File(db.path + it) }
    private var oks = 0
    private fun say(s: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $s")
    private fun need(value: Boolean, label: String) {
        if (!value) { say("FAIL $label"); throw IllegalStateException(label) }
        oks++; say("ok $label")
    }
    private fun refused(f: () -> Any?) = runCatching { f() }.isFailure
    private fun wipe() {
        for (n in listOf(ns, otherNs)) ks().deleteEntry(alias(n))
        if (Files.isSymbolicLink(root.toPath())) Files.delete(root.toPath())
        base.deleteRecursively()
    }
    fun run(phase: String) {
        when (phase) {
            "ph-provision" -> {
                wipe(); root.mkdirs()
                wrapping.createIfAbsent(ns, ByteArray(32) { 7 }).first.fill(0)
                wrapping.createIfAbsent(otherNs, ByteArray(32) { 9 }).first.fill(0)
                targets().forEach { it.writeText("synthetic-not-sqlite") }
                otherDb.writeText("newer-scope-sentinel")
                need(blob.isFile && ks().containsAlias(alias(ns)), "old exact blob and real alias exist")
                need(targets().all { it.isFile }, "synthetic database and all sidecars exist")
                need(otherDb.isFile && ks().containsAlias(alias(otherNs)), "newer scope sentinel exists")
            }
            "ph-restart" -> {
                val old = wrapping.read(ns)
                need(old?.contentEquals(ByteArray(32) { 7 }) == true, "old wrapping key survives process restart")
                old?.fill(0)
                need(targets().all { it.readText() == "synthetic-not-sqlite" }, "all synthetic files survive restart")
                need(ks().containsAlias(alias(otherNs)), "newer alias survives restart")
            }
            "ph-denied" -> {
                need(refused { physical.workspaceKeyAbsent(intent) }, "unacknowledged test closure gate refuses key deletion")
                need(refused { physical.filesCleaned(intent) }, "unacknowledged test closure gate refuses file deletion")
                need(blob.isFile && ks().containsAlias(alias(ns)) && targets().all { it.isFile }, "closure refusal leaves physical data untouched")
                closed = true
                val bad = RetirementIntent(intent.id, owner, install, scope.copy(namespace = otherNs), 0, intent.step, 1)
                need(refused { physical.workspaceKeyAbsent(bad) }, "mismatched namespace is refused")
                need(ks().containsAlias(alias(otherNs)), "namespace refusal preserves newer key")
            }
            "ph-faults" -> {
                closed = true
                val wal = File(db.path + "-wal")
                wal.delete(); wal.mkdir()
                need(refused { physical.filesCleaned(intent) }, "directory at sidecar target is refused")
                need(db.isFile && File(db.path + "-shm").isFile, "prevalidation leaves earlier targets untouched")
                wal.delete(); Os.symlink(otherDb.path, wal.path)
                need(refused { physical.filesCleaned(intent) }, "symlink at sidecar target is refused")
                need(otherDb.readText() == "newer-scope-sentinel", "symlink target stays untouched")
                wal.delete(); wal.writeText("synthetic-not-sqlite")
                need(targets().all { it.isFile }, "fixture restored exact ordinary files")
            }
            "ph-path-faults" -> {
                closed = true
                val moved = File(base, "held-real-workspace")
                need(root.renameTo(moved), "fixture moved exact workspace directory")
                Os.symlink(moved.path, root.path)
                need(refused { physical.filesCleaned(intent) }, "symlinked workspace root is refused")
                need(refused { physical.workspaceKeyAbsent(intent) }, "symlinked workspace root refuses key deletion too")
                need(File(moved, "$key.db").isFile && ks().containsAlias(alias(ns)), "root-link refusal preserves real files and key")
                root.delete()
                need(moved.renameTo(root), "fixture restored workspace root")
                val other = RetirementIntent(intent.id, owner, install, scope.copy(epoch = 1, path = otherDb.path), 1, intent.step, 2)
                need(refused { physical.filesCleaned(other) }, "valid epoch1 scope key with epoch0 namespace is refused")
                need(otherDb.readText() == "newer-scope-sentinel" && db.isFile, "path refusal leaves both scopes untouched")
            }
            "ph-delete" -> {
                closed = true
                val k = physical.workspaceKeyAbsent(intent)
                need(k.intentId == intent.id && k.namespace == ns && k.owner == owner && k.install == install, "key receipt names exact captured identity")
                need(!blob.exists() && !ks().containsAlias(alias(ns)), "fresh Keystore reads exact alias absent and blob absent")
                val f = physical.filesCleaned(intent)
                need(f.intentId == intent.id && f.path == db.path, "file receipt names exact path and intent")
                need(targets().none { it.exists() }, "database and sidecars read back absent")
                need(otherDb.readText() == "newer-scope-sentinel" && ks().containsAlias(alias(otherNs)), "newer scope key and file remain")
            }
            "ph-replay" -> {
                need(!blob.exists() && !ks().containsAlias(alias(ns)) && targets().none { it.exists() }, "absence survives fresh process")
                need(refused { physical.filesCleaned(intent) }, "fresh process still requires closure acknowledgment before idempotent cleanup")
                closed = true
                need(physical.workspaceKeyAbsent(intent).namespace == ns, "exact absent key deletion is idempotent after new test gate")
                need(physical.filesCleaned(intent).path == db.path, "exact absent file cleanup is idempotent")
                need(wrapping.read(otherNs)?.contentEquals(ByteArray(32) { 9 }) == true, "newer wrapping key remains usable")
            }
            "ph-cleanup" -> {
                wipe()
                need(!base.exists() && listOf(ns, otherNs).none { ks().containsAlias(alias(it)) }, "fixture files and aliases cleaned")
            }
            else -> error("unknown physical fixture phase")
        }
        say("END phase=$phase oks=$oks")
    }
}
