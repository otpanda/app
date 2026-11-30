package org.otpanda.sensitive

import java.net.HttpURLConnection
import java.net.URL

/** Native session owner must expose monotonic credential/identity epochs and invalidate
 * sensitive work on auth refusal. Routine bearer replacement alone leaves the validated original scope/revision stable. No UI bearer argument. */
interface RecoverySession {
    fun snapshot(): EnrollmentSession?
    fun revision(): Long
    fun accessToken(): String?
    fun invalidate()
}
internal class RecoveryAuthenticationRefusal(val status:Int):Exception()
class RecoveryWireFailure(val unconfirmed: Boolean):Exception()

/** Direct fixed-origin native wire. No host registration. Single connection/attempt,
 * redirects/cookies forbidden, system HTTPS trust only, explicit byte and time bounds. */
internal class HttpsRecoveryWire(private val source:RecoverySession,
    private val open:(URL)->HttpURLConnection={it.openConnection() as HttpURLConnection}):RecoveryWire {
    override fun session()=source.snapshot()
    override fun authorityRevision()=source.revision()
    override fun post(step:String,body:Map<String,Any>,expected:EnrollmentSession):RecoveryHttpReply {
        require(step in setOf("session-context","enroll-final-state","enroll-cancel-begin","enroll-cancel-finish"))
        val revision=source.revision()
        fun checkAuthority(){check(source.snapshot()==expected && source.revision()==revision){"native session changed"}}
        checkAuthority()
        val bearer=source.accessToken()
        checkAuthority() // accessToken may renew. Never silently rebind this invocation.
        require(!bearer.isNullOrBlank() && bearer.length<=8192 && bearer.none{it=='\r'||it=='\n'})
        check(java.net.CookieHandler.getDefault()==null){"cookie handler not permitted"}
        val bytes=EnrollmentJson.encode(body).toByteArray(Charsets.UTF_8)
        require(bytes.size<=200000)
        val url=URL("https://otpanda-api.abrahammurciano.workers.dev/v1/scratch-android-sensitive/$step")
        var sent=false
        try{
            val c=open(url)
            val timer=java.util.Timer("sensitive-http-deadline", true)
            val expired=java.util.concurrent.atomic.AtomicBoolean(false)
            timer.schedule(object:java.util.TimerTask(){override fun run(){expired.set(true);c.disconnect()}},30000)
            try{
                check(c.url==url)
                c.requestMethod="POST";c.instanceFollowRedirects=false;c.useCaches=false;c.connectTimeout=10000;c.readTimeout=20000
                c.setRequestProperty("Content-Type","application/json");c.setRequestProperty("Accept","application/json")
                c.setRequestProperty("Authorization","Bearer $bearer");c.doOutput=true;c.setFixedLengthStreamingMode(bytes.size)
                checkAuthority()
                sent=true // connection/output acquisition can transmit headers or a partial request.
                val output=c.outputStream
                checkAuthority()
                sent=true // acquiring/writing/closing output may have sent bytes; never retry.
                output.use{it.write(bytes)}
                val status=c.responseCode
                if(status==401||status==403){source.invalidate();throw RecoveryAuthenticationRefusal(status)} // server refusal, not unknown outcome.
                val stream=if(status in 200..299)c.inputStream else c.errorStream
                val response=stream?.use{input->
                    val out=java.io.ByteArrayOutputStream();val buf=ByteArray(4096)
                    while(out.size()<=65536){val n=input.read(buf,0,minOf(buf.size,65537-out.size()));if(n<0)break;out.write(buf,0,n)}
                    require(out.size()<=65536);out.toByteArray()
                }?:ByteArray(0)
                
                checkAuthority()
                check(!expired.get()) { "total deadline" }
                return RecoveryHttpReply(status,response)
            }finally{timer.cancel();c.disconnect()}
        }catch(e:RecoveryAuthenticationRefusal){throw e}
        catch(e:RecoveryWireFailure){throw e}
        catch(e:Exception){throw RecoveryWireFailure(sent)}
    }
}
