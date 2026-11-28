package app.otpanda

import org.otpanda.totp.*
import org.otpanda.wrappingkey.*

/** Unregistered wrapping-key lane. Host must replace direct wrapping channel,
 * sharing lifecycle and admission objects with seed host. Never fall back to
 * direct caller namespace. Explicit deletion belongs to captured retirement.
 */
class NativeWorkspaceKeyDispatcher(
    private val lifecycle:NativeRotationCore,
    private val admission:WorkspaceAdmissionCore,
    private val wrapping:WrappingKeyCore,
    private val freshCreateAllowed:(WorkspaceScope)->Boolean = {false},
) {
    fun handle(method:String,args:Any?):WkReply {
        val key=(args as? Map<*,*>)?.get("key") as? ByteArray
        try {
            if(method !in setOf("wrappingKeyRead","wrappingKeyCreate","wrappingKeyDelete"))return WkReply.NotImplemented
            if(method=="wrappingKeyDelete")return WkReply.Err("retirementRequired",false)
            val a=args as? Map<*,*>?:return WkReply.Err("unavailable",false)
            val expected=if(method=="wrappingKeyCreate")setOf("namespace","key","lifecycleGeneration")else setOf("namespace","lifecycleGeneration")
            if(a.keys!=expected)return WkReply.Err("unavailable",false)
            val gen=when(val g=a["lifecycleGeneration"]){is Long->g;is Int->g.toLong();else->return WkReply.Err("unavailable",false)}
            return lifecycle.withSelected{owner,current->
                if(gen!=current)throw RotationStale()
                val selected=admission.selectedScope(owner)
                if(selected.namespace!=a["namespace"])throw RotationStale()
                val phase=admission.createPhase(owner,selected.namespace)
                // Read first. Corrupt/unreadable/absent-alias errors never
                // become null and never authorize replacement.
                var actual=wrapping.read(selected.namespace)
                var created=false
                try {
                    if(phase!=CreatePhase.KEY_COMPLETE){
                        val attempt=admission.reserveCreate(owner,selected.namespace)
                        if(actual==null&&method=="wrappingKeyCreate"){
                            if(key==null||key.size!=32||!freshCreateAllowed(selected))throw RotationUnavailable()
                            val made=wrapping.createIfAbsent(selected.namespace,key)
                            actual=made.first;created=made.second
                            val back=wrapping.read(selected.namespace)?:throw RotationUnavailable()
                            try{if(!back.contentEquals(actual))throw RotationUnavailable()}finally{back.fill(0)}
                        }
                        if(actual!=null)admission.markKeyComplete(KeyReadbackReceipt(attempt.id,owner,selected.install,selected.epoch,selected.namespace))
                    } else if(method=="wrappingKeyCreate"&&actual==null) {
                        throw RotationUnavailable() // completed missing key is never recreated
                    }
                    val reply=if(method=="wrappingKeyCreate"){
                        if(actual==null)throw RotationUnavailable()
                        WkReply.Ok(mapOf("key" to actual,"created" to created))
                    } else WkReply.Ok(mapOf("key" to actual))
                    actual=null // ownership transferred to channel reply
                    reply
                }finally{actual?.fill(0)}
            }
        }catch(_:AdmissionFailure){return WkReply.Err("unavailable",false)}
         catch(_:RotationStale){return WkReply.Err("lifecycleStale",false)}
         catch(_:RotationUnavailable){return WkReply.Err("unavailable",false)}
         catch(e:WrappingKeyFailure){return WkReply.Err(when(e.kind){WrappingKeyFailure.Kind.LOCKED->"locked";WrappingKeyFailure.Kind.CORRUPT->"corrupt";WrappingKeyFailure.Kind.MISSING_ALIAS->"missingAlias";else->"unavailable"},false)}
        finally{key?.fill(0)}
    }
}
