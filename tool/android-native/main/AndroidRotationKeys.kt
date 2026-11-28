package app.otpanda
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec

/** Not registered. Requires already-persisted native-derived alias from WAL.
 * Never deletes/replaces, and refuses a non-P256/non65byte point. */
class AndroidRotationKeys : RotationKeys {
    private fun ks()=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
    override fun publicPointOrAbsent(alias:String):ByteArray? {
        require(alias.matches(Regex("otpanda-session-[a-f0-9-]{36}")))
        val store=ks();if(!store.containsAlias(alias))return null
        val key=store.getCertificate(alias).publicKey as? ECPublicKey?:throw RotationUnavailable()
        require(key.params.curve.field.fieldSize==256&&key.params.order==java.math.BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551",16))
        fun pad(n:java.math.BigInteger):ByteArray{val b=n.toByteArray().dropWhile{it==0.toByte()}.toByteArray();require(b.size<=32);return ByteArray(32-b.size)+b}
        return byteArrayOf(4)+pad(key.w.affineX)+pad(key.w.affineY)
    }
    override fun generateIfAbsent(alias:String):ByteArray {
        publicPointOrAbsent(alias)?.let{return it}
        val g=KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC,"AndroidKeyStore")
        g.initialize(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_SIGN).setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).setDigests(KeyProperties.DIGEST_SHA256).setUserAuthenticationRequired(false).build())
        g.generateKeyPair();return publicPointOrAbsent(alias)?:throw RotationUnavailable()
    }
}

/** Owns actual native HTTPS observation. The response is never supplied by Dart.
 * Network outside WAL lock; bindObserved rechecks native lifecycle/op under WAL.
 * Not a channel until DTO, native generation and migration are reviewed. */
class NativeAuthenticatedHandoff(private val core:NativeRotationCore,private val reader:NativeSessionBindingReader) {
    fun observeAndCommit(operationId:String,access:String):RotationRow {
        val binding=reader.observe(access)
        core.bindObserved(operationId,binding)
        return core.commit(operationId)
    }
}
