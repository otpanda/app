package org.otpanda.sensitive

/** Direct single-attempt native transport seam. Must return only the authenticated
 * endpoint's decoded JSON body. It must not renew/replay a sent request. */
interface EnrollmentWire {
    fun session(): EnrollmentSession?
    fun authorityRevision(): Long
    fun post(step: String, body: Map<String, Any>, expected: EnrollmentSession): Map<String, Any?>
}

/** Owns invocation provenance and timing. Receipt constructors are private and no API
 * accepts a caller-provided 'fresh session'. Actual HTTP implementation remains unmounted.
 * One instance belongs to one native authenticated host, never to the UI. */
class EnrollmentTransport(private val wire: EnrollmentWire, private val elapsed: () -> Long) {
    private val seal = Any()
    private data class Stamp(val session: EnrollmentSession, val revision: Long, val started: Long)
    class IssueReceipt private constructor(internal val issue: EnrollmentIssue, private val stamp: Stamp,
        private val owner: EnrollmentTransport, private val deadline: Long, private val proof: Any) {
        internal fun validate(t: EnrollmentTransport): EnrollmentSession {
            check(owner === t && proof === t.seal); t.checkStamp(stamp)
            check(t.elapsed() < deadline - 1000) { "issue receipt expired" }
            return stamp.session
        }
        internal fun sameAuthority(s: EnrollmentSession) = stamp.session == s
        internal fun identity(): Any = this
        // Factory remains inside the enclosing transport through a private helper below.
        internal object Factory {
            fun make(issue: EnrollmentIssue, session: EnrollmentSession, revision: Long, started: Long,
                owner: EnrollmentTransport, deadline: Long, proof: Any): IssueReceipt = IssueReceipt(issue, Stamp(session, revision, started), owner, deadline, proof)
        }
    }
    class StatusReceipt private constructor(internal val status: SensitiveEnrollmentCoordinator.CommittedStatus,
        private val stamp: Stamp, private val owner: EnrollmentTransport, private val proof: Any) {
        internal fun validate(t: EnrollmentTransport): EnrollmentSession { check(owner === t && proof === t.seal); t.checkStamp(stamp); return stamp.session }
        internal object Factory {
            fun make(status: SensitiveEnrollmentCoordinator.CommittedStatus, session: EnrollmentSession,
                revision: Long, started: Long, owner: EnrollmentTransport, proof: Any) = StatusReceipt(status, Stamp(session, revision, started), owner, proof)
        }
    }
    class FinishReceipt private constructor(internal val id: String, private val stamp: Stamp,
        private val owner: EnrollmentTransport, private val proof: Any) {
        internal fun validate(t: EnrollmentTransport): EnrollmentSession { check(owner === t && proof === t.seal); t.checkStamp(stamp); return stamp.session }
        internal object Factory {
            fun make(id: String, session: EnrollmentSession, revision: Long, started: Long,
                owner: EnrollmentTransport, proof: Any) = FinishReceipt(id, Stamp(session, revision, started), owner, proof)
        }
    }
    /** Caller persists FINISH_ATTEMPTED before this call. A failure never restarts it. */
    internal fun finish(request: SensitiveEnrollmentCoordinator.FinishRequest, receipt: IssueReceipt): FinishReceipt {
        val expected = validate(receipt)
        require(request.id == receipt.issue.id)
        val s = stamp(); check(s.session == expected)
        val r = result(wire.post("enroll-finish", mapOf("id" to request.id, "chain" to request.chainBase64), s.session))
        checkStamp(s)
        require(r.keys == setOf("id") && r["id"] == request.id)
        return FinishReceipt.Factory.make(request.id, s.session, s.revision, s.started, this, seal)
    }
    internal fun validate(receipt: FinishReceipt) = receipt.validate(this)
    private fun stamp(): Stamp {
        val s = wire.session() ?: error("no session")
        val r = wire.authorityRevision(); val time = elapsed(); check(time >= 0)
        check(wire.session() == s && wire.authorityRevision() == r)
        return Stamp(s, r, time)
    }
    private fun checkStamp(s: Stamp) {
        check(wire.session() == s.session && wire.authorityRevision() == s.revision) { "authority changed" }
        check(elapsed() >= s.started) { "monotonic clock reset" }
    }
    fun issue(passkeyToken: String, passkeyResponse: Map<String, Any>): IssueReceipt {
        val s = stamp()
        val body = wire.post("enroll-issue", mapOf("token" to passkeyToken, "response" to passkeyResponse), s.session)
        checkStamp(s)
        val r = result(body)
        require(r.keys == setOf("id", "challenge", "expiresAt", "serverNow", "expiresInMs"))
        val exp = integer(r["expiresAt"]); val now = integer(r["serverNow"]); val remaining = integer(r["expiresInMs"])
        require(exp > now && remaining == exp - now && remaining > 1000)
        // Start-of-request anchoring deliberately subtracts the entire network duration.
        require(remaining <= Long.MAX_VALUE - s.started)
        val issue = EnrollmentIssue(r["id"] as String, r["challenge"] as String, exp)
        val receipt = IssueReceipt.Factory.make(issue, s.session, s.revision, s.started, this, s.started + remaining, seal)
        receipt.validate(this)
        return receipt
    }
    fun status(id: String): StatusReceipt {
        validId(id); val s = stamp()
        val r = result(wire.post("enroll-status", mapOf("id" to id), s.session))
        checkStamp(s)
        require(r.keys == setOf("version", "enrollmentId", "ownerId", "deviceId", "generation", "spkiSha256", "state"))
        require(integer(r["version"]) == 1L)
        val status = SensitiveEnrollmentCoordinator.CommittedStatus(r["enrollmentId"] as String, r["ownerId"] as String,
            r["deviceId"] as String, integer(r["generation"]), r["spkiSha256"] as String, r["state"] as String)
        require(status.enrollmentId == id && status.ownerId == s.session.ownerId && status.deviceId == s.session.deviceId && status.generation == s.session.generation)
        require(status.spkiSha256.matches(Regex("[0-9a-f]{64}")) && status.state in setOf("active", "held"))
        return StatusReceipt.Factory.make(status, s.session, s.revision, s.started, this, seal)
    }
    internal fun validate(receipt: IssueReceipt) = receipt.validate(this)
    internal fun validate(receipt: StatusReceipt) = receipt.validate(this)
    private fun result(body: Map<String, Any?>): Map<String, Any?> {
        require(body.keys == setOf("ok", "result") && body["ok"] == true)
        val r = body["result"] as? Map<*, *> ?: error("bad result")
        require(r.keys.all { it is String })
        @Suppress("UNCHECKED_CAST") return r as Map<String, Any?>
    }
    private fun integer(v: Any?): Long {
        require(v is Long || v is Int)
        val n = (v as Number).toLong(); require(n in 0..9007199254740991L); return n
    }
}
