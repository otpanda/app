package app.otpanda

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.otpanda.totp.*
import java.util.concurrent.Executors

/** Composed local adapters (seed custody, seed sync and workspace admission on one worker). Registration alone does not enroll, fetch, provision
 * or select an account. Production MainActivity registers this host after the
 * synthetic installed cold-workspace qualification on API34. One worker/core pair spans engine recreation in this process.
 */
object SeedCustodyHost {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private class State(context: Context) {
        val custody = NativeSeedCustodyCore(AndroidSeedVault(), OwnerStateFileStore(context))
        val installIds = NoBackupInstallIdStore(context)
        val syncCore = SeedSyncKeyCore(AndroidSyncKeyVault(), SeedSyncStateFileStore(context), custody)
        // The same worker coordinates seed use and retirement. A deny-first
        // automatic intent must suppress native use even before the custody
        // state advances or its checked write can be retried.
        val custodyChannel = NativeCustodyChannelHandler(custody,
            onPositiveKeyLoss = { owner ->
                val knownInstall = try { installIds.read() } catch (_: Exception) { null }
                try { syncCore.retireAfterNativeKeyLoss(owner, installedId = knownInstall) } catch (_: Exception) {} // original typed loss reaches Dart
            },
            allowLocalUse = { owner -> try { !syncCore.erasePending(owner) } catch (_: SyncKeyFailure) { false } },
        )
        // Both channels and the fused proof + erase run on the same worker.
        val admissionCore = WorkspaceAdmissionCore(
            AndroidWorkspaceAdmissionDocs(context), NoBackupWorkspaceCanary(context), installIds,
            { owner ->
                // A durable erase intent can precede the seed custody epoch write.
                // Do not reopen that old workspace in the crash gap.
                if (syncCore.erasePending(owner)) throw CustodyFailure(CustodyError.UNAVAILABLE)
                custody.readOwnerState(owner)
            },
            androidWorkspacePathFor(context), ::newCanaryId, androidPrepareWorkspaceDir(context),
            localDeviceId = { context.getSharedPreferences("otpanda_native", Context.MODE_PRIVATE).getString("device_id", null) },
            retiredQueue = { owner, install, epoch -> syncCore.retiredOfflineQueue(owner, install, epoch)?.name?.lowercase() },
            confirmedSuccessor = { owner, install, previous, next -> syncCore.confirmedSuccessor(owner, install, previous, next)?.name?.lowercase() },
            automaticPredecessor = { owner, install, previous -> syncCore.automaticPredecessor(owner, install, previous)?.name?.lowercase() },
            automaticSuccessor = { owner, install, previous, next -> syncCore.confirmedAutomaticSuccessor(owner, install, previous, next)?.name?.lowercase() },
        )
        val admission = WorkspaceAdmissionChannelHandler(admissionCore)
        val sync = SeedSyncChannelHandler(
            syncCore,
            custody, System::currentTimeMillis,
            installIds = installIds,
            authorizeDisable = { owner, install, epoch ->
                try { admissionCore.requireBoundSession(owner, install, epoch); true }
                catch (_: AdmissionFailure) { false }
            },
        )
        fun handle(method: String, args: Any?): ChannelReply =
            if (method.startsWith("sync")) sync.handle(method, args)
            else custodyChannel.handle(method, args)
    }
    // Only worker accesses state. The application context never retains Activity.
    private var state: State? = null

    fun register(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "app.otpanda/seed-custody").setMethodCallHandler { call, result ->
            dispatch(app, call.method, call.arguments(), result) { st, m, a -> st.handle(m, a) }
        }
        MethodChannel(messenger, "app.otpanda/workspace-admission").setMethodCallHandler { call, result ->
            dispatch(app, call.method, call.arguments(), result) { st, m, a -> st.admission.handle(m, a) }
        }
    }

    private fun dispatch(app: Context, method: String, arguments: Any?, result: MethodChannel.Result, run: (State, String, Any?) -> ChannelReply) {
        if (Build.VERSION.SDK_INT < 30) {
            ((arguments as? Map<*, *>)?.get("seed") as? ByteArray)?.fill(0)
            result.error("UNAVAILABLE", null, null)
            return
        }
        worker.execute {
            val reply = try {
                val current = state ?: State(app).also { state = it }
                run(current, method, arguments)
            } catch (_: Throwable) {
                ((arguments as? Map<*, *>)?.get("seed") as? ByteArray)?.fill(0)
                ChannelReply.Err("UNAVAILABLE")
            }
            main.post {
                when (reply) {
                    is ChannelReply.Ok -> result.success(reply.value)
                    is ChannelReply.Err -> result.error(reply.code, null, null)
                    is ChannelReply.NotImplemented -> result.notImplemented()
                }
            }
        }
    }
}
