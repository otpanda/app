package org.otpanda.totp

import java.security.SecureRandom

// UNREGISTERED seed-sync channel contract (design v4). Pure JVM, no Flutter or Android types, so it runs in the JVM suite. A host would forward (method, arguments)
// exactly like NativeCustodyChannelHandler; nothing here is registered, and the release guard forbids constructing it outside this file and the tests.
//
// Rules of the contract (the Dart side mirrors them):
//  * Native builds every signed message. Dart passes only what the server said (challenge, expiresAt, actionDigest, state, entry specs from its own signed snapshot).
//    ownerId, keyId and the proof label never cross the channel as inputs (native supplies them). installId is the exception: Dart persists it and passes it to syncEnroll, and native pins it and refuses a different one. Time is the native clock: Dart never supplies "now".
//  * A seed never leaves native: sealed entries are opened and handed to custody inside the guarded provision step. No reply carries seed, key or ciphertext bytes.
//  * Arguments are a Map with EXACTLY the listed keys. Long or Int for numbers (never Double or String), String for text. Anything else is INVALID_INPUT.
//  * Errors carry a code only: a SyncKeyError name, "INVALID_INPUT", "BUSY", or "WIRE_<REASON>" (the wire reason up to its first ':', upper case).
//    WIRE_EPOCH, WIRE_INACTIVE, WIRE_EXPIRED, WIRE_STATE, WIRE_STATUS and every other refusal mean: change nothing, never purge; for a batch, start a fresh begin.
//  * Batch handles are native objects named by a random handleId. At most [MAX_HANDLES] live at once; a handle ends when it is DONE or DISCARDED, when the
//    host calls syncBatchFinish, or when [HANDLE_TTL_MS] passes after begin. Dead handles are swept on every call.
//
// Methods (reply on success):
//   syncEnroll {owner, installId, generation} -> {keyId, publicKey(bytes), generation, installId}
//   syncEnrollmentState {owner} -> {keyId or null, provable:Boolean}   (provable: this process made the active enrollment and can still sign its enroll proof)
//   syncSignEnrollProof {owner, challenge, actionDigest, expiresAt, keyId} -> signature (86-char base64url)   [keyId = the id syncEnroll returned]
//   syncSignSnapshotProof {owner, deviceId, generation, epoch, challenge, expiresAt, keyId} -> signature
//   syncSignRevokeProof {owner, deviceId, generation, challenge, expiresAt, keyId} -> signature
//   syncBatchBegin {owner, deviceId, generation, epoch, entries:[{entryId, seedVersion, algorithm, digits, periodSeconds}]} -> {handleId, ephemeralPublic}
//   syncBatchBind {handleId, challenge, expiresAt} -> null         syncBatchSign {handleId} -> signature
//   syncBatchOpen {handleId, entryId, serverPublicKey, nonce, ciphertext} -> {pending:[entryIds]}   (provisions into custody; refuses epoch/inactive)
//   syncBatchSkip {handleId, entryId} -> {pending:[...]}           syncBatchFinish {handleId} -> null (idempotent, also for an unknown handle)
//   syncDiscoverOwners {} -> {owners:[{owner, keyId or null, pending:Boolean}], unreadable:Long, complete:Boolean}   (durable, no session or bearer needed)
//   syncStatusKeyId {owner} -> keyId or null (null: nothing to ask; make no status request)
//   syncStatusSign {owner, keyId, challenge, expiresAt} -> signature
//   syncStatusApply {owner, keyId, state} -> {outcome:"kept"|"purged"|"noop"|"pending"|"unreadable", retiredThrough:Long only for purged}
//   syncErase {owner, epoch, trigger:"sign_out"|"disable"|"owner_switch"} -> {seedsPurged, keyDeleted, epoch, retiredThrough}   (remote triggers exist only through syncStatusApply)
//   syncRetryPending {} -> {keyDeletesPending, purgesOwed, unreadableOwners}
// syncBatchOpen and a failed syncBatchSign discard the whole handle. syncBatchFinish ONLY discards: it never signs, opens or provisions.
//
// Owner discovery for the status loop: syncDiscoverOwners lists every owner with a seed-sync document, from the same durable store as syncRetryPending. keyId is the active
// key (null when none or while an erase is pending); pending=true means an erase, owed purge or key delete is unresolved (call syncRetryPending, send no status request for
// that owner). complete=false (unreadable>0) means some documents could not be read and were left untouched: the list is NOT the whole truth, retry later and never treat
// it as "nothing to check". An unlistable store is the error METADATA_UNAVAILABLE, never an empty list. Only owner and keyId are disclosed (no alias, install id, generation).
//
// Dart contract (typed, none of these is a purge reason except a successful syncStatusApply "purged" or an explicit syncErase):
//  * Any SyncKeyError code (MISSING_KEY, UNAVAILABLE, METADATA_UNAVAILABLE, NOT_ENROLLED, ERASE_INCOMPLETE, INVALID_INPUT) and every WIRE_* code: change nothing, never
//    purge. MISSING_KEY means the signing key is gone: tell the user sync needs enrolling again; seeds stay until a definitive remote code or explicit erase.
//  * syncStatusKeyId null: make NO status request (not enrolled, erase pending or state unreadable). BUSY: retry the begin later.
//  * syncStatusApply: "kept" nothing to do. "purged" done (this owner's batch handles were discarded). "noop": the asked key is no longer the active key or is already
//    gone with nothing pending: TERMINAL, do not retry. "pending": an erase or key delete is already owed: call syncRetryPending, send no new status request.
//    "unreadable": the enrollment document cannot be read, nothing changed: retry later, never treat as purge. WIRE_STATUS (unknown state string): retry later.
//  * Half enrollment: syncEnroll makes a durable ACTIVE key but only this process holds the public point the enroll proof needs. After a process death before the
//    server replied, syncEnrollmentState gives provable=false; syncSignEnrollProof still signs for the SAME journaled key (public point is durable) against a fresh server challenge. This does NOT prove that the server did not commit.
//    Preserve the same durable key and pending attempt, reconcile through key-signed status, and never auto-replace on timeout, opaque status or capped-list absence.
//  * installId: Dart is the single source (a random per-install id it persists, 22 to 64 chars of [A-Za-z0-9_-]). Native pins it in the enrollment record and refuses
//    a different id for the same owner while an enrollment is active (INVALID_INPUT). There is no native install id in this base.
//  * Erase, a status purge and re-enrollment discard that owner's live batch handles at once, so nothing begun under the old key can sign or provision.
//
// Lock order (always this direction, never reversed): channel lock -> handle lock -> core lock -> custody lock. Erase, status apply and enroll run under the channel
// lock, so a concurrent erase through the handler waits for an open in progress and then purges what it provisioned; an erase straight on the core waits on the core
// lock the same way. The provision callback must not call back into the handler or the core.

