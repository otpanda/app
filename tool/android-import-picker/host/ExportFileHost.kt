package app.otpanda

import android.app.Activity
import android.content.Intent
import android.net.Uri
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.UUID

/** Metadata-only create picker followed by one exact-ticket commit. No seed
 * crosses into the picker or any persistent queue. User destination is explicit.
 * Provider writes are not transactional: a failed write can leave a partial file
 * and the UI must say so, never claim a failed write left nothing behind. */
class ExportFileHost : FlutterPlugin, ActivityAware, PluginRegistry.ActivityResultListener {
    private var binding: ActivityPluginBinding? = null
    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null
    private var uri: Uri? = null
    private var ticket: String? = null
    // Reserve each request code durably before launch. Process/engine restart
    // cannot route an old picker result to a newly chosen destination.
    private var context: android.content.Context? = null
    private var activeCode: Int? = null

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        context = b.applicationContext
        channel = MethodChannel(b.binaryMessenger, "app.otpanda/export-file").also { it.setMethodCallHandler(::call) }
    }
    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        retire(); channel?.setMethodCallHandler(null); channel = null; context = null
    }
    override fun onAttachedToActivity(b: ActivityPluginBinding) { binding = b; b.addActivityResultListener(this) }
    override fun onDetachedFromActivityForConfigChanges() { binding?.removeActivityResultListener(this); binding = null }
    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)
    override fun onDetachedFromActivity() { binding?.removeActivityResultListener(this); binding = null; retire() }
    private fun retire() { pending?.success(null); pending = null; activeCode = null; uri = null; ticket = null }

    private fun call(call: MethodCall, result: MethodChannel.Result) {
        val a = call.arguments as? Map<*, *> ?: run { result.error("unavailable", null, null); return }
        when (call.method) {
            "choose" -> {
                val name = a["name"] as? String
                if (a.keys != setOf("name") || name == null || !Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,99}").matches(name) || name.contains("..")) {
                    result.error("unavailable", null, null); return
                }
                if (pending != null || ticket != null) { result.error("busy", null, null); return }
                val activity = binding?.activity
                if (activity == null) { result.error("unavailable", null, null); return }
                val code = reserveCode()
                if (code == null) { result.error("unavailable", null, null); return }
                activeCode = code; pending = result
                try { activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType("application/octet-stream")
                    .putExtra(Intent.EXTRA_TITLE, name), code) }
                catch (_: Exception) { retire() }
            }
            "cancel" -> {
                if (a.keys != setOf("ticket") || a["ticket"] != ticket) { result.error("unavailable", null, null); return }
                uri = null; ticket = null; result.success(null)
            }
            "commit" -> {
                val text = a["text"] as? String
                if (a.keys != setOf("ticket", "text") || a["ticket"] != ticket || ticket == null || text == null) {
                    result.error("unavailable", null, null); return
                }
                val destination = uri; val context = binding?.activity?.applicationContext
                uri = null; ticket = null
                if (destination == null || context == null || text.length > 4 * 1024 * 1024) { result.success(false); return }
                val bytes = text.toByteArray(Charsets.UTF_8)
                try {
                    if (bytes.size > 4 * 1024 * 1024) { result.success(false); return }
                    val output = context.contentResolver.openOutputStream(destination, "wt") ?: run { result.success(false); return }
                    output.use { it.write(bytes); it.flush() }
                    result.success(true)
                } catch (_: Exception) { result.success(false) }
                finally { bytes.fill(0) }
            }
            else -> result.notImplemented()
        }
    }
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != activeCode) return false
        val reply = pending; pending = null; activeCode = null
        val selected = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (selected?.scheme != "content") { reply?.success(null); return true }
        uri = selected; ticket = UUID.randomUUID().toString(); reply?.success(ticket)
        return true
    }
    private fun reserveCode(): Int? = synchronized(ExportFileHost::class.java) {
        val prefs = context?.getSharedPreferences("otpanda_export_picker", android.content.Context.MODE_PRIVATE) ?: return@synchronized null
        val next = try { prefs.getInt("next", 0) } catch (_: Exception) { return@synchronized null }
        if (next !in 0..2047 || !prefs.edit().putInt("next", next + 1).commit()) return@synchronized null
        0x6800 + next
    }
    companion object { fun register(engine: FlutterEngine) { engine.plugins.add(ExportFileHost()) } }
}
