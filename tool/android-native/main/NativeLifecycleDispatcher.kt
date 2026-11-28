package app.otpanda
import org.otpanda.totp.*

/** Unregistered prospective dispatcher. No legacy fallback after enabled.
 * New channels must supply captured lifecycleGeneration envelope, removed before
 * existing exact-key handlers. Handle owner/gen is native-captured at batch begin,
 * never inferred from later callback arguments. Current host remains unchanged.
 * Explicit destructive erase/cleanup routes refused here until their WAL exists.
 */
class NativeLifecycleDispatcher(
    private val lifecycle:NativeRotationCore,
    private val custody:NativeCustodyChannelHandler,
    private val sync:SeedSyncChannelHandler,
    private val admission:WorkspaceAdmissionChannelHandler,
) {
    private data class Handle(val owner:String,val generation:Long,val born:Long)
    private val handles=mutableMapOf<String,Handle>() // loss after restart denies callbacks, not authority
    companion object {
        val globalRead=setOf("capability","syncInstallIdGet","syncDiscoverOwners")
        val ownerCurrent=setOf("readOwnerState","readCatalog","provision","generate","delete","reconcile","syncPrepareEnrollment","syncEnrollmentJournal","syncConfirmEnrollment","syncEnroll","syncEnrollmentState","syncSignEnrollProof","syncSignSnapshotProof","syncSignRevokeProof","syncBatchBegin","syncStatusKeyId","syncStatusSign")
        val handleOps=setOf("syncBatchBind","syncBatchSign","syncBatchOpen","syncBatchSkip","syncBatchFinish")
        val denied=setOf("syncErase","syncStatusApply","clearOwner","purgeOwner","purgePending","sweepOrphans","syncRetryPending","enableOwner","syncInstallIdEnsure")
        val admissionAllowed=setOf("discover","admit","confirm")
        val admissionDenied=setOf("invalidate")
        fun classificationComplete(custody:Set<String>,sync:Set<String>,admission:Set<String>):Boolean =
            custody+sync==globalRead+ownerCurrent+handleOps+denied && admission==admissionAllowed+admissionDenied
    }
    fun custody(method:String,args:Any?):ChannelReply=dispatch(method,args,false)
    fun admission(method:String,args:Any?):ChannelReply=dispatch(method,args,true)
    private fun dispatch(method:String,args:Any?,isAdmission:Boolean):ChannelReply {
        val seed=((args as? Map<*,*>)?.get("seed") as? ByteArray)
        var unpublishedHandle:String?=null
        try {
            if(isAdmission){
                if(method !in admissionAllowed)return ChannelReply.Err("LIFECYCLE_UNAVAILABLE")
            } else if(method !in globalRead&&method !in ownerCurrent&&method !in handleOps) return ChannelReply.Err("LIFECYCLE_UNAVAILABLE")
            val raw=args as? Map<*,*>?:return ChannelReply.Err("INVALID_INPUT")
            val gen=when(val g=raw["lifecycleGeneration"]){is Long->g;is Int->g.toLong();else->return ChannelReply.Err("INVALID_INPUT")}
            val a=raw.filterKeys{it!="lifecycleGeneration"}
            synchronized(handles){handles.entries.removeAll{System.nanoTime()-it.value.born>150_000_000_000L}}
            if(!isAdmission&&method in globalRead)return lifecycle.withSelected { _,selectedGen ->
                if(gen!=selectedGen)throw RotationStale()
                if(method.startsWith("sync"))sync.handle(method,a)else custody.handle(method,a)
            }
            if(isAdmission&&method=="discover") {
                return lifecycle.withSelected { selectedOwner,selectedGen ->
                    if(gen!=selectedGen)throw RotationStale()
                    val reply=admission.handle(method,a)
                    val scope=((reply as? ChannelReply.Ok)?.value as? Map<*,*>)?.get("scope") as? Map<*,*>
                    if(scope!=null&&scope["owner"]!=selectedOwner)throw RotationStale()
                    reply
                }
            }
            val handle=if(method in handleOps) synchronized(handles){handles[a["handleId"] as? String]} else null
            if(method in handleOps&&handle==null)return ChannelReply.Err("LIFECYCLE_STALE")
            val owner=handle?.owner?:a["owner"] as? String?:return ChannelReply.Err("INVALID_INPUT")
            if(handle!=null&&handle.generation!=gen)return ChannelReply.Err("LIFECYCLE_STALE")
            return lifecycle.withCurrent(owner,gen) {
                if(method=="syncBatchBegin"&&synchronized(handles){handles.size>=4})return@withCurrent ChannelReply.Err("BUSY")
                val result=if(isAdmission)admission.handle(method,a)else if(method.startsWith("sync"))sync.handle(method,a)else custody.handle(method,a)
                if(method=="syncBatchBegin"&&result is ChannelReply.Ok) {
                    val id=(result.value as? Map<*,*>)?.get("handleId") as? String
                    if(id!=null){unpublishedHandle=id;synchronized(handles){handles[id]=Handle(owner,gen,System.nanoTime())}}
                }
                if(method=="syncBatchFinish")synchronized(handles){handles.remove(a["handleId"] as? String)}
                result
            }
        }catch(_:RotationEffectUnpublished){
            unpublishedHandle?.let{id->
                synchronized(handles){handles.remove(id)}
                sync.handle("syncBatchFinish",mapOf("handleId" to id))
            }
            return ChannelReply.Err("LIFECYCLE_OUTCOME_UNKNOWN")
        }catch(_:RotationStale){return ChannelReply.Err("LIFECYCLE_STALE")}
         catch(_:RotationUnavailable){return ChannelReply.Err("LIFECYCLE_UNAVAILABLE")}
        finally{seed?.fill(0)}
    }
}
