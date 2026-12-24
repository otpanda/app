package app.otpanda

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.AtomicFile
import java.io.File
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
    private class State(private val context: Context) {
        // Runs on the shared native worker. A sealed prepared record reserves
        // the exact older owner before network send, closing the gap between a
        // remotely committed logout and publication of the confirmed phase.
        private val qualification = context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0 &&
            Build.HARDWARE in setOf("ranchu", "goldfish")
        private fun ordinaryMutationAllowed(owner: String): Boolean = !qualification || logoutRecords.reserved()?.workspace?.owner != owner

        /** Same denies as ordinary local use, but do not recover speculative reads. */
        private fun localUseAllowed(owner: String, settledOnly: Boolean): Boolean = try {
            val protected = if (!qualification) false else
                (if (settledOnly) logoutRecords.confirmedForColdRenewal() else logoutRecords.confirmed())?.workspace?.owner == owner
            !protected && !(if (settledOnly) syncCore.erasePendingForColdRenewal(owner) else syncCore.erasePending(owner))
        } catch (_: Exception) { false }

        private fun coldRenewalDisplayAllowed(owner: String, install: String, epoch: Long, namespace: String, device: String): Boolean =
            try { admissionCore.requireRenewalBinding(owner, install, epoch, device).namespace == namespace }
            catch (_: AdmissionFailure) { false }

        val custody = NativeSeedCustodyCore(AndroidSeedVault(), OwnerStateFileStore(context))
        val installIds = NoBackupInstallIdStore(context)
        val syncCore = SeedSyncKeyCore(AndroidSyncKeyVault(), SeedSyncStateFileStore(context), custody,
            authorizeLogoutGrant = ::authorizedLogoutGrant)
        // The same worker coordinates seed use and retirement. A deny-first
        // automatic intent must suppress native use even before the custody
        // state advances or its checked write can be retried.
        val custodyChannel = NativeCustodyChannelHandler(custody,
            onPositiveKeyLoss = { owner ->
                val knownInstall = try { installIds.read() } catch (_: Exception) { null }
                try { if (ordinaryMutationAllowed(owner)) syncCore.retireAfterNativeKeyLoss(owner, installedId = knownInstall) } catch (_: Exception) {} // original typed loss reaches Dart
            },
            allowLocalUse = { owner -> localUseAllowed(owner, false) },
            allowOwnerMutation = ::ordinaryMutationAllowed,
            allowColdRenewalDisplay = ::coldRenewalDisplayAllowed,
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
            settledOwnerState = { owner ->
                if (!localUseAllowed(owner, true)) throw CustodyFailure(CustodyError.UNAVAILABLE)
                custody.readSettledOwnerState(owner)
            },
        )
        val admission = WorkspaceAdmissionChannelHandler(admissionCore)
        private val logoutRecords by lazy { AndroidProtectedLogoutRecords(context) }
        private val logoutStorage by lazy { AndroidLogoutWorkspaceStorage(context, admissionCore) }
        private val logoutCredentials by lazy { AndroidDurableLogoutCredentials(context) }

        fun logoutNamespace(incarnation: String): String? = logoutRecords.confirmed()
            ?.takeIf { it.workspace.incarnation == incarnation }?.let { admissionCore.deniedLogoutNamespace(it.workspace) }

        fun terminalLogout(incarnation: String): AndroidProtectedLogoutRecords.Exact? = logoutRecords.confirmed()
            ?.takeIf { it.workspace.incarnation == incarnation && admissionCore.logoutTerminal(it.workspace) }


        /** Preparation-only bridge. Registration waits for the separate
         * credential terminal and disposable Android qualification. */
        private var explicitSuccessorAttempt: Pair<LogoutAdmissionBinding, String>? = null
        private data class GrantSuccessorAttempt(val old: LogoutAdmissionBinding, val session: String, val expiresAt: Long)
        private var grantSuccessorAttempt: GrantSuccessorAttempt? = null

        private fun authorizedLogoutGrant(owner: String, epoch: Long): String? {
            val attempt = grantSuccessorAttempt ?: return null
            return attempt.session.takeIf {
                qualification && attempt.expiresAt > SystemClock.elapsedRealtime() &&
                    attempt.old.owner == owner && attempt.old.epoch + 1 == epoch &&
                    explicitSuccessorOld(owner, it, false) == attempt.old
            }
        }

        private fun logoutSuccessorOld(owner: String, seed: SeedSyncKeyCore.LogoutSuccessorSeedProof?): LogoutAdmissionBinding? {
            // Cleared is allowed only after storage and credential terminal;
            // protected read errors are not treated as an empty journal.
            if (seed == null || logoutRecords.readForRecovery() != null) return null
            val retired = logoutCredentials.retiredDeviceFor(seed.incarnation) ?: return null
            val current = logoutCredentials.activeDevice() ?: return null
            if (current == retired || AndroidLogoutRenewalIdentity.fingerprint(context, current).isEmpty()) return null
            return LogoutAdmissionBinding(owner, seed.install, seed.oldEpoch, retired, seed.incarnation)
        }

        private fun explicitSuccessorOld(owner: String, nextServerSession: String, requireEnrolled: Boolean): LogoutAdmissionBinding? {
            val old = logoutSuccessorOld(owner, syncCore.logoutSuccessorSeedProof(owner, requireEnrolled)) ?: return null
            return old.takeIf { admissionCore.canExplicitlyStartLogoutSuccessor(it, old.epoch + 1, nextServerSession) }
        }

        fun logoutDraft(method: String, arguments: Any?): ChannelReply {
            val args = arguments as? Map<*, *> ?: return ChannelReply.Err("INVALID_INPUT")
            return when (method) {
                "logoutRead" -> if (args.isEmpty()) ChannelReply.Ok(logoutRecords.readForRecovery()) else ChannelReply.Err("INVALID_INPUT")
                "logoutCapture" -> {
                    if (args.keys != setOf("owner", "install", "epoch", "device")) return ChannelReply.Err("INVALID_INPUT")
                    val owner = args["owner"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val install = args["install"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val epoch = when (val n = args["epoch"]) { is Int -> n.toLong(); is Long -> n; else -> return ChannelReply.Err("INVALID_INPUT") }
                    val device = args["device"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val binding = admissionCore.captureLogoutBinding(owner, install, epoch, device)
                    val seeds = syncCore.captureLogoutSeedBinding(binding)
                    val fingerprint = AndroidLogoutRenewalIdentity.fingerprint(context, device)
                    ChannelReply.Ok(mapOf("owner" to owner, "install" to install, "epoch" to epoch, "device" to device,
                        "incarnation" to binding.incarnation, "seedKeyId" to seeds.keyId, "renewalFingerprint" to fingerprint))
                }
                "logoutCompareAndSwap" -> {
                    if (args.keys != setOf("expected", "replacement")) return ChannelReply.Err("INVALID_INPUT")
                    val expected = args["expected"].let { if (it == null) null else it as? String ?: return ChannelReply.Err("INVALID_INPUT") }
                    val replacement = args["replacement"].let { if (it == null) null else it as? String ?: return ChannelReply.Err("INVALID_INPUT") }
                    ChannelReply.Ok(logoutRecords.change(expected, replacement, canPrepare = { entry ->
                        admissionCore.matchesCapturedLogout(entry.workspace) &&
                            syncCore.captureLogoutSeedBinding(entry.workspace) == entry.seeds &&
                            AndroidLogoutRenewalIdentity.fingerprint(context, entry.workspace.device) == entry.renewalFingerprint
                    }, canClear = { entry -> admissionCore.logoutTerminal(entry.workspace) && logoutCredentials.terminal(entry) }))
                }
                "logoutCanStartExplicitSuccessor", "logoutPreflightExplicitSuccessor", "logoutStageExplicitSuccessor" -> {
                    if (args.keys != setOf("owner", "session")) return ChannelReply.Err("INVALID_INPUT")
                    val owner = args["owner"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val session = args["session"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val stage = method == "logoutStageExplicitSuccessor"
                    val old = explicitSuccessorOld(owner, session, stage) ?: return ChannelReply.Ok(false)
                    val exact = old to session
                    if (!stage) {
                        if (method == "logoutPreflightExplicitSuccessor") explicitSuccessorAttempt = exact
                        ChannelReply.Ok(true)
                    } else if (explicitSuccessorAttempt != exact) ChannelReply.Ok(false)
                    else {
                        explicitSuccessorAttempt = null
                        ChannelReply.Ok(admissionCore.stageExplicitLogoutSuccessor(old, old.epoch + 1, session) {
                            explicitSuccessorOld(owner, session, true) == old
                        })
                    }
                }
                "logoutPreflightGrantSuccessor", "logoutStageGrantSuccessor" -> {
                    if (!qualification) return ChannelReply.Ok(false)
                    if (args.keys != setOf("owner", "session")) return ChannelReply.Err("INVALID_INPUT")
                    val owner = args["owner"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val session = args["session"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    if (method == "logoutPreflightGrantSuccessor") {
                        val old = explicitSuccessorOld(owner, session, false) ?: return ChannelReply.Ok(false)
                        val now = SystemClock.elapsedRealtime()
                        val current = grantSuccessorAttempt
                        // Rechecking one lease never extends its lifetime.
                        if (current?.old == old && current.session == session) return ChannelReply.Ok(current.expiresAt > now)
                        grantSuccessorAttempt = GrantSuccessorAttempt(old, session, now + 120_000L)
                        ChannelReply.Ok(true)
                    } else {
                        fun confirmedOld() = logoutSuccessorOld(owner, syncCore.confirmedLogoutGrantSuccessor(owner, session))
                        val old = confirmedOld() ?: return ChannelReply.Ok(false)
                        val staged = admissionCore.stageExplicitLogoutSuccessor(old, old.epoch + 1, session) {
                            confirmedOld() == old
                        }
                        if (staged && grantSuccessorAttempt?.session == session) grantSuccessorAttempt = null
                        ChannelReply.Ok(staged)
                    }
                }
                "logoutDeny" -> {
                    if (args.keys != setOf("incarnation")) return ChannelReply.Err("INVALID_INPUT")
                    val token = args["incarnation"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    ChannelReply.Ok(logoutStorage.denyFromConfirmedJournal(token, syncCore))
                }
                "logoutRemoveAfterWriterClose" -> {
                    if (args.keys != setOf("incarnation")) return ChannelReply.Err("INVALID_INPUT")
                    val token = args["incarnation"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val namespace = logoutNamespace(token) ?: return ChannelReply.Ok(false)
                    if (!WrappingKeyHost.isFencedForLogout(namespace, token)) return ChannelReply.Ok(false)
                    ChannelReply.Ok(logoutStorage.removeFromConfirmedJournalAfterClose(token, syncCore))
                }
                else -> ChannelReply.NotImplemented
            }
        }

        val sync = SeedSyncChannelHandler(
            syncCore,
            custody, System::currentTimeMillis,
            allowOwnerMutation = ::ordinaryMutationAllowed,
            installIds = installIds,
            authorizeDisable = { owner, install, epoch ->
                try { admissionCore.requireBoundSession(owner, install, epoch); true }
                catch (_: AdmissionFailure) { false }
            },
            manualDownloadImageRecorder = ManualDownloadImageRecorder(::recordManualDownloadImage),
        )
        private val manualSetupDir by lazy { File(context.noBackupFilesDir, "otpanda-manual-offline-setup-v1") }
        private val attemptFormat = Regex("[0-9a-f]{32}")
        private val digestFormat = Regex("[0-9a-f]{64}")
        private data class ManualSetup(val attempt: String, val binding: String? = null, val image: String? = null) {
            fun text() = if (image == null) "pending $attempt\n" else "writing $attempt $binding $image\n"
        }
        private fun manualSetupName(owner: String) = "${ownerKey(owner)}.setup"
        private fun manualReadText(owner: String): String? =
            CustodyStateFiles.readSettledAtomicPrimary(manualSetupDir, manualSetupName(owner), 256)?.toString(Charsets.UTF_8)
        private fun emptyBinding(text: String): String? =
            text.removePrefix("empty ").removeSuffix("\n").takeIf { digestFormat.matches(it) && text == "empty $it\n" }
        private fun manualRead(owner: String): ManualSetup? {
            val text = manualReadText(owner) ?: return null
            if (text == "complete\n" || emptyBinding(text) != null) return null
            val parts = text.removeSuffix("\n").split(' ')
            val pending = when {
                parts.size == 2 && parts[0] == "pending" -> ManualSetup(parts[1])
                parts.size == 4 && parts[0] == "writing" && digestFormat.matches(parts[2]) && digestFormat.matches(parts[3]) ->
                    ManualSetup(parts[1], parts[2], parts[3])
                else -> throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
            }
            if (!attemptFormat.matches(pending.attempt) || pending.text() != text) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
            return pending
        }
        private fun manualWrite(owner: String, state: ManualSetup?) = manualWriteText(owner, state?.text() ?: "complete\n")
        private fun manualWriteText(owner: String, text: String) {
            if (!(manualSetupDir.isDirectory || manualSetupDir.mkdirs())) throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
            val file = AtomicFile(File(manualSetupDir, manualSetupName(owner)))
            val bytes = text.toByteArray(Charsets.UTF_8)
            val writer = file.startWrite()
            try { writer.write(bytes); file.finishWrite(writer) }
            catch (e: Exception) { file.failWrite(writer); throw e }
            if (CustodyStateFiles.readSettledAtomicPrimary(manualSetupDir, manualSetupName(owner), 256)?.contentEquals(bytes) != true)
                throw CustodyFailure(CustodyError.METADATA_UNAVAILABLE)
        }
        private fun bindingDigest(b: OfflineDownloadBinding): String = ownerKey(
            listOf("manual-offline-setup-v1", b.owner, b.install, b.device, b.key, b.generation.toString(), b.epoch.toString())
                .joinToString("") { "${it.length}:$it" }
        )
        // Invoked inside native custody's save fence. Access only this
        // separate metadata file, never reenter admission or either core.
        private fun recordManualDownloadImage(binding: OfflineDownloadBinding, attempt: String, image: String) {
            val marker = manualRead(binding.owner)
            if (marker?.attempt != attempt || marker.image != null) throw CustodyFailure(CustodyError.DENIED)
            manualWrite(binding.owner, ManualSetup(attempt, bindingDigest(binding), image))
        }
        private fun confirmedDownloadBinding(owner: String, args: Map<*, *>): OfflineDownloadBinding? {
            val install = args["install"] as? String ?: throw CustodyFailure(CustodyError.INVALID_INPUT)
            val device = args["device"] as? String ?: throw CustodyFailure(CustodyError.INVALID_INPUT)
            val epoch = when (val v = args["epoch"]) { is Int -> v.toLong(); is Long -> v; else -> throw CustodyFailure(CustodyError.INVALID_INPUT) }
            if (!ordinaryMutationAllowed(owner) || !localUseAllowed(owner, true)) return null
            val scope = try { admissionCore.requireRenewalBinding(owner, install, epoch, device) }
                catch (_: AdmissionFailure) { return null }
            if (scope.namespace != args["namespace"]) return null
            val journal = syncCore.settledEnrollmentJournal(owner) ?: return null
            if (journal.phase != "confirmed" || journal.installId != install) return null
            return OfflineDownloadBinding(owner, install, device, journal.keyId, journal.generation, epoch)
        }
        private fun recoverableSetup(owner: String, args: Map<*, *>): ManualSetup? {
            val pending = manualRead(owner) ?: return null
            val image = pending.image ?: return null
            val binding = confirmedDownloadBinding(owner, args) ?: return null
            if (pending.binding != bindingDigest(binding)) return null
            return pending.takeIf { custody.matchesSettledDownloadImage(owner, binding.epoch, image) }
        }
        // A fresh owner has no settled snapshot yet, so this reads the durable
        // catalog itself: enabled, no entry, nothing pending, same epoch.
        private fun settledCatalogIsEmpty(binding: OfflineDownloadBinding): Boolean =
            custody.readCatalog(binding.owner).let {
                it.enabled && it.epoch == binding.epoch &&
                    it.entries.isEmpty() && it.pendingPurge.isEmpty()
            }
        private fun manualSetup(method: String, raw: Any?): ChannelReply {
            val args = raw as? Map<*, *> ?: return ChannelReply.Err("INVALID_INPUT")
            val owner = (args["owner"] as? String)?.takeIf(::validCustodyId) ?: return ChannelReply.Err("INVALID_INPUT")
            if (method == "manualSetupPending") {
                if (args.keys != setOf("owner")) return ChannelReply.Err("INVALID_INPUT")
                return ChannelReply.Ok(manualRead(owner) != null)
            }
            if (!ordinaryMutationAllowed(owner)) return ChannelReply.Err("DENIED")
            val scopeFields = setOf("owner", "install", "device", "epoch", "namespace")
            if (method == "manualSetupRecover") {
                if (args.keys != scopeFields) return ChannelReply.Err("INVALID_INPUT")
                return ChannelReply.Ok(recoverableSetup(owner, args)?.attempt)
            }
            if (method == "manualSetupEmptyEnabled") {
                if (args.keys != scopeFields) return ChannelReply.Err("INVALID_INPUT")
                val recorded = manualReadText(owner)?.let(::emptyBinding) ?: return ChannelReply.Ok(false)
                val binding = confirmedDownloadBinding(owner, args) ?: return ChannelReply.Ok(false)
                return ChannelReply.Ok(recorded == bindingDigest(binding) && settledCatalogIsEmpty(binding))
            }
            if (args.keys != (if (method in setOf("manualSetupRecoverComplete", "manualSetupEmptyComplete")) scopeFields + "attempt" else setOf("owner", "attempt")))
                return ChannelReply.Err("INVALID_INPUT")
            val attempt = (args["attempt"] as? String)?.takeIf(attemptFormat::matches) ?: return ChannelReply.Err("INVALID_INPUT")
            when (method) {
                "manualSetupBegin" -> {
                    // An explicit retry may replace an interrupted marker,
                    // including an unreadable one. It only denies passive
                    // work. A passive read may never repair or replace it.
                    manualWrite(owner, ManualSetup(attempt))
                }
                "manualSetupEmptyComplete" -> {
                    val pending = manualRead(owner)
                    if (pending?.attempt != attempt || pending.image != null) return ChannelReply.Err("METADATA_UNAVAILABLE")
                    val binding = confirmedDownloadBinding(owner, args) ?: return ChannelReply.Err("DENIED")
                    if (!settledCatalogIsEmpty(binding)) return ChannelReply.Err("DENIED")
                    manualWriteText(owner, "empty ${bindingDigest(binding)}\n")
                }
                "manualSetupComplete", "manualSetupRecoverComplete" -> {
                    val pending = if (method == "manualSetupRecoverComplete") recoverableSetup(owner, args) else manualRead(owner)
                    if (pending?.attempt != attempt) return ChannelReply.Err("METADATA_UNAVAILABLE")
                    manualWrite(owner, null)
                }
            }
            return ChannelReply.Ok(true)
        }

        fun handle(method: String, args: Any?): ChannelReply = when (method) {
            "manualSetupPending", "manualSetupBegin", "manualSetupComplete", "manualSetupRecover", "manualSetupRecoverComplete",
            "manualSetupEmptyEnabled", "manualSetupEmptyComplete" -> manualSetup(method, args)
            else -> if (method.startsWith("sync")) sync.handle(method, args) else custodyChannel.handle(method, args)
        }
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

    // The first fixture engine owns the writer lifecycle for this process.
    // Activity/engine recreation does not prove SQLite handles are gone.
    private var qualificationEngineClaimed = false // Android main thread only
    private var qualificationWorkspaceStarted = false // Android main thread only

    internal fun registerLogoutDraft(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        val processOwner = !qualificationEngineClaimed
        qualificationEngineClaimed = true
        MethodChannel(messenger, "app.otpanda/logout-recovery").setMethodCallHandler { call, result ->
            if (!processOwner) {
                result.error("UNAVAILABLE", null, null)
                return@setMethodCallHandler
            }
            if (call.method == "logoutStartWorkspaceAccess") {
                if ((call.arguments() as? Map<*, *>)?.isEmpty() != true) result.error("INVALID_INPUT", null, null)
                else { qualificationWorkspaceStarted = true; result.success(true) }
                return@setMethodCallHandler
            }
            if (call.method == "logoutColdWriterAbsent") {
                val token = (call.arguments() as? Map<*, *>)?.takeIf { it.keys == setOf("incarnation") }?.get("incarnation") as? String
                if (token == null || qualificationWorkspaceStarted) result.success(false)
                else worker.execute {
                    val verified = try {
                        val st = state ?: State(app).also { state = it }
                        st.logoutNamespace(token) != null
                    } catch (_: Exception) { false }
                    main.post { result.success(verified && !qualificationWorkspaceStarted) }
                }
                return@setMethodCallHandler
            }
            if (call.method != "logoutFenceWrappingWorker") {
                dispatch(app, call.method, call.arguments(), result) { st, m, a -> st.logoutDraft(m, a) }
            } else {
                val args = call.arguments() as? Map<*, *>
                val token = args?.get("incarnation") as? String
                if (args?.keys != setOf("incarnation") || token == null || Build.VERSION.SDK_INT < 30) {
                    result.error("INVALID_INPUT", null, null)
                } else worker.execute {
                    try {
                        val st = state ?: State(app).also { state = it }
                        val ns = st.logoutNamespace(token)
                        if (ns == null) main.post { result.success(false) }
                        else WrappingKeyHost.fenceAndDrainForLogout(ns, token) { result.success(it) }
                    } catch (_: Exception) { main.post { result.error("UNAVAILABLE", null, null) } }
                }
            }
        }
    }

    /** Return the exact verified terminal record asynchronously to the
     * credential thread. No confirmation tuple is accepted from Flutter. */
    internal fun verifiedLogoutTerminal(context: Context, incarnation: String, done: (AndroidProtectedLogoutRecords.Exact?) -> Unit) {
        val app = context.applicationContext
        worker.execute {
            val terminal = try {
                val st = state ?: State(app).also { state = it }
                st.terminalLogout(incarnation)
            } catch (_: Exception) { null }
            main.post { done(terminal) }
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
