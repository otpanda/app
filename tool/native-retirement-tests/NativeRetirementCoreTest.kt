package app.otpanda
import java.nio.file.Files
fun main() {
    val dir=Files.createTempDirectory("retirement-test").resolve("ledger")
    var count=0
    val signature=byteArrayOf(7,9)
    fun core()=NativeRetirementCore(FileRetirementLane(dir)){_,_->count++;signature}
    val c=core(); val active=CredentialBinding("owner","device","a");val pending=active.copy(alias="p")
    c.bind(active);c.bind(pending)
    fun msg(endpoint:String="logout",device:String="device",token:String="otpda_"+"A".repeat(55),expiry:String="1234")=("otpanda-native-v1\nPOST /auth/native/$endpoint\n$device\n$token\n$expiry").toByteArray()
    fun denied(block:()->Unit) { val before=count;try{block();error("not denied")}catch(_:RetirementDenied){};check(count==before) }
    check(c.sign("a",msg("renew")).contentEquals(signature));check(count==1)
    c.retire(DeviceRetirement("owner","device","intent"));c.retire(DeviceRetirement("owner","device","intent"))
    denied{c.sign("a",msg("renew"))};denied{c.sign("p",msg("renew"))}
    denied{c.bind(active.copy(alias="future"))}
    denied{c.mutate(setOf("owner" to "device"),setOf("a","p")){error("must not execute")}}
    denied{c.sign("p",msg(device="wrong"))}
    for(n in listOf(54,56))denied{c.sign("a",msg(token="otpda_"+"A".repeat(n)))}
    for(e in listOf("","1".repeat(17)))denied{c.sign("a",msg(expiry=e))}
    for(raw in listOf(msg().toString(Charsets.UTF_8)+"\n", "\uFEFF"+msg().toString(Charsets.UTF_8),msg().toString(Charsets.UTF_8).replace("\n","\r\n"),msg().toString(Charsets.UTF_8).replace("device","dev\tice")))denied{c.sign("a",raw.toByteArray())}
    denied{core().sign("p",msg("renew"))}
    check(core().sign("p",msg()).contentEquals(signature));check(count==2)
    val before=count
    try{c.retire(DeviceRetirement("owner","device","different"));error("conflict absent")}catch(_:RetirementConflict){}
    check(count==before)
    c.bind(CredentialBinding("owner","new-device","new-alias"));check(c.sign("new-alias",msg("renew","new-device")).contentEquals(signature))
    val pool=java.util.concurrent.Executors.newFixedThreadPool(2)
    val race=CredentialBinding("owner","race-device","race-alias");c.bind(race)
    val start=java.util.concurrent.CountDownLatch(1)
    val tasks=(1..2).map { n -> pool.submit<Boolean>{start.await();try{core().retire(DeviceRetirement("owner","race-device","i$n"));true}catch(_:RetirementConflict){false}} }
    start.countDown();check(tasks.count{it.get()}==1);pool.shutdown()
    Files.writeString(dir.resolve("ledger.bin"),"corrupt")
    try{core().sign("a",msg());error("unreadable accepted")}catch(_:RetirementUnavailable){}
    check(count==3)
    println("Native Kotlin file-lane binding/retirement/sign/mutation/restart/corrupt syntax checks PASS; JVM filesystem only, no Android host proof")
}
