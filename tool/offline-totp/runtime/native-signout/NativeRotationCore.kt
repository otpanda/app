package app.otpanda

import java.io.*
import java.nio.channels.FileChannel
import java.nio.file.*
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock

// Isolated implementation; not registered. Contains no credentials. A single
// append record is written+fsynced BEFORE the next Keystore effect is allowed.
// Only provably incomplete final append is recovered; complete corrupt records quarantine.
enum class RotationPhase { PREPARED, KEY_READY, REMOTE_BOUND, COMMITTED, ADOPTED, CAPTURED, ABANDONED }
data class SessionBinding(val owner:String,val device:String,val generation:Long,val publicKeySha256:String)
data class RotationRow(val id:String,val alias:String,val lifecycle:Long,val phase:RotationPhase,val fingerprint:String?=null,val binding:SessionBinding?=null)
class RotationUnavailable(cause:Throwable?=null):IOException("Rotation unavailable",cause)
class RotationEffectUnpublished:SecurityException("Effect may have completed; result withheld")
class RotationStale:SecurityException("Rotation lifecycle changed")
private class RotationEffectFailure(val original:Exception):RuntimeException(original)

interface RotationKeys {
    // Actual native Keystore only. Existing alias is never overwritten.
    fun publicPointOrAbsent(alias:String):ByteArray?
    fun generateIfAbsent(alias:String):ByteArray
}

/** Append-only hash integrity chain, NOT rollback protection.
 * Digest detects torn/corrupt records, does not authenticate against app-file
 * replacement. dir must be private noBackup; only incomplete-final-record recovery allowed.
 * Normal reads do not append. Tail recovery may truncate+fsync. Bound blocks rotations BEFORE keygen,
 * never reads of existing committed state. Device test durability still owed. */
