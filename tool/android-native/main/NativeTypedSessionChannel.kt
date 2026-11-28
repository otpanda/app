package app.otpanda

import java.security.KeyStore
import java.security.interfaces.ECPublicKey

/** Strict wire adapter for current typed operations. Recovery methods are not
 * invented here. Registered only by the still-unmounted prospective host. */
internal class NativeTypedSessionChannel(
    private val lifecycle:NativeRotationCore,
    private val bearer:NativeBearerGate,
) {
    private class Bad:Exception()
    private fun Map<*,*>.exact(vararg keys:String){if(this.keys!=keys.toSet())throw Bad()}
    private fun Map<*,*>.str(k:String)=this[k] as? String?:throw Bad()
    private fun Map<*,*>.num(k:String):Long=when(val n=this[k]){is Int->n.toLong();is Long->n;else->throw Bad()}
    private fun point(alias:String):ByteArray {
        val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        val key=store.getCertificate(alias)?.publicKey as? ECPublicKey?:throw RotationUnavailable()
        require(key.params.curve.field.fieldSize==256&&key.params.order==java.math.BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551",16))
        fun pad(n:java.math.BigInteger):ByteArray{val b=n.toByteArray().dropWhile{it==0.toByte()}.toByteArray();require(b.size<=32);return ByteArray(32-b.size)+b}
        return byteArrayOf(4)+pad(key.w.affineX)+pad(key.w.affineY)
    }
    private fun encode(r:RotationRow):Map<String,Any?> {
        val phase=when(r.phase){RotationPhase.PREPARED->"prepared";RotationPhase.KEY_READY->"keyReady";RotationPhase.REMOTE_BOUND->"remoteBound";RotationPhase.COMMITTED->"committed";RotationPhase.ADOPTED->"adopted";else->throw RotationStale()}
        val b=r.binding
        return mapOf("id" to r.id,"lifecycle" to r.lifecycle,"phase" to phase,"point" to if(r.phase==RotationPhase.PREPARED)null else point(r.alias),"binding" to b?.let{mapOf("owner" to it.owner,"device" to it.device,"generation" to it.generation,"publicKeySha256" to it.publicKeySha256)})
    }
    fun handle(method:String,args:Any?):org.otpanda.totp.ChannelReply {
        return try{
            val a=(args as? Map<*,*>)?:if(args==null&&method in setOf("generation","prepareKey","pending","active"))emptyMap<Any,Any>()else throw Bad()
            val value:Any?=when(method){
                "generation"->{a.exact();lifecycle.generation()}
                "prepareKey"->{a.exact();val row=lifecycle.prepare();encode(lifecycle.keyReady(row.id))}
                "pending"->{a.exact();lifecycle.pending()?.let(::encode)}
                "active"->{a.exact();lifecycle.active()?.let(::encode)}
                "observeBinding"->{a.exact("id","access");val binding=NativeSessionBindingReader().observe(a.str("access"));encode(lifecycle.bindObserved(a.str("id"),binding))}
                "commit"->{a.exact("id");encode(lifecycle.commit(a.str("id")))}
                "abandon"->{a.exact("id");lifecycle.abandon(a.str("id"));null}
                "signRenew","signLogout"->{
                    a.exact("id","device","nonce","expiresAt")
                    val signer=AndroidLifecycleSigning(lifecycle)
                    if(method=="signRenew")signer.signRenew(a.str("id"),a.str("device"),a.str("nonce"),a.num("expiresAt"))
                    else signer.signLogout(a.str("id"),a.str("device"),a.str("nonce"),a.num("expiresAt"))
                }
                "publishBearer"->{a.exact("access");bearer.observeAndPublish(a.str("access"))}
                "releaseTicket"->{a.exact("ticket");bearer.release(a.str("ticket"));null}
                else->return org.otpanda.totp.ChannelReply.Err("LIFECYCLE_UNAVAILABLE")
            }
            org.otpanda.totp.ChannelReply.Ok(value)
        }catch(_:RotationStale){org.otpanda.totp.ChannelReply.Err("LIFECYCLE_STALE")}
         catch(_:Exception){org.otpanda.totp.ChannelReply.Err("LIFECYCLE_UNAVAILABLE")}
    }
}
