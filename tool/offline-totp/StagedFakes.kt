package org.otpanda.totp

import java.io.File
import java.io.FileOutputStream
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// TEST-ONLY JVM fakes. The keyring is a directory of AES-256 key files, NOT the Android Keystore: it proves logic and process-kill behavior, not
// hardware protection or non-exportability. The doc store does a real fsync and rename on the JVM file system, NOT AtomicFile on Android.

class FileKeyring(private val dir: File) : StagedSealer {
    var deleteDown = false
    var listDown = false
    var locked = false
    private fun f(alias: String) = File(dir, "$alias.key")
    override fun ensureKey(alias: String) {
        if (locked) throw SealerException(SealerException.Kind.LOCKED)
        dir.mkdirs()
        if (f(alias).exists()) return
        val tmp = File(dir, "$alias.tmp"); val k = ByteArray(32).also { SecureRandom().nextBytes(it) }
        FileOutputStream(tmp).use { it.write(k); it.fd.sync() }
        if (!tmp.renameTo(f(alias))) throw SealerException(SealerException.Kind.UNAVAILABLE)
    }
    override fun hasKey(alias: String) = f(alias).exists()
    override fun aliases(): Set<String> { if (listDown) throw SealerException(SealerException.Kind.UNAVAILABLE); return (dir.listFiles() ?: emptyArray()).map { it.name }.filter { it.endsWith(".key") }.map { it.removeSuffix(".key") }.toSet() }
    private fun key(alias: String): SecretKeySpec { if (locked) throw SealerException(SealerException.Kind.LOCKED); if (!f(alias).exists()) throw SealerException(SealerException.Kind.MISSING); return SecretKeySpec(f(alias).readBytes(), "AES") }
    override fun seal(alias: String, aad: ByteArray, plain: ByteArray): ByteArray {
        val iv = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.ENCRYPT_MODE, key(alias), GCMParameterSpec(128, iv)); c.updateAAD(aad)
        return iv + c.doFinal(plain)
    }
    override fun open(alias: String, aad: ByteArray, sealed: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding"); c.init(Cipher.DECRYPT_MODE, key(alias), GCMParameterSpec(128, sealed, 0, 12)); c.updateAAD(aad)
        return c.doFinal(sealed, 12, sealed.size - 12)
    }
    override fun deleteKey(alias: String) { if (deleteDown) throw SealerException(SealerException.Kind.UNAVAILABLE); f(alias).delete(); if (f(alias).exists()) throw SealerException(SealerException.Kind.UNAVAILABLE) }
}

class FileDocStore(private val dir: File, private val afterTemp: () -> Unit = {}) : StagedDocStore {
    var writeDown = false
    var deleteDown = false
    var readDown = false
    /** Keys that are listed but read as absent (an ambiguous interrupted state). */
    val ghosts = HashSet<String>()
    private fun f(key: String) = File(dir, "$key.doc")
    private fun bak(key: String) = File(dir, "$key.doc.bak")
    override fun read(key: String): String? {
        if (readDown) throw java.io.IOException("down")
        if (key in ghosts) return null
        if (!f(key).exists() && bak(key).exists()) bak(key).renameTo(f(key)) // legacy AtomicFile-style recovery: a backup alone is the record
        return if (f(key).exists()) f(key).readText(Charsets.UTF_8) else null
    }
    override fun write(key: String, text: String) {
        if (writeDown) throw java.io.IOException("down")
        dir.mkdirs()
        val tmp = File(dir, "$key.tmp")
        FileOutputStream(tmp).use { it.write(text.toByteArray(Charsets.UTF_8)); it.fd.sync() }
        afterTemp()
        java.nio.file.Files.move(tmp.toPath(), f(key).toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
    }
    override fun delete(key: String) { if (deleteDown) throw java.io.IOException("down"); f(key).delete() }
    override fun keys(): Set<String> { if (readDown) throw java.io.IOException("down"); return ((dir.listFiles() ?: emptyArray()).map { it.name }.filter { it.endsWith(".doc") || it.endsWith(".doc.bak") }.map { it.removeSuffix(".bak").removeSuffix(".doc") } + ghosts).toSet() }
}

class FakeAdmission : AdmissionCheck { @Volatile var current = true; override fun isCurrent(owner: String, install: String) = current }
class FakePins : LogoutIntentPins { var all = true; val pinned = HashSet<String>(); override fun isPinned(owner: String, install: String, intent: String) = all || intent in pinned }

class MemVault : KeyVault {
    val keys = HashMap<String, javax.crypto.spec.SecretKeySpec>()
    override fun containsAlias(alias: String) = alias in keys
    override fun aliases(): Set<String> = keys.keys.toSet()
    override fun importSeed(alias: String, seed: ByteArray, algorithm: TotpCalculator.Algorithm): ProtectionReport { keys[alias] = javax.crypto.spec.SecretKeySpec(seed.copyOf(), algorithm.jcaName); return ProtectionReport(true, "secure_hardware") }
    override fun key(alias: String): javax.crypto.SecretKey? = keys[alias]
    override fun delete(alias: String) { keys.remove(alias) }
    override fun probe() = ProtectionReport(true, "x")
}
class MemOwnerStore : OwnerStateStore {
    val docs = HashMap<String, String>()
    override fun read(key: String) = docs[key]
    override fun write(key: String, text: String) { docs[key] = text }
    override fun keys(): Set<String> = docs.keys.toSet()
}
