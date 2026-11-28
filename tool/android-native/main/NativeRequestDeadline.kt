package app.otpanda

import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Whole-call bound, including slow-drip reads. Interruption requests disconnect;
 * Android socket connect/read timeouts remain the fallback if disconnect stalls. */
internal object NativeRequestDeadline {
    private val scheduler=Executors.newSingleThreadScheduledExecutor{r->Thread(r,"native-http-deadline").apply{isDaemon=true}}
    fun <T> run(connection:HttpURLConnection,timeoutMs:Long=12000,work:()->T):T {
        require(timeoutMs>0)
        val expired=AtomicBoolean(false)
        val future=scheduler.schedule({expired.set(true);connection.disconnect()},timeoutMs,TimeUnit.MILLISECONDS)
        try {
            val value=work()
            if(expired.get())throw SocketTimeoutException("Native request deadline")
            return value
        }finally{future.cancel(false)}
    }
}
