package app.otpanda

import android.content.Context
import android.os.Build
import java.io.File
import java.security.KeyStore
import org.otpanda.totp.ChannelReply

/** Synthetic installed native DTO contract, NOT a Flutter engine/channel or root mount. */
class FixtureV5(private val ctx:Context,private val out:(String)->Unit){
    fun run(phase:String){
        var oks=0
        fun say(s:String)=out("FIXTURE api=${Build.VERSION.SDK_INT} $s")
        fun need(b:Boolean,s:String){check(b){s};oks++;say("ok $s")}
        fun value(r:ChannelReply):Any?=(r as? ChannelReply.Ok)?.value?:error("expected success: $r")
        val dir=File(ctx.noBackupFilesDir,"fx-v5-typed")
        dir.deleteRecursively()
        val core=NativeRotationCore(RotationWal(dir.toPath()),AndroidRotationKeys())
        val channel=NativeTypedSessionChannel(core,NativeBearerGate(core))
        var alias:String?=null
        try{
            need(value(channel.handle("generation",null))==0L,"empty generation")
            need(channel.handle("pending",null)==ChannelReply.Ok(null),"empty pending")
            need(channel.handle("active",emptyMap<String,Any>())==ChannelReply.Ok(null),"empty active")
            val prepared=value(channel.handle("prepareKey",null)) as Map<*,*>
            need(prepared.keys==setOf("id","lifecycle","phase","point","binding"),"exact row keys")
            need(prepared["phase"]=="keyReady"&&prepared["lifecycle"]==0L&&prepared["binding"]==null,"keyReady row types")
            val id=prepared["id"] as String;alias="otpanda-session-$id"
            val point=prepared["point"] as ByteArray
            need(point.size==65&&point[0]==4.toByte(),"real Android P256 point")
            val pending=value(channel.handle("pending",emptyMap<String,Any>())) as Map<*,*>
            need((pending["point"] as ByteArray).contentEquals(point)&&pending["id"]==id,"pending readback same key")
            val invalid=listOf("generation" to mapOf("owner" to "caller"),"prepareKey" to mapOf("alias" to alias),"commit" to mapOf("id" to id,"owner" to "caller"),"signRenew" to mapOf("id" to id,"device" to "x","nonce" to "x","expiresAt" to 1.0),"publishBearer" to mapOf("access" to 1))
            for((m,a) in invalid)need(channel.handle(m,a) is ChannelReply.Err,"reject malformed $m")
            need(channel.handle("unknown",null) is ChannelReply.Err,"unknown refused")
            need(channel.handle("commit",mapOf("id" to id)) is ChannelReply.Err,"unbound commit refused")
            need(channel.handle("abandon",mapOf("id" to id))==ChannelReply.Ok(null),"abandon exact pending")
            need(channel.handle("pending",null)==ChannelReply.Ok(null),"no pending after abandon")
            say("END phase=$phase oks=$oks")
        }finally{
            alias?.let{KeyStore.getInstance("AndroidKeyStore").apply{load(null)}.deleteEntry(it)}
            dir.deleteRecursively()
        }
    }
}
