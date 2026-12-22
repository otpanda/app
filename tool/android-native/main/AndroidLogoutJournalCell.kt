package app.otpanda

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.LinkOption
import java.nio.file.StandardOpenOption
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.otpanda.totp.AndroidDirSync
import org.otpanda.totp.DocPresence
import org.otpanda.totp.CustodyStateFiles
import org.otpanda.totp.admissionDocPresence
import org.otpanda.totp.readBounded

/** Dedicated encrypted journal cell. Not registered or called by the app yet.
 * Android's normal host lives in a single process. All instances here share
 * one lock; no other path may open or mutate this directory. A blank cell is
 * an authenticated tombstone, so clearing never races a new write or relies
 * on an unconfirmed file/key deletion. This never deletes a workspace. */
internal class AndroidLogoutJournalCell(context: Context, private val purpose: Purpose = Purpose.OPERATION) {
    enum class Purpose(val directory: String, val keyAlias: String, val domain: String) {
        OPERATION("otpanda-native-logout-journal-v1", "otpanda_logout_journal_v1", "otpanda-native-logout-journal/android/v1"),
        CREDENTIAL("otpanda-native-logout-credential-v1", "otpanda_logout_credential_v1", "otpanda-native-logout-credential/android/v1"),
    }
    companion object {
        private val lock = Any()
        private const val NAME = "pending"
        private const val MAX_VALUE = 28_000
        private const val IV = 12
        private const val TAG = 16
    }

    private val aad = purpose.domain.toByteArray(Charsets.UTF_8)
    private val dir = File(context.noBackupFilesDir, purpose.directory)
    private val target = File(dir, NAME)
    private val dirs = AndroidDirSync()
    private val file get() = AtomicFile(target)

    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = store.getKey(purpose.keyAlias, null)
        if (existing != null) return existing as? SecretKey ?: throw IOException("logout journal key type")
        if (!create) throw IOException("logout journal key unavailable")
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(purpose.keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }

    private fun forcePublished() {
        FileChannel.open(target.toPath(), StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS).use { it.force(true) }
        dirs.sync(dir)
        dirs.sync(dir.parentFile ?: throw IOException("logout journal directory unavailable"))
    }

    private fun readPresent(): String? = decode(file.openRead().use { readBounded(it, 1 + IV + TAG + MAX_VALUE + 1) })

    private fun decode(bytes: ByteArray): String? {
        require(bytes.size in (1 + IV + TAG)..(1 + IV + TAG + MAX_VALUE) && bytes[0] == 1.toByte())
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, bytes.copyOfRange(1, 1 + IV)))
        cipher.updateAAD(aad)
        val plain = cipher.doFinal(bytes.copyOfRange(1 + IV, bytes.size))
        return try {
            if (plain.isEmpty()) null else Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(plain)).toString()
        } finally { plain.fill(0) }
    }

    /** An unreadable present file, partial publication or missing key throws.
     * Force the visible bytes before a fresh process can treat them as proof. */
    fun read(): String? = synchronized(lock) {
        when (admissionDocPresence(dir, NAME)) {
            DocPresence.ABSENT -> null
            DocPresence.UNKNOWN -> throw IOException("logout journal presence unavailable")
            DocPresence.PRESENT -> {
                val value = readPresent()
                forcePublished()
                if (readPresent() != value) throw IOException("logout journal read mismatch")
                value
            }
        }
    }

    /** Qualification-only gate. Keep force/readback, but leave AtomicFile
     * recovery to the ordinary reader if publication is unsettled. */
    fun readSettled(): String? = synchronized(lock) {
        fun bytes() = CustodyStateFiles.readSettledAtomicPrimary(dir, NAME, 1 + IV + TAG + MAX_VALUE)
        val first = bytes() ?: return@synchronized null
        val value = decode(first)
        forcePublished()
        val second = bytes() ?: throw IOException("logout journal read mismatch")
        if (!first.contentEquals(second)) throw IOException("logout journal read mismatch")
        value
    }

    fun compareAndSwap(expected: String?, replacement: String?): Boolean = synchronized(lock) {
        val absent = admissionDocPresence(dir, NAME) == DocPresence.ABSENT
        if (read() != expected) return@synchronized false
        if (replacement == null && expected == null) return@synchronized true
        val plain = replacement?.toByteArray(Charsets.UTF_8) ?: ByteArray(0)
        val bytes = try {
            require(plain.size <= MAX_VALUE && (replacement == null || plain.isNotEmpty()))
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key(absent))
            cipher.updateAAD(aad)
            check(cipher.iv.size == IV)
            byteArrayOf(1) + cipher.iv + cipher.doFinal(plain)
        } finally { plain.fill(0) }
        if (!dir.isDirectory && !dir.mkdir() && !dir.isDirectory) throw IOException("logout journal directory unavailable")
        val atomic = file
        val out = atomic.startWrite()
        try {
            out.write(bytes)
            atomic.finishWrite(out)
        } catch (e: Exception) {
            atomic.failWrite(out)
            throw e
        }
        forcePublished()
        if (readPresent() != replacement) throw IOException("logout journal write mismatch")
        true
    }
}
