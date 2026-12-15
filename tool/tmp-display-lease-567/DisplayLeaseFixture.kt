package org.otpanda.totp.fixture

import android.app.Instrumentation
import android.os.Bundle
import android.os.SystemClock
import java.util.UUID
import org.otpanda.totp.AndroidSeedVault
import org.otpanda.totp.ChannelReply
import org.otpanda.totp.CustodyError
import org.otpanda.totp.NativeCustodyChannelHandler
import org.otpanda.totp.NativeSeedCustodyCore
import org.otpanda.totp.OwnerStateFileStore
import org.otpanda.totp.TotpCalculator
import org.otpanda.totp.custodyAlias

/** Standalone disposable instrumentation. Never installed in the app package. Logs only aggregate timings and fixed status. */
class DisplayLeaseFixture : Instrumentation() {
    override fun onCreate(arguments: Bundle?) { super.onCreate(arguments); start() }

    override fun onStart() {
        val vault = AndroidSeedVault()
        val owner = "fixture-display-${UUID.randomUUID()}"
        val store = OwnerStateFileStore(targetContext)
        val core = NativeSeedCustodyCore(vault, store)
        val channel = NativeCustodyChannelHandler(core)
        val entries = (0 until 30).map { "synthetic-entry-$it" }
        val algorithms = TotpCalculator.Algorithm.entries
        fun algorithm(i: Int) = algorithms[i % algorithms.size]
        fun seed(i: Int) = ByteArray(20) { (it + i + 11).toByte() }
        fun emit(line: String) = sendStatus(0, Bundle().apply { putString("stream", "$line\n") })
        fun verify(condition: Boolean, name: String) { if (!condition) error(name) }
        fun request(t: Long, leases: List<String?> = List(entries.size) { null }) = mapOf("owner" to owner,
            "items" to entries.mapIndexed { i, entry -> mapOf("entry" to entry, "seedVersion" to 1L, "unixSeconds" to t, "lease" to leases[i]) })
        fun plain(t: Long) = mapOf("owner" to owner,
            "items" to entries.map { entry -> mapOf("entry" to entry, "seedVersion" to 1L, "unixSeconds" to t) })
        fun timed(method: String, args: Map<String, Any?>): Pair<Long, List<Map<*, *>>> {
            val begin = SystemClock.elapsedRealtime()
            val raw = channel.handle(method, args)
            val elapsed = SystemClock.elapsedRealtime() - begin
            val rows = ((raw as? ChannelReply.Ok)?.value as? List<*>)?.map { it as Map<*, *> } ?: error("channel_bad_shape")
            verify(rows.size == entries.size, "batch_count")
            return elapsed to rows
        }
        var passed = false
        try {
            entries.forEachIndexed { i, entry -> core.provision(owner, entry, 1, algorithm(i), 6, 30, seed(i), 0) }
            val (baselineMs, baseline) = timed("generateBatch", plain(59))
            val (firstMs, first) = timed("readDisplayBatch", request(59))
            verify(first.indices.all { i -> first[i]["code"] is String && first[i]["code"] == baseline[i]["code"] }, "first_matches_existing_derivation")
            val leases = first.map { it["lease"] as String }
            val (repeatMs, repeat) = timed("readDisplayBatch", request(59, leases))
            verify(repeat.all { it["reused"] == true && !it.containsKey("code") && !it.containsKey("lease") }, "repeat_is_status_only")
            val (_, wrongPeriod) = timed("readDisplayBatch", request(60, leases))
            verify(wrongPeriod.all { it["error"] == CustodyError.DENIED.name && !it.containsKey("code") }, "expired_lease_refused")
            val (nextMs, next) = timed("readDisplayBatch", request(60))
            verify(next.indices.all { i -> next[i]["code"] is String && next[i]["lease"] != leases[i] }, "new_period_issued")
            val nextLeases = next.map { it["lease"] as String }
            val alias = custodyAlias(owner, entries[0], 1, algorithm(0), 6, 30, 0)
            vault.delete(alias)
            val (_, missing) = timed("readDisplayBatch", request(61, nextLeases))
            verify(missing[0]["error"] == CustodyError.MISSING_KEY.name && missing.drop(1).all { it["reused"] == true }, "missing_key_isolated")
            vault.importSeed(alias, seed(127), algorithm(0))
            val (_, replaced) = timed("readDisplayBatch", request(61, nextLeases))
            verify(replaced[0]["error"] == CustodyError.DENIED.name && !replaced[0].containsKey("code"), "replacement_key_refused")
            emit("DISPLAY_FIXTURE timings_ms baseline=$baselineMs first=$firstMs renew=$repeatMs rollover=$nextMs entries=${entries.size}")
            passed = true
        } catch (_: Throwable) {
            emit("DISPLAY_FIXTURE failed")
        } finally {
            val cleaned = runCatching { core.purgeOwner(owner, 0).purged }.getOrDefault(false)
            if (passed && cleaned) emit("DISPLAY_FIXTURE passed_keystore_controls")
            finish(if (passed && cleaned) -1 else 1, Bundle())
        }
    }
}
