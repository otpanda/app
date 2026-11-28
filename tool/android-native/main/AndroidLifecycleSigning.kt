package app.otpanda

import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature

/** Unregistered concrete signer. Only the core resolves allowed alias/purpose.
 * No channel takes arbitrary bytes. Challenge DTO is bounded and canonical.
 * Only renew/logout exist; all other device-proof families use their own key.
 */
class AndroidLifecycleSigning(private val lifecycle:NativeRotationCore) {
    fun signRenew(operationId:String,device:String,nonce:String,expiresAt:Long):ByteArray = sign(operationId,"renew",device,nonce,expiresAt)
    fun signLogout(operationId:String,device:String,nonce:String,expiresAt:Long):ByteArray = sign(operationId,"logout",device,nonce,expiresAt)
    private fun sign(operationId:String,purpose:String,device:String,nonce:String,expiresAt:Long):ByteArray {
        require(device.matches(Regex("[A-Za-z0-9_-]{12}")))
        require(nonce.matches(Regex("otpda_[A-Za-z0-9_-]{55}")))
        require(expiresAt in 0..9007199254740991L)
        val bytes="otpanda-native-v1\nPOST /auth/native/$purpose\n$device\n$nonce\n$expiresAt".toByteArray(Charsets.UTF_8)
        return lifecycle.sign(operationId,bytes){alias,message->
            val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
            val key=store.getKey(alias,null) as? PrivateKey?:throw RotationUnavailable()
            Signature.getInstance("SHA256withECDSA").run{initSign(key);update(message);sign()}
        }
    }
}
