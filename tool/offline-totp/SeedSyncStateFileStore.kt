package org.otpanda.totp

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption

/** Durable seed-sync enrollment state under noBackupFilesDir, in its OWN directory (never the custody state directory). One atomic file per owner key.
 * Contains no key material, only opaque ids and aliases. Unlistable directory or unreadable file throws, so callers fail closed. Not rollback-proof against
 * code running as the app UID (same documented limit as OwnerStateFileStore). */
class SeedSyncStateFileStore(context: Context, private val dirSync: DirSync = AndroidDirSync()) : SyncStateStore {
    private val dir = File(context.noBackupFilesDir, "otpanda-seedsync-v1")
    private fun file(key: String): AtomicFile {
        require(key.matches(Regex("[0-9a-f]{64}")))
        return AtomicFile(File(dir, "$key.state"))
    }
    override fun read(key: String): String? = try {
        file(key).openRead().use { s ->
            val bytes = readBounded(s, 65_537)
            require(bytes.size <= 65_536)
            bytes.toString(Charsets.UTF_8)
        }
    } catch (e: java.io.FileNotFoundException) {
        // An inaccessible existing record or unresolved AtomicFile sidecar
        // cannot be used as evidence that this owner lacks enrollment.
        val base = dir.toPath()
        if (Files.notExists(base, LinkOption.NOFOLLOW_LINKS) ||
            (Files.isDirectory(base, LinkOption.NOFOLLOW_LINKS) &&
                listOf("$key.state", "$key.state.bak", "$key.state.new").all {
                    Files.notExists(base.resolve(it), LinkOption.NOFOLLOW_LINKS)
                })) null else throw e
    }

    override fun write(key: String, text: String) {
        check(dir.isDirectory || dir.mkdirs()) { "State directory unavailable" }
        val atomic = file(key)
        val stream = atomic.startWrite()
        try { stream.write(text.toByteArray(Charsets.UTF_8)); atomic.finishWrite(stream) } catch (e: Exception) { atomic.failWrite(stream); throw e }
    }

    override fun writeChecked(key: String, text: String) {
        require(key.matches(Regex("[0-9a-f]{64}")))
        check(dir.isDirectory || dir.mkdirs()) { "State directory unavailable" }
        val target = File(dir, "$key.state").toPath()
        // If a legacy AtomicFile backup survived, refuse rather than publish
        // state that a later recovery read might replace.
        if (!Files.notExists(File(dir, "$key.state.bak").toPath(), LinkOption.NOFOLLOW_LINKS) ||
            !Files.notExists(File(dir, "$key.state.new").toPath(), LinkOption.NOFOLLOW_LINKS)) throw IOException("Ambiguous seed-sync state")
        val temp = Files.createTempFile(dir.toPath(), "$key-", ".staged")
        try {
            FileOutputStream(temp.toFile()).use { out ->
                out.write(text.toByteArray(Charsets.UTF_8))
                out.fd.sync()
            }
            Files.move(temp, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            confirmChecked(key, text)
        } finally { Files.deleteIfExists(temp) }
    }

    override fun confirmChecked(key: String, text: String) {
        require(key.matches(Regex("[0-9a-f]{64}")))
        if (read(key) != text) throw IOException("Seed-sync state mismatch")
        FileChannel.open(File(dir, "$key.state").toPath(), StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS).use { it.force(true) }
        dirSync.sync(dir)
        dirSync.sync(dir.parentFile ?: throw IOException("State parent unavailable"))
        if (read(key) != text) throw IOException("Seed-sync state changed")
    }

    override fun keys(): Set<String> {
        if (!dir.exists()) return emptySet()
        val files = dir.listFiles() ?: throw java.io.IOException("State directory unreadable")
        return files.map { it.name }.filter { it.endsWith(".state") }.map { it.removeSuffix(".state") }.filter { it.matches(Regex("[0-9a-f]{64}")) }.toSet()
    }
}
