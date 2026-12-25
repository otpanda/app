package app.otpanda

import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest
import java.util.zip.ZipFile

object WitnessNative {
    @JvmStatic external fun check(db: Long, dartOpen: Long, dartControl: Long, path: String, other: String, apk: String, offset: Long, size: Long): Int
}

// This activity is copied only into the throwaway host after bootstrap.
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "otpanda-test/623-witness").setMethodCallHandler { call, reply ->
            try {
                when (call.method) {
                    "files" -> reply.success(filesDir.absolutePath)
                    "loadAfterDart" -> {
                        val path = applicationInfo.sourceDir
                        val expected = call.argument<String>("expected") ?: error("no expected digest")
                        val offset = intent.getLongExtra("zip_offset", -1)
                        check(offset >= 16384 && offset % 16384 == 0L)
                        val size = ZipFile(path).use { apk ->
                            val entry = apk.getEntry("lib/x86_64/libsqlcipher.so") ?: error("missing sqlite ELF")
                            check(entry.method == java.util.zip.ZipEntry.STORED && entry.size in 1L..20000000L)
                            val bytes = apk.getInputStream(entry).use { it.readBytes() }
                            val digest = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
                            check(digest == expected)
                            entry.size
                        }
                        System.loadLibrary("otp623_witness")
                        reply.success(listOf(path, offset, size))
                    }
                    "verdict" -> {
                        val message = call.arguments as String
                        check(message.startsWith("PASS:") || message.startsWith("FAIL:"))
                        Log.i("OTP623Witness", message)
                        reply.success(null)
                    }
                    else -> reply.notImplemented()
                }
            } catch (e: Throwable) {
                reply.error("OTP623", e.toString(), null)
            }
        }
    }
}
