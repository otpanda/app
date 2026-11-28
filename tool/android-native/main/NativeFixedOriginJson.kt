package app.otpanda

import java.net.URL
import javax.net.ssl.HttpsURLConnection
import org.json.JSONObject
import org.json.JSONTokener

/** Exact fixed-origin JSON transport for native-owned auth ceremonies. No
 * cookies, redirects, dynamic destination or persistent bearer. Public method
 * accepts only individually reviewed route literals, never URL fragments. */
internal class NativeFixedOriginJson {
    fun logout204(body:JSONObject):Boolean {
        val data=body.toString().toByteArray(Charsets.UTF_8);require(data.size<=4096)
        val c=URL("https://otpanda-api.abrahammurciano.workers.dev/auth/native/logout").openConnection() as HttpsURLConnection
        return NativeRequestDeadline.run(c){try{
            c.instanceFollowRedirects=false;c.connectTimeout=10000;c.readTimeout=10000;c.requestMethod="POST";c.doOutput=true
            c.setRequestProperty("Content-Type","application/json");c.setRequestProperty("Cache-Control","no-store");c.setFixedLengthStreamingMode(data.size)
            c.outputStream.use{it.write(data)}
            c.responseCode==204
        }finally{data.fill(0);c.disconnect()}}
    }
    fun post(path:String,body:JSONObject):JSONObject {
        require(path in setOf("/auth/native/challenge","/auth/native/renew"))
        val data=body.toString().toByteArray(Charsets.UTF_8)
        require(data.size<=16384)
        val c=URL("https://otpanda-api.abrahammurciano.workers.dev$path").openConnection() as HttpsURLConnection
        return NativeRequestDeadline.run(c){try {
            c.instanceFollowRedirects=false;c.connectTimeout=10000;c.readTimeout=10000
            c.requestMethod="POST";c.doOutput=true
            c.setRequestProperty("Content-Type","application/json");c.setRequestProperty("Cache-Control","no-store")
            c.setFixedLengthStreamingMode(data.size);c.outputStream.use{it.write(data)}
            if(c.responseCode!=200)throw RotationUnavailable()
            val bytes=c.inputStream.use{input->
                val out=java.io.ByteArrayOutputStream();val buf=ByteArray(1024)
                while(out.size()<=16384){val n=input.read(buf,0,minOf(buf.size,16385-out.size()));if(n<0)break;out.write(buf,0,n)}
                out.toByteArray()
            }
            require(bytes.size<=16384)
            val text=Charsets.UTF_8.newDecoder().onMalformedInput(java.nio.charset.CodingErrorAction.REPORT).decode(java.nio.ByteBuffer.wrap(bytes)).toString()
            StrictNativeJson(text).validate()
            val tok=JSONTokener(text);val result=tok.nextValue() as? JSONObject?:throw RotationUnavailable()
            require(tok.nextClean()=='\u0000');result
        } finally {data.fill(0);c.disconnect()}}
    }
}
