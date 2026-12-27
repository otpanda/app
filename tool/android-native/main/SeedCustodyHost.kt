package app.otpanda

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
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
    private val logoutLease = AndroidRegistrationWriters.logoutLease
    private class State(private val context: Context) {
        // Runs on the shared native worker. A sealed prepared record reserves
        // the exact older owner before network send, closing the gap between a
        // remotely committed logout and publication of the confirmed phase.
        private val liveLogoutReservation = AndroidLiveLogoutOperation<AndroidProtectedLogoutRecords.Exact> { a, b -> a.sameOperation(b) }
        private var liveReservationTicket: String? = null // worker only; no restart authority

        private fun ordinaryMutationAllowed(owner: String): Boolean = try {
            run {
                val reserved = logoutRecords.reserved()
                val ticket = liveReservationTicket
                val held = if (reserved == null || reserved.workspace.owner != owner || ticket == null ||
                    !liveLogoutReservation.stillOwns(reserved, ticket)) false else {
                    AndroidRegistrationWriters.guard.withCurrent(ticket, { AndroidRegistrationWriters.identity(context) }) {
                        admissionCore.matchesCapturedLogout(reserved.workspace)
                    } == true
                }
                !held && !hasExactLogoutDeny(owner, false, reserved)
            }
        } catch (_: Exception) { false }

        private fun hasExactLogoutDeny(owner: String, settledOnly: Boolean, record: AndroidProtectedLogoutRecords.Exact?): Boolean =
            record?.phase == AndroidProtectedLogoutRecords.Phase.CONFIRMED && record.workspace.owner == owner &&
                admissionCore.deniedLogoutNamespace(record.workspace, settledOnly) != null

        /** Deny local use only for an exact native workspace denial. Reading
         * a receipt for the same owner cannot fence a successor workspace. */
        private fun localUseAllowed(owner: String, settledOnly: Boolean): Boolean = try {
            val current = if (settledOnly) logoutRecords.confirmedForColdRenewal() else logoutRecords.confirmed()
            !hasExactLogoutDeny(owner, settledOnly, current) &&
                !(if (settledOnly) syncCore.erasePendingForColdRenewal(owner) else syncCore.erasePending(owner))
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

        fun logoutNamespace(incarnation: String, ticket: String? = null): String? = logoutRecords.confirmed()
            ?.takeIf { it.workspace.incarnation == incarnation && (ticket == null || liveLogoutReservation.stillOwns(it, ticket)) }
            ?.let { admissionCore.deniedLogoutNamespace(it.workspace) }

        fun terminalLogout(incarnation: String, ticket: String?): VerifiedLogoutTerminal? = logoutRecords.confirmed()
            ?.takeIf { it.workspace.incarnation == incarnation && admissionCore.logoutTerminal(it.workspace) }
            ?.let { VerifiedLogoutTerminal(it, liveLogoutReservation.stillOwns(it, ticket)) }


        /** Preparation-only bridge. Registration waits for the separate
         * credential terminal and disposable Android qualification. */
        private var explicitSuccessorAttempt: Pair<LogoutAdmissionBinding, String>? = null
        private data class GrantSuccessorAttempt(val old: LogoutAdmissionBinding, val session: String, val expiresAt: Long)
        private var grantSuccessorAttempt: GrantSuccessorAttempt? = null

        private fun authorizedLogoutGrant(owner: String, epoch: Long): String? {
            val attempt = grantSuccessorAttempt ?: return null
            return attempt.session.takeIf {
                attempt.expiresAt > SystemClock.elapsedRealtime() &&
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
                    val base = setOf("expected", "replacement")
                    if (args.keys != base && args.keys != base + "ticket") return ChannelReply.Err("INVALID_INPUT")
                    val expected = args["expected"].let { if (it == null) null else it as? String ?: return ChannelReply.Err("INVALID_INPUT") }
                    val replacement = args["replacement"].let { if (it == null) null else it as? String ?: return ChannelReply.Err("INVALID_INPUT") }
                    val ticket = args["ticket"] as? String
                    var reservation: AndroidProtectedLogoutRecords.Exact? = null
                    val changed = logoutRecords.change(expected, replacement, canPrepare = { entry ->
                        if (ticket == null) false else AndroidRegistrationWriters.guard.withCurrent(ticket, { AndroidRegistrationWriters.identity(context) }) { original ->
                            val allowed = original.device == entry.workspace.device && original.fingerprint == entry.renewalFingerprint &&
                                admissionCore.matchesCapturedLogout(entry.workspace) && syncCore.captureLogoutSeedBinding(entry.workspace) == entry.seeds
                            if (allowed) reservation = entry
                            allowed
                        } == true
                    }, canClear = { entry -> admissionCore.logoutTerminal(entry.workspace) && logoutCredentials.terminal(entry) })
                    if (changed) {
                        if (ticket != null) reservation?.let {
                            liveLogoutReservation.reserve(it, ticket)
                            liveReservationTicket = ticket
                        }
                        if (replacement == null) {
                            liveLogoutReservation.clear()
                            liveReservationTicket = null
                        }
                    }
                    ChannelReply.Ok(changed)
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
                    if (args.keys != setOf("incarnation") && args.keys != setOf("incarnation", "ticket")) return ChannelReply.Err("INVALID_INPUT")
                    val token = args["incarnation"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val ticket = args["ticket"] as? String
                    if (ticket == null) {
                        // Recovery can continue an exact durable deny, never mint a new one
                        // from a same-id live key after process restart.
                        return ChannelReply.Ok(logoutNamespace(token) != null && logoutStorage.denyFromConfirmedJournal(token, syncCore))
                    }
                    val allowed = AndroidRegistrationWriters.guard.withCurrent(ticket, { AndroidRegistrationWriters.identity(context) }) { original ->
                        val record = logoutRecords.confirmed() ?: return@withCurrent false
                        liveLogoutReservation.stillOwns(record, ticket) && record.workspace.incarnation == token &&
                            record.workspace.device == original.device &&
                            record.renewalFingerprint == original.fingerprint && logoutStorage.denyFromConfirmedJournal(token, syncCore)
                    }
                    ChannelReply.Ok(allowed == true)
                }
                "logoutRemoveAfterWriterClose" -> {
                    if (args.keys != setOf("incarnation") && args.keys != setOf("incarnation", "ticket")) return ChannelReply.Err("INVALID_INPUT")
                    val token = args["incarnation"] as? String ?: return ChannelReply.Err("INVALID_INPUT")
                    val ticket = args["ticket"] as? String
                    val namespace = logoutNamespace(token, ticket) ?: return ChannelReply.Ok(false)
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
        )
        fun handle(method: String, args: Any?): ChannelReply =
            if (method.startsWith("sync")) sync.handle(method, args)
            else custodyChannel.handle(method, args)
    }
    // Only worker accesses state. The application context never retains Activity.
    private var state: State? = null
    private data class OrdinarySelection(val ticket: String, val binding: LogoutAdmissionBinding?)
    private var ordinarySelection: OrdinarySelection? = null // worker only, never durable

    private fun captureOrdinarySelection(app: Context, args: Any?, result: MethodChannel.Result) {
        val map = args as? Map<*, *>
        if (map?.keys != setOf("ticket", "owner", "scope")) { result.error("INVALID_INPUT", null, null); return }
        val ticket = map["ticket"] as? String
        val ownerValue = map["owner"]
        val scopeValue = map["scope"]
        val scope = scopeValue as? Map<*, *>
        val expected = if (scope != null && scope.keys == setOf("install", "epoch", "namespace")) {
            val install = scope["install"] as? String
            val epoch = when (val value = scope["epoch"]) {
                is Int -> value.toLong()
                is Long -> value
                else -> null
            }
            val namespace = scope["namespace"] as? String
            if (install == null || epoch == null || namespace == null) null else Triple(install, epoch, namespace)
        } else null
        if (ticket == null || (ownerValue != null && ownerValue !is String) ||
            (scopeValue != null && (expected == null || ownerValue == null))) { result.error("INVALID_INPUT", null, null); return }
        worker.execute {
            val captured = try {
                AndroidRegistrationWriters.guard.withCurrent(ticket, { AndroidRegistrationWriters.identity(app) }) { original ->
                    // A selection left behind by an abandoned attempt must not
                    // reserve an admission binding for a ticket that will never
                    // be retired, and must not stay matchable by a later call.
                    ordinarySelection?.takeIf { it.ticket != ticket }?.let { stale ->
                        ordinarySelection = null
                        if (Build.VERSION.SDK_INT >= 30) {
                            // Releasing the abandoned reservation must never fail
                            // the capture that replaces it.
                            try {
                                state?.let { it.admissionCore.releaseColdSignOutSelection(original.device, stale.binding) }
                            } catch (_: Exception) {
                            }
                        }
                    }
                    val binding = if (Build.VERSION.SDK_INT < 30) {
                        if (expected != null || !AndroidWorkspaceAdmissionDocs(app).definitelyNoAdmissionDirectory()) return@withCurrent false
                        null
                    } else {
                        val st = state ?: State(app).also { state = it }
                        st.admissionCore.captureColdSignOutSelection(original.device, ownerValue as? String, expected)
                    }
                    ordinarySelection = OrdinarySelection(ticket, binding)
                    true
                } == true
            } catch (_: Exception) { false }
            main.post { result.success(captured) }
        }
    }

    /** Keep admission release and exact credential retirement in the same
     * native serialized operation. No blocking wait on the main looper. */
    internal fun retireOrdinaryRegistration(context: Context, ticket: String, step: AndroidLogoutProcessLease.Step,
                                            done: (AndroidRegistrationRetirement.Result) -> Unit) {
        val app = context.applicationContext
        worker.execute {
            val outcome = withLogoutStep(step, AndroidRegistrationRetirement.Result.SUPERSEDED) {
                AndroidRegistrationWriters.guard.retire(ticket, { AndroidRegistrationWriters.identity(app) }) { original ->
                    val selection = ordinarySelection?.takeIf { it.ticket == ticket } ?: return@retire false
                    ordinarySelection = null
                    val released = if (Build.VERSION.SDK_INT < 30) {
                        selection.binding == null && AndroidWorkspaceAdmissionDocs(app).definitelyNoAdmissionDirectory()
                    } else {
                        val st = state ?: return@retire false
                        st.admissionCore.releaseColdSignOutSelection(original.device, selection.binding)
                    }
                    released && AndroidRegistrationWriters.removeMatchedRegistration(app, original)
                }
            }
            main.post { done(outcome) }
        }
    }


    // Sign can retire a missing key. Apply can purge. Discovery is included
    // so a stale sweep stops before contacting the status endpoint again.
    private val seedStatusMethods = setOf("syncRetryPending", "syncDiscoverOwners", "syncStatusKeyId", "syncStatusSign", "syncStatusApply")

    internal fun register(context: Context, messenger: BinaryMessenger, currentEngine: () -> AndroidLogoutProcessLease.Engine?) {
        val app = context.applicationContext
        MethodChannel(messenger, "app.otpanda/seed-custody").setMethodCallHandler { call, result ->
            val engine = if (call.method in seedStatusMethods) {
                val current = currentEngine()
                if (current == null || logoutLease.policy(current) != AndroidLogoutProcessLease.Policy.OWNER_READY) {
                    result.error("UNAVAILABLE", null, null)
                    return@setMethodCallHandler
                }
                current
            } else null
            dispatch(app, call.method, call.arguments(), result, seedStatusEngine = engine) { st, m, a -> st.handle(m, a) }
        }
        MethodChannel(messenger, "app.otpanda/workspace-admission").setMethodCallHandler { call, result ->
            val engine = currentEngine()
            if (engine == null || logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY) {
                result.error("UNAVAILABLE", null, null)
                return@setMethodCallHandler
            }
            if (call.method == "captureOrdinarySignOutSelection") captureOrdinarySelection(app, call.arguments(), result)
            else dispatch(app, call.method, call.arguments(), result) { st, m, a -> st.admission.handle(m, a) }
        }
    }

    // One engine owns the writer lifecycle for this process at a time, and
    // activity or engine recreation alone does not prove SQLite handles are
    // gone. Ownership therefore follows the process lease: a registration takes
    // the writer lifecycle when no engine owns it yet, or when the engine that
    // owned it has been detached from the lease. A replacement engine (hot
    // restart, new activity) can then claim it, instead of every later engine
    // being refused for the life of the process.
    private val qualificationOwnership = LogoutDraftOwnership(logoutLease)
    private var qualificationWorkspaceStarted = false // Android main thread only

    internal fun registerLogoutDraft(context: Context, messenger: BinaryMessenger, currentEngine: () -> AndroidLogoutProcessLease.Engine?) {
        val app = context.applicationContext
        MethodChannel(messenger, "app.otpanda/logout-recovery").setMethodCallHandler { call, result ->
            val engine = currentEngine()
            if (engine == null || !qualificationOwnership.claim(engine)) {
                result.error("UNAVAILABLE", null, null)
                return@setMethodCallHandler
            }
            val args = call.arguments() as? Map<*, *>
            if (call.method.endsWith("Successor") && logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY) {
                result.success(false)
                return@setMethodCallHandler
            }
            val mutatingStep = call.method in setOf("logoutDeny", "logoutFenceWrappingWorker", "logoutRemoveAfterWriterClose")
            val ticket = if (mutatingStep) args?.get("ticket") as? String else null
            val step = ticket?.let { logoutLease.enqueue(engine, it) }
            if ((ticket != null && step == null) ||
                (mutatingStep && ticket == null && logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY)) {
                result.success(false)
                return@setMethodCallHandler
            }
            if (args?.containsKey("ticket") == true && mutatingStep && ticket == null) {
                result.error("INVALID_INPUT", null, null)
                return@setMethodCallHandler
            }
            if (call.method == "logoutCompareAndSwap" && args != null && args["expected"] == null) {
                val preparationTicket = args["ticket"] as? String
                if (preparationTicket == null || !logoutLease.ownsCapture(engine, preparationTicket)) {
                    result.success(false)
                    return@setMethodCallHandler
                }
            }
            if (call.method == "logoutStartWorkspaceAccess") {
                if (args?.isEmpty() != true) result.error("INVALID_INPUT", null, null)
                else if (logoutLease.policy(engine) != AndroidLogoutProcessLease.Policy.OWNER_READY) result.success(false)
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
                dispatch(app, call.method, call.arguments(), result, step) { st, m, a -> st.logoutDraft(m, a) }
            } else {
                val token = args?.get("incarnation") as? String
                if ((args?.keys != setOf("incarnation") && args?.keys != setOf("incarnation", "ticket")) ||
                    token == null || Build.VERSION.SDK_INT < 30) {
                    result.error("INVALID_INPUT", null, null)
                } else worker.execute {
                    if (step != null && !logoutLease.claim(step)) {
                        main.post { result.success(false) }
                        return@execute
                    }
                    fun done(ok: Boolean) {
                        if (step != null) logoutLease.complete(step)
                        main.post { result.success(ok) }
                    }
                    try {
                        val st = state ?: State(app).also { state = it }
                        val ns = st.logoutNamespace(token, ticket)
                        if (ns == null) done(false)
                        else WrappingKeyHost.fenceAndDrainForLogout(ns, token, ::done)
                    } catch (_: Exception) { done(false) }
                }
            }
        }
    }

    /** Return the exact verified terminal record asynchronously to the
     * credential thread. No confirmation tuple is accepted from Flutter. */
    internal data class VerifiedLogoutTerminal(val record: AndroidProtectedLogoutRecords.Exact, val originalTicket: Boolean)

    internal fun verifiedLogoutTerminal(context: Context, incarnation: String, ticket: String?,
                                        step: AndroidLogoutProcessLease.Step?, done: (String) -> Unit,
                                        finish: (VerifiedLogoutTerminal?) -> String) {
        val app = context.applicationContext
        worker.execute {
            val result = withLogoutStep(step, "pending") {
                val terminal = try {
                    val st = state ?: State(app).also { state = it }
                    st.terminalLogout(incarnation, ticket)
                } catch (_: Exception) { null }
                finish(terminal)
            }
            main.post { done(result) }
        }
    }

    private fun <T> withLogoutStep(step: AndroidLogoutProcessLease.Step?, canceled: T, action: () -> T): T {
        if (step != null && !logoutLease.claim(step)) return canceled
        return try { action() } finally { if (step != null) logoutLease.complete(step) }
    }

    private fun dispatch(app: Context, method: String, arguments: Any?, result: MethodChannel.Result,
                         step: AndroidLogoutProcessLease.Step? = null, seedStatusEngine: AndroidLogoutProcessLease.Engine? = null,
                         run: (State, String, Any?) -> ChannelReply) {
        if (Build.VERSION.SDK_INT < 30) {
            ((arguments as? Map<*, *>)?.get("seed") as? ByteArray)?.fill(0)
            result.error("UNAVAILABLE", null, null)
            return
        }
        worker.execute {
            val statusWork = seedStatusEngine?.let(logoutLease::claimSeedStatusWork)
            if (seedStatusEngine != null && statusWork == null) {
                main.post { result.error("UNAVAILABLE", null, null) }
                return@execute
            }
            val reply = try {
                withLogoutStep<ChannelReply>(step, ChannelReply.Ok(false)) {
                    try {
                        val current = state ?: State(app).also { state = it }
                        run(current, method, arguments)
                    } catch (_: Throwable) {
                        ((arguments as? Map<*, *>)?.get("seed") as? ByteArray)?.fill(0)
                        ChannelReply.Err("UNAVAILABLE")
                    }
                }
            } finally {
                if (statusWork != null) logoutLease.completeSeedStatusWork(statusWork)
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
