package app.otpanda

import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

private typealias Disposition = AndroidRegistrationRetirement.Result
private typealias Identity = AndroidRegistrationRetirement.Identity

private fun processLeaseControls() {
    val guard = AndroidLogoutProcessLease()
    val engine1 = guard.attach()
    val exact = "captured-original"
    check(guard.captured(engine1, exact))
    check(!guard.begin(engine1, "fresh-ticket"))
    check(guard.begin(engine1, exact))
    val queued = checkNotNull(guard.enqueue(engine1, exact))
    check(guard.policy(engine1) == AndroidLogoutProcessLease.Policy.PENDING)
    guard.detach(engine1)
    val engine2 = guard.attach()
    check(!guard.claim(queued)) // A stale queued worker cannot affect its successor.
    check(guard.policy(engine2) == AndroidLogoutProcessLease.Policy.OWNER_READY)
    check(guard.restart(engine1) == null)
    check(!guard.begin(engine2, exact))

    val second = "second-capture"
    check(guard.captured(engine2, second) && guard.begin(engine2, second))
    val claimed = checkNotNull(guard.enqueue(engine2, second))
    check(guard.claim(claimed))
    check(!guard.finish(engine2, second)) // Dart abandons its wait, not the operation.
    val engine3 = checkNotNull(guard.restart(engine2))
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.PENDING)
    guard.detach(engine2) // A late detach must not cancel the replacement owner.
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.PENDING)
    check(!guard.captured(engine3, "new-key-after-reattach"))
    check(!guard.finish(engine3, second))
    check(!guard.claim(claimed) && guard.enqueue(engine2, second) == null)
    guard.complete(queued) // Stale acknowledgement cannot release claimed work.
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.PENDING)
    guard.complete(claimed)
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.OWNER_READY)
    check(!guard.begin(engine3, second))

    val next = "next-engine-capture"
    check(guard.captured(engine3, next) && guard.begin(engine3, next))
    val completed = checkNotNull(guard.enqueue(engine3, next))
    check(guard.claim(completed))
    guard.complete(completed)
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.PENDING) // Multi-step logout.
    check(guard.finish(engine3, next))
    check(guard.policy(engine3) == AndroidLogoutProcessLease.Policy.OWNER_READY)

    // A status sweep passed the channel gate and is waiting on the worker.
    // Sign-out claims first, so no status retry/purge may run when dequeued.
    val queuedStatusEngine = engine3
    val another = "final-capture"
    check(guard.policy(queuedStatusEngine) == AndroidLogoutProcessLease.Policy.OWNER_READY)
    check(guard.captured(engine3, another) && guard.begin(engine3, another))
    check(guard.claimSeedStatusWork(queuedStatusEngine) == null)
    check(guard.finish(engine3, another))

    // Inverse order: an already-claimed status purge may finish. An exact
    // sign-out is refused while it runs, including after an engine change.
    val purge = checkNotNull(guard.claimSeedStatusWork(engine3))
    val nextEngine = guard.attach()
    check(guard.claimSeedStatusWork(engine3) == null)
    check(guard.captured(nextEngine, another))
    check(!guard.begin(nextEngine, another))
    check(guard.claimSeedStatusWork(nextEngine) == null)
    guard.completeSeedStatusWork(AndroidLogoutProcessLease.SeedStatusWork())
    check(!guard.begin(nextEngine, another))
    guard.completeSeedStatusWork(purge)
    check(guard.begin(nextEngine, another))
    check(guard.claimSeedStatusWork(nextEngine) == null)
    check(guard.finish(nextEngine, another))
    val resumed = checkNotNull(guard.claimSeedStatusWork(nextEngine))
    guard.completeSeedStatusWork(resumed)
}

private fun draftOwnershipFollowsTheProcessLease() {
    val lease = AndroidLogoutProcessLease()
    val ownership = LogoutDraftOwnership(lease)
    val first = lease.attach()
    check(ownership.claim(first)) // The first engine owns the writer lifecycle.
    check(ownership.claim(first)) // And keeps it while it stays attached.

    // A replacement engine cannot take the writer lifecycle from a live one.
    check(!ownership.claim(AndroidLogoutProcessLease.Engine()))

    // Once the owner is detached, the next engine claims it instead of every
    // later engine being refused for the life of the process.
    lease.detach(first)
    check(!ownership.claim(first)) // A detached engine cannot hold it again.
    check(!ownership.claim(first)) // And cannot regain it by asking again.
    val second = lease.attach()
    check(ownership.claim(second))
    check(ownership.claim(second))
    check(!ownership.claim(first))
    println("PASS protected logout draft ownership follows the process lease")
}

