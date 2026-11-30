package org.otpanda.sensitive

import android.content.Context
import android.util.AtomicFile
import java.io.*

/** Bounded crash journal; corruption blocks, it never becomes an absent journal. */
class NoBackupSensitivePendingStore(context: Context) : UnsentRestartStore {
    companion object { private val lock = SensitiveLedgerFiles.lock }
    private val file = AtomicFile(File(context.noBackupFilesDir, SensitiveLedgerFiles.NAME))
    private fun ledger(): EnrollmentLedger = synchronized(lock) {
        val bytes = try { file.openRead().use { stream ->
            val b = ByteArray(EnrollmentLedgerCodec.MAX_BYTES+1); var n = 0
            while (n < b.size) { val got = stream.read(b, n, b.size-n); if (got < 0) break; n += got }
            require(n <= EnrollmentLedgerCodec.MAX_BYTES); b.copyOf(n)
        } } catch (_: FileNotFoundException) { return@synchronized EnrollmentLedger(null, emptyList()) }
        EnrollmentLedgerCodec.decode(bytes)
    }
    override fun read(): PendingEnrollment? = synchronized(lock) { ledger().active }
    private fun save(next: EnrollmentLedger) {
        val bytes = EnrollmentLedgerCodec.encode(next)
        val stream = file.startWrite()
        try { stream.write(bytes); file.finishWrite(stream) }
        catch (e: Exception) { file.failWrite(stream); throw e }
    }
    override fun write(record: PendingEnrollment) = synchronized(lock) {
        val current = ledger(); val old = current.active
        if (old != null) {
            check(old.session == record.session && old.issue == record.issue && old.alias == record.alias)
            check(record.phase.ordinal >= old.phase.ordinal && record.phase.ordinal <= old.phase.ordinal + 1)
            if (old.evidence != null) check(record.evidence == old.evidence)
        }
        save(EnrollmentLedger(record, current.orphans))
    }
    override fun archiveAndReplace(expected: PendingEnrollment, next: PendingEnrollment) = synchronized(lock) {
        save(ledger().restarted(expected, next)) // ONE AtomicFile contains orphan+new active.
    }
}
