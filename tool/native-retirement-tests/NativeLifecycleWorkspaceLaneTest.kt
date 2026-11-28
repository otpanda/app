package app.otpanda
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*
import java.nio.file.Files
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec
fun main(){
    val vault=object:KeyVault{
        val keys=mutableMapOf<String,SecretKey>()
        override fun containsAlias(a:String)=keys.containsKey(a)
        override fun aliases()=keys.keys.toSet()
        override fun importSeed(a:String,s:ByteArray,g:TotpCalculator.Algorithm):ProtectionReport{keys[a]=SecretKeySpec(s.copyOf(),"HmacSHA1");return ProtectionReport(false,"software")}
        override fun key(a:String)=keys[a]
        override fun delete(a:String){keys.remove(a)}
    }
    val states=object:OwnerStateStore{val m=mutableMapOf<String,String>();override fun read(k:String)=m[k];override fun write(k:String,t:String){m[k]=t};override fun keys()=m.keys.toSet()}
    val custody=NativeSeedCustodyCore(vault,states)
    val docs=object:AdmissionDocs{var s:String?=null;override fun read()=s;override fun write(t:String){s=t}}
    fun install()=object:InstallIdStore{var s:String?="I".repeat(22);override fun read()=s;override fun createIfAbsent(c:String):Pair<String,Boolean>{val was=s==null;if(was)s=c;return s!! to was}}
    val canary=object:InstallIdStore{var s:String?=null;override fun read()=s;override fun createIfAbsent(c:String):Pair<String,Boolean>{val was=s==null;if(was)s=c;return s!! to was}}
    val admission=WorkspaceAdmissionCore(docs,canary,install(),custody::readOwnerState,{"/fake/$it.db"},{"C".repeat(22)})
    val dir=Files.createTempDirectory("shared-lifecycle").resolve("wal")
    val keys=object:RotationKeys{val m=mutableMapOf<String,ByteArray>();override fun publicPointOrAbsent(a:String)=m[a];override fun generateIfAbsent(a:String)=(byteArrayOf(4)+ByteArray(64){1}).also{m[a]=it}}
    val core=NativeRotationCore(RotationWal(dir),keys)
    val row=core.prepare();val ready=core.keyReady(row.id);core.bindObserved(row.id,SessionBinding("owner","device",0,ready.fingerprint!!));core.commit(row.id)
    val lane=NativeLifecycleWorkspaceLane(core,custody,admission)
    lane.admit("owner",0,0);lane.confirm("owner",0,0)
    check(lane.discover() is DiscoverResult.Ready)
    lane.provision("owner",0,"entry",1,TotpCalculator.Algorithm.SHA1,6,30,"12345678901234567890".toByteArray(),0)
    check(custody.readCatalog("owner").entries.size==1)
    try{lane.provision("owner",0,"bad-epoch",1,TotpCalculator.Algorithm.SHA1,6,30,ByteArray(20){1},9);error("epoch accepted")}catch(_:CustodyFailure){}
    val syncKeys=object:SyncKeyVault{
      override fun containsAlias(a:String)=false
      override fun aliases()=emptySet<String>()
      override fun generate(a:String):ByteArray=error("unexpected keygen")
      override fun sign(a:String,m:ByteArray):ByteArray=error("unexpected signer")
      override fun delete(a:String){}
    }
    val syncStore=object:SyncStateStore{val m=mutableMapOf<String,String>();override fun read(k:String)=m[k];override fun write(k:String,t:String){m[k]=t};override fun keys()=m.keys.toSet()}
    val dispatcher=NativeLifecycleDispatcher(core,NativeCustodyChannelHandler(custody),SeedSyncChannelHandler(SeedSyncKeyCore(syncKeys,syncStore,custody),custody,{0L}),WorkspaceAdmissionChannelHandler(admission))
    check(NativeLifecycleDispatcher.classificationComplete(NativeCustodyChannelHandler(custody).known,SeedSyncChannelHandler(SeedSyncKeyCore(syncKeys,syncStore,custody),custody,{0L}).known,WorkspaceAdmissionChannelHandler(admission).known))
    check(!NativeLifecycleDispatcher.classificationComplete(setOf("futureMethod"),emptySet(),emptySet()))
    fun err(r:ChannelReply,code:String){check(r is ChannelReply.Err&&r.code==code)}
    check(dispatcher.admission("discover",mapOf("lifecycleGeneration" to 0L)) is ChannelReply.Ok)
    err(dispatcher.custody("readCatalog",mapOf("owner" to "owner")),"INVALID_INPUT")
    err(dispatcher.custody("readCatalog",mapOf("owner" to "other","lifecycleGeneration" to 0)),"LIFECYCLE_STALE")
    err(dispatcher.custody("syncBatchOpen",mapOf("handleId" to "unknown","owner" to "owner","lifecycleGeneration" to 0)),"LIFECYCLE_STALE")
    err(dispatcher.custody("syncStatusApply",mapOf("owner" to "owner","lifecycleGeneration" to 0)),"LIFECYCLE_UNAVAILABLE")
    val outer=NativeOuterIntentFile(dir.parent.resolve("outer"))
    // Real create-only blob core, software test wrapper, no Android claim.
    val wrapDir=Files.createTempDirectory("dispatcher-wrap").toFile()
    val wrapper=object:KeyWrapper{
        override fun ensureKey(){}
        override fun wrap(p:ByteArray,a:ByteArray)=ByteArray(12)+p+ByteArray(16)
        override fun unwrap(b:ByteArray,a:ByteArray)=b.copyOfRange(12,44)
        override fun deleteKey(){}
    }
    val wraps=WrappingKeyCore(java.io.File(wrapDir,"store"),WkDirSync{}, {wrapper})
    val readyScope=admission.selectedScope("owner")
    val keyDispatcher=NativeWorkspaceKeyDispatcher(core,admission,wraps){true}
    val deniedKey=ByteArray(32){8}
    check(keyDispatcher.handle("wrappingKeyCreate",mapOf("namespace" to readyScope.namespace,"key" to deniedKey,"lifecycleGeneration" to 0)) is WkReply.Err)
    check(deniedKey.all{it==0.toByte()}) // ready + absent never recreated
    // A separate pending scope recovers exact blob after effect-before-ledger crash.
    val pd=object:AdmissionDocs{var text:String?=null;override fun read()=text;override fun write(t:String){text=t}}
    val pc=object:InstallIdStore{var id:String?=null;override fun read()=id;override fun createIfAbsent(c:String):Pair<String,Boolean>{val fresh=id==null;if(fresh)id=c;return id!! to fresh}}
    val pa=WorkspaceAdmissionCore(pd,pc,install(),custody::readOwnerState,{"/fake/$it.db"},{"C".repeat(22)})
    val ps=pa.admit("owner",0).scope
    val attempt=pa.reserveCreate("owner",ps.namespace)
    wraps.createIfAbsent(ps.namespace,ByteArray(32){9}).first.fill(0)
    val recovering=NativeWorkspaceKeyDispatcher(core,pa,wraps){error("existing blob cannot need fresh permission")}
    val reply=recovering.handle("wrappingKeyRead",mapOf("namespace" to ps.namespace,"lifecycleGeneration" to 0)) as WkReply.Ok
    check(((reply.value as Map<*,*>)["key"] as ByteArray).all{it==9.toByte()})
    check(pa.createPhase("owner",ps.namespace)==CreatePhase.KEY_COMPLETE)
    check(pa.confirm("owner",0)==ps)
    // Fresh initial create requires the explicit native absence adapter and
    // persists KEY_COMPLETE before key bytes can escape to Dart.
    val fd=object:AdmissionDocs{var text:String?=null;override fun read()=text;override fun write(t:String){text=t}}
    val fc=object:InstallIdStore{var id:String?=null;override fun read()=id;override fun createIfAbsent(c:String):Pair<String,Boolean>{val fresh=id==null;if(fresh)id=c;return id!! to fresh}}
    val fa=WorkspaceAdmissionCore(fd,fc,install(),custody::readOwnerState,{"/fresh/$it.db"},{"C".repeat(22)})
    val fs=fa.admit("owner",0).scope
    // Same namespace intentionally uses separate blob store (fresh install).
    val fw=WrappingKeyCore(java.io.File(wrapDir,"fresh"),WkDirSync{}, {wrapper})
    val noPermission=NativeWorkspaceKeyDispatcher(core,fa,fw)
    val freshCandidate=ByteArray(32){4}
    check(noPermission.handle("wrappingKeyCreate",mapOf("namespace" to fs.namespace,"key" to freshCandidate,"lifecycleGeneration" to 0)) is WkReply.Err)
    check(freshCandidate.all{it==0.toByte()}&&fa.createPhase("owner",fs.namespace)==CreatePhase.RESERVED)
    var absenceChecks=0
    val permitted=NativeWorkspaceKeyDispatcher(core,fa,fw){absenceChecks++;true}
    val c2=ByteArray(32){5}
    val freshReply=permitted.handle("wrappingKeyCreate",mapOf("namespace" to fs.namespace,"key" to c2,"lifecycleGeneration" to 0)) as WkReply.Ok
    check((freshReply.value as Map<*,*>)["created"]==true&&absenceChecks==1&&c2.all{it==0.toByte()})
    val returned=(freshReply.value as Map<*,*>)["key"] as ByteArray
    check(returned!==c2&&returned.all{it==5.toByte()}&&fw.read(fs.namespace)!!.contentEquals(returned))
    check(fa.createPhase("owner",fs.namespace)==CreatePhase.KEY_COMPLETE)
    java.io.File(wrapDir,"fresh/${fs.namespace}.key").delete()
    val c3=ByteArray(32){6}
    check(permitted.handle("wrappingKeyCreate",mapOf("namespace" to fs.namespace,"key" to c3,"lifecycleGeneration" to 0)) is WkReply.Err)
    check(absenceChecks==1&&c3.all{it==0.toByte()})
    val closure=NativeRetirementClosure(core,admission,outer,{"I".repeat(22) to 0L}) {}
    err(dispatcher.custody("futureMethod",mapOf("owner" to "owner","lifecycleGeneration" to 0)),"LIFECYCLE_UNAVAILABLE")
    val challenged=closure.begin()
    check(challenged.outer.oldEpoch==0L&&challenged.generation==1L)
    fun unavailable(f:()->Unit){try{f();error("cleanup accepted")}catch(_:RotationUnavailable){}}
    fun stale(f:()->Unit){try{f();error("stale accepted")}catch(_:RotationStale){}}
    unavailable{closure.withCleanup{error("effect before close")}}
    stale{closure.acknowledge(challenged.outer.id,1,"wrong")}
    stale{closure.acknowledge("0".repeat(64),1,challenged.nonce)}
    stale{closure.acknowledge(challenged.outer.id,0,challenged.nonce)}
    check(closure.begin()==challenged)
    val retireChannel=NativeRetirementChannel(closure,WorkspaceRetirementDriver(admission))
    val envelope=mapOf("intentId" to challenged.outer.id,"generation" to 1L,"nonce" to challenged.nonce)
    err(retireChannel.handle("resume",envelope),"LIFECYCLE_UNAVAILABLE")
    err(retireChannel.handle("closed",envelope+mapOf("path" to "/evil")),"INVALID_INPUT")
    closure.acknowledge(challenged.outer.id,1,challenged.nonce)
    var effects=0
    closure.withCleanup{effects++}
    check(effects==1)
    check(closure.begin().outer.id==challenged.outer.id)
    unavailable{closure.withCleanup{effects++}} // recapture resets old ack
    closure.acknowledge(challenged.outer.id,1,challenged.nonce)
    val owed=retireChannel.handle("resume",envelope) as ChannelReply.Ok
    check(owed.value==mapOf("localRetired" to false,"remoteConfirmed" to false))
    closure.detach()
    unavailable{closure.withCleanup{effects++}}
    val recreated=NativeRetirementClosure(NativeRotationCore(RotationWal(dir),keys),admission,outer,{error("must not recapture epoch")}) {}
    val recovered=recreated.begin()
    check(recovered.outer.id==challenged.outer.id&&recovered.outer==challenged.outer&&recovered.generation==challenged.generation&&recovered.nonce!=challenged.nonce)
    stale{recreated.acknowledge(challenged.outer.id,1,challenged.nonce)}
    unavailable{recreated.withCleanup{effects++}}
    recreated.acknowledge(recovered.outer.id,1,recovered.nonce)
    recreated.withCleanup{effects++}
    check(effects==2)
    // Admission capture is retried under persisted deny after callback/store failure.
    var attempts=0
    try{core.captureSelected<Unit>{_,_->attempts++;throw java.io.IOException("injected")}}catch(_:java.io.IOException){}
    check(core.generation()==1L)
    core.captureSelected{old,g->check(old.binding!!.owner=="owner"&&g==1L);attempts++}
    check(attempts==2)
    check(core.generation()==1L)
    fun denied(f:()->Unit){try{f();error("late callback accepted")}catch(_:RotationStale){}}
    denied{lane.discover()}
    denied{lane.confirm("owner",0,0)}
    denied{lane.provision("owner",0,"late",1,TotpCalculator.Algorithm.SHA1,6,30,ByteArray(20){1},0)}
    denied{lane.reconcile("owner",0,Snapshot(0,2,true,emptyMap()))}
    check(custody.readCatalog("owner").entries.size==1)
    val rejectedSeed=ByteArray(20){1}
    err(dispatcher.custody("provision",mapOf("owner" to "owner","lifecycleGeneration" to 0,"seed" to rejectedSeed)),"LIFECYCLE_STALE")
    check(rejectedSeed.all{it==0.toByte()})
    err(dispatcher.admission("discover",mapOf("lifecycleGeneration" to 0)),"LIFECYCLE_STALE")
    val restarted=NativeRotationCore(RotationWal(dir),keys)
    check(restarted.generation()==1L)
    denied{NativeLifecycleWorkspaceLane(restarted,custody,admission).admit("owner",0,0)}
    // Never-opened workspace still captures credential/epoch durably. No
    // custody-only completion is inferred from absence of an admission scope.
    val emptyDocs=object:AdmissionDocs{override fun read():String?=null;override fun write(t:String){error("unexpected admission write")}}
    val emptyCanary=object:InstallIdStore{override fun read():String?=null;override fun createIfAbsent(c:String)=error("unexpected canary")}
    val emptyAdmission=WorkspaceAdmissionCore(emptyDocs,emptyCanary,install(),custody::readOwnerState,{"/fake/$it.db"},{"C".repeat(22)})
    val bareDir=Files.createTempDirectory("custody-only")
    val bareCore=NativeRotationCore(RotationWal(bareDir.resolve("wal")),keys)
    val br=bareCore.prepare();val bk=bareCore.keyReady(br.id);bareCore.bindObserved(br.id,SessionBinding("owner","device",0,bk.fingerprint!!));bareCore.commit(br.id)
    val bareStore=NativeOuterIntentFile(bareDir.resolve("outer"))
    val bare=NativeRetirementClosure(bareCore,emptyAdmission,bareStore,{"I".repeat(22) to 7L}) {}
    val bc=bare.begin();check(bc.intent==null&&bc.outer.oldEpoch==7L&&bc.outer.workspaceId==null)
    val bareRestart=NativeRetirementClosure(NativeRotationCore(RotationWal(bareDir.resolve("wal")),keys),emptyAdmission,bareStore,{error("epoch recaptured")}) {}
    val bc2=bareRestart.begin();check(bc2.outer==bc.outer)
    bareRestart.acknowledge(bc2.outer.id,bc2.generation,bc2.nonce)
    stale{bareRestart.withCleanup{error("custody-only treated as workspace complete")}}
    Files.write(bareDir.resolve("outer/retirement"),byteArrayOf(1))
    unavailable{bareRestart.begin()}
    // Urgent durable deny does not wait for a stalled admitted effect. The
    // effect is allowed to finish its already-admitted mutation, but its result
    // is denied; exact capture after drain sees it, no deletion races it.
    val urgentDir=Files.createTempDirectory("urgent-deny")
    val urgentFence=NativeRetirementFence(urgentDir)
    val urgentCore=NativeRotationCore(RotationWal(urgentDir.resolve("wal")),keys,{urgentFence.allowed()},urgentFence::allowed)
    val ur=urgentCore.prepare();val uk=urgentCore.keyReady(ur.id);urgentCore.bindObserved(ur.id,SessionBinding("owner","device",0,uk.fingerprint!!));urgentCore.commit(ur.id)
    val entered=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
    var lateDenied=false
    val stuck=Thread{
        try{urgentCore.withCurrent("owner",0){entered.countDown();check(release.await(3,java.util.concurrent.TimeUnit.SECONDS));"late"}}
        catch(_:RotationEffectUnpublished){lateDenied=true}
    }
    stuck.start();check(entered.await(2,java.util.concurrent.TimeUnit.SECONDS))
    urgentFence.deny();check(!NativeRetirementFence(urgentDir).allowed())
    release.countDown();stuck.join(3000);check(lateDenied)
    try{urgentCore.prepare();error("new session after deny")}catch(_:RotationUnavailable){}
    urgentCore.captureSelected{old,g->check(old.id==ur.id&&g==1L)}
    urgentCore.capture(java.util.UUID.randomUUID().toString()) // extra native bump cannot lose old binding
    urgentCore.captureSelected{old,g->check(old.id==ur.id&&g==2L)}
    // Terminal receipt coordinator releases denial only after durable exact
    // completion. A new session then receives a distinct retirement identity.
    val doneDir=Files.createTempDirectory("terminal-signout")
    val doneFence=NativeRetirementFence(doneDir)
    val doneStore=NativeOuterIntentFile(doneDir.resolve("outer"))
    val doneCore=NativeRotationCore(RotationWal(doneDir.resolve("wal")),keys,{doneFence.allowed()&&doneStore.read()?.completed!=false},doneFence::allowed)
    val dr=doneCore.prepare();val dk=doneCore.keyReady(dr.id);doneCore.bindObserved(dr.id,SessionBinding("owner","device",0,dk.fingerprint!!));doneCore.commit(dr.id)
    check(doneCore.captureEligible)
    doneFence.deny()
    val di=doneCore.captureSelected{old,g->NativeOuterIntent(outerIntentId("owner","device",old.id,g,"I".repeat(22),0,null),"owner","device",old.id,g,"I".repeat(22),0,null).also{doneStore.write(it)}}
    try{doneFence.releaseAfterTerminal(di.id,doneStore);error("nonterminal denial released")}catch(_:RotationStale){}
    try{doneStore.complete(di.id);error("terminal marked without receipts")}catch(_:RotationUnavailable){}
    doneStore.recordLocal(di.id);doneStore.recordRemote(di.id)
    doneStore.complete(di.id) // models verified exact local+remote terminal receipts, not actual physical proof
    doneCore.markCaptureCompleted()
    doneFence.releaseAfterTerminal(di.id,doneStore)
    val nr=doneCore.prepare();val nk=doneCore.keyReady(nr.id);doneCore.bindObserved(nr.id,SessionBinding("owner","device-new",0,nk.fingerprint!!));doneCore.commit(nr.id)
    check(nr.id!=dr.id&&doneCore.captureEligible)
    doneFence.deny()
    doneCore.captureSelected{old,g->
        val ni=NativeOuterIntent(outerIntentId("owner","device-new",old.id,g,"I".repeat(22),1,null),"owner","device-new",old.id,g,"I".repeat(22),1,null)
        doneStore.write(ni);check(ni.id!=di.id&&doneStore.read()==ni)
    }
    // Joined terminal driver: remote may finish while local is unavailable;
    // only exact durable BOTH releases the fence and permits a later session.
    val td=Files.createTempDirectory("terminal-joined")
    val tf=NativeRetirementFence(td);val ts=NativeOuterIntentFile(td.resolve("outer"))
    val tc=NativeRotationCore(RotationWal(td.resolve("wal")),keys,{tf.allowed()&&ts.read()?.completed!=false},tf::allowed)
    val tr=tc.prepare();val tk=tc.keyReady(tr.id);tc.bindObserved(tr.id,SessionBinding("owner","device",0,tk.fingerprint!!));tc.commit(tr.id)
    val cl=NativeRetirementClosure(tc,emptyAdmission,ts,{"I".repeat(22) to 0L}){}
    tf.deny();val ch=cl.begin();cl.acknowledge(ch.outer.id,ch.generation,ch.nonce)
    var localReady=false;var remoteCalls=0;var localCalls=0
    val te=object:NativeTerminalEffects{
        override fun retireLocal(i:NativeOuterIntent):Boolean{check(i.id==ch.outer.id);localCalls++;return localReady}
        override fun logout204(i:NativeOuterIntent):Boolean{check(i.selectedRow==tr.id);remoteCalls++;return true}
    }
    val terminal=NativeTerminalRetirement(cl,ts,tc,tf,te)
    check(terminal.resume()==mapOf("localRetired" to false,"remoteConfirmed" to true))
    check(!tf.allowed()&&!ts.read()!!.completed)
    localReady=true
    check(terminal.resume()==mapOf("localRetired" to true,"remoteConfirmed" to true))
    check(tf.allowed()&&ts.read()!!.completed&&remoteCalls==1&&localCalls==2)
    check(terminal.resume()==mapOf("localRetired" to true,"remoteConfirmed" to true))
    check(tf.allowed()&&remoteCalls==1&&localCalls==2) // exact complete replay has no repeated effects
    cl.validate(ch.outer.id,ch.generation,ch.nonce) // latest persisted local receipt, not stale challenge status
    check(tc.prepare().id!=tr.id)
    // Death after admission terminal receipt but before outer local mark: exact
    // terminal lookup survives with no open retirement. Synthetic receipts only.
    val recoverDocs=object:AdmissionDocs{var t:String?=null;override fun read()=t;override fun write(x:String){t=x}}
    val recoverCanary=object:InstallIdStore{var t:String?=null;override fun read()=t;override fun createIfAbsent(x:String):Pair<String,Boolean>{val fresh=t==null;if(fresh)t=x;return t!! to fresh}}
    val recoverAdmission=WorkspaceAdmissionCore(recoverDocs,recoverCanary,install(),custody::readOwnerState,{"/fake/$it.db"},{"C".repeat(22)})
    recoverAdmission.admit("owner",0);recoverAdmission.confirm("owner",0)
    val ri=recoverAdmission.captureRetirement("owner")!!
    recoverAdmission.commitPreflight(ri.id,StagedPreflightReceipt(ri.id,ri.owner,ri.install,ri.oldEpoch,StagedPreflightVerdict.NONE_VERIFIED))
    recoverAdmission.recordCustodyPurge(ri.id,CustodyPurgeReceipt(ri.id,ri.owner,ri.oldEpoch,ri.oldEpoch+1))
    recoverAdmission.recordSyncKeyAbsent(ri.id,SyncKeyAbsentReceipt(ri.id,ri.owner,ri.install,ri.oldEpoch))
    recoverAdmission.recordWorkspaceKeyAbsent(ri.id,WorkspaceKeyAbsentReceipt(ri.id,ri.owner,ri.install,ri.oldScope.namespace))
    recoverAdmission.recordFilesCleaned(ri.id,FilesCleanedReceipt(ri.id,ri.oldScope.path))
    recoverAdmission.completeRetirement(ri.id)
    check(recoverAdmission.openRetirement("owner")==null)
    check(WorkspaceRetirementDriver(recoverAdmission).completed(ri.id)?.step==RetireStep.RETIRED)
    check(WorkspaceRetirementDriver(recoverAdmission).completed("wrong")==null)
    // Lifetime capacity never prunes a referenced terminal receipt.
    for(index in 1..31){
        val owner="capacity$index"
        recoverAdmission.admit(owner,0);recoverAdmission.confirm(owner,0)
        val x=recoverAdmission.captureRetirement(owner)!!
        recoverAdmission.commitPreflight(x.id,StagedPreflightReceipt(x.id,x.owner,x.install,x.oldEpoch,StagedPreflightVerdict.NONE_VERIFIED))
        recoverAdmission.recordCustodyPurge(x.id,CustodyPurgeReceipt(x.id,x.owner,x.oldEpoch,x.oldEpoch+1))
        recoverAdmission.recordSyncKeyAbsent(x.id,SyncKeyAbsentReceipt(x.id,x.owner,x.install,x.oldEpoch))
        recoverAdmission.recordWorkspaceKeyAbsent(x.id,WorkspaceKeyAbsentReceipt(x.id,x.owner,x.install,x.oldScope.namespace))
        recoverAdmission.recordFilesCleaned(x.id,FilesCleanedReceipt(x.id,x.oldScope.path))
        recoverAdmission.completeRetirement(x.id)
    }
    try{recoverAdmission.admit("overflow",0);error("capacity pruned old receipts")}
    catch(e:AdmissionFailure){check(e.error==AdmissionError.LEDGER_FULL)}
    check(recoverAdmission.completedRetirement(ri.id)?.step==RetireStep.RETIRED)
    // Native logout challenge is durable before submit and immutable on retry.
    val journalRoot=Files.createTempDirectory("logout-journal").resolve("outer")
    val journal=NativeOuterIntentFile(journalRoot)
    journal.write(ch.outer)
    val nonce="otpda_"+"A".repeat(55)
    journal.recordChallenge(ch.outer.id,nonce,123L)
    check(NativeOuterIntentFile(journalRoot).read()!!.logoutNonce==nonce&&NativeOuterIntentFile(journalRoot).read()!!.logoutExpiresAt==123L)
    journal.recordChallenge(ch.outer.id,nonce,123L)
    try{journal.recordChallenge(ch.outer.id,"otpda_"+"B".repeat(55),124L);error("challenge replaced")}catch(_:RotationStale){}
    // Actual dispatcher + actual sync handler: urgent deny after batch effect
    // withholds its handle AND disposes both unpublished handle registries.
    var gateCalls=0;var armed=false
    val bcBatch=NativeRotationCore(RotationWal(Files.createTempDirectory("batch-unpublished").resolve("wal")),keys,currentAllowed={if(armed){gateCalls++;gateCalls==1}else true})
    val bpBatch=bcBatch.prepare();val bkBatch=bcBatch.keyReady(bpBatch.id);bcBatch.bindObserved(bpBatch.id,SessionBinding("owner","device",0,bkBatch.fingerprint!!));bcBatch.commit(bpBatch.id)
    val bvBatch=object:SyncKeyVault{
        val m=mutableSetOf<String>()
        override fun containsAlias(a:String)=a in m
        override fun aliases()=m.toSet()
        override fun generate(a:String):ByteArray{m.add(a);return byteArrayOf(4)+ByteArray(64){1}}
        override fun sign(a:String,m:ByteArray)=ByteArray(64)
        override fun delete(a:String){m.remove(a)}
    }
    val bsBatch=object:SyncStateStore{val m=mutableMapOf<String,String>();override fun read(k:String)=m[k];override fun write(k:String,t:String){m[k]=t};override fun keys()=m.keys.toSet()}
    val bcoreBatch=SeedSyncKeyCore(bvBatch,bsBatch,custody);bcoreBatch.enroll("owner","I".repeat(22),0)
    val bhBatch=SeedSyncChannelHandler(bcoreBatch,custody,{0L})
    val bdBatch=NativeLifecycleDispatcher(bcBatch,NativeCustodyChannelHandler(custody),bhBatch,WorkspaceAdmissionChannelHandler(emptyAdmission))
    armed=true
    err(bdBatch.custody("syncBatchBegin",mapOf("owner" to "owner","deviceId" to "device","generation" to 0L,"epoch" to 0L,"entries" to listOf(mapOf("entryId" to "entry","seedVersion" to 1L,"algorithm" to "sha1","digits" to 6,"periodSeconds" to 30)),"lifecycleGeneration" to 0L)),"LIFECYCLE_OUTCOME_UNKNOWN")
    fun handles(o:Any)=o.javaClass.getDeclaredField("handles").apply{isAccessible=true}.get(o) as Map<*,*>
    check(gateCalls==2&&handles(bdBatch).isEmpty()&&handles(bhBatch).isEmpty())
    println("Persisted shared WAL capture fences actual custody provision/reconcile and admission confirm/admit PASS; JVM fake platform stores, no Android mount")
}