fun main() {
    processLeaseControls()
    draftOwnershipFollowsTheProcessLease()
    val prior = Identity("registration", "active", "same-fingerprint")
    val replacement = prior.copy(alias = "next-active", fingerprint = "next-fingerprint")
    val guard = AndroidRegistrationRetirement()
    val current = AtomicReference<Identity?>(prior)
    val keys = mutableSetOf("active", "renewal-pending", "phone-pending")
    fun remove(identity: Identity): Boolean {
        check(keys.remove(identity.alias))
        current.set(null)
        return true
    }
    fun noRemoval(identity: Identity): Boolean = error("Unexpected removal of ${identity.alias}")
    fun ticket() = checkNotNull(guard.capture(prior.device, current::get))

    check(guard.capture("wrong-device", current::get) == null)
    // Publishing an old receipt, by itself, is not a native credential deny.
    val sealedOriginal = "old-owner/install/incarnation/request"
    val reservation = AndroidLiveLogoutOperation<String> { left, right -> left == right }
    var denial: AndroidNativeCredentialDenial? = null
    fun ordinaryBlocked() = guard.readRegistration {
        val live = current.get()!!
        denial?.denies(live.device, live.alias) { alias -> live.fingerprint.takeIf { alias == live.alias } } == true
    }
    val originalTicket = ticket()
    reservation.reserve(sealedOriginal, originalTicket)
    check(reservation.stillOwns(sealedOriginal, originalTicket))
    check(!reservation.stillOwns("other-operation", originalTicket))
    check(!ordinaryBlocked())
    check(guard.readRegistration { current.get() } == prior) // ordinary reads
    check(guard.readRegistration { keys.contains(prior.alias) }) // ordinary signing-key access
    guard.mutate { current.set(prior) } // successful byte-identical successor write
    val freshTicket = ticket()
    check(guard.isCurrent(freshTicket, current::get))
    check(!reservation.stillOwns(sealedOriginal, freshTicket))
    check(!reservation.stillOwns(sealedOriginal, null))
    check(!AndroidLiveLogoutOperation<String> { left, right -> left == right }.stillOwns(sealedOriginal, freshTicket))
    check(!ordinaryBlocked())
    val verifiedDeny = AndroidNativeCredentialDenial(prior, complete = false)
    denial = verifiedDeny
    check(ordinaryBlocked())
    val afterProcessDeath = AndroidNativeCredentialDenial(prior.copy(), complete = false)
    val sameKey: (String) -> String? = { alias -> prior.fingerprint.takeIf { alias == prior.alias } }
    check(afterProcessDeath.denies(prior.device, prior.alias, sameKey))
    check(afterProcessDeath.denies(null, null, sameKey)) // prefs cleanup did not yet erase the old key
    check(!afterProcessDeath.denies(null, null) { null })
    check(!afterProcessDeath.denies(replacement.device, replacement.alias, sameKey))
    check(!afterProcessDeath.denies(prior.device, prior.alias) { replacement.fingerprint })
    check(!afterProcessDeath.denies("other-device", prior.alias, sameKey))
    denial = verifiedDeny.copy(complete = true)
    check(!ordinaryBlocked())

    val beforeAdoption = ticket()
    // A new registration can adopt byte-identical identity. Invalidation must
    // depend on the lifetime of the registration, not just its values.
    guard.mutate { current.set(prior) }
    check(guard.retire(beforeAdoption, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    val missedFingerprint = ticket()
    current.set(replacement) // Backstop: even if a reader observes unexpected identity drift.
    check(guard.retire(missedFingerprint, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    current.set(prior)
    val readFailed = ticket()
    check(guard.retire(readFailed, { error("read unavailable") }, ::noRemoval) == Disposition.UNAVAILABLE)
    check(guard.retire(readFailed, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    val removalFailed = ticket()
    check(guard.retire(removalFailed, current::get) { false } == Disposition.UNAVAILABLE)
    check(guard.retire(removalFailed, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    val beforeSplitWrite = ticket()
    guard.beginDevicePublication { current.set(prior) }
    check(guard.capture(prior.device, current::get) == null)
    check(guard.retire(beforeSplitWrite, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    check(runCatching { guard.completeDevicePublication { error("key commit unavailable") } }.isFailure)
    check(guard.capture(prior.device, current::get) == null)
    guard.completeDevicePublication { current.set(prior) }
    val afterComplete = ticket()
    check(guard.readRegistration { current.get() } == prior)
    check(guard.isCurrent(afterComplete, current::get))
    val retiredProcessTicket = ticket()
    check(AndroidRegistrationRetirement().retire(retiredProcessTicket, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    val newTicket = ticket()
    check(guard.retire(retiredProcessTicket, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    check(guard.retire(newTicket, current::get) {
        check(guard.capture(prior.device, current::get) == null)
        var entered = false
        check(runCatching { guard.mutate { entered = true } }.exceptionOrNull() is IllegalStateException)
        check(!entered)
        false
    } == Disposition.UNAVAILABLE)
    check(keys == setOf("active", "renewal-pending", "phone-pending"))

    val final = ticket()
    val compared = CountDownLatch(1)
    val release = CountDownLatch(1)
    val retiring = FutureTask {
        guard.retire(final, current::get) { identity ->
            compared.countDown()
            check(release.await(5, TimeUnit.SECONDS))
            check(current.get() == prior)
            remove(identity)
        }
    }
    Thread(retiring, "retire original registration").apply { isDaemon = true; start() }
    try {
        check(compared.await(5, TimeUnit.SECONDS))
        val adopt = FutureTask {
            guard.mutate {
                check(current.get() == null)
                check(keys == setOf("renewal-pending", "phone-pending"))
                // Simulate the alias becoming occupied by a successor again.
                keys.add(prior.alias)
                current.set(prior)
            }
        }
        val writer = Thread(adopt, "adopt replacement").apply { isDaemon = true; start() }
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (writer.state != Thread.State.BLOCKED && !adopt.isDone && System.nanoTime() < until) Thread.yield()
        check(writer.state == Thread.State.BLOCKED && !adopt.isDone)
        release.countDown()
        check(retiring.get(5, TimeUnit.SECONDS) == Disposition.RETIRED)
        adopt.get(5, TimeUnit.SECONDS)
    } finally {
        release.countDown()
    }
    check(guard.retire(final, current::get, ::noRemoval) == Disposition.SUPERSEDED)
    check(current.get() == prior && keys == setOf("active", "renewal-pending", "phone-pending"))
    println("PASS Android volatile exact registration retirement (JVM synthetic controls)")
}
