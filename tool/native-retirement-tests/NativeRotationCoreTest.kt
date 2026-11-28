package app.otpanda
import java.nio.file.Files
import java.security.MessageDigest
fun main(args:Array<String>){
    if(args.size==2&&args[0]=="capture-child") {
      val noKeys=object:RotationKeys{override fun publicPointOrAbsent(a:String):ByteArray?=error("key read");override fun generateIfAbsent(a:String):ByteArray=error("keygen")}
      check(NativeRotationCore(RotationWal(java.nio.file.Paths.get(args[1])),noKeys).captureCurrent()==1L)
      return
    }

    if(args.size==1&&args[0]=="capacity-benchmark") {
      val d=Files.createTempDirectory("wal-benchmark").resolve("wal");val w=RotationWal(d)
      var n=0
      try{w.locked{_,append->while(true){val id=java.util.UUID.randomUUID().toString();val r=RotationRow(id,"otpanda-session-$id",0,RotationPhase.PREPARED);append(r);append(r.copy(phase=RotationPhase.ABANDONED));n++}}}catch(_:RotationUnavailable){}
      val noKeys=object:RotationKeys{override fun publicPointOrAbsent(a:String):ByteArray?=null;override fun generateIfAbsent(a:String):ByteArray=error("keygen")}
      val core=NativeRotationCore(w,noKeys)
      val times=(1..5).map{val start=System.nanoTime();check(core.generation()==0L);(System.nanoTime()-start)/1000000}
      println("WAL bounded replay benchmark bytes="+Files.size(d.resolve("rotation.wal"))+" operations="+n+" milliseconds="+times)
      return
    }
    val dir=Files.createTempDirectory("rotation-wal").resolve("private")
    val wal=RotationWal(dir)
    var generated=0
    val points=mutableMapOf<String,ByteArray>()
    val keys=object:RotationKeys{
        override fun publicPointOrAbsent(alias:String)=points[alias]
        override fun generateIfAbsent(alias:String):ByteArray{check(!points.containsKey(alias));generated++;return (byteArrayOf(4)+ByteArray(64){generated.toByte()}).also{points[alias]=it}}
    }
    fun core()=NativeRotationCore(wal,keys)
    // Strict DER conversion used only by native legacy fixed-origin renew.
    val simple=byteArrayOf(0x30,6,2,1,1,2,1,2)
    val converted=legacyDerToRaw(simple)
    check(converted.size==64&&converted[31]==1.toByte()&&converted[63]==2.toByte())
    for(bad in listOf(byteArrayOf(),simple+0,byteArrayOf(0x30,6,2,1,0x80.toByte(),2,1,2))){
        var refused=false
        try{legacyDerToRaw(bad)}catch(_:Exception){refused=true}
        check(refused)
    }
    val c=core();val r=c.prepare();check(generated==0)
    val ready=c.keyReady(r.id);check(generated==1);check(core().keyReady(r.id)==ready&&generated==1)
    try{c.commit(r.id);error("commit without binding")}catch(_:RotationUnavailable){}
    val b=SessionBinding("owner","device",0,ready.fingerprint!!)
    c.bindObserved(r.id,b);c.commit(r.id);check(core().active()!!.id==r.id)
    val size=Files.size(dir.resolve("rotation.wal"));c.active();check(Files.size(dir.resolve("rotation.wal"))==size)
    var signatures=0
    fun message(p:String)="otpanda-native-v1\nPOST /auth/native/$p\ndevice\notpda_${"A".repeat(55)}\n123".toByteArray()
    c.sign(r.id,message("renew")){_,_->signatures++;byteArrayOf(1)}
    val r2=c.prepare();val ready2=c.keyReady(r2.id);c.bindObserved(r2.id,b.copy(device="second",publicKeySha256=ready2.fingerprint!!));c.commit(r2.id)
    try{c.sign(r.id,message("renew")){_,_->signatures++;byteArrayOf(1)};error("superseded renewed")}catch(_:RotationStale){}
    check(signatures==1)
    c.sign(r.id,message("logout")){_,_->signatures++;byteArrayOf(1)};check(signatures==2)
    val pending=c.prepare();c.keyReady(pending.id);c.capture(java.util.UUID.randomUUID().toString())
    try{core().bindObserved(pending.id,b);error("stale binding")}catch(_:RotationStale){}
    try{core().sign(pending.id,message("renew")){_,_->error("signer reached")};error("stale signed")}catch(_:RotationStale){}
    check(core().active()==null)
    check(core().generation()==1L)
    core().sign(r.id,message("logout")){_,_->byteArrayOf(1)}
    try{core().sign(r.id,message("renew")){_,_->error("signer reached")};error("retired renewed")}catch(_:RotationStale){}

    val readSize=Files.size(dir.resolve("rotation.wal"))
    try{core().capture("not-uuid");error("bad id accepted")}catch(_:IllegalArgumentException){}
    check(Files.size(dir.resolve("rotation.wal"))==readSize)
    val recover=core().prepare();check(core().pending()!!.id==recover.id);core().abandon(recover.id);check(core().pending()==null)
    val next=core().prepare();val k=core().keyReady(next.id);core().bindObserved(next.id,b.copy(publicKeySha256=k.fingerprint!!))
    try{core().abandon(next.id);error("bound evidence dropped")}catch(_:RotationUnavailable){}
    core().commit(next.id)
    try{core().sign(next.id,byteArrayOf(1)){_,_->error("arbitrary signer reached")};error("oracle")}catch(_:RotationStale){}
    for(tail in listOf(byteArrayOf(0,0),byteArrayOf(0,0,0,10,1),byteArrayOf(0,0,0,1,1,2,3))) {
      val sizeBefore=Files.size(dir.resolve("rotation.wal"));Files.write(dir.resolve("rotation.wal"),tail,java.nio.file.StandardOpenOption.APPEND)
      check(core().active()!!.id==next.id);check(Files.size(dir.resolve("rotation.wal"))==sizeBefore)
    }
    Files.write(dir.resolve("rotation.wal"),byteArrayOf(1,2),java.nio.file.StandardOpenOption.APPEND)
    check(core().active()!!.id==next.id) // provably incomplete tail recovered under WAL lock
    check(Files.size(dir.resolve("rotation.wal"))>0)

    // The normal cap rejects further rotations but reserves a final durable
    // capture. Restart/repeated capture cannot exhaust the capture reserve.
    val capDir=Files.createTempDirectory("capacity").resolve("wal")
    fun capCore()=NativeRotationCore(RotationWal(capDir,normalLimit=1800,captureLimit=10000),keys)
    var prepared=0
    while(true){try{val p=capCore().prepare();capCore().abandon(p.id);prepared++}catch(_:RotationUnavailable){break}}
    check(prepared>0)
    check(capCore().captureCurrent()==1L)
    val cappedSize=Files.size(capDir.resolve("rotation.wal"))
    repeat(20){check(capCore().captureCurrent()==1L)}
    check(Files.size(capDir.resolve("rotation.wal"))==cappedSize)
    val initDir=Files.createTempDirectory("missing-wal").resolve("wal");Files.createDirectory(initDir)
    try{NativeRotationCore(RotationWal(initDir),keys).prepare();error("missing WAL repaired")}catch(_:RotationUnavailable){}
    try{c.withCurrent("owner",1){c.captureCurrent()};error("reentrant lifecycle accepted")}catch(_:RotationUnavailable){}
    check(c.generation()==1L)
    val started=java.util.concurrent.CountDownLatch(1)
    val release=java.util.concurrent.CountDownLatch(1)
    var lateSigner:Throwable?=null
    val signer=Thread {
      try{c.sign(next.id,message("renew")){_,_->started.countDown();check(release.await(3,java.util.concurrent.TimeUnit.SECONDS));byteArrayOf(1)};error("late signer escaped capture")}
      catch(t:Throwable){lateSigner=t}
    }
    signer.start();check(started.await(2,java.util.concurrent.TimeUnit.SECONDS))
    check(c.captureCurrent()==2L) // stalled signer holds no WAL lock
    release.countDown();signer.join(3000);check(!signer.isAlive&&lateSigner is RotationStale)
    check(core().generation()==2L)
    val genStarted=java.util.concurrent.CountDownLatch(1);val genRelease=java.util.concurrent.CountDownLatch(1)
    val stallKeys=object:RotationKeys{
      override fun publicPointOrAbsent(a:String):ByteArray?=null
      override fun generateIfAbsent(a:String):ByteArray{genStarted.countDown();check(genRelease.await(3,java.util.concurrent.TimeUnit.SECONDS));return byteArrayOf(4)+ByteArray(64){1}}
    }
    val stalled=NativeRotationCore(RotationWal(Files.createTempDirectory("keygen-stall").resolve("wal")),stallKeys)
    val preparing=stalled.prepare();var keyFailure:Throwable?=null
    val keyWorker=Thread{try{stalled.keyReady(preparing.id);error("late key selected")}catch(t:Throwable){keyFailure=t}}
    keyWorker.start();check(genStarted.await(2,java.util.concurrent.TimeUnit.SECONDS));check(stalled.captureCurrent()==1L)
    genRelease.countDown();keyWorker.join(3000);check(!keyWorker.isAlive&&keyFailure is RotationStale);check(stalled.active()==null)
    val processDir=Files.createTempDirectory("process-capture").resolve("wal")
    val cross=NativeRotationCore(RotationWal(processDir),keys);cross.prepare()
    val javaBin=java.nio.file.Paths.get(System.getProperty("java.home"),"bin","java").toString()
    fun child()=ProcessBuilder(javaBin,"-cp",System.getProperty("java.class.path"),"app.otpanda.NativeRotationCoreTestKt","capture-child",processDir.toString()).inheritIO().start()
    val childA=child();val childB=child()
    check(childA.waitFor(5,java.util.concurrent.TimeUnit.SECONDS)&&childA.exitValue()==0)
    check(childB.waitFor(5,java.util.concurrent.TimeUnit.SECONDS)&&childB.exitValue()==0)
    check(cross.generation()==1L)
    val legacyDir=Files.createTempDirectory("legacy-adoption").resolve("wal")
    fun legacy()=NativeRotationCore(RotationWal(legacyDir),keys)
    val point=byteArrayOf(4)+ByteArray(64){7}
    val legacyBinding=SessionBinding("legacy-owner","legacy-device",0,MessageDigest.getInstance("SHA-256").digest(point).joinToString(""){"%02x".format(it)})
    val adopted=legacy().adoptVerifiedLegacy("otpanda_renewal_a",point,legacyBinding)
    check(legacy().active()==adopted)
    check(legacy().adoptVerifiedLegacy("otpanda_renewal_a",point,legacyBinding)==adopted)
    legacy().withCurrent("legacy-owner",0){}
    val gate=NativeBearerGate(legacy())
    val bearer="otpda_"+"A".repeat(55)
    val ticket=gate.publishObserved(bearer,legacyBinding)["ticket"] as String
    check(gate.access(ticket)==bearer)
    try{gate.publishObserved(bearer,legacyBinding.copy(owner="other"));error("wrong owner published")}catch(_:RotationStale){}
    legacy().captureCurrent()
    try{legacy().adoptVerifiedLegacy("otpanda_renewal_a",point,legacyBinding);error("legacy rearmed after capture")}catch(_:RotationStale){}
    try{gate.access(ticket);error("old bearer released after capture")}catch(_:RotationStale){}
    check(legacy().active()==null)
    for(raw in listOf("{\"x\":1,\"x\":2}","{x:1}","{\"x\":1}junk","{\"x\":01}","{\"x\":\"\\uD800\"}")) {
      try{StrictNativeJson(raw).validate();error("invalid JSON accepted")}catch(_:IllegalArgumentException){}
    }
    StrictNativeJson("{\"x\":1,\"s\":\"panda\"}").validate()
    println("Typed WAL prepare/key/observed-binding/commit/supersession/read-only/stale/torn checks PASS; fake keys only")
}
