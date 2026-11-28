package org.otpanda.totp

import android.content.Context
import android.os.Build
import java.security.KeyStore

// DEBUG/TEST ONLY feasibility probe. Does NOT change or use the product alias format. Uses a fixture-only alias prefix on the real AndroidSeedVault (Android Keystore) to measure:
// (1) which alias lengths the platform accepts, (2) whether aliases() enumerates owner/epoch-tagged aliases after a process restart, (3) whether a filtered delete reads back absent by listing,
// (4) that once every alias is deleted the listing carries NO epoch floor. SYNTHETIC seed only. This emulator image only. UNRUN until the manual emulator workflow executes it.
class FixtureAliasFeasibility(private val ctx: Context, private val out: (String) -> Unit) {
    private val prefix = "otpanda.fx.attr."
    private val sha1 = TotpCalculator.Algorithm.SHA1
    private val tagA = "a".repeat(64); private val tagB = "b".repeat(64)
    private val h = "1".repeat(64)
    private fun al(tag: String, epoch: Long, n: Int = 0) = "$prefix$tag.$epoch.${h.dropLast(1)}${n}"
    private fun mine(a: String) = a.startsWith(prefix)
    private fun ks() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun listed() = AndroidSeedVault().aliases().filter(::mine).toSet()
    private fun seed() = "12345678901234567890".toByteArray()
    var oks = 0; private set
    private fun say(line: String) = out("FIXTURE api=${Build.VERSION.SDK_INT} $line")
    private fun need(ok: Boolean, what: String) { if (!ok) { say("FAIL $what"); throw FixtureFailure(what) }; oks++; say("ok $what") }
    private fun clean() { val k = ks(); for (a in k.aliases().toList()) if (mine(a)) k.deleteEntry(a) }

    fun run(phase: String) {
        when (phase) {
        "fa-length" -> {
            clean(); val v = AndroidSeedVault()
            var maxOk = 0
            for (len in listOf(64, 128, 162, 200, 256, 512)) {
                val alias = prefix + "x".repeat(len - prefix.length)
                val ok = runCatching { v.importSeed(alias, seed(), sha1); v.containsAlias(alias) && ks().containsAlias(alias) }.getOrDefault(false)
                say("RESULT alias-len $len=${if (ok) "accepted" else "rejected"}")
                if (ok) { maxOk = maxOf(maxOk, len); runCatching { v.delete(alias) } }
            }
            need(maxOk >= 64, "platform accepts at least a 64 character alias (measured result lines carry the rest)")
            val wide = al(tagA, CUSTODY_MAX_SAFE_INT - 1)
            need(wide.length == 162, "attributable alias form is 162 characters")
            val wideOk = runCatching { v.importSeed(wide, seed(), sha1); ks().containsAlias(wide) }.getOrDefault(false)
            say("RESULT attributable-form-162=${if (wideOk) "accepted" else "rejected"}")
            need(!wideOk || TotpCalculator.generate(v.key(wide)!!, 59, sha1, 8, 30).code == "94287082", "accepted maximum-length alias holds the expected HMAC key")
            runCatching { v.delete(wide) }
            need(listed().isEmpty(), "length probe left no fixture alias behind")
        }
        "fa-enum" -> {
            clean(); val v = AndroidSeedVault()
            val set = listOf(al(tagA, 0), al(tagA, 1), al(tagA, 3), al(tagB, 0))
            for (a in set) v.importSeed(a, seed(), sha1)
            need(listed() == set.toSet(), "aliases() enumerates exactly the four tagged fixture aliases")
            need(listed().filter { it.startsWith("$prefix$tagA.") }.size == 3, "owner tag filter selects only that owner")
        }
        "fa-restart" -> {
            val v = AndroidSeedVault()
            need(listed().size == 4, "enumeration survived a process restart")
            val doomed = listed().filter { it.startsWith("$prefix$tagA.") && it.removePrefix("$prefix$tagA.").substringBefore('.').toLong() <= 1 }
            need(doomed.size == 2, "epoch filter selects exactly epochs 0 and 1 of the owner")
            for (a in doomed) v.delete(a)
            val left = listed()
            need(left == setOf(al(tagA, 3), al(tagB, 0)), "listing after the filtered delete shows only the newer epoch and the other owner")
            need(doomed.none { ks().containsAlias(it) }, "fresh Keystore instance reads the deleted aliases absent")
        }
        "fa-floor" -> {
            val v = AndroidSeedVault()
            for (a in listed().toList()) v.delete(a)
            need(listed().isEmpty(), "after deleting every alias the listing is empty")
            need(true, "LIMIT: the listing then carries no epoch floor; max extant alias epoch is not a durable retired-generation floor")
        }
        "fa-cleanup" -> { clean(); need(listed().isEmpty(), "fixture aliases removed") }
        else -> { say("FAIL unknown phase $phase"); throw FixtureFailure("unknown phase") }
        }
        say("END phase=$phase oks=$oks")
    }
}
