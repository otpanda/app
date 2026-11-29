package app.otpanda.fixture

import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.util.Log
import app.otpanda.MainActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// DEBUG-ONLY fixture activity. Extends the REAL MainActivity: the real engine and the real
// SensitiveClipboardHost registration in configureFlutterEngine run unchanged (that composition
// is what is under test). The only addition is a "clipfx/driver" channel that lets the fixture
// Dart entry (clipboard_fixture_main.dart) read back the system ClipboardManager and log what the
// clip description really carries (tag CLPFX). Everything copied is a SYNTHETIC string.
class ClipboardFixtureActivity : MainActivity() {
    private val tag = "CLPFX"
    private val legacyKey = "android.content.extra.IS_SENSITIVE"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clipfx/driver").setMethodCallHandler { call, result ->
            when (call.method) {
                "hasFocus" -> result.success(window.decorView.hasWindowFocus())
                "log" -> {
                    val kv = (call.argument<Map<*, *>>("kv") ?: emptyMap<String, String>()).entries.joinToString(" ") { "${it.key}=${it.value}" }
                    Log.i(tag, "ev=log name=${call.argument<String>("name")} $kv")
                    result.success(null)
                }
                "inspect" -> {
                    val label = call.argument<String>("label") ?: "none"
                    val expected = call.argument<String>("expected") ?: ""
                    val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    val clip = cm.primaryClip
                    if (clip == null || clip.itemCount < 1) {
                        Log.i(tag, "ev=log name=clip_result label=$label clip=null textMatch=false sensitive=false extraKeys=0 api=${Build.VERSION.SDK_INT}")
                    } else {
                        val text = clip.getItemAt(0).coerceToText(this).toString()
                        val extras = clip.description.extras
                        val sensitive = extras?.getBoolean(legacyKey, false) == true
                        val constMatches = if (Build.VERSION.SDK_INT >= 33)
                            (android.content.ClipDescription.EXTRA_IS_SENSITIVE == legacyKey).toString() else "na"
                        Log.i(tag, "ev=log name=clip_result label=$label clip=present textMatch=${text == expected} " +
                            "sensitive=$sensitive extraKeys=${extras?.keySet()?.size ?: 0} constMatches=$constMatches api=${Build.VERSION.SDK_INT}")
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}
