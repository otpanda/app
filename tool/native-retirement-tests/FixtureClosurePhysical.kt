package app.otpanda

import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import java.io.File
import java.security.KeyStore
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*

/** Disposable fixture only. Real persisted closure/WAL/admission/Keystore/file adapters,
 * synthetic session binding and custody state, no SQLCipher handles or network.
 * An acknowledged closure here is a test caller assertion, not product-root closure. */
internal class FixtureClosurePhysical(context: Context, private val out: (String) -> Unit) {
    private val base = File(context.noBackupFilesDir, "fx-closure-physical")
    private val isolated = object : ContextWrapper(context) {
        override fun getApplicationContext(): Context = this
        override fun getNoBackupFilesDir(): File = base
    }
    private val owner = "fx-closure-owner"
    private val install = "e".repeat(64)
    private val root get() = File(base, "otpanda-workspace-v1")
    private val key = workspaceScopeKey(owner, install)
    private val ns = workspaceNamespace(key)
    private val db get() = File(root, "$key.db")
    private val blob get() = File(base, "otpanda-wrapping-key-v1/$ns.key")
    private val wrapping get() = androidWrappingKeyCore(isolated)
    private val ids get() = NoBackupInstallIdStore(isolated)
    private fun admission() = AdmissionOwnership.releaseForRestartSimulation(isolated.noBackupFilesDir).let { androidWorkspaceAdmissionCore(isolated, ids) { CustodyOwnerState(0, true) } }
    private fun core() = NativeRotationCore(RotationWal(File(base, "wal").toPath()), AndroidRotationKeys())
    private fun outer() = NativeOuterIntentFile(File(base, "outer").toPath())
    private fun closure(c: NativeRotationCore, a: WorkspaceAdmissionCore) = NativeRetirementClosure(c, a, outer(), { install to 0L }) {}
    private fun files() = listOf("", "-wal", "-shm", "-journal").map { File(db.path + it) }
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private var oks = 0
    private fun say(s: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $s")
    private fun need(v: Boolean, label: String) { if (!v) { say("FAIL $label"); error(label) }; oks++; say("ok $label") }
    private fun unavailable(f: () -> Any?): Boolean = try { f(); false } catch (_: RotationUnavailable) { true }
    private fun stale(f: () -> Any?): Boolean = try { f(); false } catch (_: RotationStale) { true }
    private fun intact() = blob.isFile && ks().containsAlias("otpanda.wrapkey.v1.$ns") && files().all { it.isFile }
    private fun wipe() {
        val aliasFile = File(base, "session-alias")
        if (aliasFile.isFile) ks().deleteEntry(aliasFile.readText())
        ks().deleteEntry("otpanda.wrapkey.v1.$ns")
        base.deleteRecursively()
    }
    fun run(phase: String) {
        when (phase) {
            "cl-provision" -> {
                wipe(); check(base.mkdirs())
                ids.createIfAbsent(install)
                val a = admission(); val scope = a.admit(owner, 0).scope
                check(scope.path == db.path && scope.namespace == ns)
                wrapping.createIfAbsent(ns, ByteArray(32) { 13 }).first.fill(0)
                files().forEach { it.writeText("synthetic-not-sqlite") }
                a.confirm(owner, 0)
                val c = core(); val r = c.prepare(); val ready = c.keyReady(r.id)
                File(base, "session-alias").writeText(r.alias)
                c.bindObserved(r.id, SessionBinding(owner, "synthetic-device", 0, ready.fingerprint!!)); c.commit(r.id)
                need(c.active()?.id == r.id, "synthetic bound native session persisted")
                need(a.selectedScope(owner) == scope, "real admission scope persisted")
                need(intact(), "real wrapping key and synthetic database sidecars provisioned")
            }
            "cl-capture" -> {
                val c = core(); val a = admission(); val cl = closure(c, a); val ch = cl.begin(); val i = ch.intent!!
                File(base, "old-nonce").writeText(ch.nonce)
                File(base, "outer-id").writeText(ch.outer.id)
                val p = AndroidWorkspaceRetirement(isolated, wrapping, cl)
                need(ch.generation == 1L && ch.outer.workspaceId == i.id, "actual closure captures exact durable retirement")
                need(unavailable { p.workspaceKeyAbsent(i) }, "actual unacknowledged closure refuses key effect")
                need(unavailable { cl.withCleanup { p.filesCleaned(i) } }, "actual barrier refuses file effect before acknowledgment")
                need(stale { cl.acknowledge(ch.outer.id, ch.generation, "wrong") }, "wrong nonce refused by actual closure")
                need(intact(), "capture and refusal preserve physical files and key")
            }
            "cl-acknowledge" -> {
                val cl = closure(core(), admission()); val ch = cl.begin()
                need(ch.outer.id == File(base, "outer-id").readText(), "restart recovers same outer identity")
                need(ch.nonce != File(base, "old-nonce").readText(), "restart generates fresh engine challenge")
                need(stale { cl.acknowledge(ch.outer.id, ch.generation, File(base, "old-nonce").readText()) }, "prior process nonce refused")
                cl.acknowledge(ch.outer.id, ch.generation, ch.nonce)
                need(cl.withCleanup { it == owner }, "actual acknowledged barrier permits exact owner lane")
                File(base, "old-nonce").writeText(ch.nonce)
                need(intact(), "acknowledgment alone has no physical effect")
            }
            "cl-restart-delete" -> {
                val cl = closure(core(), admission()); val ch = cl.begin(); val i = ch.intent!!
                val p = AndroidWorkspaceRetirement(isolated, wrapping, cl)
                need(unavailable { cl.withCleanup { p.workspaceKeyAbsent(i) } }, "prior process acknowledgment not durable permission")
                need(stale { cl.acknowledge(ch.outer.id, ch.generation, File(base, "old-nonce").readText()) }, "last acknowledged nonce refused after restart")
                need(intact(), "restart refusal preserves real key and files")
                cl.acknowledge(ch.outer.id, ch.generation, ch.nonce)
                cl.detach()
                need(unavailable { cl.withCleanup { p.filesCleaned(i) } }, "detach invalidates actual closure acknowledgment")
                val fresh = cl.begin(); cl.acknowledge(fresh.outer.id, fresh.generation, fresh.nonce)
                val k = cl.withCleanup { p.workspaceKeyAbsent(fresh.intent!!) }
                val f = cl.withCleanup { p.filesCleaned(fresh.intent!!) }
                need(k.intentId == i.id && k.namespace == ns && f.intentId == i.id && f.path == db.path, "actual closure lane returns exact physical receipts")
                need(!blob.exists() && !ks().containsAlias("otpanda.wrapkey.v1.$ns") && files().none { it.exists() }, "fresh reads prove exact physical key and file absence")
                need(outer().read()?.localRetired == false, "helper receipts do not manufacture whole local completion")
            }
            "cl-replay" -> {
                val cl = closure(core(), admission()); val ch = cl.begin(); val p = AndroidWorkspaceRetirement(isolated, wrapping, cl)
                need(unavailable { cl.withCleanup { p.filesCleaned(ch.intent!!) } }, "absent files still require fresh acknowledgment")
                cl.acknowledge(ch.outer.id, ch.generation, ch.nonce)
                need(cl.withCleanup { p.workspaceKeyAbsent(ch.intent!!).namespace } == ns, "acknowledged exact key absence replay succeeds")
                need(cl.withCleanup { p.filesCleaned(ch.intent!!).path } == db.path, "acknowledged exact file absence replay succeeds")
                need(outer().read()?.completed == false, "replay leaves whole terminal completion owed")
            }
            "cl-cleanup" -> { wipe(); need(!base.exists() && !ks().containsAlias("otpanda.wrapkey.v1.$ns"), "fixture files and exact wrapping alias cleaned") }
            else -> error("unknown closure fixture phase")
        }
        say("END phase=$phase oks=$oks")
    }
}
