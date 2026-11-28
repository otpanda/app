package app.otpanda
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
object NativeLogoutMessage {
    fun valid(bytes:ByteArray,device:String)=check(bytes,device,"logout")
    fun validRenew(bytes:ByteArray,device:String)=check(bytes,device,"renew")
    private fun check(bytes:ByteArray,device:String,purpose:String):Boolean {
        val s=try{Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()}catch(_:Exception){return false}
        val p=s.split('\n')
        return p.size==5&&p[0]=="otpanda-native-v1"&&p[1]=="POST /auth/native/$purpose"&&p[2]==device&&Regex("otpda_[A-Za-z0-9_-]{55}").matches(p[3])&&Regex("[0-9]{1,16}").matches(p[4])
    }
}
