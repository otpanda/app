package org.otpanda.sensitive

/** Trusted-app adapter seam, not a public method-channel contract. Session() returns
 * authenticated app context, never an arbitrary map. Dart remains credential owner. */
internal class RecoveryAdmission(private val wire:RecoveryWire,private val elapsed:()->Long) {
 data class Admitted(val session:EnrollmentSession,val revision:Long)
 fun admit(journal:PendingEnrollment):Admitted {
  val current=wire.session()?:throw RecoveryAuthorityChanged()
  // Historical process epochs are not replayable authority. Server identity is exact.
  check(current.ownerId==journal.session.ownerId&&current.deviceId==journal.session.deviceId&&current.generation==journal.session.generation)
  val revision=wire.authorityRevision();val started=elapsed();check(started>=0)
  fun live(){if(wire.session()!=current||wire.authorityRevision()!=revision||elapsed()<started)throw RecoveryAuthorityChanged()}
  live()
  val response=try{wire.post("session-context",emptyMap(),current)}catch(e:Exception){if(e is RecoveryAuthenticationRefusal)throw e;throw RecoveryUnknownOutcome()}
  try{live()}catch(_:Exception){throw RecoveryUnknownOutcome()}
  if(response.status!=200)throw RecoveryTransport.RecoveryRefusal(response.status)
  val b=EnrollmentJson.decode(response.bytes);require(b.keys==setOf("ok","result")&&b["ok"]==true)
  val r=b["result"] as? Map<*,*>?:error("context")
  require(r.keys==setOf("version","ownerId","deviceId","generation","clientKind","serverNow","accessExpiresAt","accessExpiresInMs"))
  fun integer(key:String):Long {val v=r[key];require(v is Long||v is Int);return (v as Number).toLong().also{require(it in 0..9007199254740991L)}}
  require(integer("version")==1L&&r["clientKind"]=="android")
  require(r["ownerId"]==current.ownerId&&r["deviceId"]==current.deviceId&&integer("generation")==current.generation)
  val now=integer("serverNow");val expiry=integer("accessExpiresAt");val remaining=integer("accessExpiresInMs")
  require(expiry>now&&remaining==expiry-now&&remaining>1000&&elapsed()-started<remaining-1000)
  live()
  // Used only to stamp this explicit READ/CANCEL request. No journal mutation.
  return Admitted(current,revision)
 }
}
