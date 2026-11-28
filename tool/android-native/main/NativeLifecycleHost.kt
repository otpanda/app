package app.otpanda

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*
import java.util.concurrent.Executors

/** Prospective all-channel replacement, NOT called by MainActivity. One worker
 * owns assembly and all local effects. No partial legacy fallback. The native
 * session channel is intentionally unavailable pending typed rotation/ticket
 * Dart integration. This cannot be activated into a usable release yet. */
internal object NativeLifecycleHost {
    private val worker=Executors.newSingleThreadExecutor()
    private val urgent=Executors.newSingleThreadExecutor()
    private val main=Handler(Looper.getMainLooper())
    @Volatile private var state:NativeLifecycleAssembly?=null
    @Volatile private var engine=0L
    fun register(context:Context,messenger:BinaryMessenger){
        val app=context.applicationContext
        val token=++engine // register/dispose called by Flutter engine main thread
        worker.execute{state?.detachEngine()}
        fun channel(name:String,run:(NativeLifecycleAssembly,String,Any?)->ChannelReply){
            MethodChannel(messenger,name).setMethodCallHandler{call,result->
                val args=call.arguments
                val enqueue={ worker.execute{
                    val reply=try{
                        if(token!=engine)throw RotationStale()
                        val s=state?:NativeLifecycleAssembly(app).also{state=it}
                        run(s,call.method,args)
                    }catch(_:Exception){
                        ((args as? Map<*,*>)?.get("seed") as? ByteArray)?.fill(0)
                        ((args as? Map<*,*>)?.get("key") as? ByteArray)?.fill(0)
                        ChannelReply.Err("LIFECYCLE_UNAVAILABLE")
                    }
                    main.post{
                        if(token!=engine){
                            ((reply as? ChannelReply.Ok)?.value as? Map<*,*>)?.values?.forEach{if(it is ByteArray)it.fill(0)}
                            result.error("LIFECYCLE_STALE",null,null);return@post
                        }
                        when(reply){is ChannelReply.Ok->result.success(reply.value);is ChannelReply.Err->result.error(reply.code,null,null);is ChannelReply.NotImplemented->result.notImplemented()}
                    }
                }; Unit }
                if(name=="app.otpanda/lifecycle"&&call.method=="capture"){
                    // Marker has its own lane, never queues behind Keystore.
                    urgent.execute{
                        try{
                            if((args as? Map<*,*>)?.isEmpty()!=true||state?.lifecycle?.captureEligible!=true)throw RotationStale()
                            NativeRetirementFence(app.noBackupFilesDir.toPath()).deny();enqueue()
                        }
                        catch(_:Exception){main.post{result.error("LIFECYCLE_UNAVAILABLE",null,null)}}
                    }
                } else enqueue()
            }
        }
        channel("app.otpanda/seed-custody"){s,m,a->s.workspace.custody(m,a)}
        channel("app.otpanda/workspace-admission"){s,m,a->s.workspace.admission(m,a)}
        channel("app.otpanda/typed-session"){s,m,a->s.session.handle(m,a)}
        channel("app.otpanda/lifecycle"){s,m,a->s.retirement.handle(m,a)}
        channel("app.otpanda/wrapping-key"){s,m,a->when(val r=s.workspaceKeys.handle(m,a)){
            is WkReply.Ok->ChannelReply.Ok(r.value)
            is WkReply.Err->ChannelReply.Err(r.code)
            is WkReply.NotImplemented->ChannelReply.NotImplemented
        }}
        // No raw sign, direct deleteKey, or unbound owner/device pointer edits.
        channel("app.otpanda/native"){_,_,_->ChannelReply.Err("LIFECYCLE_UNAVAILABLE")}
    }
    fun detach(){++engine;worker.execute{state?.detachEngine()}}
}
