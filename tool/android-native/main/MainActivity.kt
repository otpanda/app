package app.otpanda

import android.content.Intent
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec

open class MainActivity : FlutterActivity() {
    private companion object {
        const val STOP_RESET_MS = 60_000L
        val registration = AndroidRegistrationWriters.guard
        val logoutLease = AndroidRegistrationWriters.logoutLease
    }
    private var channel: MethodChannel? = null
    private var pendingLink: String? = null
    // A page link (https://otpanda.github.io/app/#/route) carries only a route fragment; Dart re-validates it.
    private var pageChannel: MethodChannel? = null
    private var pendingPageLink: String? = null
    private val prefs get() = getSharedPreferences("otpanda_native", Context.MODE_PRIVATE)
    private val aliases = arrayOf("otpanda_renewal_a", "otpanda_renewal_b")
    // The installed qualification lane is debug-only. Production never
    // registers this draft route, even if an external intent carries extras.
    private val logoutQualification get() =
        applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0 &&
            android.os.Build.HARDWARE in setOf("ranchu", "goldfish")
    private val logoutRecords by lazy { AndroidProtectedLogoutRecords(this) }
    private val logoutCredentials by lazy { AndroidDurableLogoutCredentials(this) }
    private val credentialMutations = setOf("phonePendingWrite", "phonePendingClear", "phoneRequestBegin", "phoneRequestAdopt",
        "phoneRequestSign", "ensureKey", "beginNewKey", "commitNewKey", "discardNewKey", "sign", "deleteKey", "writeDeviceId", "clearDeviceId")

    private val credentialReads = setOf("readDeviceId", "hasPendingKey", "readLogoutCredentialFingerprint",
        "phonePendingRead", "phonePendingKey", "captureRegistrationForSignOut", "isSignOutRegistrationCurrent")

