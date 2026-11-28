package app.otpanda.fixture

import app.otpanda.MainActivity
import android.content.pm.PackageManager
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// DEBUG-ONLY fixture activity. Extends the REAL MainActivity: the real engine, the real
// ContactSuggestionsHost registration and the real onRequestPermissionsResult forward all run
// unchanged (that composition is the thing under test). Additions, all debug-only:
//  - a "contactsfx/driver" channel so the fixture Dart entry (contacts_fixture_main.dart) can seed
//    synthetic contacts, read its scenario config, ask for an activity recreation and report
//    evidence to logcat (tag CNTFX);
//  - native CNTFX probe logs for activity_create / activity_destroy / permission_result, so the
//     harness can prove recreation happened and the permission forward delivered a result.
// Seeded contacts use a fixture account type and are removed by clear. WRITE_CONTACTS is declared in
// the DEBUG manifest only; production declares READ_CONTACTS via bootstrap.sh. No real account or
// address book entry is touched.
class ContactsFixtureActivity : MainActivity() {
    private val tag = "CNTFX"

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        Log.i(tag, "ev=log name=activity_create recreated=${intent.getBooleanExtra("recreated", false)}")
        super.onCreate(savedInstanceState)
    }

    override fun onDestroy() {
        Log.i(tag, "ev=log name=activity_destroy")
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        Log.i(tag, "ev=log name=permission_result requestCode=$requestCode granted=${grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED}")
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "contactsfx/driver").setMethodCallHandler { call, result ->
            when (call.method) {
                "config" -> result.success(mapOf(
                    "scenario" to (intent.getStringExtra("scenario") ?: "none"),
                    "query" to (intent.getStringExtra("query") ?: "dana"),
                    "recreated" to (intent.getBooleanExtra("recreated", false))))
                "log" -> {
                    val kv = (call.argument<Map<*, *>>("kv") ?: emptyMap<String, String>()).entries.joinToString(" ") { "${it.key}=${it.value}" }
                    Log.i(tag, "ev=log name=${call.argument<String>("name")} $kv")
                    result.success(null)
                }
                "seed" -> {
                    @Suppress("UNCHECKED_CAST")
                    val rows = (call.argument<List<Map<String, String>>>("contacts") ?: emptyList())
                    result.success(seed(rows))
                }
                "clear" -> result.success(clear())
                "recreateNow" -> {
                    intent.putExtra("recreated", true)
                    result.success(null)
                    recreate()
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun seed(rows: List<Map<String, String>>): Int {
        val ops = ArrayList<android.content.ContentProviderOperation>()
        rows.forEachIndexed { i, c ->
            val raw = ops.size
            ops += android.content.ContentProviderOperation.newInsert(android.provider.ContactsContract.RawContacts.CONTENT_URI)
                .withValue(android.provider.ContactsContract.RawContacts.ACCOUNT_TYPE, "app.otpanda.fixture")
                .withValue(android.provider.ContactsContract.RawContacts.ACCOUNT_NAME, "contactsfx").build()
            ops += android.content.ContentProviderOperation.newInsert(android.provider.ContactsContract.Data.CONTENT_URI)
                .withValueBackReference(android.provider.ContactsContract.Data.RAW_CONTACT_ID, raw)
                .withValue(android.provider.ContactsContract.Data.MIMETYPE, android.provider.ContactsContract.CommonDataKinds.StructuredName.CONTENT_ITEM_TYPE)
                .withValue(android.provider.ContactsContract.CommonDataKinds.StructuredName.DISPLAY_NAME, c["name"] ?: "Fixture $i").build()
            ops += android.content.ContentProviderOperation.newInsert(android.provider.ContactsContract.Data.CONTENT_URI)
                .withValueBackReference(android.provider.ContactsContract.Data.RAW_CONTACT_ID, raw)
                .withValue(android.provider.ContactsContract.Data.MIMETYPE, android.provider.ContactsContract.CommonDataKinds.Email.CONTENT_ITEM_TYPE)
                .withValue(android.provider.ContactsContract.CommonDataKinds.Email.ADDRESS, c["email"] ?: "fixture$i@example.test").build()
        }
        return try { contentResolver.applyBatch(android.provider.ContactsContract.AUTHORITY, ops).size } catch (t: Throwable) { Log.i(tag, "ev=log name=seed_error type=${t.javaClass.simpleName}"); -1 }
    }

    private fun clear(): Int = try {
        contentResolver.delete(android.provider.ContactsContract.RawContacts.CONTENT_URI,
            "${android.provider.ContactsContract.RawContacts.ACCOUNT_TYPE}=?", arrayOf("app.otpanda.fixture"))
    } catch (t: Throwable) { -1 }
}
