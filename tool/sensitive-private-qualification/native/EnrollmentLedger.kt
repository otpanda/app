package org.otpanda.sensitive

/** Atomic ledger replacement must retain the complete old journal before exposing next.
 * Only unsent states can enter this path; no finish-attempted cancellation is inferred. */
interface UnsentRestartStore : PendingEnrollmentStore {
    fun archiveAndReplace(expected: PendingEnrollment, next: PendingEnrollment)
}

/** Codec resource bound: active plus at most eight retained orphan journals. At most
 * 9 * 230000 + framing bytes. Full record retained, no key or evidence deletion. */
data class EnrollmentLedger(val active: PendingEnrollment?, val orphans: List<PendingEnrollment>) {
    init {
        require(orphans.size <= 8)
        require(orphans.all { it.phase == EnrollmentPhase.RESERVED || it.phase == EnrollmentPhase.EVIDENCE_READY })
        val all = orphans + listOfNotNull(active)
        require(all.map { it.alias }.distinct().size == all.size)
        require(all.map { it.issue.id }.distinct().size == all.size)
        require(all.map { it.issue.challengeHex }.distinct().size == all.size)
    }
    fun restarted(expected: PendingEnrollment, next: PendingEnrollment): EnrollmentLedger {
        if (active == next && orphans.lastOrNull() == expected) return this // crash/retry idempotence
        check(active == expected)
        check(expected.phase == EnrollmentPhase.RESERVED || expected.phase == EnrollmentPhase.EVIDENCE_READY)
        check(next.phase == EnrollmentPhase.RESERVED && next.evidence == null)
        check(expected.session.ownerId == next.session.ownerId && expected.session.deviceId == next.session.deviceId && expected.session.generation == next.session.generation)
        check(next.issue.challengeHex != expected.issue.challengeHex)
        check(orphans.size < 8) { "orphan limit reached; no automatic deletion" }
        return EnrollmentLedger(next, orphans + expected)
    }
}
object EnrollmentLedgerCodec {
    const val MAX_BYTES = 2070100
    fun encode(ledger: EnrollmentLedger): ByteArray = java.io.ByteArrayOutputStream().apply {
        java.io.DataOutputStream(this).use { out ->
            out.writeInt(1); out.writeBoolean(ledger.active != null)
            ledger.active?.let { r -> val b=PendingCodec.encode(r); out.writeInt(b.size);out.write(b) }
            out.writeInt(ledger.orphans.size)
            ledger.orphans.forEach { r -> val b=PendingCodec.encode(r);out.writeInt(b.size);out.write(b) }
        }
    }.toByteArray().also { require(it.size <= MAX_BYTES) }
    fun decode(bytes: ByteArray): EnrollmentLedger {
        require(bytes.size <= MAX_BYTES)
        return java.io.DataInputStream(java.io.ByteArrayInputStream(bytes)).use { input ->
            require(input.readInt() == 1)
            fun record(): PendingEnrollment { val n=input.readInt();require(n in 1..230000);val b=ByteArray(n);input.readFully(b);return PendingCodec.decode(b) }
            val active=if(input.readBoolean()) record() else null
            val n=input.readInt();require(n in 0..8)
            val result=EnrollmentLedger(active,List(n){record()})
            require(input.read() == -1);result
        }
    }
}