internal data class OfflineDownloadBinding(val owner: String, val install: String, val device: String,
    val key: String, val generation: Long, val epoch: Long)

internal fun interface ManualDownloadImageRecorder {
    fun record(binding: OfflineDownloadBinding, attempt: String, expectedImage: String)
}

class SeedSyncChannelHandler internal constructor(
    private val core: SeedSyncKeyCore,
    private val custody: NativeSeedCustodyCore,
    private val clockMs: () -> Long,
    private val random: SecureRandom = SecureRandom(),
    /** Receives the seed INSIDE the guarded provision step. Default: custody, which zeroes the array it is given. The handle zeroes the same array again. Never copy it. */
    private val provisioner: (String, SealedEntrySpec, ByteArray, Long) -> Unit = { owner, spec, seed, epoch ->
        custody.provision(owner, spec.entryId, spec.seedVersion, wireAlgorithm(spec.algorithm), spec.digits, spec.period, seed, epoch)
    },
    /** Optional install id store. null: the two install id methods are NotImplemented and syncEnroll does not consult it. Present: syncEnroll requires the stored id. */
    private val installIds: InstallIdStore? = null,
    /** Host checks the exact bound workspace on the same serial worker as custody. */
    private val authorizeDisable: ((String, String, Long) -> Boolean)? = null,
    /** Independent protected logout reservation. It is not erase authority. */
    private val allowOwnerMutation: (String) -> Boolean = { true },
    private val manualDownloadImageRecorder: ManualDownloadImageRecorder? = null,
) {
    companion object { const val MAX_HANDLES = 4; const val HANDLE_TTL_MS = 150_000L }

    private class Bad : Exception()
    private class Live(val owner: String, val epoch: Long, val handle: SeedSyncBatchHandle, val bornMs: Long, val buffered: Boolean)

    private val lock = Any()
    private val handles = LinkedHashMap<String, Live>()
    /** The last enrollment per owner, in memory only: the public point is not persisted (the state document holds ids only), and the enroll proof needs it to
     * recompute the action digest. After restart the enroll proof is unavailable, but the durable key can still sign status. Never auto-replace an unknown-outcome enrollment. */
    private val enrolled = HashMap<String, Enrollment>()

    private fun Map<*, *>.str(k: String) = (this[k] as? String) ?: throw Bad()
    private fun Map<*, *>.long(k: String): Long = when (val v = this[k]) { is Long -> v; is Int -> v.toLong(); else -> throw Bad() }
    private fun Map<*, *>.int(k: String): Int { val v = long(k); if (v < Int.MIN_VALUE || v > Int.MAX_VALUE) throw Bad(); return v.toInt() }
    private fun Map<*, *>.optionalGrant(vararg keys: String): Long? {
        if (!containsKey("grantEpoch")) { exact(*keys); return null }
        exact(*keys, "grantEpoch")
        return long("grantEpoch").also { if (it !in 0 until CUSTODY_MAX_SAFE_INT) throw Bad() }
    }
    private fun Map<*, *>.exact(vararg keys: String) { if (this.keys != keys.toSet()) throw Bad() }

    private val ownerWork = setOf("syncPrepareEnrollment", "syncConfirmEnrollment", "syncEnroll", "syncSignEnrollProof", "syncSignSnapshotProof",
        "syncSignRevokeProof", "syncStatusSign", "syncStatusApply", "syncDisableBound", "syncErase", "syncBatchBegin", "syncBufferedBatchBegin", "syncCommitCompleteDownload", "syncAcknowledgeDisabled")
    private val known = setOf("syncPrepareEnrollment", "syncEnrollmentJournal", "syncPermitsAutomaticEnrollment", "syncConfirmEnrollment", "syncEnroll", "syncEnrollmentState", "syncSignEnrollProof", "syncSignSnapshotProof", "syncSignRevokeProof", "syncBatchBegin", "syncBatchBind", "syncBatchSign",
        "syncBatchOpen", "syncBatchSkip", "syncBatchFinish", "syncBufferedBatchBegin", "syncCommitCompleteDownload", "syncDiscoverOwners", "syncStatusKeyId", "syncStatusSign", "syncStatusApply", "syncNativeLossReceipt", "syncErase", "syncDisableBound", "syncDisableNotices", "syncAcknowledgeDisabled", "syncRetryPending", "syncInstallIdGet", "syncInstallIdEnsure")

    private fun sweep(now: Long) {
        val it = handles.entries.iterator()
        while (it.hasNext()) {
            val e = it.next().value
            val dead = e.handle.state == SeedSyncBatchHandle.State.DONE || e.handle.state == SeedSyncBatchHandle.State.DISCARDED
            if (dead || now - e.bornMs >= HANDLE_TTL_MS || now < e.bornMs) { e.handle.discard(); it.remove() }
        }
    }
    /** Discards every live handle of [owner] now (erase, status purge, re-enrollment). Caller holds [lock]. A discarded handle can no longer sign or provision. */
    private fun discardOwner(owner: String) {
        val it = handles.entries.iterator()
        while (it.hasNext()) { val e = it.next().value; if (e.owner == owner) { e.handle.discard(); it.remove() } }
    }
    private fun live(a: Map<*, *>): Live = synchronized(lock) {
        val id = a.str("handleId")
        val existing = handles[id] ?: throw WireException("state")
        if (!allowOwnerMutation(existing.owner)) { handles.remove(id); existing.handle.discard(); throw SyncKeyFailure(SyncKeyError.ERASE_INCOMPLETE) }
        existing
    }
    private fun pending(l: Live) = ChannelReply.Ok(mapOf("pending" to l.handle.pendingEntries().sorted()))

    private fun versions(raw: Any?): Map<String, Long> {
        val map = (raw as? Map<*, *>) ?: throw Bad()
        if (map.size > 1000) throw Bad()
        return map.entries.associate { (entry, value) ->
            val id = (entry as? String)?.takeIf(::validCustodyId) ?: throw Bad()
            val version = when (value) { is Int -> value.toLong(); is Long -> value; else -> throw Bad() }
            if (version !in 1..CUSTODY_MAX_SAFE_INT) throw Bad()
            id to version
        }
    }

    private fun commitCompleteDownload(a: Map<*, *>): ChannelReply = synchronized(lock) {
        val fields = arrayOf("owner", "installId", "deviceId", "generation", "keyId", "snapshot", "batches")
        val attempt = if (a.containsKey("manualAttempt")) {
            a.exact(*fields, "manualAttempt")
            a.str("manualAttempt").takeIf { it.matches(Regex("[0-9a-f]{32}")) } ?: throw Bad()
        } else { a.exact(*fields); null }
        val recorder = if (attempt != null) manualDownloadImageRecorder ?: throw WireException("state") else null
        val owner = a.str("owner"); val install = a.str("installId"); val device = a.str("deviceId")
        val generation = a.long("generation"); val keyId = a.str("keyId")
        val raw = a["snapshot"] as? Map<*, *> ?: throw Bad()
        raw.exact("epoch", "revision", "complete", "versions", "tombstones")
        if (raw["complete"] != true) throw Bad()
        val snapshot = Snapshot(raw.long("epoch"), raw.long("revision"), true, versions(raw["versions"]), versions(raw["tombstones"]))
        val batches = a["batches"] as? List<*> ?: throw Bad()
        if (batches.isEmpty() || batches.size > MAX_HANDLES) throw Bad()
        val staged = ArrayList<NativeSeedCustodyCore.DownloadedSeed>()
        val borrowed = LinkedHashMap<String, Pair<Live, Map<*, *>>>()
        try {
            sweep(clockMs())
            val journal = core.enrollmentJournal(owner) ?: throw WireException("inactive")
            if (journal.keyId != keyId || journal.installId != install || journal.generation != generation || journal.phase != "confirmed")
                throw WireException("inactive")
            val received = HashSet<String>()
            for (record in batches) {
                val batch = record as? Map<*, *> ?: throw Bad()
                batch.exact("handleId", "serverPublicKey", "entries")
                val id = batch.str("handleId")
                val native = live(batch)
                if (!native.buffered || !native.handle.matchesScope(owner, device, generation, snapshot.epoch, keyId)) throw WireException("state")
                if (borrowed.putIfAbsent(id, native to batch) != null) throw Bad()
                val pending = native.handle.pendingEntries()
                val rows = batch["entries"] as? List<*> ?: throw Bad()
                if (rows.isEmpty() || rows.size != pending.size || rows.size > SeedSyncBatchHandle.BUFFERED_MAX_ENTRIES || batch.str("serverPublicKey").length != 87) throw Bad()
                for (row in rows) {
                    val sealed = row as? Map<*, *> ?: throw Bad()
                    sealed.exact("entryId", "nonce", "ciphertext")
                    val entry = sealed.str("entryId")
                    if (entry !in pending || !received.add(entry) || sealed.str("nonce").length != 16 || sealed.str("ciphertext").length !in 35..192) throw Bad()
                }
            }
            // Only now, after the full input is in hand, open the ciphertext.
            // Each existing one-use handle performs its own authenticated open.
            for ((native, batch) in borrowed.values) {
                for (row in batch["entries"] as List<*>) {
                    val sealed = row as Map<*, *>
                    native.handle.open(sealed.str("entryId"), batch.str("serverPublicKey"), sealed.str("nonce"), sealed.str("ciphertext"), clockMs()) { spec, seed ->
                        staged.add(NativeSeedCustodyCore.DownloadedSeed(spec.entryId, spec.seedVersion, wireAlgorithm(spec.algorithm), spec.digits, spec.period, seed.copyOf()))
                    }
                }
            }
            if (!allowOwnerMutation(owner)) throw SyncKeyFailure(SyncKeyError.ERASE_INCOMPLETE)
            val binding = OfflineDownloadBinding(owner, install, device, keyId, generation, snapshot.epoch)
            val record: ((String) -> Unit)? = if (attempt != null && recorder != null) {
                { image -> recorder.record(binding, attempt, image) }
            } else null
            val refused = core.runIfActive(owner, keyId, snapshot.epoch) {
                custody.publishCompleteDownload(owner, snapshot, staged, record)
            }
            if (refused != null) throw WireException(refused)
            ChannelReply.Ok(null)
        } finally {
            for (item in staged) item.bytes.fill(0)
            for (id in borrowed.keys) handles.remove(id)?.handle?.finish()
        }
    }

    private fun trigger(name: String) = when (name) {
        "sign_out" -> EraseTrigger.SIGN_OUT; "disable" -> EraseTrigger.DISABLE; "owner_switch" -> EraseTrigger.OWNER_SWITCH; else -> throw Bad()
    }

    fun handle(method: String, arguments: Any?): ChannelReply {
        if (method !in known) return ChannelReply.NotImplemented
        return try {
            val a = arguments as? Map<*, *> ?: if (method == "syncRetryPending" || method == "syncDiscoverOwners" || method == "syncInstallIdGet") emptyMap<Any, Any>() else throw Bad()
            if (method in ownerWork && !allowOwnerMutation(a.str("owner"))) {
                if (method == "syncStatusApply") return ChannelReply.Ok(mapOf("outcome" to "pending"))
                return ChannelReply.Err("ERASE_INCOMPLETE")
            }
            val now = clockMs()
            when (method) {
                "syncEnrollmentJournal" -> { a.exact("owner"); synchronized(lock) {
                    ChannelReply.Ok(core.enrollmentJournal(a.str("owner"))?.let { mapOf("keyId" to it.keyId, "publicKey" to it.publicKey.copyOf(), "installId" to it.installId, "generation" to it.generation, "phase" to it.phase, "actionDigest" to it.actionDigest) }) } }
                "syncPermitsAutomaticEnrollment" -> { a.exact("owner"); synchronized(lock) {
                    ChannelReply.Ok(core.permitsAutomaticEnrollment(a.str("owner"))) } }
                "syncConfirmEnrollment" -> { val grant = a.optionalGrant("owner", "keyId", "actionDigest"); synchronized(lock) {
                    ChannelReply.Ok(core.confirmEnrollment(a.str("owner"), a.str("keyId"), a.str("actionDigest"), grant)) } }
                "syncEnroll", "syncPrepareEnrollment" -> { val grant = a.optionalGrant("owner", "installId", "generation"); if (method == "syncEnroll" && grant != null) throw Bad(); val owner = a.str("owner"); val install = a.str("installId")
                    synchronized(lock) {
                        // Dart is the single source of installId (a random per-install id it persists). Native pins it in the enrollment record and refuses a different one
                        // for the same owner while an enrollment is active: an id that changes inside one install is a bug or tampering, never a repair.
                        // The store id and the owner's pinned id must both equal the caller's. A lost or changed store against an active pin is INSTALL_ID_MISMATCH (nothing changes);
                        // recovery is an explicit, authorized local erase of that owner (syncErase) and then a fresh Ensure and enroll, never an automatic one.
                        // EFFECT of that erase: it deletes that owner's native sync key and, for sign_out, purges that owner's native seeds, so offline codes for that owner stay unavailable
                        // until the owner re-enrolls and re-syncs. Ensure succeeds only after EVERY owner with an active enrollment has been erased; erasing one leaves the others untouched.
                        installIds?.let { st -> val stored = st.read() // unreadable throws InstallIdFailure: nothing enrolled
                            if (stored == null) return ChannelReply.Err(if (core.installIdFor(owner) != null) "INSTALL_ID_MISMATCH" else "INVALID_INPUT")
                            if (stored != install) return ChannelReply.Err("INSTALL_ID_MISMATCH") }
                        core.installIdFor(owner)?.let { if (it != install) return ChannelReply.Err("INSTALL_ID_MISMATCH") }
                        try {
                            (if (method == "syncPrepareEnrollment") core.prepareEnrollment(owner, install, a.long("generation"), grant) else core.enroll(owner, install, a.long("generation"))).let { enrolled[owner] = it
                                ChannelReply.Ok(mapOf("keyId" to it.keyId, "publicKey" to it.publicKey.copyOf(), "generation" to it.generation, "installId" to it.installId)) }
                        } finally { discardOwner(owner) } // a new key invalidates every batch begun under the old one
                    } }
                "syncEnrollmentState" -> { a.exact("owner"); val owner = a.str("owner"); synchronized(lock) {
                    val kid = SeedSyncWire.statusKeyId(core, owner)
                    ChannelReply.Ok(mapOf("keyId" to kid, "provable" to (kid != null && enrolled[owner]?.keyId == kid))) } }
                "syncSignEnrollProof" -> { val grant = a.optionalGrant("owner", "challenge", "actionDigest", "expiresAt", "keyId"); val owner = a.str("owner")
                    // the asked keyId must be the enrollment this process made; signEnrollProof then requires it to still be the ACTIVE key
                    // After a restart the in-memory enrollment is gone; the durable journal holds the same key id and public point, so an unconfirmed (prepared or
                    // signed) attempt can be signed again for the SAME key. A confirmed journal is refused inside signEnrollment.
                    val en = synchronized(lock) { enrolled[owner] }?.takeIf { it.keyId == a.str("keyId") }
                        ?: synchronized(lock) { core.enrollmentJournal(owner) }?.takeIf { it.keyId == a.str("keyId") && it.phase != "confirmed" }
                            ?.let { Enrollment(it.keyId, it.publicKey, it.generation, it.installId) } ?: throw WireException("key")
                    ChannelReply.Ok(SeedSyncWire.signEnrollProof(core, owner, en, a.str("challenge"), a.str("actionDigest"), a.long("expiresAt"), now, grant)) }
                "syncSignSnapshotProof" -> { a.exact("owner", "deviceId", "generation", "epoch", "challenge", "expiresAt", "keyId")
                    ChannelReply.Ok(SeedSyncWire.signProof(core, a.str("owner"), SyncPurpose.SNAPSHOT, mapOf("deviceId" to a.str("deviceId"), "generation" to a.long("generation"),
                        "epoch" to a.long("epoch"), "challenge" to a.str("challenge"), "expiresAt" to a.long("expiresAt")), now, a.str("keyId"))) }
                "syncSignRevokeProof" -> { a.exact("owner", "deviceId", "generation", "challenge", "expiresAt", "keyId")
                    ChannelReply.Ok(SeedSyncWire.signProof(core, a.str("owner"), SyncPurpose.REVOKE, mapOf("deviceId" to a.str("deviceId"), "generation" to a.long("generation"),
                        "challenge" to a.str("challenge"), "expiresAt" to a.long("expiresAt")), now, a.str("keyId"))) }
                "syncDiscoverOwners" -> { a.exact(); core.discoverOwners().let { d ->
                    ChannelReply.Ok(mapOf("owners" to d.owners.map { mapOf("owner" to it.owner, "keyId" to it.keyId, "pending" to it.pending) }, "unreadable" to d.unreadable.toLong(), "complete" to d.complete)) } }
                "syncStatusKeyId" -> { a.exact("owner"); ChannelReply.Ok(SeedSyncWire.statusKeyId(core, a.str("owner"))) }
                "syncStatusSign" -> { a.exact("owner", "keyId", "challenge", "expiresAt")
                    val owner = a.str("owner"); val key = a.str("keyId")
                    synchronized(lock) {
                        try { ChannelReply.Ok(SeedSyncWire.signStatusProof(core, owner, a.str("challenge"), a.long("expiresAt"), now, key)) }
                        catch (e: SyncKeyFailure) {
                            if (e.error == SyncKeyError.MISSING_KEY) {
                                try { core.retireAfterNativeKeyLoss(owner, key) } catch (_: Exception) {} // native retry owns unsettled proof
                                discardOwner(owner); enrolled.remove(owner)
                            }
                            throw e
                        }
                    } }
                "syncNativeLossReceipt" -> {
                    a.exact("owner")
                    val install = installIds?.read() ?: return ChannelReply.Err("INSTALL_ID_MISMATCH")
                    ChannelReply.Ok(core.nativeLossReceipt(a.str("owner"), install)?.let {
                        mapOf("through" to it.through, "denied" to it.denied, "complete" to it.complete)
                    })
                }
                "syncStatusApply" -> { a.exact("owner", "keyId", "state"); val owner = a.str("owner")
                    synchronized(lock) {
                        val (outcome, retiredThrough) = try { SeedSyncWire.applyStatusScoped(core, owner, a.str("keyId"), a["state"] as? String ?: throw Bad()) }
                            catch (e: WireException) { throw e } catch (e: Bad) { throw e } catch (e: Throwable) { discardOwner(owner); throw e } // a failure after the deny step still ended the key
                        if (outcome == SeedSyncWire.StatusOutcome.PURGED) { discardOwner(owner); enrolled.remove(owner) }
                        ChannelReply.Ok(if (retiredThrough == null) mapOf("outcome" to outcome.name.lowercase()) else mapOf("outcome" to outcome.name.lowercase(), "retiredThrough" to retiredThrough))
                    } }
                "syncDisableNotices" -> {
                    a.exact("owner")
                    ChannelReply.Ok(mapOf("notices" to core.disableNotices(a.str("owner")).map { n ->
                        mapOf("keyId" to n.keyId, "installId" to n.install, "generation" to n.generation, "signature" to n.signature)
                    }))
                }
                "syncAcknowledgeDisabled" -> {
                    a.exact("owner", "keyId", "installId", "generation")
                    ChannelReply.Ok(core.acknowledgeDisabled(a.str("owner"), a.str("keyId"), a.str("installId"), a.long("generation")))
                }
                "syncDisableBound" -> {
                    a.exact("owner", "install", "epoch", "keyId", "queue")
                    val queue = OffQueueChoice.values().firstOrNull { it.name.lowercase() == a.str("queue") } ?: throw Bad()
                    val owner = a.str("owner"); val install = a.str("install"); val epoch = a.long("epoch"); val keyId = a.str("keyId")
                    synchronized(lock) {
                        if (authorizeDisable?.invoke(owner, install, epoch) != true) return ChannelReply.Err("DISABLE_REFUSED")
                        val outcome = try { core.disableConfirmed(owner, install, epoch, keyId, queue) }
                            catch (e: Throwable) { discardOwner(owner); enrolled.remove(owner); throw e }
                            ?: return ChannelReply.Err("DISABLE_REFUSED")
                        discardOwner(owner); enrolled.remove(owner)
                        ChannelReply.Ok(mapOf("seedsPurged" to outcome.seedsPurged, "keyDeleted" to outcome.keyDeleted, "epoch" to outcome.epoch, "retiredThrough" to outcome.retiredThrough))
                    }
                }
                "syncErase" -> { a.exact("owner", "epoch", "trigger"); val owner = a.str("owner"); val tr = trigger(a.str("trigger"))
                    synchronized(lock) {
                        try { core.erase(owner, a.long("epoch"), tr).let { ChannelReply.Ok(mapOf("seedsPurged" to it.seedsPurged, "keyDeleted" to it.keyDeleted, "epoch" to it.epoch, "retiredThrough" to it.retiredThrough)) } }
                        finally { discardOwner(owner); enrolled.remove(owner) }
                    } }
                "syncInstallIdGet" -> { a.exact(); val st = installIds ?: return ChannelReply.NotImplemented; ChannelReply.Ok(mapOf("installId" to st.read())) }
                "syncInstallIdEnsure" -> { a.exact("installId"); val st = installIds ?: return ChannelReply.NotImplemented
                    synchronized(lock) {
                        // A lost id (store empty) while any owner still has an ACTIVE enrollment must not mint a new id silently: that enrollment is pinned to the old one.
                        if (st.read() == null) { val d = core.discoverOwners()
                            if (!d.complete) return ChannelReply.Err("METADATA_UNAVAILABLE")
                            if (d.owners.any { it.keyId != null }) return ChannelReply.Err("INSTALL_ID_MISMATCH") }
                        st.createIfAbsent(a.str("installId")).let { ChannelReply.Ok(mapOf("installId" to it.first, "created" to it.second)) }
                    } }
                "syncRetryPending" -> { a.exact(); core.retryPending(allowOwnerMutation).let { ChannelReply.Ok(mapOf("keyDeletesPending" to it.keyDeletesPending.toLong(), "purgesOwed" to it.purgesOwed.toLong(), "unreadableOwners" to it.unreadableOwners.toLong())) } }
                "syncCommitCompleteDownload" -> commitCompleteDownload(a)
                "syncBatchBegin", "syncBufferedBatchBegin" -> { a.exact("owner", "deviceId", "generation", "epoch", "entries")
                    val isBuffered = method == "syncBufferedBatchBegin"
                    val rows = a["entries"] as? List<*> ?: throw Bad()
                    val cap = if (isBuffered) SeedSyncBatchHandle.BUFFERED_MAX_ENTRIES else SeedSyncBatchHandle.DEFAULT_MAX_ENTRIES
                    if (rows.isEmpty() || rows.size > cap) throw WireException("entries")
                    val specs = rows.map { e ->
                        val m = e as? Map<*, *> ?: throw Bad(); m.exact("entryId", "seedVersion", "algorithm", "digits", "periodSeconds")
                        SealedEntrySpec(m.str("entryId"), m.long("seedVersion"), m.str("algorithm"), m.int("digits"), m.int("periodSeconds"))
                    }
                    synchronized(lock) {
                        sweep(now)
                        if (handles.size >= MAX_HANDLES) return ChannelReply.Err("BUSY")
                        val owner = a.str("owner")
                        val h = if (isBuffered) SeedSyncBatchHandle.beginBuffered(core, owner, a.str("deviceId"), a.long("generation"), a.long("epoch"), specs)
                                else SeedSyncBatchHandle.begin(core, owner, a.str("deviceId"), a.long("generation"), a.long("epoch"), specs)
                        val id = ByteArray(16).also { random.nextBytes(it) }.joinToString("") { "%02x".format(it) }
                        handles[id] = Live(owner, a.long("epoch"), h, now, isBuffered)
                        ChannelReply.Ok(mapOf("handleId" to id, "ephemeralPublic" to h.ephemeralPublic()))
                    } }
                "syncBatchBind" -> { a.exact("handleId", "challenge", "expiresAt"); synchronized(lock) { sweep(now); live(a).handle.bind(a.str("challenge"), a.long("expiresAt"), now) }; ChannelReply.Ok(null) }
                "syncBatchSign" -> { a.exact("handleId"); synchronized(lock) { sweep(now); ChannelReply.Ok(live(a).handle.signProof(now)) } }
                "syncBatchOpen" -> { a.exact("handleId", "entryId", "serverPublicKey", "nonce", "ciphertext"); synchronized(lock) {
                    sweep(now); val l = live(a)
                    if (l.buffered) throw WireException("state")
                    // provisioning happens inside the guarded step: the seed goes straight into custody at the handle's epoch, and custody keeps its own copy
                    l.handle.open(a.str("entryId"), a.str("serverPublicKey"), a.str("nonce"), a.str("ciphertext"), now) { spec, seed ->
                        provisioner(l.owner, spec, seed, l.epoch)
                    }
                    sweep(now); pending(l) } }
                "syncBatchSkip" -> { a.exact("handleId", "entryId"); synchronized(lock) { sweep(now); val l = live(a); if (l.buffered) throw WireException("state"); l.handle.skip(a.str("entryId"), now); val r = pending(l); sweep(now); r } }
                "syncBatchFinish" -> { a.exact("handleId"); synchronized(lock) { handles.remove(a.str("handleId"))?.handle?.finish(); sweep(now) }; ChannelReply.Ok(null) }
                else -> ChannelReply.NotImplemented
            }
        } catch (e: InstallIdFailure) { ChannelReply.Err(when (e.kind) { InstallIdFailure.Kind.INVALID_INPUT -> "INVALID_INPUT"; InstallIdFailure.Kind.UNREADABLE -> "INSTALL_ID_UNREADABLE"; InstallIdFailure.Kind.UNAVAILABLE -> "UNAVAILABLE" }) }
        catch (e: SyncKeyFailure) { ChannelReply.Err(e.error.name) }
        catch (e: WireException) { ChannelReply.Err("WIRE_" + e.reason.substringBefore(':').uppercase().filter { it in 'A'..'Z' || it == '_' }) }
        catch (e: CustodyFailure) { ChannelReply.Err(e.error.name) }
        catch (_: Bad) { ChannelReply.Err("INVALID_INPUT") }
        catch (_: Exception) { ChannelReply.Err("UNAVAILABLE") } // anything unexpected: a bare code, never a message, never a crash across the channel; no purge
    }
}
