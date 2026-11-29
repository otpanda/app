package app.otpanda

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Copies a secret to the clipboard flagged as sensitive, so the system and
 *  keyboards can hide the preview. API 33+ uses the platform constant; older
 *  releases get the legacy extra key, which only some keyboards honor. The
 *  text is never logged and never echoed back. */
object SensitiveClipboardHost {
    private const val CHANNEL = "app.otpanda/clipboard"
    private const val LEGACY_KEY = "android.content.extra.IS_SENSITIVE"

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "copy") return@setMethodCallHandler result.notImplemented()
            val text = call.argument<String>("text")
            if (text == null) return@setMethodCallHandler result.error("args", "text", null)
            try {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                val clip = ClipData.newPlainText("", text)
                clip.description.extras = PersistableBundle().apply {
                    putBoolean(
                        if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else LEGACY_KEY,
                        true
                    )
                }
                cm.setPrimaryClip(clip)
                result.success(true)
            } catch (e: Exception) {
                result.error("clipboard", e.javaClass.simpleName, null)
            }
        }
    }
}