class RotationWal(private val dir:Path,private val waitMs:Long=1000,private val normalLimit:Long=4_000_000,private val captureLimit:Long=4_190_000) {
    init {require(normalLimit>0&&captureLimit-normalLimit>=8192&&captureLimit<=4_190_000)}
    companion object {private val locks=java.util.concurrent.ConcurrentHashMap<String,ReentrantLock>()}
    private val lock=locks.computeIfAbsent(dir.toAbsolutePath().normalize().toString()){ReentrantLock()}
    private val target get()=dir.resolve("rotation.wal")
    private fun digest(b:ByteArray)=MessageDigest.getInstance("SHA-256").digest(b)
    fun <T> locked(action:(List<RotationRow>,(RotationRow)->Unit)->T):T {
        if(lock.isHeldByCurrentThread)throw RotationUnavailable() // lock order is non-reentrant across all effects
        if(!lock.tryLock(waitMs,TimeUnit.MILLISECONDS))throw RotationUnavailable()
        try {
            if(Files.isSymbolicLink(dir))throw RotationUnavailable()
            if(Files.notExists(dir,LinkOption.NOFOLLOW_LINKS)) {
                // Publish a complete empty WAL directory, not mkdir then create:
                // death before rename leaves only an unused staging directory.
                // An existing missing WAL is NEVER repaired from inference.
                val staging=Files.createTempDirectory(dir.parent,".rotation-init-")
                try {
                    val initial=staging.resolve("rotation.wal")
                    Files.createFile(initial)
                    FileChannel.open(initial,StandardOpenOption.WRITE).use{it.force(true)}
                    FileChannel.open(staging,StandardOpenOption.READ).use{it.force(true)}
                    try { Files.move(staging,dir) } catch(e:FileAlreadyExistsException) { /* another process initialized; validate below */ }
                    FileChannel.open(dir.parent,StandardOpenOption.READ).use{it.force(true)}
                } finally { if(Files.exists(staging)){Files.deleteIfExists(staging.resolve("rotation.wal"));Files.deleteIfExists(staging)} }

            }
            if(!Files.isDirectory(dir,LinkOption.NOFOLLOW_LINKS)||!Files.isRegularFile(target,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
            return FileChannel.open(target,StandardOpenOption.READ,StandardOpenOption.WRITE,LinkOption.NOFOLLOW_LINKS).use { f ->
                val deadline=System.nanoTime()+TimeUnit.MILLISECONDS.toNanos(waitMs)
                var held:java.nio.channels.FileLock?=null
                while(held==null){held=f.tryLock();if(held==null){if(System.nanoTime()>deadline)throw RotationUnavailable();Thread.sleep(5)}}
                held.use {
                    val rows=mutableListOf<RotationRow>();val latest=mutableMapOf<String,RotationRow>();var generation=0L;var prior=ByteArray(32)
                    if(f.size()>4_194_304)throw RotationUnavailable()
                    // Never open/close a second descriptor on the locked inode:
                    // POSIX close can release this process's advisory file lock.
                    val snapshot=java.nio.ByteBuffer.allocate(f.size().toInt())
                    f.position(0);while(snapshot.hasRemaining()){if(f.read(snapshot)<0)throw RotationUnavailable()}
                    val input=DataInputStream(ByteArrayInputStream(snapshot.array()))
                    var validSize=0L
                    while(input.available()>0){
                        // Every effect requires completed+fsynced intent append.
                        // Only incomplete final record is pre-effect. Bad length
                        // or complete-record hash corruption stays fatal.
                        if(input.available()<4){f.truncate(validSize);f.force(true);break}
                        val n=input.readInt();require(n in 1..8192)
                        if(input.available()<n+32){f.truncate(validSize);f.force(true);break}
                        val bytes=ByteArray(n);input.readFully(bytes);val hash=ByteArray(32);input.readFully(hash)
                        require(digest(prior+bytes).contentEquals(hash));prior=hash
                        val row=decode(bytes);validateAppend(rows.isEmpty(),latest[row.id],generation,row);rows.add(row);latest[row.id]=row;if(row.phase==RotationPhase.CAPTURED)generation=row.lifecycle;validSize+=4+n+32
                    }
                    try { action(rows){row ->
                        val bytes=encode(row);decode(bytes);validateAppend(rows.isEmpty(),latest[row.id],generation,row)
                        if(f.size()+4+bytes.size+32>(if(row.phase==RotationPhase.CAPTURED)captureLimit else normalLimit))throw RotationUnavailable()
                        val hash=digest(prior+bytes)
                        val out=ByteArrayOutputStream();DataOutputStream(out).use{it.writeInt(bytes.size);it.write(bytes);it.write(hash)}
                        f.position(f.size());val b=java.nio.ByteBuffer.wrap(out.toByteArray());while(b.hasRemaining())f.write(b);f.force(true)
                        prior=hash;rows.add(row);latest[row.id]=row;if(row.phase==RotationPhase.CAPTURED)generation=row.lifecycle
                    } }catch(e:RotationUnavailable){throw e}catch(e:Exception){throw RotationEffectFailure(e)}
                }
            }
        } catch(e:RotationEffectFailure){throw e.original}catch(e:RotationStale){throw e}catch(e:RotationUnavailable){throw e}catch(e:Exception){throw RotationUnavailable(e)}finally{lock.unlock()}
    }
    // Separate per-alias OS lock: slow Keystore work cannot hold capture's
    // WAL lock. File is never unlinked, so waiters cannot lock another inode.
    internal fun <T> keyLocked(id:String,effect:()->T):T {
        require(id.matches(Regex("[a-f0-9-]{36}")))
        val path=dir.resolve("key-$id.lock")
        val local=locks.computeIfAbsent(path.toAbsolutePath().normalize().toString()){ReentrantLock()}
        if(local.isHeldByCurrentThread||!local.tryLock(waitMs,TimeUnit.MILLISECONDS))throw RotationUnavailable()
        try {
            return FileChannel.open(path,StandardOpenOption.CREATE,StandardOpenOption.READ,StandardOpenOption.WRITE,LinkOption.NOFOLLOW_LINKS).use{channel->
                val deadline=System.nanoTime()+TimeUnit.MILLISECONDS.toNanos(waitMs)
                var held:java.nio.channels.FileLock?=null
                while(held==null){held=channel.tryLock();if(held==null){if(System.nanoTime()>deadline)throw RotationUnavailable();Thread.sleep(5)}}
                held.use{effect()}
            }
        }finally{local.unlock()}
    }
    private fun validateAppend(empty:Boolean,old:RotationRow?,generation:Long,r:RotationRow) {
        if(r.phase==RotationPhase.CAPTURED){require(old==null&&r.lifecycle==generation+1);return}
        require(r.lifecycle==generation)
        if(old==null){
            if(r.phase==RotationPhase.ADOPTED){require(empty);return}
            require(r.phase==RotationPhase.PREPARED);return
        }
        require(old.alias==r.alias&&old.lifecycle==r.lifecycle)
        require(when(old.phase){
            RotationPhase.PREPARED -> r.phase in setOf(RotationPhase.KEY_READY,RotationPhase.ABANDONED)
            RotationPhase.KEY_READY -> r.phase in setOf(RotationPhase.REMOTE_BOUND,RotationPhase.ABANDONED)
            RotationPhase.REMOTE_BOUND -> r.phase==RotationPhase.COMMITTED
            else -> false
        })
        if(old.fingerprint!=null)require(old.fingerprint==r.fingerprint)
        if(old.binding!=null)require(old.binding==r.binding)
    }
    private fun encode(r:RotationRow):ByteArray {val out=ByteArrayOutputStream();DataOutputStream(out).use{d->
        d.writeUTF("otpanda-rotation-v1");d.writeUTF(r.id);d.writeUTF(r.alias);d.writeLong(r.lifecycle);d.writeUTF(r.phase.name);d.writeUTF(r.fingerprint?:"");d.writeBoolean(r.binding!=null)
        r.binding?.let{d.writeUTF(it.owner);d.writeUTF(it.device);d.writeLong(it.generation);d.writeUTF(it.publicKeySha256)}
    };return out.toByteArray()}
    private fun decode(bytes:ByteArray):RotationRow=DataInputStream(ByteArrayInputStream(bytes)).use{d->
        require(d.readUTF()=="otpanda-rotation-v1");val id=d.readUTF();val alias=d.readUTF();val epoch=d.readLong();val phase=RotationPhase.valueOf(d.readUTF());val fp=d.readUTF().ifEmpty{null}
        val binding=if(d.readBoolean())SessionBinding(d.readUTF(),d.readUTF(),d.readLong(),d.readUTF())else null
        require(id.matches(Regex("[a-f0-9-]{36}"))&&
            (if(phase==RotationPhase.ADOPTED)alias in setOf("otpanda_renewal_a","otpanda_renewal_b")else alias=="otpanda-session-$id")&&epoch>=0&&d.read()==-1)
        require(fp==null||Regex("[a-f0-9]{64}").matches(fp));require(phase in setOf(RotationPhase.PREPARED,RotationPhase.CAPTURED,RotationPhase.ABANDONED)||fp!=null)
        require((phase in setOf(RotationPhase.REMOTE_BOUND,RotationPhase.COMMITTED,RotationPhase.ADOPTED))==(binding!=null))
        RotationRow(id,alias,epoch,phase,fp,binding)
    }
}

/** Owns persisted capture generation and typed key operations. The same WAL
 * lock must wrap custody/admission commits via withCurrent. MainActivity does
 * not register this source. No stale callback may bypass this lane. */
class NativeRotationCore(private val wal:RotationWal,private val keys:RotationKeys,private val sessionStartAllowed:()->Boolean={true},private val currentAllowed:()->Boolean={true}) {
    @Volatile internal var captureEligible=false
        private set
    internal fun refreshCaptureEligibility(){
        captureEligible=wal.locked{rows,_->rows.any{it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}}
    }
    internal fun hasSelectedOrPending():Boolean=wal.locked{rows,_->
        val gen=generation(rows)
        rows.any{it.lifecycle==gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED,RotationPhase.PREPARED,RotationPhase.KEY_READY,RotationPhase.REMOTE_BOUND)}
    }
    internal fun markCaptureCompleted(){captureEligible=false}
    private fun generation(rows:List<RotationRow>)=rows.lastOrNull{it.phase==RotationPhase.CAPTURED}?.lifecycle?:0L
    fun generation():Long=wal.locked{rows,_->generation(rows)}
    // Channel entry uses native canonical scope identity, never a caller ID.
    // Repeated capture with no intervening new operation is the SAME capture;
    // reserved WAL space therefore covers one final capture after rotation cap.
    fun captureCurrent():Long=wal.locked{rows,append->
        val gen=generation(rows)
        val live=rows.filter{it.lifecycle==gen&&it.phase!=RotationPhase.CAPTURED}
        if(live.isEmpty()&&rows.any{it.phase==RotationPhase.CAPTURED})return@locked gen
        val id=UUID.nameUUIDFromBytes(("otpanda.capture.v1/$gen/"+live.joinToString("/"){it.id}).toByteArray(Charsets.UTF_8)).toString()
        val r=RotationRow(id,"otpanda-session-$id",gen+1,RotationPhase.CAPTURED)
        append(r);gen+1
    }
    /** Native retirement entry. Deny is fsynced before the effect; retry after
     * an effect failure recovers the old selected row from the captured epoch.
     * No selection supplied by Dart. Callback runs under the same WAL lock. */
    internal fun <T> captureSelected(effect:(RotationRow,Long)->T):T=wal.locked{rows,append->
        var gen=generation(rows)
        val selected=rows.lastOrNull{it.lifecycle==gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}
        if(selected==null&&rows.any{it.lifecycle==gen&&it.phase!=RotationPhase.CAPTURED})throw RotationStale()
        val old=selected?:rows.lastOrNull{it.lifecycle<gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}?:throw RotationStale()
        if(selected!=null){
            val id=UUID.nameUUIDFromBytes(("otpanda.retire.capture.v1/"+old.id+"/"+gen).toByteArray(Charsets.UTF_8)).toString()
            append(RotationRow(id,"otpanda-session-$id",gen+1,RotationPhase.CAPTURED));gen++
        }
        effect(old,gen)
    }
    /** Read-only: for a CAPTURED row [intentId], the selected session row of the lifecycle it denied (the last committed or adopted row before the capture), or null. Used to prove a
     * pinned logout intent still names that exact old credential row. Never selects the current or any newer session. */
    internal fun oldRowOfCapture(intentId:String):Pair<RotationRow,Long>?=wal.locked{rows,_->
        val cap=rows.lastOrNull{it.id==intentId&&it.phase==RotationPhase.CAPTURED}?:return@locked null
        val old=rows.lastOrNull{it.lifecycle<cap.lifecycle&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}?:return@locked null
        old to cap.lifecycle
    }
    /** Like [captureSelected], but [guard] runs on the old row UNDER THE SAME LOCK BEFORE the CAPTURED append, so a refused guard captures nothing (captureSelected appends first, so a
     * failing check inside its effect would already have denied the real session). [guard] and [effect] must not call back into this core. */
    internal fun <T> captureSelectedGuarded(guard:(RotationRow)->Unit,effect:(RotationRow,Long)->T):T=wal.locked{rows,append->
        var gen=generation(rows)
        val selected=rows.lastOrNull{it.lifecycle==gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}
        if(selected==null&&rows.any{it.lifecycle==gen&&it.phase!=RotationPhase.CAPTURED})throw RotationStale()
        val old=selected?:rows.lastOrNull{it.lifecycle<gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}?:throw RotationStale()
        guard(old)
        if(selected!=null){
            val id=UUID.nameUUIDFromBytes(("otpanda.retire.capture.v1/"+old.id+"/"+gen).toByteArray(Charsets.UTF_8)).toString()
            append(RotationRow(id,"otpanda-session-$id",gen+1,RotationPhase.CAPTURED));gen++
        }
        effect(old,gen)
    }
    internal fun <T> withCaptured(owner:String,gen:Long,effect:()->T):T=wal.locked{rows,_->
        if(generation(rows)!=gen||rows.any{it.lifecycle==gen&&it.phase!=RotationPhase.CAPTURED})throw RotationStale()
        val old=rows.lastOrNull{it.lifecycle<gen&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}?:throw RotationStale()
        if(old.binding?.owner!=owner)throw RotationStale()
        effect()
    }
    internal fun capture(intentId:String):Long=wal.locked{rows,append->
        require(Regex("[a-f0-9-]{36}").matches(intentId))
        require(rows.none{it.id==intentId&&it.phase!=RotationPhase.CAPTURED})
        rows.firstOrNull{it.phase==RotationPhase.CAPTURED&&it.id==intentId}?.let{return@locked it.lifecycle}
        val next=generation(rows)+1
        val r=RotationRow(intentId,"otpanda-session-$intentId",next,RotationPhase.CAPTURED)
        append(r);next // fsynced deny of every old-lifecycle operation, bound or not
    }
    internal fun <T> withSelectedBinding(effect:(RotationRow)->T):T=wal.locked{rows,_->
        if(!currentAllowed())throw RotationStale()
        val gen=generation(rows)
        val selected=rows.lastOrNull{it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)&&it.lifecycle==gen}?:throw RotationStale()
        if(selected.binding==null)throw RotationStale()
        effect(selected).also{if(!currentAllowed())throw RotationStale()}
    }
    fun <T> withSelected(effect:(String,Long)->T):T=wal.locked{rows,_->
        if(!currentAllowed())throw RotationStale()
        val gen=generation(rows)
        val selected=rows.lastOrNull{it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)&&it.lifecycle==gen}?:throw RotationStale()
        captureEligible=true
        effect(selected.binding?.owner?:throw RotationStale(),gen).also{if(!currentAllowed())throw RotationEffectUnpublished()}
    }
    fun <T> withCurrent(owner:String,expectedGeneration:Long,effect:()->T):T=wal.locked{rows,_->
        if(!currentAllowed())throw RotationStale()
        if(generation(rows)!=expectedGeneration)throw RotationStale()
        val active=rows.lastOrNull{it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)&&it.lifecycle==expectedGeneration}
        if(active?.binding?.owner!=owner)throw RotationStale()
        effect().also{if(!currentAllowed())throw RotationEffectUnpublished()} // in-flight effect may commit, never publish after deny
    }

    // Only the fixed-origin native bootstrap calls this, after validating the
    // actual existing key point and native device pointer. No Dart binding DTO.
    // Empty WAL only: a captured or rotated installation cannot re-adopt legacy.
    internal fun requireLegacyBootstrapAllowed()=wal.locked{rows,_->
        if(!sessionStartAllowed()||!currentAllowed()||rows.isNotEmpty())throw RotationStale()
    }
    internal fun adoptVerifiedLegacy(alias:String,point:ByteArray,binding:SessionBinding):RotationRow=wal.locked{rows,append->
        if(!sessionStartAllowed()||!currentAllowed())throw RotationStale()
        require(alias in setOf("otpanda_renewal_a","otpanda_renewal_b"))
        require(point.size==65&&point[0]==4.toByte())
        val fp=MessageDigest.getInstance("SHA-256").digest(point).joinToString(""){"%02x".format(it)}
        require(fp==binding.publicKeySha256&&binding.owner.isNotBlank()&&binding.device.isNotBlank()&&binding.generation>=0)
        val id=UUID.nameUUIDFromBytes(("otpanda.legacy.v1/$alias/$fp").toByteArray(Charsets.UTF_8)).toString()
        rows.singleOrNull()?.takeIf{it.phase==RotationPhase.ADOPTED&&it.id==id&&it.binding==binding}?.let{return@locked it}
        if(rows.isNotEmpty())throw RotationStale()
        val r=RotationRow(id,alias,0,RotationPhase.ADOPTED,fp,binding);append(r);captureEligible=true;r
    }
    private fun latest(rows:List<RotationRow>,id:String)=rows.lastOrNull{it.id==id}?:throw RotationUnavailable()
    private fun current(r:RotationRow,rows:List<RotationRow>){if(generation(rows)!=r.lifecycle)throw RotationStale()}
    internal fun active():RotationRow?=wal.locked{rows,_->
        if(!currentAllowed())throw RotationStale()
        rows.lastOrNull{it.lifecycle==generation(rows)&&it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)}
    }
    internal fun row(id:String):RotationRow=wal.locked{rows,_->latest(rows,id)}
    fun pending():RotationRow?=wal.locked{rows,_->
        rows.groupBy{it.id}.values.map{it.last()}.singleOrNull{it.lifecycle==generation(rows)&&it.phase in setOf(RotationPhase.PREPARED,RotationPhase.KEY_READY,RotationPhase.REMOTE_BOUND)}
    }
    fun prepare():RotationRow=wal.locked{rows,append->
        if(!sessionStartAllowed())throw RotationUnavailable()
        val gen=generation(rows)
        val latest=rows.groupBy{it.id}.values.map{it.last()}
        if(latest.any{it.lifecycle==gen&&it.phase in setOf(RotationPhase.PREPARED,RotationPhase.KEY_READY,RotationPhase.REMOTE_BOUND)})throw RotationUnavailable()

        val id=UUID.randomUUID().toString();val r=RotationRow(id,"otpanda-session-$id",generation(rows),RotationPhase.PREPARED);append(r);r
    }
    fun keyReady(id:String):RotationRow {
        val initial=wal.locked{rows,_->if(!currentAllowed())throw RotationStale();latest(rows,id).also{current(it,rows)}}
        if(initial.phase!=RotationPhase.PREPARED)return initial
        return wal.keyLocked(id) {
            val reserved=wal.locked{rows,_->latest(rows,id).also{current(it,rows)}}
            if(reserved.phase!=RotationPhase.PREPARED)return@keyLocked reserved
            // PREPARED was fsynced before the key operation. A blocked Keystore
            // cannot hold the lifecycle WAL lock or delay capture. A late key
            // remains unselected and denied after capture; never delete blindly.
            val point=keys.publicPointOrAbsent(reserved.alias)?:keys.generateIfAbsent(reserved.alias)
            require(point.size==65&&point[0]==4.toByte())
            val fp=MessageDigest.getInstance("SHA-256").digest(point).joinToString(""){"%02x".format(it)}
            wal.locked{rows,append->
                if(!currentAllowed())throw RotationStale()
                val r=latest(rows,id);current(r,rows)
                if(r.phase!=RotationPhase.PREPARED){require(r.fingerprint==fp);return@locked r}
                val next=r.copy(phase=RotationPhase.KEY_READY,fingerprint=fp);append(next);next
            }
        }
    }
    // Called ONLY with response obtained by fixed-origin native HTTPS binding
    // reader. Not exposed as a Dart method taking arbitrary SessionBinding.
    internal fun bindObserved(id:String,b:SessionBinding):RotationRow=wal.locked{rows,append->
        if(!sessionStartAllowed()||!currentAllowed())throw RotationStale()
        val r=latest(rows,id);current(r,rows);if(r.phase!=RotationPhase.KEY_READY)throw RotationUnavailable()
        require(b.owner.isNotBlank()&&b.device.isNotBlank()&&b.generation>=0&&b.publicKeySha256==r.fingerprint)
        val next=r.copy(phase=RotationPhase.REMOTE_BOUND,binding=b);append(next);next
    }
    fun commit(id:String):RotationRow=wal.locked{rows,append->
        if(!sessionStartAllowed())throw RotationUnavailable()
        val r=latest(rows,id);current(r,rows);if(r.phase==RotationPhase.COMMITTED)return@locked r
        if(r.phase!=RotationPhase.REMOTE_BOUND)throw RotationUnavailable()
        val next=r.copy(phase=RotationPhase.COMMITTED);append(next);captureEligible=true;next // durable pointer, no key deletion
    }
    // A superseded committed operation is never renewal-capable: active is
    // derived from the last COMMITTED append, so selection and supersession
    // denial share one durable record. Unbound/stale lifecycle aliases deny ALL.
    fun sign(id:String,message:ByteArray,signer:(String,ByteArray)->ByteArray):ByteArray {
        val snap=message.copyOf()
        fun allowed(r:RotationRow,rows:List<RotationRow>) {
            if(!currentAllowed()&&!NativeLogoutMessage.valid(snap,r.binding?.device?:""))throw RotationStale()
            if(r.phase !in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)||r.binding==null)throw RotationStale()
            val active=rows.lastOrNull{it.phase in setOf(RotationPhase.COMMITTED,RotationPhase.ADOPTED)&&it.lifecycle==generation(rows)}
            if(!NativeLogoutMessage.valid(snap,r.binding.device)&&!NativeLogoutMessage.validRenew(snap,r.binding.device))throw RotationStale()
            val retired=r.lifecycle!=generation(rows)||active?.id!=id
            if(retired&&!NativeLogoutMessage.valid(snap,r.binding.device))throw RotationStale()
        }
        val before=wal.locked{rows,_->latest(rows,id).also{allowed(it,rows)}}
        val result=signer(before.alias,snap) // worker; native lock NOT held over stalled keystore
        wal.locked{rows,_->val after=latest(rows,id);if(after!=before)throw RotationStale();allowed(after,rows)}
        return result
    }
    fun abandon(id:String):RotationRow=wal.locked{rows,append->
        val r=latest(rows,id);current(r,rows)
        if(r.phase in setOf(RotationPhase.REMOTE_BOUND,RotationPhase.COMMITTED,RotationPhase.ADOPTED,RotationPhase.CAPTURED))throw RotationUnavailable()
        val n=r.copy(phase=RotationPhase.ABANDONED,binding=null);append(n);n
    }
}
