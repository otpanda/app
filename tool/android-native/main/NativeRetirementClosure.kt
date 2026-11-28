package app.otpanda

import org.otpanda.totp.*
import java.util.UUID

/** Normal-app close coordination only. The root must drain every opener and
 * close all retained handles before acknowledging. Not a native SQLite fence
 * against arbitrary FFI, nor guaranteed RAM zeroization. */
internal interface NativeWorkspaceClosure { fun requireClosed(intent:RetirementIntent) }
internal object UnavailableWorkspaceClosure:NativeWorkspaceClosure {
    override fun requireClosed(intent:RetirementIntent){throw RotationUnavailable()}
}
internal data class ClosureChallenge(val intent:RetirementIntent?,val outer:NativeOuterIntent,val generation:Long,val nonce:String)

/** Acknowledgments are process/engine-local, deliberately not replayed across
 * engine recreation. The durable authority is the captured WAL + admission
 * intent; after restart a fresh root barrier is required before cleanup.
 * All methods run on the one host worker. No caller supplies owner/path/scope.
 * This component is not registered until every key/DB channel uses that lane. */
internal class NativeRetirementClosure(
    private val lifecycle:NativeRotationCore,
    private val admission:WorkspaceAdmissionCore,
    private val outerStore:NativeOuterIntents,
    private val captureIdentity:(String)->Pair<String,Long>,
    private val captureSync:(NativeOuterIntent)->Unit = {throw RotationUnavailable()},
):NativeWorkspaceClosure {
    private var challenge:ClosureChallenge?=null
    private var acknowledged=false
    fun begin():ClosureChallenge {
        acknowledged=false
        return lifecycle.captureSelected{row,generation->
        val owner=row.binding?.owner?:throw RotationStale()
        val existingOuter=outerStore.read()?.takeUnless{it.completed}
        val intent=if(existingOuter?.localRetired==true)null else admission.captureRetirement(owner)
        val outer=if(existingOuter!=null){
            if(existingOuter.owner!=owner||existingOuter.device!=row.binding!!.device||existingOuter.selectedRow!=row.id||existingOuter.generation!=generation||(!existingOuter.localRetired&&existingOuter.workspaceId!=intent?.id))throw RotationStale()
            existingOuter
        } else {
            val identity=captureIdentity(owner)
            val install=intent?.install?:identity.first
            val epoch=intent?.oldEpoch?:identity.second
            if(install!=identity.first||epoch!=identity.second)throw RotationStale()
            val device=row.binding!!.device
            NativeOuterIntent(outerIntentId(owner,device,row.id,generation,install,epoch,intent?.id),owner,device,row.id,generation,install,epoch,intent?.id).also{outerStore.write(it)}
        }
        // No-scope capture is durable too. Physical effects remain unavailable
        // until its separate custody-only driver supplies exact receipts.
        if(!outer.localRetired)captureSync(outer)
        val existing=challenge
        if(existing!=null&&existing.generation==generation&&existing.outer.id==outer.id)return@captureSelected existing
        acknowledged=false
        ClosureChallenge(intent,outer,generation,UUID.randomUUID().toString()).also{challenge=it}
    }
    }
    fun validate(id:String,generation:Long,nonce:String){
        val c=challenge?:throw RotationStale()
        lifecycle.withCaptured(c.outer.owner,c.generation){
            val current=outerStore.read()?:throw RotationStale()
            if(id!=c.outer.id||current.id!=id||generation!=c.generation||nonce!=c.nonce||(!current.localRetired&&admission.openRetirement(c.outer.owner)?.id!=c.outer.workspaceId))throw RotationStale()
        }
    }
    fun acknowledge(id:String,generation:Long,nonce:String){
        validate(id,generation,nonce)
        acknowledged=true
    }
    /** Engine disposal invalidates ack even while process survives. */
    fun detach(){challenge=null;acknowledged=false}
    /** Caller must hold withCleanup, never invoke physical effects directly. */
    override fun requireClosed(intent:RetirementIntent){
        val c=challenge?:throw RotationUnavailable()
        if(!acknowledged||c.outer.workspaceId!=intent.id||c.intent?.oldScope!=intent.oldScope||c.outer.owner!=intent.owner||c.outer.oldEpoch!=intent.oldEpoch||c.outer.install!=intent.install)throw RotationUnavailable()
    }
    fun captured():NativeOuterIntent {
        val c=challenge?:throw RotationUnavailable()
        return outerStore.read()?.takeIf{it.id==c.outer.id}?:throw RotationStale()
    }
    fun <T> withBarrier(effect:(NativeOuterIntent)->T):T {
        val c=challenge?:throw RotationUnavailable()
        return lifecycle.withCaptured(c.outer.owner,c.generation){
            if(!acknowledged)throw RotationUnavailable()
            effect(captured())
        }
    }
    fun <T> withCleanup(effect:(String)->T):T {
        val c=challenge?:throw RotationUnavailable()
        return lifecycle.withCaptured(c.outer.owner,c.generation){
            val current=admission.openRetirement(c.outer.owner)?:throw RotationStale()
            requireClosed(current)
            effect(c.outer.owner)
        }
    }
}
