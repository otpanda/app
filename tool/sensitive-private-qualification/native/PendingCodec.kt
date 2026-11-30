package org.otpanda.sensitive

import java.io.*

object PendingCodec {
    fun encode(r: PendingEnrollment): ByteArray = ByteArrayOutputStream().apply {
        DataOutputStream(this).use { o ->
            o.writeInt(1); o.writeUTF(r.session.ownerId); o.writeUTF(r.session.deviceId)
            o.writeLong(r.session.generation); o.writeLong(r.session.identityEpoch); o.writeLong(r.session.credentialEpoch)
            o.writeUTF(r.issue.id); o.writeUTF(r.issue.challengeHex); o.writeLong(r.issue.expiresAt)
            o.writeUTF(r.alias); o.writeInt(r.phase.ordinal)
            r.evidence?.let { e -> o.writeUTF(e.spkiHex); o.writeInt(e.chainBase64.size); e.chainBase64.forEach(o::writeUTF) }
        }
    }.toByteArray().also { require(it.size <= 230000) }
    fun decode(bytes: ByteArray): PendingEnrollment {
        require(bytes.size <= 230000)
        return DataInputStream(ByteArrayInputStream(bytes)).use { i ->
            require(i.readInt() == 1)
            val s = EnrollmentSession(i.readUTF(), i.readUTF(), i.readLong(), i.readLong(), i.readLong())
            val issue = EnrollmentIssue(i.readUTF(), i.readUTF(), i.readLong())
            val alias = i.readUTF(); val n = i.readInt(); require(n in 0..3)
            val phase = EnrollmentPhase.values()[n]
            val e = if (phase == EnrollmentPhase.RESERVED) null else {
                val spki = i.readUTF(); val count = i.readInt(); require(count in 3..5)
                CandidateEvidence(spki, List(count) { i.readUTF() })
            }
            require(i.read() == -1)
            PendingEnrollment(s, issue, alias, phase, e)
        }
    }
}
