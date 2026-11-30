package org.otpanda.sensitive

import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** Isolated fixture only. No disk, keystore, confirmation or production registration. */
internal object ReadOnlyHostQualification {
 fun run(messenger:BinaryMessenger,mode:String):Map<String,Any> {
  require(mode in setOf("closed","active","held","hash","missing","journal-change","overlap","close","retire","401","403","bootstrap401","stamp-race","key-mismatch","bootstrap-overlap"))
  val mutations=AtomicInteger();val reads=AtomicInteger();val overlaps=AtomicBoolean()
  val evidence=CandidateEvidence("abcd",listOf("YQ==","Yg==","Yw=="))
  val original=PendingEnrollment(EnrollmentSession("owner","device",0,99,99),EnrollmentIssue("original","ab".repeat(32),9000),"otpanda.sensitive.v1.fixture-host",EnrollmentPhase.FINISH_ATTEMPTED,evidence)
  val originalBytes=PendingCodec.encode(original)
  val record=java.util.concurrent.atomic.AtomicReference(PendingCodec.decode(PendingCodec.encode(original)))
  val store=object:PendingEnrollmentStore {
   override fun read()=record.get()
   override fun write(record:PendingEnrollment){mutations.incrementAndGet();error("fixture custody write forbidden")}
  }
  val keys=object:EnrollmentKeyAccess {
   override fun createOrRead(alias:String,challengeHex:String):CandidateEvidence{mutations.incrementAndGet();error("fixture key create forbidden")}
   override fun read(alias:String):CandidateEvidence?{check(alias==original.alias);reads.incrementAndGet();return when(mode){"missing"->null;"key-mismatch"->CandidateEvidence("abce",evidence.chainBase64);else->evidence}}
  }
  val rpc=PrivateRecoveryRpc.prepare(messenger)
  val wire=PrivateRecoveryWire(rpc){record.get()}
  val base=object:EnrollmentWire {
   override fun session()=wire.session()
   override fun authorityRevision()=wire.authorityRevision()
   override fun post(step:String,body:Map<String,Any>,expected:EnrollmentSession):Map<String,Any?>{error("fixture enrollment network forbidden")}
  }
  val host=SensitiveEnrollmentHost(store,keys,{mutations.incrementAndGet();error("fixture confirmed binding access forbidden")},{mutations.incrementAndGet();error("fixture confirmation forbidden")},base,SystemClock::elapsedRealtime,recoveryWire=wire)
  try {
   // Wait for the final-state network call before injecting a race. The read-only
   // snapshot callback is inside shared Host exclusion; a separate signal is set
   // by the Dart fixture through the driver only after that network call starts.
   activeSignal.set {
    when(mode){
     "journal-change"->record.set(original.copy(phase=EnrollmentPhase.CONFIRMED))
     "overlap","bootstrap-overlap"->try{host.readOriginalFinality()}catch(e:IllegalStateException){check(e.message=="enrollment operation already active");overlaps.set(true)}
     "close"->rpc.close()
    }
   }
   var state="refused";var failure="none";var authStatus=0
   try{val terminal=host.readOriginalFinality();state=terminal.state+":"+(terminal.enrollmentState?:"none")}
   catch(e:Exception){failure=e.javaClass.simpleName;if(e is RecoveryAuthenticationRefusal)authStatus=e.status}
   if(mode in setOf("closed","active","held","overlap","bootstrap-overlap"))check(failure=="none") else check(state=="refused"&&failure!="none")
   if(mode in setOf("overlap","bootstrap-overlap")){check(overlaps.get());check(state=="committed:active")}
   check(mutations.get()==0)
   if(mode=="closed")check(reads.get()==0)
   val journalUnchanged=PendingCodec.encode(record.get()).contentEquals(originalBytes)
   if(mode!="journal-change")check(journalUnchanged) else {check(!journalUnchanged);record.set(PendingCodec.decode(originalBytes))}
   if(mode in setOf("hash","missing","key-mismatch","journal-change"))check(failure=="RecoveryEvidenceUnavailable")
   if(mode in setOf("close","retire","stamp-race"))check(failure=="RecoveryUnknownOutcome")
   if(mode in setOf("401","403","bootstrap401"))check(failure=="RecoveryAuthenticationRefusal"&&authStatus==if(mode=="403")403 else 401)
   return mapOf("mode" to mode,"state" to state,"failure" to failure,"authStatus" to authStatus,"mutations" to mutations.get(),"keyReads" to reads.get(),"overlapRefused" to overlaps.get(),"journalUnchanged" to journalUnchanged,"journalRestored" to PendingCodec.encode(record.get()).contentEquals(originalBytes))
  }finally{activeSignal.set(null);rpc.close()}
 }
 private val activeSignal=java.util.concurrent.atomic.AtomicReference<(() -> Unit)?>(null)
 fun signal(){activeSignal.getAndSet(null)?.invoke()?:error("no active host request")}
}
