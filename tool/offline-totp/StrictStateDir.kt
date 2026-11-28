package org.otpanda.totp

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.file.Files
import java.nio.file.LinkOption

/** Atomic file I/O seam. Android uses android.util.AtomicFile (its own backup recovery is kept as is); JVM tests use a fake. */
interface StateAtomicIo {
    fun openRead(file: File): InputStream
    /** Whole-document atomic replace through ONE platform handle (start, write, finish; fail on error). Throws on any failure. */
    fun write(file: File, bytes: ByteArray)
}

/** fsync of a directory entry table. Android: Os.open(O_RDONLY)+Os.fsync. Must throw on failure. */
fun interface StateDirSync { fun sync(dir: File) }

/** Raised for every uncertain outcome. After a write, it means the stored state is UNKNOWN (old, new or recovering), never "not written". */
class StateStoreUncertain(message: String, cause: Throwable? = null) : IOException(message, cause)

/**
 * One directory of `<64 hex>.state` documents, one per key, over [StateAtomicIo].
 *
 * Presence contract: read() returns null ONLY after proving definitive absence: the directory is missing, or it is a real directory (not a symlink)
 * whose complete listing holds no entry for the key (base file or any `<key>.state.*` sidecar). Anything else (unreadable file, directory or symlink in
 * the way, sidecar without a base, listing failure, over-size, malformed UTF-8) throws [StateStoreUncertain] and is never null.
 *
 * Write contract: the document is size-checked against the read limit, written through the atomic seam, the directory (and the parent when the
 * directory was just created) is fsynced, and the stored bytes are read back and compared. Any failure is [StateStoreUncertain]; it never claims the
 * previous or the new state.
 */
class StrictStateDir(
    private val dir: File,
    private val maxBytes: Int,
    private val io: StateAtomicIo,
    private val dirSync: StateDirSync,
) {
    private val keyRe = Regex("[0-9a-f]{64}")
    private val sidecars = setOf("bak", "new")
    private fun target(key: String): File { require(keyRe.matches(key)); return File(dir, "$key.state") }
    private fun nofollow(f: File) = f.toPath()
    private fun missing(f: File) = Files.notExists(nofollow(f), LinkOption.NOFOLLOW_LINKS)
    private fun realDir(f: File) = Files.isDirectory(nofollow(f), LinkOption.NOFOLLOW_LINKS)

    private fun decode(bytes: ByteArray): String = try {
        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
    } catch (e: java.nio.charset.CharacterCodingException) { throw StateStoreUncertain("State document is not valid UTF-8", e) }

    private fun list(): Array<File> {
        if (!realDir(dir)) throw StateStoreUncertain("State directory is not a plain directory")
        return dir.listFiles() ?: throw StateStoreUncertain("State directory unreadable")
    }

    private fun entriesFor(key: String, files: Array<File>) = files.filter { it.name == "$key.state" || it.name.startsWith("$key.state.") }

    private fun guardEntries(f: File) {
        for (name in listOf(f.name) + sidecars.map { "${f.name}.$it" }) {
            val e = File(f.parentFile, name)
            if (Files.isSymbolicLink(nofollow(e))) throw StateStoreUncertain("State entry is a symlink")
            if (Files.isDirectory(nofollow(e), LinkOption.NOFOLLOW_LINKS)) throw StateStoreUncertain("State entry is a directory")
        }
    }

    fun read(key: String): String? {
        val f = target(key)
        // Validate BEFORE any platform read: AtomicFile recovery renames and reads through whatever is there, and a symlinked directory
        // or sidecar would be followed. Only a plain directory with regular (or absent) base/.bak/.new files reaches the platform read.
        if (missing(dir)) return null
        if (!realDir(dir)) throw StateStoreUncertain("State directory is not a plain directory")
        guardEntries(f)
        try {
            io.openRead(f).use { s ->
                val bytes = readBounded(s, maxBytes + 1)
                if (bytes.size > maxBytes) throw StateStoreUncertain("State document over limit")
                return decode(bytes)
            }
        } catch (e: StateStoreUncertain) { throw e
        } catch (e: java.io.FileNotFoundException) {
            // FileNotFoundException also means permission denied, a directory in the way, or a vanished race. Prove absence or fail.
            if (missing(dir)) return null
            val present = entriesFor(key, list())
            if (present.isEmpty() && missing(f)) return null
            throw StateStoreUncertain("State file present but not readable", e)
        } catch (e: Exception) { throw StateStoreUncertain("State read failed", e) }
    }

    fun write(key: String, text: String) {
        val f = target(key)
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size > maxBytes) throw IllegalArgumentException("State document over limit")
        try {
            val parent = dir.parentFile ?: throw StateStoreUncertain("State directory has no parent")
            if (Files.isSymbolicLink(nofollow(dir))) throw StateStoreUncertain("State directory is a symlink")
            if (missing(dir)) {
                if (!realDir(parent) && !parent.mkdirs()) throw StateStoreUncertain("State parent unavailable")
                if (!dir.mkdir() && !realDir(dir)) throw StateStoreUncertain("State directory unavailable")
                dirSync.sync(dir); dirSync.sync(parent)
            }
            if (!realDir(dir)) throw StateStoreUncertain("State directory is not a plain directory")
            guardEntries(f)
            io.write(f, bytes)
            dirSync.sync(dir)
            val back = io.openRead(f).use { readBounded(it, maxBytes + 1) }
            if (!back.contentEquals(bytes)) throw StateStoreUncertain("State readback differs")
        } catch (e: StateStoreUncertain) { throw e
        } catch (e: IllegalArgumentException) { throw e
        } catch (e: Exception) { throw StateStoreUncertain("State write outcome unknown", e) }
    }

    fun keys(): Set<String> {
        if (missing(dir)) return emptySet()
        val out = mutableSetOf<String>()
        for (file in list()) {
            val n = file.name
            val i = n.indexOf(".state")
            if (i != 64 || !keyRe.matches(n.substring(0, 64))) continue
            val rest = n.substring(70)
            if (rest.isEmpty()) { out.add(n.substring(0, 64)); continue }
            if (rest.startsWith(".") && rest.substring(1) in sidecars) { out.add(n.substring(0, 64)); continue }
            throw StateStoreUncertain("Unrecognised state sidecar")
        }
        return out
    }
}
