package org.otpanda.totp

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.IOException
import java.security.SecureRandom

/** The admission document: one atomic file under noBackupFilesDir (excluded from backup and device transfer, never restored without the Keystore keys it relates to).
 * AtomicFile fsyncs the file; the directories are then confirmed with the platform dir sync, and a failed confirmation throws (the next read decides what was applied).
 * Contains no secret: owner id, install id, epoch, scope states and the canary id. UNVERIFIED on a device. */
class AndroidWorkspaceAdmissionDocs(context: Context, private val dirSync: DirSync = AndroidDirSync()) : AdmissionDocs {
    private val dir = File(context.noBackupFilesDir, "otpanda-workspace-admission-v1")
    private val file get() = AtomicFile(File(dir, "admission"))
    /** Absent only when the file system definitely says so (admissionDocPresence). Any open failure, including FileNotFoundException on an existing unreadable file or directory, is thrown, never null. */
    override fun read(): String? {
        if (admissionDocPresence(dir) == DocPresence.ABSENT) return null
        return file.openRead().use { s -> val b = readBounded(s, 65_537); require(b.size <= 65_536); String(b, Charsets.UTF_8) }
    }
    override fun write(text: String) {
        check(dir.isDirectory || dir.mkdir() || dir.isDirectory) { "admission directory unavailable" }
        val atomic = file
        val out = atomic.startWrite()
        try { out.write(text.toByteArray(Charsets.UTF_8)); atomic.finishWrite(out) } catch (e: Exception) { atomic.failWrite(out); throw e }
        dir.parentFile?.let { dirSync.sync(it) }; dirSync.sync(dir)
    }
}

/** The create-only canary, in its own directory, with the existing install-id machinery (locks, temp file, atomic rename, directory sync). */
class NoBackupWorkspaceCanary(context: Context) : InstallIdStore by InstallIdFile(File(context.noBackupFilesDir, "otpanda-workspace-canary-v1"), AndroidDirSync())

/** Private database path: noBackup, one directory, file name from the scope key only. Dart never supplies any part of it. */
fun androidWorkspacePathFor(context: Context): (String) -> String {
    val dir = File(context.noBackupFilesDir, "otpanda-workspace-v1")
    return { key -> require(Regex("[0-9a-f]{64}").matches(key)); File(dir, "$key.db").path }
}

/** mkdir of the private database directory, then base and directory confirmed durable. An existing non-directory fails closed. */
fun androidPrepareWorkspaceDir(context: Context, dirSync: DirSync = AndroidDirSync()): () -> Unit = {
    val dir = File(context.noBackupFilesDir, "otpanda-workspace-v1")
    if (!dir.isDirectory && !dir.mkdir() && !dir.isDirectory) throw IOException("workspace directory unavailable")
    dir.parentFile?.let { dirSync.sync(it) }; dirSync.sync(dir)
}

fun newCanaryId(): String {
    val b = ByteArray(32).also { SecureRandom().nextBytes(it) }
    return java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(b) // 43 chars, passes validInstallId
}

/** Strict committed/pending digest store, one document `otpanda-admission-anchor-v1\ncommitted <64 hex|->\npending <64 hex|->\n` in [StrictStateDir] (atomic replace, directory sync, byte readback).
 * Missing document = uninitialised (null/null): never a guess at an earlier digest. Any malformed, oversized or unreadable document throws, so the ledger fails closed (UNAVAILABLE).
 * prepare/commit are compare-and-set against the freshly read state: commit accepts only the announced pending digest (or the one already committed). Every write is read back by StrictStateDir.
 * GUARANTEE: replacement or rollback of the admission document while THIS directory is intact is detected. NOT guaranteed: rollback of the whole app directory or device, or removal of both. */
class StateDirDigestAnchor(private val dir: File, io: StateAtomicIo, dirSync: StateDirSync) : AdmissionDigestAnchor {
    private val store = StrictStateDir(dir, 512, io, dirSync)
    private val key = java.security.MessageDigest.getInstance("SHA-256").digest("otpanda.admission.digest-anchor.v1".toByteArray()).joinToString("") { "%02x".format(it) }
    private val lock = Any()
    private val hex = Regex("[0-9a-f]{64}")
    private fun parse(t: String): AnchorState {
        val l = t.split('\n')
        if (l.size != 4 || l[3].isNotEmpty() || l[0] != "otpanda-admission-anchor-v1" || !l[1].startsWith("committed ") || !l[2].startsWith("pending ")) throw IOException("anchor malformed")
        fun f(s: String): String? = if (s == "-") null else if (hex.matches(s)) s else throw IOException("anchor malformed")
        return AnchorState(f(l[1].removePrefix("committed ")), f(l[2].removePrefix("pending ")))
    }
    private fun enc(c: String?, p: String?) = "otpanda-admission-anchor-v1\ncommitted ${c ?: "-"}\npending ${p ?: "-"}\n"
    override fun read(): AnchorState = synchronized(lock) { store.read(key)?.let(::parse) ?: AnchorState(null, null) }
    override fun prepare(digest: String) = synchronized(lock) {
        require(hex.matches(digest)); val cur = read()
        store.write(key, enc(cur.committed, digest))
        val back = read(); if (back.committed != cur.committed || back.pending != digest) throw IOException("anchor readback differs")
    }
    override fun commit(digest: String) = synchronized(lock) {
        require(hex.matches(digest)); val cur = read()
        if (cur.committed == digest && cur.pending == null) return@synchronized
        if (cur.pending != digest && cur.committed != digest) throw IOException("anchor commit does not match the announced digest")
        store.write(key, enc(digest, null))
        val back = read(); if (back.committed != digest || back.pending != null) throw IOException("anchor readback differs")
    }
}

/** The production anchor: its own directory under noBackupFilesDir, a sibling of (NEVER inside) the admission document directory, written with android.util.AtomicFile and directory fsync. UNVERIFIED on a device. */
fun androidAdmissionDigestAnchor(context: Context): AdmissionDigestAnchor =
    StateDirDigestAnchor(File(context.noBackupFilesDir, "otpanda-workspace-admission-anchor-v1"), AndroidAtomicStateIo, AndroidStateDirSync)

/** One admission core, hence one anchor writer, per install per process. The anchor's compare-and-set is per instance, so a second core over the same files could overwrite a pending digest or
 * recover stale state. A second claim throws. NOT a cross-process guard (a second process over the same files is unprotected) and not a replacement for the single lifecycle lane. */
object AdmissionOwnership {
    private val claimed = HashSet<String>()
    @Synchronized fun claim(root: File) { val k = root.canonicalPath; check(claimed.add(k)) { "a workspace admission core already exists for this install" } }
    /** Tests and fixtures that simulate a restart inside one process only. */
    @Synchronized fun releaseForRestartSimulation(root: File) { claimed.remove(root.canonicalPath) }
}

/** The ONLY production way to build the admission core: the digest anchor is not optional here, and only one core may exist per install per process. */
fun androidWorkspaceAdmissionCore(context: Context, installIds: InstallIdStore, ownerState: (String) -> CustodyOwnerState): WorkspaceAdmissionCore = AdmissionOwnership.claim(context.noBackupFilesDir).let { WorkspaceAdmissionCore(
    AndroidWorkspaceAdmissionDocs(context), NoBackupWorkspaceCanary(context), installIds, ownerState, androidWorkspacePathFor(context), ::newCanaryId, androidPrepareWorkspaceDir(context), androidAdmissionDigestAnchor(context),
) }
