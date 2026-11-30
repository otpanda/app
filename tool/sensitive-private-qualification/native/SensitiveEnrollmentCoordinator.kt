package org.otpanda.sensitive

/** All inputs below are produced by the future native authenticated transport, not a
 * method-channel map. Receipt/finish types do not themselves prove authentication. */
data class EnrollmentSession(val ownerId: String, val deviceId: String, val generation: Long,
    val identityEpoch: Long, val credentialEpoch: Long) {
    init { validId(ownerId); validId(deviceId); require(generation in 0..9007199254740991L); require(identityEpoch >= 0 && credentialEpoch >= 0) }
}
data class EnrollmentIssue(val id: String, val challengeHex: String, val expiresAt: Long) {
    init { validId(id); require(challengeHex.matches(Regex("[0-9a-f]{64}"))); require(expiresAt in 1..9007199254740991L) }
}
data class CandidateEvidence(val spkiHex: String, val chainBase64: List<String>) {
    init {
        require(spkiHex.length in 2..8192 && spkiHex.length % 2 == 0 && spkiHex.matches(Regex("[0-9a-f]+")))
        require(chainBase64.size in 3..5 && chainBase64.all { it.length in 4..43692 && it.length % 4 == 0 && it.matches(Regex("[A-Za-z0-9+/]+={0,2}")) })
    }
    fun spkiBytes() = spkiHex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
}
enum class EnrollmentPhase { RESERVED, EVIDENCE_READY, FINISH_ATTEMPTED, CONFIRMED }
data class PendingEnrollment(val session: EnrollmentSession, val issue: EnrollmentIssue,
    val alias: String, val phase: EnrollmentPhase, val evidence: CandidateEvidence? = null) {
    init {
        require(alias.matches(Regex("otpanda\\.sensitive\\.v1\\.[a-zA-Z0-9-]{1,64}")))
        require((phase == EnrollmentPhase.RESERVED) == (evidence == null))
    }
    fun binding(): SensitiveBinding {
        val e = evidence ?: error("no candidate evidence")
        return SensitiveBinding(session.ownerId, session.deviceId, session.generation, issue.id, alias, sha256(e.spkiBytes()))
    }
}
interface PendingEnrollmentStore {
    fun read(): PendingEnrollment?
    /** Atomic replacement for the SAME immutable session/issue/alias only. */
    fun write(record: PendingEnrollment)
}
interface EnrollmentKeyAccess {
    /** Never deletes or replaces an alias. On recovery read an existing key and its
     * original certificate chain; never generate under a different challenge. */
    fun createOrRead(alias: String, challengeHex: String): CandidateEvidence
    fun read(alias: String): CandidateEvidence?
}

/** Unmounted single-process coordinator. No networking or key creation until its methods
 * are explicitly invoked by a future authenticated native enrollment host. A durable
 * attempted marker is written BEFORE the finish request is handed out. Unknown finish
 * results remain blocked; no generic restart, replacement, retry, or new passkey prompt. */
