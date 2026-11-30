package org.otpanda.sensitive

internal data class RecoveryHttpReply(val status:Int,val bytes:ByteArray)
internal interface RecoveryWire {
 fun session():EnrollmentSession?
 fun authorityRevision():Long
 fun post(step:String,body:Map<String,Any>,expected:EnrollmentSession):RecoveryHttpReply
}
/** Separate unmounted host. Construct only with original locally retained request scope.
 * No journal/key writes; no implicit renewal, replay, begin or prompt. */
internal class RecoveryUnknownOutcome:Exception()
internal class RecoveryAuthorityChanged:Exception()
internal class RecoveryTransport(private val wire:RecoveryWire,private val elapsed:()->Long) {
 private val seal=Any()
 internal data class Stamp(val session:EnrollmentSession,val revision:Long,val started:Long)
 inner class Request internal constructor(private val scope:FinalityResponse.Scope,private val stamp:Stamp,private val proof:Any) {
  fun finalRead():FinalityResponse.Terminal { checkRequest();return call("enroll-final-state",mapOf("id" to scope.enrollmentId)) as FinalityResponse.Terminal }
  fun beginCancel():Begin {
   checkRequest();val begun=elapsed()
   return when(val r=call("enroll-cancel-begin",mapOf("id" to scope.enrollmentId))) {
    is FinalityResponse.Terminal->Begin.Done(r)
    is FinalityResponse.Ceremony-> {
     Begin.Prompt(CancelReceipt(this,r,stamp,begun,seal))
    }
   }
  }
  private fun checkRequest(){check(proof===seal);checkStamp(stamp);check(scope.ownerId==stamp.session.ownerId&&scope.deviceId==stamp.session.deviceId&&scope.generation==stamp.session.generation)}
  private fun call(step:String,body:Map<String,Any>):FinalityResponse.Reply {
   checkRequest()
   val r=try { wire.post(step,body,stamp.session) } catch(e:Exception) {
    if(e is RecoveryAuthenticationRefusal || e is RecoveryWireFailure && !e.unconfirmed)throw e
    throw RecoveryUnknownOutcome()
   }
   try{checkRequest()}catch(_:Exception){throw RecoveryUnknownOutcome()}
   // Nonterminal refusal is surfaced, not converted to closed nor retried.
   if(r.status!=200)throw RecoveryRefusal(r.status)
   return try{FinalityResponse.parse(r.status,r.bytes,step,scope)}catch(_:Exception){throw RecoveryUnknownOutcome()}
  }
  internal fun finish(receipt:CancelReceipt,response:Map<String,Any>):FinalityResponse.Terminal {
   checkRequest();receipt.claim(this)
   return call("enroll-cancel-finish",mapOf("id" to scope.enrollmentId,"token" to receipt.ceremony.token,"response" to response)) as FinalityResponse.Terminal
  }
 }
 sealed interface Begin { data class Done(val terminal:FinalityResponse.Terminal):Begin;data class Prompt(val receipt:CancelReceipt):Begin }
 inner class CancelReceipt internal constructor(private val request:Request,internal val ceremony:FinalityResponse.Ceremony,private val stamp:Stamp,private val received:Long,private val proof:Any) {
  private var used=false
  // No wall-clock freshness claim. Bounded start-to-submit timer only; server verifies expiry.
  @Synchronized internal fun claim(owner:Request){check(proof===seal&&owner===request&&!used);checkStamp(stamp);val now=elapsed();check(now>=received&&now-received<120000);used=true}
  fun finish(response:Map<String,Any>)=request.finish(this,response)
 }
 class RecoveryRefusal(val status:Int):Exception()
 fun original(session:EnrollmentSession,id:String,admittedRevision:Long):Request {
  val current=wire.session()?:error("no authority");check(current==session);val revision=wire.authorityRevision();val now=elapsed();check(now>=0)
  if(revision!=admittedRevision)throw RecoveryAuthorityChanged()
  val stamp=Stamp(current,revision,now);checkStamp(stamp)
  return Request(FinalityResponse.Scope(current.ownerId,current.deviceId,current.generation,id),stamp,seal)
 }
 private fun checkStamp(s:Stamp){if(wire.session()!=s.session||wire.authorityRevision()!=s.revision||elapsed()<s.started)throw RecoveryAuthorityChanged()}
}
