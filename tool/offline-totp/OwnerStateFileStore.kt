package org.otpanda.totp

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.InputStream
import java.io.OutputStream

/** Durable owner metadata under noBackupFilesDir (not restored without its Keystore keys). One state document per owner key.
 * Hardened by StrictStateDir: read() is null ONLY for proven absence; every other condition (unreadable, directory or symlink in the way, sidecar without
 * base, listing failure) throws StateStoreUncertain. Writes fsync the file (AtomicFile), then the directory entry (and the parent when the directory is
 * created) and read the bytes back; any failure is outcome-uncertain, never absence. AtomicFile backup recovery is unchanged. Not rollback-proof against
 * code running as the app UID (documented limit). Contains no seed or key material. */
class OwnerStateFileStore internal constructor(dir: File, io: StateAtomicIo, sync: StateDirSync) : OwnerStateStore {
    constructor(context: Context) : this(File(context.noBackupFilesDir, "otpanda-custody-v2"), AndroidAtomicStateIo, AndroidStateDirSync)
    private val store = StrictStateDir(dir, 1_048_576, io, sync)
    override fun read(key: String): String? = store.read(key)
    override fun write(key: String, text: String) = store.write(key, text)
    override fun keys(): Set<String> = store.keys()
}