class SensitiveEnrollmentCoordinator(
    private val pending: PendingEnrollmentStore,
    private val keys: EnrollmentKeyAccess,
    private val readConfirmed: () -> SensitiveBinding?,
    private val saveConfirmed: (SensitiveBinding) -> Unit,
    private val currentSession: () -> EnrollmentSession?,
    private val now: () -> Long = System::currentTimeMillis,
    private val transport: EnrollmentTransport? = null,
) {
    companion object { private val lock = Any() }
    private var liveReceipt: EnrollmentTransport.IssueReceipt? = null
    fun reserve(receipt: EnrollmentTransport.IssueReceipt, alias: String): PendingEnrollment {
        val t = transport ?: error("native transport required")
        val session = t.validate(receipt)
        val value = reserve(session, receipt.issue, alias)
        liveReceipt = receipt
        return value
    }
    /** Explicit new passkey-backed issue receipt. Never accepts FINISH_ATTEMPTED. */
    fun restartUnsent(receipt: EnrollmentTransport.IssueReceipt, newAlias: String): PendingEnrollment = synchronized(lock) {
        val t = transport ?: error("native transport required")
        val session = t.validate(receipt)
        check(currentSession() == session && readConfirmed() == null)
        val old = pending.read() ?: error("no pending enrollment")
        val next = PendingEnrollment(session, receipt.issue, newAlias, EnrollmentPhase.RESERVED)
        t.validate(receipt)
        (pending as? UnsentRestartStore ?: error("atomic archive unavailable")).archiveAndReplace(old, next)
        liveReceipt = receipt
        next
    }
    fun capture(receipt: EnrollmentTransport.IssueReceipt): PendingEnrollment {
        val t = transport ?: error("native transport required")
        check(liveReceipt === receipt); t.validate(receipt)
        val value = capture()
        t.validate(receipt)
        return value
    }
    fun takeFinishRequest(receipt: EnrollmentTransport.IssueReceipt): FinishRequest {
        val t = transport ?: error("native transport required")
        check(liveReceipt === receipt); t.validate(receipt)
        return takeFinishRequest()
    }
    /** Full single-attempt finish. Exceptions leave the durable attempted marker intact. */
    fun finish(receipt: EnrollmentTransport.IssueReceipt): SensitiveBinding {
        val t = transport ?: error("native transport required")
        val request = takeFinishRequest(receipt)
        val response = t.finish(request, receipt)
        return acceptFinishReceipt(response)
    }
    private fun acceptFinishReceipt(receipt: EnrollmentTransport.FinishReceipt): SensitiveBinding = synchronized(lock) {
        val t = transport ?: error("native transport required")
        val session = t.validate(receipt)
        acceptFinishSuccess(session, receipt.id) { t.validate(receipt); Unit }
    }
    fun reconcileCommitted(receipt: EnrollmentTransport.StatusReceipt): SensitiveBinding? {
        val t = transport ?: error("native transport required")
        val session = t.validate(receipt)
        return reconcileCommitted(session, receipt.status) { t.validate(receipt); Unit }
    }
    private fun requireLive(session: EnrollmentSession, issue: EnrollmentIssue) {
        liveReceipt?.let { transport!!.validate(it) }
        check(currentSession() == session) { "session changed" }
        check(now() < issue.expiresAt - 1000) { "expired" }
    }
    internal fun reserve(session: EnrollmentSession, issue: EnrollmentIssue, alias: String): PendingEnrollment = synchronized(lock) {
        requireLive(session, issue)
        check(readConfirmed() == null) { "already enrolled" }
        val desired = PendingEnrollment(session, issue, alias, EnrollmentPhase.RESERVED)
        val old = pending.read()
        if (old != null) {
            check(old.session == session && old.issue == issue && old.alias == alias) { "pending enrollment must be reconciled" }
            return@synchronized old
        }
        pending.write(desired) // BEFORE generation; a crash cannot lose the alias/challenge binding.
        desired
    }
    internal fun capture(): PendingEnrollment = synchronized(lock) {
        val old = pending.read() ?: error("no pending enrollment")
        requireLive(old.session, old.issue)
        check(old.phase == EnrollmentPhase.RESERVED || old.phase == EnrollmentPhase.EVIDENCE_READY)
        val e = if (old.phase == EnrollmentPhase.RESERVED) keys.createOrRead(old.alias, old.issue.challengeHex)
            else keys.read(old.alias) ?: error("candidate key missing")
        // Key generation/read may block; recheck the exact authority afterwards.
        requireLive(old.session, old.issue)
        if (old.evidence != null) check(e == old.evidence) { "candidate changed" }
        val next = old.copy(phase = EnrollmentPhase.EVIDENCE_READY, evidence = e.copy(chainBase64 = e.chainBase64.toList()))
        pending.write(next)
        next
    }
    data class FinishRequest(val id: String, val chainBase64: List<String>)
    internal fun takeFinishRequest(): FinishRequest = synchronized(lock) {
        val old = pending.read() ?: error("no pending enrollment")
        requireLive(old.session, old.issue)
        check(old.phase == EnrollmentPhase.EVIDENCE_READY) { "finish cannot be replayed" }
        check(keys.read(old.alias) == old.evidence) { "candidate changed" }
        requireLive(old.session, old.issue)
        // Fail closed even if the caller never sends after receiving this request.
        pending.write(old.copy(phase = EnrollmentPhase.FINISH_ATTEMPTED))
        FinishRequest(old.issue.id, old.evidence!!.chainBase64.toList())
    }
    data class CommittedStatus(val enrollmentId: String, val ownerId: String, val deviceId: String,
        val generation: Long, val spkiSha256: String, val state: String)
    /** A NEW explicit read-only recovery invocation, not acceptance of an old crossed response.
     * The native transport must capture freshSession before its read and require unchanged
     * epochs/revision after it. The coordinator additionally checks current epoch equality.
     * Held facts never create a usable local binding. No absent-status retry is provided. */
    internal fun reconcileCommitted(freshSession: EnrollmentSession, status: CommittedStatus, guard: () -> Unit = {}): SensitiveBinding? = synchronized(lock) {
        guard()
        val old = pending.read() ?: error("no pending enrollment")
        check(old.phase == EnrollmentPhase.FINISH_ATTEMPTED || old.phase == EnrollmentPhase.CONFIRMED)
        check(currentSession() == freshSession) { "recovery invocation crossed session change" }
        check(old.session.ownerId == freshSession.ownerId && old.session.deviceId == freshSession.deviceId &&
            old.session.generation == freshSession.generation) { "stable identity changed" }
        val binding = old.binding()
        check(status.enrollmentId == binding.enrollmentId && status.ownerId == binding.ownerId &&
            status.deviceId == binding.deviceId && status.generation == binding.generation &&
            status.spkiSha256 == binding.spkiSha256) { "status binding mismatch" }
        check(status.state == "active" || status.state == "held")
        check(keys.read(old.alias) == old.evidence) { "candidate changed" }
        check(currentSession() == freshSession) { "recovery session changed during key read" }
        guard()
        if (status.state == "held") return@synchronized null // does not restore or enable anything
        val existing = readConfirmed()
        check(existing == null || existing == binding) { "confirmed binding conflict" }
        saveConfirmed(binding)
        pending.write(old.copy(phase = EnrollmentPhase.CONFIRMED))
        binding
    }

    /** Only the exact authenticated finish success for THIS attempted invocation.
     * On timeout/lost response do not call; retain FINISH_ATTEMPTED for reconciliation. */
    internal fun acceptFinishSuccess(session: EnrollmentSession, returnedId: String, guard: () -> Unit = {}): SensitiveBinding = synchronized(lock) {
        val old = pending.read() ?: error("no pending enrollment")
        check(old.phase == EnrollmentPhase.FINISH_ATTEMPTED || old.phase == EnrollmentPhase.CONFIRMED)
        check(session == old.session && currentSession() == session) { "session changed" }
        guard()
        check(returnedId == old.issue.id) { "wrong enrollment id" }
        check(keys.read(old.alias) == old.evidence) { "candidate changed" }
        check(currentSession() == session) { "session changed during key read" }
        val binding = old.binding()
        val existing = readConfirmed()
        check(existing == null || existing == binding) { "confirmed binding conflict" }
        guard()
        saveConfirmed(binding) // Atomic native-owned binding. A crash here is idempotent.
        pending.write(old.copy(phase = EnrollmentPhase.CONFIRMED))
        binding
    }
}
