package org.otpanda.sensitive

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import java.util.concurrent.atomic.AtomicReference

/** Final leg only. Real process acquisition, synthetic H11 directory/key/network. */
internal object RuntimeOwnershipQualification {
 private val active=AtomicReference<SensitiveRecoveryRuntime?>(null)
 fun signal() { (active.get()?:error("no runtime read")).close() }
 fun run(context:Context,messenger:BinaryMessenger):Map<String,Any> {
  fun refused(message:String,f:()->Unit) { var denied=false;try{f()}catch(e:IllegalStateException){check(e.message==message);denied=true};check(denied) }
  // H9-H11 owners must all be explicitly closed first. Claim never disposes one.
  val runtime=SensitiveRecoveryProcess.install(context)
  active.set(runtime)
  try {
   check(runtime.prepare()==SensitiveRecoveryGate.LocalPreparation.CleanLedger)
   var keyReads=0
   val read=runtime.bind(messenger) {alias->check(alias=="otpanda.sensitive.v1.fixture-disk");keyReads++;CandidateEvidence("abcd",listOf("YQ==","Yg==","Yw=="))}
   val before=runtime.channelState()!!;check(before.revision==0L&&!before.retired)
   refused("runtime ownership claimed"){PrivateRecoveryRpc.prepare(messenger)}
   refused("RPC ownership unavailable"){SensitiveRecoveryProcess.install(context)}
   refused("engine already bound"){runtime.bind(messenger){error("unexpected key read")}}
   check(runtime.channelState()==before)
   val fact=read.readOriginalFinality();check(fact.state=="committed"&&fact.enrollmentState=="active"&&keyReads==1)
   check(runtime.channelState()==before)
   // Dart's next final HTTP call signals close while that native read is pending.
   var pendingFailure="none"
   try{read.readOriginalFinality()}catch(e:Exception){check(e is RecoveryUnknownOutcome || e is SensitiveRuntimeNotReady);pendingFailure=e.javaClass.simpleName}
   check(pendingFailure!="none"&&runtime.state()==SensitiveRecoveryGate.State.Closed)
   check(runtime.channelState()==before.copy(revision=1L,retired=true));runtime.close();check(runtime.channelState()==before.copy(revision=1L,retired=true))
   refused("runtime ownership claimed"){PrivateRecoveryRpc.prepare(messenger)}
   var typedClosed=false;try{read.readOriginalFinality()}catch(e:SensitiveRuntimeNotReady){typedClosed=e.observed==SensitiveRecoveryGate.State.Closed};check(typedClosed)
   return mapOf("state" to "closed","firstFact" to "committed:active","legacyRefusedBeforeAndAfter" to true,"secondInstallRefused" to true,"secondBindRefused" to true,"channelUnchangedAfterRefusals" to true,"pendingRefused" to (pendingFailure!="none"),"pendingFailure" to pendingFailure,"incarnation" to before.incarnation,"revision" to 1,"retired" to true,"keyReads" to keyReads)
  }finally{runtime.close();active.set(null)}
 }
}
