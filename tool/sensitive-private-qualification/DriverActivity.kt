package org.otpanda.qualify.sensitive_private_engine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Handler
import android.os.Looper
import org.otpanda.sensitive.*
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.CompletableFuture

/** Disposable generated fixture only. Production startup untouched. */
class MainActivity:FlutterActivity(){
 private var rpc:PrivateRecoveryRpc?=null
 override fun configureFlutterEngine(engine:FlutterEngine){
  super.configureFlutterEngine(engine)
  MethodChannel(engine.dartExecutor.binaryMessenger,"org.otpanda.qualify/driver").setMethodCallHandler{call,result->
   if(call.method=="runtimeSignal"){try{RuntimeOwnershipQualification.signal();result.success(null)}catch(e:Exception){result.error("runtime-signal",e.javaClass.simpleName,null)};return@setMethodCallHandler}
   if(call.method=="runRuntime"){Thread{try{val reply=RuntimeOwnershipQualification.run(this,engine.dartExecutor.binaryMessenger);Handler(Looper.getMainLooper()).post{result.success(reply)}}catch(e:Exception){Handler(Looper.getMainLooper()).post{result.error("runtime-qualification",e.javaClass.simpleName,e.stackTraceToString())}}}.start();return@setMethodCallHandler}
   if(call.method=="diskPrepare"){Thread{try{val reply=LedgerDiskQualification.run(this);Handler(Looper.getMainLooper()).post{result.success(reply)}}catch(e:Exception){Handler(Looper.getMainLooper()).post{result.error("disk-qualification",e.javaClass.simpleName,e.stackTraceToString())}}}.start();return@setMethodCallHandler}
   if(call.method=="hostSignal"){try{ReadOnlyHostQualification.signal();result.success(null)}catch(e:Exception){result.error("host-signal",e.javaClass.simpleName,null)};return@setMethodCallHandler}
   if(call.method=="runHost"||call.method=="runDiskHost"){val disk=call.method=="runDiskHost";val mode=call.arguments as String;Thread{try{val reply=ReadOnlyHostQualification.run(engine.dartExecutor.binaryMessenger,mode,if(disk)this else null);Handler(Looper.getMainLooper()).post{result.success(reply)}}catch(e:Exception){Handler(Looper.getMainLooper()).post{result.error("host-qualification",e.javaClass.simpleName,e.stackTraceToString())}}}.start();return@setMethodCallHandler}
   if(call.method!="run"){result.notImplemented();return@setMethodCallHandler}
   Thread{
    val timer=Executors.newSingleThreadScheduledExecutor()
    var stage="attach-first"
    try{
     val link=PrivateRecoveryRpc.prepare(engine.dartExecutor.binaryMessenger);rpc=link;link.attach()
     stage="authority-first";val authority=link.call("authority");check(authority["kind"]=="authority")
     fun post(r:PrivateRecoveryRpc,body:ByteArray)=r.call("post",mapOf("step" to "enroll-final-state","deviceId" to "device","body" to body))
     fun accepted(r:Map<*,*>){check(r["kind"]=="response"&&(r["body"] as ByteArray).contentEquals(byteArrayOf(-1,1)))}
     stage="bytes-first";accepted(post(link,byteArrayOf(1,2,3)))
     // Close while the engine remains alive and Dart response is pending.
     stage="pending-close";timer.schedule({link.close()},300,TimeUnit.MILLISECONDS)
     val started=System.nanoTime();var refused=false
     try{post(link,byteArrayOf(4))}catch(_:Exception){refused=true}
     val waitMs=(System.nanoTime()-started)/1_000_000;check(refused&&waitMs<5000)
     // Same messenger and same retained Dart owner, new native incarnation.
     stage="replacement-attach";val replacement=PrivateRecoveryRpc.prepare(engine.dartExecutor.binaryMessenger);rpc=replacement;replacement.attach()
     check(replacement.incarnation!=link.incarnation)
     accepted(post(replacement,byteArrayOf(1,2,3)));replacement.close()
     for(code in listOf(401,403)){stage="refusal-$code-admission"
      val refusalLink=PrivateRecoveryRpc.prepare(engine.dartExecutor.binaryMessenger);rpc=refusalLink
      val journal=PendingEnrollment(EnrollmentSession("owner","device",0,99,99),EnrollmentIssue("original","ab".repeat(32),9000),"otpanda.sensitive.v1.fixture-no-real-key",EnrollmentPhase.RESERVED)
      val wire=PrivateRecoveryWire(refusalLink){journal}
      val admitted=RecoveryAdmission(wire,android.os.SystemClock::elapsedRealtime).admit(journal)
      val request=RecoveryTransport(wire,android.os.SystemClock::elapsedRealtime).original(admitted.session,"original",admitted.revision)
      // Native drives fixed route; synthetic Dart server picks status by ordinal.
      stage="refusal-$code-post";var status=0;try{request.finalRead()}catch(e:RecoveryAuthenticationRefusal){status=e.status}
      check(status==code);refusalLink.close()
     }
     stage="timeout";val timed=PrivateRecoveryRpc.prepare(engine.dartExecutor.binaryMessenger);rpc=timed;timed.attach()
     val timeoutStarted=System.nanoTime();val timeoutReply=post(timed,byteArrayOf(8))
     val timeoutMs=(System.nanoTime()-timeoutStarted)/1_000_000
     check(timeoutReply["kind"]=="unknown"&&timeoutMs in 24000..29500);timed.close()
     stage="destroy";val destroyed=CompletableFuture<Boolean>();val postClose=CompletableFuture<Boolean>();var disposeOutcome="not-observed"
     Handler(Looper.getMainLooper()).post{
      val disposable=FlutterEngine(this)
      val detached=PrivateRecoveryRpc.prepare(disposable.dartExecutor.binaryMessenger)
      disposable.addEngineLifecycleListener(object:FlutterEngine.EngineLifecycleListener {
       override fun onPreEngineRestart(){detached.close()}
       override fun onEngineWillDestroy(){detached.close()}
      })
      disposable.destroy()
      Handler(Looper.getMainLooper()).post{disposeOutcome=detached.disposeOutcome;destroyed.complete(detached.revision.get()==1L)}
      Thread{var blocked=false;try{detached.call("authority")}catch(_:Exception){blocked=true};postClose.complete(blocked);println("SENSITIVE_DESTROY_POST_CLOSE_REFUSED="+blocked)}.start()
     }
     check(destroyed.get(5,TimeUnit.SECONDS)&&postClose.get(5,TimeUnit.SECONDS))
     Handler(Looper.getMainLooper()).post{result.success(mapOf("state" to "byte-roundtrip-replaced","retiredWaitMs" to waitMs,"timeoutMs" to timeoutMs,"destroyFenced" to true,"disposeOutcome" to disposeOutcome,"postCloseRefused" to true))}
    }catch(e:Exception){Handler(Looper.getMainLooper()).post{result.error("qualification",stage+":"+e.javaClass.simpleName,e.stackTraceToString())}}finally{timer.shutdownNow()}
   }.start()
  }
 }
 override fun cleanUpFlutterEngine(engine:FlutterEngine){rpc?.close();rpc=null;super.cleanUpFlutterEngine(engine)}
}
