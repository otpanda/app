package app.otpanda

import java.net.URL
import javax.net.ssl.HttpsURLConnection
import java.nio.charset.CodingErrorAction
import java.nio.ByteBuffer
import org.json.JSONObject
import org.json.JSONTokener

/** Isolated native transport, not registered. Fixed release-origin source,
 * never Dart-configured URL, no redirects, no persisted bearer. DTO must match
 * reviewed API candidate before mount. Synthetic fixture needs separate compiled
 * reader, never a runtime origin override in this class. Call on worker only. */
class NativeSessionBindingReader {
    fun observe(access:String):SessionBinding {
        require(Regex("otpda_[A-Za-z0-9_-]{55}").matches(access))
        val c=URL("https://otpanda-api.abrahammurciano.workers.dev/auth/native/session-binding").openConnection() as HttpsURLConnection
        try {
            c.instanceFollowRedirects=false;c.connectTimeout=10000;c.readTimeout=10000
            c.requestMethod="POST";c.setRequestProperty("Authorization","Bearer $access")
            c.setRequestProperty("Cache-Control","no-store");c.doOutput=true;c.setFixedLengthStreamingMode(0)
            c.outputStream.use{}
            if(c.responseCode!=200)throw RotationUnavailable()
            val bytes=c.inputStream.use { input ->
                val out=java.io.ByteArrayOutputStream();val buffer=ByteArray(1024)
                while(out.size()<=8192){val n=input.read(buffer,0,minOf(buffer.size,8193-out.size()));if(n<0)break;out.write(buffer,0,n)}
                out.toByteArray()
            }
            if(bytes.size>8192)throw RotationUnavailable()
            val text=Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
            StrictNativeJson(text).validate()
            val tok=JSONTokener(text)
            val j=tok.nextValue() as? JSONObject?:throw RotationUnavailable()
            require(tok.nextClean()=='\u0000')
            // Field spelling deliberately held until API source is returned.
            if(j.opt("version") !is Int || j.opt("version")!=1)throw RotationUnavailable()
            val owner=j.opt("ownerId") as? String?:throw RotationUnavailable();val device=j.opt("deviceId") as? String?:throw RotationUnavailable()
            fun integer(key:String):Long {val v=j.opt(key);require(v is Int||v is Long);return (v as Number).toLong().also{require(it>=0&&it<=9007199254740991L)}}
            val generation=integer("generation");val fp=j.opt("publicKeySha256") as? String?:throw RotationUnavailable()
            integer("accessExpiresAt");integer("deviceIdleExpiresAt") // server validated, no phone-clock dependency
            require(j.length()==7)
            require(owner.isNotEmpty()&&owner.length<=256&&device.matches(Regex("[A-Za-z0-9_-]{12}"))&&generation>=0&&fp.matches(Regex("[a-f0-9]{64}")))
            return SessionBinding(owner,device,generation,fp)
        } finally {c.disconnect()}
    }
}
