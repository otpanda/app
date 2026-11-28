package org.otpanda.totp

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Inactive Android adapters for [StagedSeedVault]. COMPILED ONLY in this slice: Keystore behavior, uninstall, backup exclusion and lock behavior on a device are UNVERIFIED.
 * Wrapping key: AES-256-GCM, non-exportable, no user-authentication requirement (so a kept record can resume after unlock without a prompt; a product choice not made here),
 * random IV per seal. A software-backed key is possible on devices without hardware backing: reported nowhere here and not a claim. */
class AndroidStagedSealer : StagedSealer {
    private fun store() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun wrap(e: Exception): SealerException = when {
        e is SealerException -> e
        e is KeyPermanentlyInvalidatedException -> SealerException(SealerException.Kind.MISSING)
        e is UserNotAuthenticatedException -> SealerException(SealerException.Kind.LOCKED)
        else -> SealerException(SealerException.Kind.UNAVAILABLE)
    }
    override fun ensureKey(alias: String) {
        try {
            val ks = store()
            if (ks.containsAlias(alias)) return
            val gen = javax.crypto.KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            gen.init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).setRandomizedEncryptionRequired(true).setUserAuthenticationRequired(false).build())
            gen.generateKey()
        } catch (e: Exception) { throw wrap(e) }
    }
    override fun hasKey(alias: String) = try { store().containsAlias(alias) } catch (e: Exception) { throw wrap(e) }
    override fun aliases(): Set<String> = try { store().aliases().toList().toSet() } catch (e: Exception) { throw wrap(e) }
    private fun key(alias: String): SecretKey = try { (store().getKey(alias, null) as SecretKey?) ?: throw SealerException(SealerException.Kind.MISSING) } catch (e: Exception) { throw wrap(e) }
    override fun seal(alias: String, aad: ByteArray, plain: ByteArray): ByteArray = try {
        val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, key(alias)); c.updateAAD(aad)
        c.iv + c.doFinal(plain) // 12-byte IV then ciphertext+tag
    } catch (e: Exception) { throw wrap(e) }
    override fun open(alias: String, aad: ByteArray, sealed: ByteArray): ByteArray {
        if (sealed.size < 12 + 16) throw SealerException(SealerException.Kind.UNAVAILABLE)
        return try {
            val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.DECRYPT_MODE, key(alias), GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(aad)
            c.doFinal(sealed, 12, sealed.size - 12)
        } catch (e: java.security.GeneralSecurityException) { if (e is java.security.InvalidKeyException) throw wrap(e) else throw IllegalStateException("tamper") }
        catch (e: Exception) { throw wrap(e) }
    }
    override fun deleteKey(alias: String) {
        try { val ks = store(); if (ks.containsAlias(alias)) ks.deleteEntry(alias); if (ks.containsAlias(alias)) throw SealerException(SealerException.Kind.UNAVAILABLE) }
        catch (e: Exception) { throw wrap(e) }
    }
}

/** One atomic file per owner+install under noBackupFilesDir (excluded from backup, so a restore cannot bring ciphertext without its Keystore key). Contains only sealed seeds. */
class StagedDocFileStore(context: Context) : StagedDocStore {
    private val dir = File(context.noBackupFilesDir, "otpanda-staged-v1")
    private fun file(key: String): AtomicFile { require(key.matches(Regex("[0-9a-f]{64}"))); return AtomicFile(File(dir, "$key.doc")) }
    override fun read(key: String): String? = try {
        file(key).openRead().use { s -> val b = readBounded(s, 1_048_577); require(b.size <= 1_048_576); b.toString(Charsets.UTF_8) }
    } catch (_: java.io.FileNotFoundException) { null }
    override fun write(key: String, text: String) {
        check(dir.isDirectory || dir.mkdirs()) { "Staged directory unavailable" }
        val a = file(key); val s = a.startWrite()
        try { s.write(text.toByteArray(Charsets.UTF_8)); a.finishWrite(s) } catch (e: Exception) { a.failWrite(s); throw e }
    }
    override fun delete(key: String) { file(key).delete(); if (File(dir, "$key.doc").exists() || File(dir, "$key.doc.bak").exists()) throw java.io.IOException("not deleted") }
    override fun keys(): Set<String> {
        if (!dir.exists()) return emptySet()
        val files = dir.listFiles() ?: throw java.io.IOException("Staged directory unreadable")
        // An interrupted AtomicFile replace can leave only ".doc.bak" or ".doc.new" next to (or instead of) the base file. Every such name counts as a record key, and read()
        // (AtomicFile.openRead) performs the platform recovery. A listed key that then reads as absent makes recover() abort without sweeping any wrapping key.
        return files.map { it.name }.filter { it.endsWith(".doc") || it.endsWith(".doc.bak") || it.endsWith(".doc.new") }
            .map { it.removeSuffix(".new").removeSuffix(".bak").removeSuffix(".doc") }.filter { it.matches(Regex("[0-9a-f]{64}")) }.toSet()
    }
}
