package org.otpanda.sensitive
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Disabled, outbound-only binding preparation. No MainActivity/overlay reference.
 * Owner must call close on engine detach/replacement, not only Activity destroy.
 * Blocking call must run on a worker. Callbacks run through the engine main loop.
 */
internal class PrivateRecoveryRpc private constructor(messenger:BinaryMessenger):AutoCloseable {
 companion object {
  private val slot=SensitiveRpcSlot<PrivateRecoveryRpc>()
  // Legacy qualification path, forbidden permanently once process install claims.
  fun prepare(messenger:BinaryMessenger):PrivateRecoveryRpc = slot.legacy({PrivateRecoveryRpc(messenger)},{it.close()})
  fun installRuntime(context:android.content.Context):SensitiveRecoveryRuntime = slot.claim { token ->
   SensitiveRecoveryRuntime(context.applicationContext) { messenger -> slot.owned(token) { PrivateRecoveryRpc(messenger) } }
  }
 }

 private val channel=MethodChannel(messenger,"app.otpanda/sensitive-private-v1")
 private val main=Handler(Looper.getMainLooper())
 val incarnation=UUID.randomUUID().toString()
 private val disposed=AtomicBoolean(false)
 val revision=AtomicLong(0)
 @Volatile var disposeOutcome="not-requested";private set
 private val pending=ConcurrentHashMap.newKeySet<CompletableFuture<Map<*,*>>>()
 fun call(method:String,body:Map<String,Any> = emptyMap()):Map<*,*> {
  check(Looper.myLooper()!=Looper.getMainLooper()){"worker required"}
  if(disposed.get())throw RecoveryWireFailure(false)
  val future=CompletableFuture<Map<*,*>>();pending.add(future)
  if(disposed.get()){pending.remove(future);throw RecoveryWireFailure(false)}
  main.post {
   if(disposed.get()){future.completeExceptionally(RecoveryWireFailure(false));return@post}
   try{channel.invokeMethod(method,body+mapOf("incarnation" to incarnation),object:MethodChannel.Result {
    override fun success(value:Any?){if(!disposed.get()) {if(value is Map<*,*>)future.complete(value)else future.completeExceptionally(RecoveryUnknownOutcome())}}
    override fun error(code:String,message:String?,details:Any?){future.completeExceptionally(RecoveryUnknownOutcome())}
    override fun notImplemented(){future.completeExceptionally(RecoveryUnknownOutcome())}
   })}catch(_:Exception){future.completeExceptionally(RecoveryUnknownOutcome())}
  }
  try{return future.get(30,TimeUnit.SECONDS)}catch(e:Exception){close();throw RecoveryUnknownOutcome()}finally{pending.remove(future)}
 }
 fun attach(){val r=call("attach");if(r["kind"]!="attached"||r["incarnation"]!=incarnation){close();throw RecoveryAuthorityChanged()}}
 fun isRetired():Boolean=disposed.get()
 override fun close() = slot.close(this) { retireLocked() }
 private fun retireLocked(){if(!disposed.compareAndSet(false,true))return;revision.incrementAndGet();pending.forEach{it.completeExceptionally(RecoveryUnknownOutcome())};pending.clear();disposeOutcome="scheduled";main.post{try{channel.invokeMethod("dispose",mapOf("incarnation" to incarnation));disposeOutcome="invoke-returned"}catch(e:Exception){disposeOutcome="threw-"+e.javaClass.simpleName}}}
}
