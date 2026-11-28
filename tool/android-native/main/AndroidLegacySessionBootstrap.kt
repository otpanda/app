package app.otpanda

import android.content.Context
import java.security.KeyStore
import java.security.interfaces.ECPublicKey
import java.security.MessageDigest

/** Unregistered. Migrates existing selected renewal key without replacement or
 * deleting either alias. Owner identity comes from fixed-origin native HTTPS,
 * not a Dart DTO or cached user/profile. Worker only, no bearer persistence.
 * Generic signing channel MUST be retired in same mount, never a fallback.
 */
class AndroidLegacySessionBootstrap(private val context:Context,private val core:NativeRotationCore) {
    private data class Existing(val alias:String,val device:String,val point:ByteArray)
    private fun existing():Existing {
        val prefs=context.getSharedPreferences("otpanda_native",Context.MODE_PRIVATE)
        val alias=prefs.getString("active",null)?:throw RotationUnavailable()
        require(alias in setOf("otpanda_renewal_a","otpanda_renewal_b"))
        val device=prefs.getString("device_id",null)?:throw RotationUnavailable()
        require(device.matches(Regex("[A-Za-z0-9_-]{12}")))
        val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        if(!store.containsAlias(alias))throw RotationUnavailable()
        val key=store.getCertificate(alias)?.publicKey as? ECPublicKey?:throw RotationUnavailable()
        require(key.params.curve.field.fieldSize==256&&key.params.order==java.math.BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551",16))
        fun pad(n:java.math.BigInteger):ByteArray{val b=n.toByteArray().dropWhile{it==0.toByte()}.toByteArray();require(b.size<=32);return ByteArray(32-b.size)+b}
        return Existing(alias,device,byteArrayOf(4)+pad(key.w.affineX)+pad(key.w.affineY))
    }
    /** Recover an existing installed legacy selection with native-owned HTTP.
     * No Dart device/alias pointer and no generic sign endpoint. A lost server
     * reply leaves the same key/pointer untouched for a fresh challenge retry. */
    internal fun renewAndAdopt():Pair<RotationRow,String> {
        val before=existing()
        core.requireLegacyBootstrapAllowed()
        val http=NativeFixedOriginJson()
        val challenge=http.post("/auth/native/challenge",org.json.JSONObject().put("device_id",before.device).put("purpose","renew"))
        require(challenge.length()==3&&challenge.opt("device_id")==before.device)
        val nonce=challenge.opt("nonce") as? String?:throw RotationUnavailable()
        val exp=challenge.opt("expires_at");require(exp is Int||exp is Long)
        val expires=(exp as Number).toLong()
        require(nonce.matches(Regex("otpda_[A-Za-z0-9_-]{55}"))&&expires in 0..9007199254740991L)
        val message="otpanda-native-v1\nPOST /auth/native/renew\n${before.device}\n$nonce\n$expires".toByteArray(Charsets.UTF_8)
        core.requireLegacyBootstrapAllowed()
        val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        val key=store.getKey(before.alias,null) as? java.security.PrivateKey?:throw RotationUnavailable()
        val der=java.security.Signature.getInstance("SHA256withECDSA").run{initSign(key);update(message);sign()}
        // Convert strict P256 ECDSA DER to API's fixed 64-byte signature.
        val raw=legacyDerToRaw(der)
        core.requireLegacyBootstrapAllowed()
        val response=http.post("/auth/native/renew",org.json.JSONObject().put("device_id",before.device).put("nonce",nonce).put("expires_at",expires).put("signature",java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(raw)))
        require(response.length()==2)
        val access=response.opt("access") as? String?:throw RotationUnavailable()
        require(response.opt("access_expires_at") is Number)
        val after=existing()
        if(before.alias!=after.alias||before.device!=after.device||!before.point.contentEquals(after.point))throw RotationStale()
        core.requireLegacyBootstrapAllowed()
        return observeAndAdopt(access) to access
    }
    fun observeAndAdopt(access:String):RotationRow {
        val before=existing()
        val binding=NativeSessionBindingReader().observe(access)
        val after=existing()
        if(before.alias!=after.alias||before.device!=after.device||!before.point.contentEquals(after.point))throw RotationStale()
        require(binding.device==after.device)
        require(binding.publicKeySha256==MessageDigest.getInstance("SHA-256").digest(after.point).joinToString(""){"%02x".format(it)})
        return core.adoptVerifiedLegacy(after.alias,after.point,binding)
    }
}

internal fun legacyDerToRaw(der:ByteArray):ByteArray {
    var pos=0
    fun byte():Int {if(pos>=der.size)throw RotationUnavailable();return der[pos++].toInt() and 255}
    require(byte()==0x30&&byte()==der.size-2)
    fun integer():ByteArray{
        require(byte()==2);val n=byte();require(n in 1..33&&pos+n<=der.size)
        val bytes=der.copyOfRange(pos,pos+n);pos+=n
        require(bytes[0].toInt()>=0)
        val body=if(bytes.size>1&&bytes[0]==0.toByte()){require(bytes[1].toInt()<0);bytes.copyOfRange(1,bytes.size)}else bytes
        require(body.size<=32);return ByteArray(32-body.size)+body
    }
    val raw=integer()+integer();require(pos==der.size);return raw
}
