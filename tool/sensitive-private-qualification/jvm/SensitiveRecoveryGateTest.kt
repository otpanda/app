package org.otpanda.sensitive

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

fun main() {
    var cases = 0
    fun test(name: String, body: () -> Unit) { body(); println("PASS $name"); cases++ }
    fun refused(body: () -> Unit) { var denied=false; try { body() } catch (_: IllegalStateException) { denied=true }; check(denied) }
    fun await(latch: CountDownLatch) { check(latch.await(2, TimeUnit.SECONDS)) { "timeout" } }
    val clean = SensitiveRecoveryGate.LocalPreparation.CleanLedger
    test("unprepared and preparing refuse, single flight, observer contention releases") {
        // Same identity injected into preparation and observer stand-in. This is a
        // state-machine lock scheduling test, not Android filesystem evidence.
        val ledgerLock=SensitiveLedgerFiles.lock; val held=CountDownLatch(1); val release=CountDownLatch(1)
        val observerDone=CountDownLatch(1); val prepareDone=CountDownLatch(1)
        val errors=AtomicReference<Throwable?>(null); val reads=AtomicInteger()
        val gate=SensitiveRecoveryGate({}, { synchronized(ledgerLock) { reads.incrementAndGet(); clean } }, {})
        refused { gate.read {} }
        val observer=thread { synchronized(ledgerLock) { held.countDown(); await(release) }; observerDone.countDown() }
        await(held)
        val preparer=thread { try { gate.prepare() } catch(e:Throwable) { errors.set(e) }; prepareDone.countDown() }
        val until=System.nanoTime()+TimeUnit.SECONDS.toNanos(2)
        while(gate.state()!=SensitiveRecoveryGate.State.Preparing && System.nanoTime()<until) Thread.yield()
        check(gate.state()==SensitiveRecoveryGate.State.Preparing)
        refused { gate.prepare() }; refused { gate.read {} }
        release.countDown(); await(observerDone); await(prepareDone); observer.join();preparer.join()
        errors.get()?.let{throw it};check(reads.get()==1);check(gate.state()==SensitiveRecoveryGate.State.Ready)
    }
    test("no-local-journal distinct plan, never a terminal") {
        val gate=SensitiveRecoveryGate({}, { SensitiveRecoveryGate.LocalPreparation.NoLocalJournal }, {})
        check(gate.prepare()==SensitiveRecoveryGate.LocalPreparation.NoLocalJournal); refused{gate.prepare()}
    }
    test("ready does not cache data, later read failure propagates") {
        val gate=SensitiveRecoveryGate({}, {clean}, {});gate.prepare()
        var reads=0
        check(gate.read{++reads}==1);check(gate.read{++reads}==2)
        refused{gate.read{error("later disk change")}};check(gate.state()==SensitiveRecoveryGate.State.Ready)
    }
    test("failed sticky, no implicit retry") {
        var prepares=0;val gate=SensitiveRecoveryGate({}, {prepares++;error("recovery required")}, {})
        refused{gate.prepare()};check(gate.state()==SensitiveRecoveryGate.State.Failed)
        refused{gate.prepare()};refused{gate.read{}};check(prepares==1)
    }
    test("worker assertion runs before any observation") {
        var observed=false;val gate=SensitiveRecoveryGate({error("main")}, {observed=true;clean}, {})
        refused{gate.prepare()};check(!observed);check(gate.state()==SensitiveRecoveryGate.State.Unprepared)
    }
    test("close during prepare wins, retirement once") {
        val entered=CountDownLatch(1);val release=CountDownLatch(1);val done=CountDownLatch(1);val retired=AtomicInteger();val refused=AtomicInteger()
        val gate=SensitiveRecoveryGate({}, {entered.countDown();await(release);clean}, {retired.incrementAndGet()})
        val t=thread{try{gate.prepare()}catch(_:IllegalStateException){refused.incrementAndGet()};done.countDown()}
        await(entered);gate.close();gate.close();release.countDown();await(done);t.join()
        check(refused.get()==1&&retired.get()==1&&gate.state()==SensitiveRecoveryGate.State.Closed)
    }
    test("close during read prevents returned result") {
        val gate=SensitiveRecoveryGate({}, {clean}, {});gate.prepare()
        refused{gate.read{gate.close();"terminal"}};refused{gate.read{}}
    }
    test("typed boundary keeps absence not-ready busy and unknown separate") {
        val gate=SensitiveRecoveryGate({}, {clean}, {})
        try { gate.read {} ; error("must refuse") } catch(e:SensitiveRuntimeNotReady) { check(e.observed==SensitiveRecoveryGate.State.Unprepared) }
        gate.prepare()
        try { gate.read { throw SensitiveNoLocalJournal() }; error("must refuse") } catch(_:SensitiveNoLocalJournal) {}
        val entered=CountDownLatch(1); val release=CountDownLatch(1); val done=CountDownLatch(1)
        val t=thread { gate.read {entered.countDown();await(release)};done.countDown() }
        await(entered)
        try { gate.read {};error("must refuse") } catch(_:SensitiveRuntimeBusy) {}
        release.countDown();await(done);t.join()
        val unknown=Exception("unknown")
        try { gate.read {throw unknown} } catch(e:Exception) { check(e===unknown) }
        gate.close()
        try { gate.read {};error("must refuse") } catch(e:SensitiveRuntimeNotReady) {check(e.observed==SensitiveRecoveryGate.State.Closed)}
    }
    println("PASS $cases JVM-only gate cases, no Android disk/network/keys/engine")
}