    private fun readCurrentDeviceForHost(): String? {
        if (!logoutQualification) return prefs.getString("device_id", null)
        return logoutCredentials.activeDevice()
    }


    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        AppLockHost.protect(this)
        super.onCreate(savedInstanceState)
    }

    private var engineLeaseListener: FlutterEngine.EngineLifecycleListener? = null
    private var engineLease: AndroidLogoutProcessLease.Engine? = null
    private fun detachEngineLease() {
        engineLease?.let(logoutLease::detach)
        engineLease = null
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        detachEngineLease()
        engineLeaseListener?.let(flutterEngine::removeEngineLifecycleListener)
        engineLeaseListener = null
        LocalLockRecoveryHost.dispose()
        super.cleanUpFlutterEngine(flutterEngine)
    }
    override fun onRequestPermissionsResult(requestCode:Int,permissions:Array<out String>,grantResults:IntArray){
        super.onRequestPermissionsResult(requestCode,permissions,grantResults)
        ContactSuggestionsHost.onPermissionResult(this,requestCode,grantResults)
    }
    // A passkey provider (e.g. Bitwarden) may stop this activity while its own screen is up. Cancelling at once would
    // end the pending request ("Request cancelled by OTPanda"), so the reset after a stop waits STOP_RESET_MS and is
    // dropped if the activity starts again. Destroy, session changes and device-id changes still reset immediately.
    private val stopHandler=android.os.Handler(android.os.Looper.getMainLooper())
    private val stopReset=Runnable{LocalLockRecoveryHost.reset()}
    // postDelayed runs on uptime, which stops while the device sleeps, so onStart also checks real elapsed time.
    private var stoppedAt=-1L
    override fun onStart(){stopHandler.removeCallbacks(stopReset);if(stoppedAt>=0&&android.os.SystemClock.elapsedRealtime()-stoppedAt>=STOP_RESET_MS)LocalLockRecoveryHost.reset();stoppedAt=-1L;super.onStart()}
    override fun onStop(){stopHandler.postDelayed(stopReset,STOP_RESET_MS);stoppedAt=android.os.SystemClock.elapsedRealtime();super.onStop()}
    override fun onDestroy(){stopHandler.removeCallbacks(stopReset);LocalLockRecoveryHost.reset();AppLockHost.reset();super.onDestroy()}

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        engineLease = logoutLease.attach()
        val listener = object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {
                engineLease = engineLease?.let(logoutLease::restart)
            }
            override fun onEngineWillDestroy() = detachEngineLease()
        }
        engineLeaseListener = listener
        flutterEngine.addEngineLifecycleListener(listener)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.otpanda/native")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            try {
                val engine = engineLease ?: run { result.error("keystore", null, null); return@setMethodCallHandler }
                val ordinaryCredentialAccess = call.method in credentialMutations || call.method in credentialReads
                if (ordinaryCredentialAccess && logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY) {
                    result.error("keystore", "logout operation pending", null)
                    return@setMethodCallHandler
                }
                if (logoutQualification && call.method in credentialMutations) {
                    if (registration.readRegistration { logoutCredentials.deniesExactLiveRegistration() }) {
                        result.error("keystore", "logout cleanup pending", null)
                        return@setMethodCallHandler
                    }
                }
                when (call.method) {
                    "phonePendingRead" -> result.success(registration.readRegistration { readPhonePending() })
                    "phonePendingWrite" -> { registration.mutate { writePhonePending(call.argument<String>("value")!!) }; result.success(null) }
                    "phonePendingClear" -> { registration.mutate { clearPhonePending() }; result.success(null) }
                    "phonePendingKey" -> result.success(registration.readRegistration { val alias = phoneSigningAlias(); require(store().containsAlias(alias)); publicPoint(alias) })
                    "phoneRequestBegin" -> result.success(registration.mutate { beginPhoneRequest() })
                    "phoneRequestSign" -> result.success(registration.readRegistration { signAlias(phoneSigningAlias(), call.argument<ByteArray>("message")!!) })
                    "phoneRequestAdopt" -> { registration.completeDevicePublication { adoptPhoneRequest(call.argument<String>("id")!!, call.argument<ByteArray>("public")!!) }; result.success(null) }
                    "ensureKey" -> result.success(registration.mutate { ensureActive() })
                    "beginNewKey" -> result.success(registration.mutate { beginNew() })
                    "commitNewKey" -> { registration.completeDevicePublication { commitNew() }; result.success(null) }
                    "discardNewKey" -> { registration.mutate { discardNew() }; result.success(null) }
                    "hasPendingKey" -> result.success(registration.readRegistration { store().containsAlias(pendingAlias()) })
                    "readLogoutCredentialFingerprint" -> result.success(registration.readRegistration { readLogoutCredentialFingerprint(call.argument<String>("device")!!) })
                    "sign" -> result.success(registration.readRegistration { sign(call.argument<ByteArray>("message")!!, call.argument<Boolean>("pending") == true) })
                    "deleteKey" -> { registration.mutate { clearPhonePending(); (aliases + phoneAliases).forEach { deleteKey(it) }; prefs.edit().remove("active").apply() }; result.success(null) }
                    "readDeviceId" -> result.success(registration.readRegistration { readCurrentDeviceForHost() })
                    "captureRegistrationForSignOut" -> {
                        val device = call.argument<String>("device")!!
                        val ticket = captureRegistrationForSignOut(device)
                        result.success(ticket?.takeIf { logoutLease.captured(engine, it) })
                    }
                    "isSignOutRegistrationCurrent" -> {
                        val ticket = call.argument<String>("ticket")!!
                        result.success(logoutLease.ownsCapture(engine, ticket) && registration.isCurrent(ticket, ::readRegistrationIdentity))
                    }
                    "nativeSignOutPending" -> when (logoutLease.policy(engine)) {
                        AndroidLogoutProcessLease.Policy.OWNER_READY -> result.success(false)
                        AndroidLogoutProcessLease.Policy.PENDING -> result.success(true)
                        AndroidLogoutProcessLease.Policy.INACTIVE -> result.error("keystore", null, null)
                    }
                    "beginExactNativeSignOut" -> {
                        val ticket = call.argument<String>("ticket")!!
                        // The worker still compares the registration under its guard.
                        // Do not wait on that guard on the UI thread to open this lease.
                        result.success(logoutLease.begin(engine, ticket))
                    }
                    "finishExactNativeSignOut" -> result.success(logoutLease.finish(engine, call.argument<String>("ticket")!!))
                    "retireRegistrationAfterReceipt" -> {
                        if (logoutQualification) { result.notImplemented(); return@setMethodCallHandler }
                        val ticket = call.argument<String>("ticket")!!
                        val step = logoutLease.enqueue(engine, ticket)
                        if (step == null) { result.success("superseded"); return@setMethodCallHandler }
                        SeedCustodyHost.retireOrdinaryRegistration(this, ticket, step) { outcome ->
                            result.success(outcome.name.lowercase())
                        }
                    }
                    "logoutFinishCredentialAfterStorage" -> {
                        if (!logoutQualification) { result.notImplemented(); return@setMethodCallHandler }
                        val token = call.argument<String>("incarnation")
                        if (token == null) { result.error("keystore", null, null); return@setMethodCallHandler }
                        val ticket = call.argument<String>("ticket")
                        val step = ticket?.let { logoutLease.enqueue(engine, it) }
                        if ((ticket != null && step == null) ||
                            (ticket == null && logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY)) {
                            result.success("pending")
                            return@setMethodCallHandler
                        }
                        SeedCustodyHost.verifiedLogoutTerminal(this, token, ticket, step, done = { result.success(it) }) { terminal ->
                            try {
                                // Re-read the same sealed record after native storage readback.
                                val current = logoutRecords.confirmed()
                                if (terminal == null || current == null || !terminal.record.sameOperation(current)) {
                                    "pending"
                                } else if (logoutCredentials.terminal(current)) {
                                    // Already-settled proof says nothing about current credentials.
                                    "complete"
                                } else if (ticket == null || !terminal.originalTicket) {
                                    // The original operation and its ticket are a pair.
                                    // Another current ticket, including after restart, cannot replace it.
                                    "pending"
                                } else {
                                    val outcome = registration.retire(ticket, ::readRegistrationIdentity) { original ->
                                        val exact = logoutRecords.confirmed() ?: return@retire false
                                        exact.sameOperation(current) && original.device == exact.workspace.device &&
                                            original.fingerprint == exact.renewalFingerprint &&
                                            AndroidLogoutCredentialRetirement(logoutCredentials).finish(exact) ==
                                                AndroidLogoutCredentialRetirement.Result.COMPLETE
                                    }
                                    when (outcome) {
                                        AndroidRegistrationRetirement.Result.RETIRED -> "complete"
                                        AndroidRegistrationRetirement.Result.SUPERSEDED -> "superseded"
                                        AndroidRegistrationRetirement.Result.UNAVAILABLE -> "pending"
                                    }
                                }
                            } catch (_: Exception) { "pending" }
                        }
                    }
                    "writeDeviceId" -> { registration.beginDevicePublication { LocalLockRecoveryHost.reset(); check(prefs.edit().putString("device_id", call.argument<String>("id")).commit()) }; result.success(null) }
                    "clearDeviceId" -> { registration.completeDevicePublication { LocalLockRecoveryHost.reset(); check(prefs.edit().remove("device_id").commit()) }; result.success(null) }
                    "readRecognition" -> result.success(readRecognition())
                    "writeRecognition" -> { writeRecognition(call.argument<String>("value")!!); result.success(null) }
                    "clearRecognition" -> { clearRecognition(); result.success(null) }
                    "deviceLabel" -> result.success(deviceLabel())
                    "takeInitialLink" -> { val l = pendingLink; pendingLink = null; result.success(l) }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("keystore", e.javaClass.simpleName, null)
            }
        }
        val pc = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.otpanda/links")
        pageChannel = pc
        pc.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePageLink" -> { val l = pendingPageLink; pendingPageLink = null; result.success(l) }
                else -> result.notImplemented()
            }
        }
        ContactSuggestionsHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        SensitiveClipboardHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        AppLockHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        LocalLockRecoveryHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        GoogleFlavor.register(this, flutterEngine.dartExecutor.binaryMessenger)
        PasskeyHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        DeviceProofHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        ImportJournalHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        ImportPickerHost.register(flutterEngine)
        ExportFileHost.register(flutterEngine)
        SeedCustodyHost.register(this, flutterEngine.dartExecutor.binaryMessenger) { engineLease }
        if (logoutQualification) SeedCustodyHost.registerLogoutDraft(this, flutterEngine.dartExecutor.binaryMessenger) { engineLease }
        WrappingKeyHost.register(this, flutterEngine.dartExecutor.binaryMessenger)
        captureLink(intent)
    }

    // Separate authenticated encryption and no-backup file for requester PKCE,
    // one operation nonce and rendezvous. No access token may be stored here.
    private val phonePendingAlias = "otpanda_phone_pending_v1"
    private val phonePendingFile get() = android.util.AtomicFile(java.io.File(noBackupFilesDir, "phone-pending-v1.bin"))
    private fun phonePendingKey(): javax.crypto.SecretKey {
        (store().getKey(phonePendingAlias, null) as? javax.crypto.SecretKey)?.let { return it }
        val gen = javax.crypto.KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(KeyGenParameterSpec.Builder(phonePendingAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
        return gen.generateKey()
    }
    private fun writePhonePending(value: String) {
        require(value.toByteArray(Charsets.UTF_8).size <= 4096)
        val o=org.json.JSONObject(value)
        require(o.keys().asSequence().toSet()==setOf("v","id","rendezvous","number","expiresAt","verifier","nonce","public"))
        val c=javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        c.init(javax.crypto.Cipher.ENCRYPT_MODE,phonePendingKey())
        c.updateAAD("otpanda-phone-pending-v1".toByteArray(Charsets.UTF_8))
        val bytes=byteArrayOf(c.iv.size.toByte())+c.iv+c.doFinal(value.toByteArray(Charsets.UTF_8))
        val file=phonePendingFile;val out=file.startWrite()
        try { out.write(bytes);file.finishWrite(out) } catch(e:Exception) {file.failWrite(out);throw e}
    }
    private fun readPhonePending(): String? {
        val file=phonePendingFile
        if(!file.baseFile.exists())return null
        val bytes=file.openRead().use { it.readBytes() }
        require(bytes.size in 30..8192 && bytes[0].toInt()==12)
        // Missing key or failed authentication must be distinguishable from no
        // record. Never silently overwrite pending custody on a storage fault.
        val key=store().getKey(phonePendingAlias,null) as? javax.crypto.SecretKey ?: error("phone pending key unavailable")
        val c=javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        c.init(javax.crypto.Cipher.DECRYPT_MODE,key,javax.crypto.spec.GCMParameterSpec(128,bytes.copyOfRange(1,13)))
        c.updateAAD("otpanda-phone-pending-v1".toByteArray(Charsets.UTF_8))
        return String(c.doFinal(bytes.copyOfRange(13,bytes.size)),Charsets.UTF_8)
    }
    private fun clearPhonePending() {
        phonePendingFile.delete();store().deleteEntry(phonePendingAlias)
        prefs.edit().remove("phone_request_base_id").commit()
        phoneAliases.filter { it != activeAlias() }.forEach { deleteKey(it) }
    }

    // Google recognition secret: AES-GCM under a non-exportable AndroidKeyStore
    // key. Only ciphertext and IV reach a no-backup file. Never logged. Any
    // failure reads as "no recognition" (the server then falls back to browser).
    private val recognitionAlias = "otpanda_recognition"

    private fun recognitionKey(): javax.crypto.SecretKey {
        (store().getKey(recognitionAlias, null) as? javax.crypto.SecretKey)?.let { return it }
        val gen = javax.crypto.KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                recognitionAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).build()
        )
        return gen.generateKey()
    }

    // noBackupFilesDir is excluded from auto-backup and device transfer.
    private val recognitionFile get() = java.io.File(noBackupFilesDir, "recognition.bin")

    private fun writeRecognition(value: String) {
        require(value.isNotEmpty() && value.length <= 200)
        val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        c.init(javax.crypto.Cipher.ENCRYPT_MODE, recognitionKey())
        val ct = c.doFinal(value.toByteArray(Charsets.UTF_8))
        val tmp = java.io.File(noBackupFilesDir, "recognition.tmp")
        tmp.writeBytes(byteArrayOf(c.iv.size.toByte()) + c.iv + ct)
        require(tmp.renameTo(recognitionFile))
    }

    private fun readRecognition(): String? = try {
        val f = recognitionFile
        if (!f.exists()) null else {
            val raw = f.readBytes()
            val n = raw[0].toInt()
            val c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            c.init(
                javax.crypto.Cipher.DECRYPT_MODE, recognitionKey(),
                javax.crypto.spec.GCMParameterSpec(128, raw.copyOfRange(1, 1 + n))
            )
            String(c.doFinal(raw.copyOfRange(1 + n, raw.size)), Charsets.UTF_8)
        }
    } catch (e: Exception) { null }

    private fun clearRecognition() {
        recognitionFile.delete()
        try { store().deleteEntry(recognitionAlias) } catch (e: Exception) {}
    }

    // Best-effort display label only: the user-set device name when readable,
    // else the model. No permission, no serial/Android ID.
    private fun deviceLabel(): String? {
        val named = try {
            android.provider.Settings.Global.getString(contentResolver, "device_name")
        } catch (e: Exception) { null }
        val v = (named ?: android.os.Build.MODEL)?.trim().orEmpty()
        if (v.isEmpty()) return null
        return if (v.codePointCount(0, v.length) <= 40) v
        else v.substring(0, v.offsetByCodePoints(0, 40))
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        captureLink(intent)
        pendingPageLink?.let { l ->
            pageChannel?.invokeMethod("pageLink", l, object : MethodChannel.Result {
                override fun success(r: Any?) { if (pendingPageLink == l) pendingPageLink = null }
                override fun error(c: String, m: String?, d: Any?) {}
                override fun notImplemented() {}
            })
        }
        // The link stays pending until Dart acknowledges it; Dart also polls
        // takeInitialLink on resume, so a link is never lost to a late engine.
        pendingLink?.let { l ->
            channel?.invokeMethod("appLink", l, object : MethodChannel.Result {
                override fun success(r: Any?) { if (pendingLink == l) pendingLink = null }
                override fun error(c: String, m: String?, d: Any?) {}
                override fun notImplemented() {}
            })
        }
    }

    private fun captureLink(i: Intent?) {
        // Only the verified App Link shape reaches Dart; Dart re-validates it.
        val d = i?.data ?: return
        if (i.action == Intent.ACTION_VIEW && d.scheme == "https" &&
            d.host == "otpanda-api.abrahammurciano.workers.dev" &&
            d.userInfo == null && (d.port == -1 || d.port == 443) &&
            d.path == "/app-return") {
            pendingLink = d.toString()
        } else if (i.action == Intent.ACTION_VIEW && d.scheme == "https" &&
            d.host == "otpanda.github.io" &&
            d.userInfo == null && (d.port == -1 || d.port == 443) &&
            (d.path == "/app" || d.path == "/app/")) {
            // Only the fragment travels to Dart (a page route); the query string never does.
            pendingPageLink = d.fragment?.takeIf { it.length <= 1500 }
        }
    }

    private fun store(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private val phoneAliases = arrayOf("otpanda_phone_request_a", "otpanda_phone_request_b")
    private fun activeAlias(): String? = prefs.getString("active", null)?.takeIf { it in aliases || it in phoneAliases }
    private fun phoneRequestAlias(): String = phoneAliases.first { it != activeAlias() }
    private fun phoneSigningAlias(): String {
        val active = activeAlias()
        val raw = readPhonePending()
        if (active != null && raw != null && store().containsAlias(active)) {
            val expected = android.util.Base64.decode(org.json.JSONObject(raw).getString("public"), android.util.Base64.URL_SAFE or android.util.Base64.NO_WRAP or android.util.Base64.NO_PADDING)
            if (publicPoint(active).contentEquals(expected)) return active
        }
        return phoneRequestAlias()
    }
    private fun beginPhoneRequest(): ByteArray {
        check(prefs.edit().putString("phone_request_base_id", prefs.getString("device_id", null) ?: "").commit())
        val alias = phoneRequestAlias()
        deleteKey(alias); generate(alias)
        return publicPoint(alias)
    }
    // Both ownership fields commit together. A crash before commit retains the
    // exact replayable request; a crash after commit renews with the active key.
    private fun adoptPhoneRequest(id: String, expected: ByteArray) {
        require(Regex("^[A-Za-z0-9_-]{12}$").matches(id))
        val old = activeAlias()
        if (old != null && prefs.getString("device_id", null) == id && store().containsAlias(old) && publicPoint(old).contentEquals(expected)) {
            clearPhonePending()
            return
        }
        // The handler is synchronous on Android's main channel thread. Compare
        // the identity captured before request creation before the atomic adopt;
        // another sign-in/logout must never have its active key overwritten.
        val base = prefs.getString("phone_request_base_id", null) ?: error("phone identity snapshot missing")
        require(base == (prefs.getString("device_id", null) ?: ""))
        val alias = phoneRequestAlias()
        require(publicPoint(alias).contentEquals(expected))
        LocalLockRecoveryHost.reset()
        check(prefs.edit().putString("active", alias).putString("device_id", id).commit())
        if (old != null && old != alias) deleteKey(old)
        clearPhonePending()
    }
    private fun pendingAlias(): String = aliases.first { it != activeAlias() }

    /** Read-only exact credential proof for the protected logout journal.
     * Does not create or adopt a key, and runs on the same method thread as
     * key commits. Refuse missing/changed state rather than guessing. */
    private fun readLogoutCredentialFingerprint(device: String): String =
        AndroidLogoutRenewalIdentity.fingerprint(this, device)

    // The caller binds this volatile capture to its original mounted workspace
    // and carries it through positive receipt. Capture is not receipt proof.
    private fun captureRegistrationForSignOut(device: String): String? =
        registration.capture(device, ::readRegistrationIdentity)

    private fun readRegistrationIdentity(): AndroidRegistrationRetirement.Identity? {
        // A new capture cannot bless the gap between two Flutter calls or a
        // staged renewal. The old ticket was invalidated at the first write.
        if (store().containsAlias(pendingAlias())) return null
        return AndroidRegistrationWriters.identity(this)
    }

    private fun publicPoint(alias: String): ByteArray {
        val pub = store().getCertificate(alias).publicKey as ECPublicKey
        fun fix(b: java.math.BigInteger): ByteArray {
            val raw = b.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
            require(raw.size <= 32)
            return ByteArray(32 - raw.size) + raw
        }
        return byteArrayOf(4) + fix(pub.w.affineX) + fix(pub.w.affineY)
    }

    private fun generate(alias: String) {
        val gen = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
        gen.initialize(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setUserAuthenticationRequired(false)
                .build()
        )
        gen.generateKeyPair()
    }

    /** Active key, created only when none exists. Never replaces a valid key. */
    private fun ensureActive(): ByteArray {
        val a = activeAlias()
        if (a != null && store().containsAlias(a)) return publicPoint(a)
        val fresh = aliases[0]
        deleteKey(fresh); generate(fresh)
        prefs.edit().putString("active", fresh).commit()
        return publicPoint(fresh)
    }

    /** New key under the other alias; the active key stays valid and untouched. */
    private fun beginNew(): ByteArray {
        val p = pendingAlias()
        deleteKey(p); generate(p)
        return publicPoint(p)
    }

    /** After exchange 200: pending becomes active, the old key is deleted. */
    private fun commitNew() {
        val old = activeAlias()
        val p = pendingAlias()
        require(store().containsAlias(p))
        check(prefs.edit().putString("active", p).commit())
        if (old != null && old != p) deleteKey(old)
    }

    private fun discardNew() = deleteKey(pendingAlias())

    /** ECDSA-SHA256, DER (as the Keystore returns it). */
    private fun sign(message: ByteArray, pending: Boolean): ByteArray {
        val alias = if (pending) pendingAlias() else (activeAlias() ?: error("no key"))
        return signAlias(alias, message)
    }
    private fun signAlias(alias: String, message: ByteArray): ByteArray {
        val key = store().getKey(alias, null) as PrivateKey
        return Signature.getInstance("SHA256withECDSA").run {
            initSign(key); update(message); sign()
        }
    }

    private fun deleteKey(alias: String) {
        val ks = store()
        if (ks.containsAlias(alias)) ks.deleteEntry(alias)
    }
}
