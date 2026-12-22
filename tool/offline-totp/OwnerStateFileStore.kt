package org.otpanda.totp

import android.content.Context
import android.util.AtomicFile
import java.io.File

/** Durable owner metadata under noBackupFilesDir (not restored without its Keystore keys). One atomic file per owner key. Contains no seed.
 * Unlistable directory or unreadable file throws, so custody fails closed. NOT rollback-proof against someone who can replace files in the app's
 * private directory: that is outside the app sandbox guarantees and is a documented limit, not mitigated here. */
class OwnerStateFileStore(context: Context) : OwnerStateStore {
    private val dir = File(context.noBackupFilesDir, "otpanda-custody-v2")
    private fun file(key: String): AtomicFile {
        require(key.matches(Regex("[0-9a-f]{64}")))
        return AtomicFile(File(dir, "$key.state"))
    }
    override fun read(key: String): String? {
        if (!CustodyStateFiles.shouldRead(dir, key)) return null
        return file(key).openRead().use { s ->
            val bytes = readBounded(s, 1_048_577)
            require(bytes.size <= 1_048_576)
            Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(bytes)).toString()
        }
    }

    override fun readSettled(key: String): String? = CustodyStateFiles.readSettled(dir, key, 1_048_576)

    override fun write(key: String, text: String) {
        check(dir.isDirectory || dir.mkdirs()) { "State directory unavailable" }
        val atomic = file(key)
        val stream = atomic.startWrite()
        try { stream.write(text.toByteArray(Charsets.UTF_8)); atomic.finishWrite(stream) } catch (e: Exception) { atomic.failWrite(stream); throw e }
    }

    override fun writeLogoutChecked(key: String, text: String) {
        write(key, text)
        confirmLogoutChecked(key, text)
    }

    override fun confirmLogoutChecked(key: String, text: String) {
        require(key.matches(Regex("[0-9a-f]{64}")))
        val target = File(dir, "$key.state").toPath()
        if (read(key) != text) throw java.io.IOException("logout custody write mismatch")
        java.nio.channels.FileChannel.open(target, java.nio.file.StandardOpenOption.WRITE, java.nio.file.LinkOption.NOFOLLOW_LINKS).use { it.force(true) }
        val sync = AndroidDirSync()
        sync.sync(dir)
        sync.sync(dir.parentFile ?: throw java.io.IOException("logout custody directory unavailable"))
        if (read(key) != text) throw java.io.IOException("logout custody write mismatch")
    }

    override fun keys(): Set<String> = CustodyStateFiles.keys(dir)
}
