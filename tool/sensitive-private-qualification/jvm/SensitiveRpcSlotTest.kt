package org.otpanda.sensitive
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

fun main() {
 fun refuse(f:()->Unit) {var ok=false;try{f()}catch(_:IllegalStateException){ok=true};check(ok)}
 repeat(100) {
  val slot=SensitiveRpcSlot<Any>();val start=CountDownLatch(1);val wins=AtomicInteger();val retired=AtomicInteger()
  val a=thread{start.await();try{slot.legacy({Any()},{retired.incrementAndGet()});wins.incrementAndGet()}catch(_:IllegalStateException){}}
  val b=thread{start.await();try{slot.claim{it};wins.incrementAndGet()}catch(_:IllegalStateException){}}
  start.countDown();a.join();b.join();check(wins.get()==1&&retired.get()==0)
 }
 println("PASS 100 concurrent legacy/claim, exactly one wins, no disposal")
 val slot=SensitiveRpcSlot<Any>();val old=slot.legacy({Any()},{error("no prior")})
 refuse{slot.claim{it}};slot.close(old){}
 var token:Any?=null;slot.claim{token=it};refuse{slot.claim{it}}
 val live=slot.owned(token!!){Any()};var disposed=0
 refuse{slot.legacy({Any()},{disposed++})};refuse{slot.owned(Any()){Any()}};refuse{slot.owned(token!!){Any()}}
 check(disposed==0);slot.close(live){disposed++};refuse{slot.owned(token!!){Any()}};refuse{slot.legacy({Any()},{disposed++})};check(disposed==1)
 println("PASS live claim refused, double claim/foreign/duplicate refused, legacy permanently fenced")
 repeat(100) {
  val race=SensitiveRpcSlot<Any>();val v=race.legacy({Any()},{error("no prior")});val start=CountDownLatch(1);val closed=AtomicInteger();var claimed=false
  val a=thread{start.await();race.close(v){closed.incrementAndGet()}}
  val b=thread{start.await();try{race.claim{it};claimed=true}catch(_:IllegalStateException){}}
  start.countDown();a.join();b.join();check(closed.get()==1);if(!claimed)race.claim{it}
 }
 println("PASS 100 claim/close races, no stale owner, no disposal from claim")
 val burned=SensitiveRpcSlot<Any>();try{burned.claim{throw Exception("construction")}}catch(_:Exception){}
 refuse{burned.claim{it}};refuse{burned.legacy({Any()},{})}
 println("PASS failed install burns claim explicitly; JVM slot only")
}
