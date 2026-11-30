package org.otpanda.sensitive

/** Native receive-time budget, never persist elapsedRealtime across reboot. After process
 * loss no receipt exists, so a fresh authenticated issue/status read is required.
 * Construct only at the authenticated transport response boundary, never at prompt start. */
class EnrollmentReceipt(val session: EnrollmentSession, val issue: EnrollmentIssue,
    serverNow: Long, receivedElapsedMs: Long, private val elapsed: () -> Long) {
    private val received = receivedElapsedMs
    private val deadline: Long
    init {
        require(serverNow >= 0 && issue.expiresAt > serverNow + 1000)
        require(receivedElapsedMs >= 0)
        val remaining = issue.expiresAt - serverNow
        require(remaining <= Long.MAX_VALUE - receivedElapsedMs)
        deadline = receivedElapsedMs + remaining
    }
    fun check(current: EnrollmentSession?) {
        check(current == session) { "receipt authority changed" }
        val now = elapsed()
        check(now >= received && now < deadline - 1000) { "receipt expired or clock reset" }
    }
}
