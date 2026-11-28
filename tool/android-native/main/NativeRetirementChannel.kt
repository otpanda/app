package app.otpanda

import org.otpanda.totp.*

/** Unregistered until one host owns every lifecycle path. The channel conveys
 * normal-root closure only; effects default unavailable and remote logout is
 * never inferred from local retirement. No paths or owner IDs accepted. */
internal class NativeRetirementChannel(
    private val closure:NativeRetirementClosure,
    private val driver:WorkspaceRetirementDriver,
    private val terminal:NativeTerminalRetirement?=null,
) {
    fun handle(method:String,args:Any?):ChannelReply {
        if(method !in setOf("capture","closed","resume"))return ChannelReply.NotImplemented
        return try {
            val a=args as? Map<*,*>?:return ChannelReply.Err("INVALID_INPUT")
            if(method=="capture") {
                if(a.isNotEmpty())return ChannelReply.Err("INVALID_INPUT")
                val c=closure.begin()
                return ChannelReply.Ok(mapOf("intentId" to c.outer.id,"generation" to c.generation,"nonce" to c.nonce))
            }
            if(a.keys!=setOf("intentId","generation","nonce"))return ChannelReply.Err("INVALID_INPUT")
            val id=a["intentId"] as? String?:return ChannelReply.Err("INVALID_INPUT")
            val nonce=a["nonce"] as? String?:return ChannelReply.Err("INVALID_INPUT")
            val gen=when(val g=a["generation"]){is Long->g;is Int->g.toLong();else->return ChannelReply.Err("INVALID_INPUT")}
            if(method=="closed"){
                closure.acknowledge(id,gen,nonce)
                ChannelReply.Ok(true)
            } else {
                // Validate supplied challenge but never let resume grant its own ack.
                closure.validate(id,gen,nonce)
                if(terminal!=null)return ChannelReply.Ok(terminal.resume())
                val result=closure.withCleanup{owner->driver.resume(owner)}
                ChannelReply.Ok(mapOf("localRetired" to (result is RetirementProgress.Complete),"remoteConfirmed" to false))
            }
        }catch(_:RotationStale){ChannelReply.Err("LIFECYCLE_STALE")}
         catch(_:Exception){ChannelReply.Err("LIFECYCLE_UNAVAILABLE")}
    }
}
