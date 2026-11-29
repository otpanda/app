package app.otpanda

import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import io.flutter.plugin.common.*
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
class HostTest {
    class Fake : BinaryMessenger {
        val h = HashMap<String, BinaryMessenger.BinaryMessageHandler?>()
        override fun send(c: String, m: ByteBuffer?) {}
        override fun send(c: String, m: ByteBuffer?, r: BinaryMessenger.BinaryReply?) {}
        override fun setMessageHandler(c: String, hh: BinaryMessenger.BinaryMessageHandler?) { h[c] = hh }
    }
    private val secret = "synthetic_secret_value"
    private fun call(f: Fake, method: String, args: Any?): Any? {
        val m = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
        var out: Any? = null
        f.h["app.otpanda/clipboard"]!!.onMessage(m.rewind() as ByteBuffer) { reply ->
            reply!!.rewind()
            out = try { StandardMethodCodec.INSTANCE.decodeEnvelope(reply) } catch (e: FlutterException) { "ERR:" + e.code }
        }
        return out
    }
    private fun check(key: String) {
        val ctx = RuntimeEnvironment.getApplication()
        val f = Fake()
        SensitiveClipboardHost.register(ctx, f)
        assertEquals(true, call(f, "copy", mapOf("text" to secret)))
        val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val c = cm.primaryClip!!
        assertEquals(secret, c.getItemAt(0).text.toString())
        val x = c.description.extras!!
        assertTrue(x.getBoolean(key, false))
        assertEquals(1, x.keySet().size)
    }
    @Test @Config(sdk = [33]) fun api33() {
        assertEquals("android.content.extra.IS_SENSITIVE", ClipDescription.EXTRA_IS_SENSITIVE)
        check(ClipDescription.EXTRA_IS_SENSITIVE)
    }
    @Test @Config(sdk = [32]) fun api32Legacy() { check("android.content.extra.IS_SENSITIVE") }
    @Test @Config(sdk = [33]) fun missingTextLeavesClipboardUntouched() {
        val ctx = RuntimeEnvironment.getApplication()
        val f = Fake()
        SensitiveClipboardHost.register(ctx, f)
        assertEquals("ERR:args", call(f, "copy", HashMap<String, Any>()))
        assertNull((ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip)
    }
}
