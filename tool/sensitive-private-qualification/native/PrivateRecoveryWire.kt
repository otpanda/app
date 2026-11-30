package org.otpanda.sensitive

/** Native journal supplies scope. Caller creates one wire+shared host per engine.
 * Bootstrap is lazy from session() while shared host holds its exclusive lock.
 * Non-thread-safe: every method requires shared host exclusive ownership on one worker.
 * This file neither registers a channel nor creates a journal/key store.
 */
internal class PrivateRecoveryWire(private val rpc:PrivateRecoveryRpc,private val journal:()->PendingEnrollment):RecoveryWire {
 private var admitted:EnrollmentSession?=null
 private var admittedStamp:Map<String,Any>?=null
 private var rawContext:RecoveryHttpReply?=null
 private var nativeRevision:Long?=null
 private fun stamp(value:Any?):Map<String,Any>{
  val m=value as? Map<*,*>?:throw RecoveryAuthorityChanged()
  if(m.keys!=setOf("incarnation","identityEpoch","revision"))throw RecoveryAuthorityChanged()
  val id=m["incarnation"] as? String?:throw RecoveryAuthorityChanged()
  fun integer(k:String):Long {val n=m[k];if(n !is Int&&n !is Long)throw RecoveryAuthorityChanged();return (n as Number).toLong().also{if(it<0)throw RecoveryAuthorityChanged()}}
  return mapOf("incarnation" to id,"identityEpoch" to integer("identityEpoch"),"revision" to integer("revision"))
 }
 private fun response(r:Map<*,*>):RecoveryHttpReply {
  if(r["kind"]=="not-sent")throw RecoveryWireFailure(false)
  if(r["kind"]!="response")throw RecoveryUnknownOutcome()
  val sent=stamp(r["sent"]);val received=stamp(r["received"])
  if(sent!=received||sent["incarnation"]!=rpc.incarnation||(admittedStamp!=null&&sent!=admittedStamp))throw RecoveryUnknownOutcome()
  val status=r["status"];val bytes=r["body"] as? ByteArray?:throw RecoveryUnknownOutcome()
  if((status !is Int&&status !is Long)||bytes.size>65536)throw RecoveryUnknownOutcome()
  if(admittedStamp==null)admittedStamp=sent
  val code=(status as Number).toInt();if(code==401||code==403)throw RecoveryAuthenticationRefusal(code)
  return RecoveryHttpReply(code,bytes)
 }
 private fun current():EnrollmentSession {
  check(android.os.Looper.myLooper()!=android.os.Looper.getMainLooper()){"worker + shared host exclusive required"}
  if(admitted==null){
   val old=journal();rpc.attach();nativeRevision=rpc.revision.get()
   rawContext=response(rpc.call("post",mapOf("step" to "session-context","deviceId" to old.session.deviceId,"body" to EnrollmentJson.encode(emptyMap<String,Any>()).toByteArray())))
   // Strict original-context parsing and freshness remain RecoveryAdmission's job.
   if(rawContext!!.status!=200)throw RecoveryTransport.RecoveryRefusal(rawContext!!.status)
   admitted=old.session.copy(identityEpoch=admittedStamp!!["identityEpoch"] as Long,credentialEpoch=0)
  }
  if(rpc.revision.get()!=nativeRevision)throw RecoveryAuthorityChanged()
  val r=rpc.call("authority")
  if(r["kind"]!="authority"||stamp(r["stamp"])!=admittedStamp)throw RecoveryAuthorityChanged()
  return admitted!!
 }
 override fun session():EnrollmentSession=current()
 override fun authorityRevision():Long {current();return admittedStamp!!["revision"] as Long}
 override fun post(step:String,body:Map<String,Any>,expected:EnrollmentSession):RecoveryHttpReply {
  if(current()!=expected)throw RecoveryAuthorityChanged()
  if(step=="session-context"){val c=rawContext;rawContext=null;if(c!=null)return c;return response(rpc.call("post",mapOf("step" to step,"deviceId" to expected.deviceId,"body" to EnrollmentJson.encode(body).toByteArray())))}
  if(step !in setOf("enroll-final-state","enroll-cancel-begin","enroll-cancel-finish"))throw RecoveryWireFailure(false)
  return response(rpc.call("post",mapOf("step" to step,"deviceId" to expected.deviceId,"body" to EnrollmentJson.encode(body).toByteArray())))
 }
}
