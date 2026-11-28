package org.otpanda.totp

import java.io.File

/** TEST-ONLY child for StagedSeedsTest: args dir crashPoint. Runs setup, arms the crash point, runs the operation under test and blocks (printing READY) when the point is reached.
 * The parent kills it with SIGKILL, so nothing after the point runs. */
val DIG = "a".repeat(64)
fun seedBytes(tag: String) = ("SEED-$tag-0123456789").toByteArray()
fun main(args: Array<String>) {
    val dir = File(args[0]); val point = args[1]
    var armed = false
    fun crash() { println("READY"); System.out.flush(); Thread.sleep(Long.MAX_VALUE) }
    val store = FileDocStore(File(dir, "docs")) { if (armed && point == "doc.afterTemp") crash() }
    val v = StagedSeedVault(FileKeyring(File(dir, "keys")), store, FakeAdmission(), FakePins()) { p -> if (armed && p == point) crash() }
    val sc = StagedScope("owner-a", "install-1", 0)
    val a = v.authority("owner-a", "install-1")!!
    v.stage(sc, "A", "n1", DIG, listOf(StagedItemIn(seedBytes("A"), TotpCalculator.Algorithm.SHA1, 6, 30)), a)
    when {
        point.startsWith("stage.") || point == "doc.afterTemp" -> { armed = true; v.stage(sc, "B", "n2", DIG, listOf(StagedItemIn(seedBytes("B"), TotpCalculator.Algorithm.SHA1, 6, 30)), a) }
        point == "capture.afterDoc" -> { armed = true; v.capture("owner-a", "install-1") }
        point == "keep.afterDoc" -> { val c = v.capture("owner-a", "install-1"); armed = true; v.commitKeep(c, "intent-1") }
        point.startsWith("discard.") -> { val c = v.capture("owner-a", "install-1"); armed = true; v.commitDiscard(c, "intent-1") }
        point == "reopen.afterDoc" -> { val c = v.capture("owner-a", "install-1"); v.commitKeep(c, "intent-1"); v.confirmLogout("owner-a", "install-1", "intent-1"); armed = true; v.reopen("owner-a", "install-1") }
        point == "handoff.afterSink" -> {
            var m = v.transition(sc, "A", 0, StagedState.SENDING, a)
            m = v.transition(sc, "A", m.revision, StagedState.SAVED, a, entryIds = listOf("srv-1"), receiptVerified = true)
            armed = true; v.handoff(sc, "A", m.revision, a) { _, _, _, _ -> true }
        }
        else -> error("unknown point")
    }
    println("COMPLETED") // reached only if the point never fired
}
