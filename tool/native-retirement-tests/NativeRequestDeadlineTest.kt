package app.otpanda
import java.net.HttpURLConnection
import java.net.URL
import java.net.SocketTimeoutException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
fun main(){
 class Fake:HttpURLConnection(URL("https://example.invalid")){
  val disconnected=CountDownLatch(1)
  override fun connect(){}
  override fun disconnect(){disconnected.countDown()}
  override fun usingProxy()=false
 }
 val immediate=Fake();check(NativeRequestDeadline.run(immediate,1000){204}==204)
 check(immediate.disconnected.count==1L)
 val slow=Fake();val start=System.nanoTime()
 try{NativeRequestDeadline.run(slow,80){check(slow.disconnected.await(2,TimeUnit.SECONDS));204};error("late204 accepted")}
 catch(_:SocketTimeoutException){}
 check(TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start)<2000)
 val failed=Fake();try{NativeRequestDeadline.run(failed,1000){throw IllegalStateException("network")};error("failure swallowed")}catch(_:IllegalStateException){}
 println("Absolute native HTTP watchdog disconnects and rejects late204; fake connections only PASS")
}
