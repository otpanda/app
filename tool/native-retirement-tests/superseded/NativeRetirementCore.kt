package app.otpanda

import java.io.*
import java.nio.file.*
import java.nio.channels.FileChannel
import java.nio.charset.CodingErrorAction
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets

// Isolated native Kotlin prerequisite, NOT wired to app/keystore/channel.
// All hosts must share THIS lane for binding, signing, capture and mutation.
// Native-authenticated bindings only. No caller/UI-supplied aliases are trusted.
data class CredentialBinding(val owner: String, val device: String, val alias: String)
data class DeviceRetirement(val owner: String, val device: String, val intent: String)
class RetirementDenied : SecurityException("Credential retired or unknown")
class RetirementConflict : SecurityException("Retirement conflict")
class RetirementUnavailable(cause: Throwable? = null) : IOException("Retirement ledger unavailable", cause)
class RetirementLedger {
    val bindings = mutableMapOf<String, CredentialBinding>()
    val retired = mutableMapOf<Pair<String,String>, DeviceRetirement>()
}
interface RetirementLane {
    // Cross-process exclusive lock for entire block, including sign/keystore effect.
    // Throws on unknown/corrupt state. Writes durable before returning.
    fun <T> transaction(block: (RetirementLedger) -> T): T
}

/** Persistent non-secret ledger, separate from workspace DB/key. Private no-backup
 * directory must be supplied by Android host. File lock inode MUST never be
 * replaced/deleted. Same-process monitor avoids OverlappingFileLockException;
 * separate processes use FileChannel.lock. Atomic move + file and dir fsync.
 * Device/permission/filesystem behavior remains an installed-test gate. */
class FileRetirementLane(private val dir: Path) : RetirementLane {
    companion object { private val monitors = java.util.concurrent.ConcurrentHashMap<String,Any>() }
    private val monitor = monitors.computeIfAbsent(dir.toAbsolutePath().normalize().toString()) { Any() }
    override fun <T> transaction(block: (RetirementLedger) -> T): T = synchronized(monitor) {
        try {
            if (Files.isSymbolicLink(dir)) throw RetirementUnavailable()
            if (!Files.exists(dir, LinkOption.NOFOLLOW_LINKS)) {
                Files.createDirectory(dir)
                FileChannel.open(dir.parent, StandardOpenOption.READ).use { it.force(true) }
            }
            if (!Files.isDirectory(dir, LinkOption.NOFOLLOW_LINKS)) throw RetirementUnavailable()
            val lockPath=dir.resolve("lane.lock")
            if(Files.isSymbolicLink(lockPath)) throw RetirementUnavailable()
            val priorLock=Files.exists(lockPath,LinkOption.NOFOLLOW_LINKS)
            FileChannel.open(lockPath, StandardOpenOption.CREATE, StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS).use { lock ->
                lock.lock().use {
                    val doc=dir.resolve("ledger.bin")
                    val temp=dir.resolve("ledger.new")
                    // Uncertain prior write is never fresh. Do not erase or repair implicitly.
                    if(Files.exists(temp,LinkOption.NOFOLLOW_LINKS)) throw RetirementUnavailable()
                    if(priorLock&&Files.notExists(doc,LinkOption.NOFOLLOW_LINKS))throw RetirementUnavailable()
                    val data=if(Files.notExists(doc,LinkOption.NOFOLLOW_LINKS)) RetirementLedger() else decode(doc)
                    val result=block(data)
                    val bytes=encode(data)
                    FileChannel.open(temp,StandardOpenOption.CREATE_NEW,StandardOpenOption.WRITE,LinkOption.NOFOLLOW_LINKS).use { out ->
                        val buffer=ByteBuffer.wrap(bytes);while(buffer.hasRemaining())out.write(buffer);out.force(true)
                    }
                    Files.move(temp,doc,StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING)
                    FileChannel.open(dir,StandardOpenOption.READ).use { it.force(true) }
                    result
                }
            }
        } catch(e: RetirementDenied) { throw e } catch(e: RetirementConflict) { throw e }
          catch(e: RetirementUnavailable) { throw e } catch(e: Exception) { throw RetirementUnavailable(e) }
    }
    private fun encode(d: RetirementLedger): ByteArray {
        require(d.bindings.size<=128&&d.retired.size<=128)
        val bytes=ByteArrayOutputStream()
        DataOutputStream(bytes).use { o ->
            o.writeUTF("otpanda-retirement-v1");o.writeInt(d.bindings.size)
            for(b in d.bindings.values){o.writeUTF(b.owner);o.writeUTF(b.device);o.writeUTF(b.alias)}
            o.writeInt(d.retired.size)
            for(r in d.retired.values){o.writeUTF(r.owner);o.writeUTF(r.device);o.writeUTF(r.intent)}
        }
        return bytes.toByteArray()
    }
    private fun decode(path: Path): RetirementLedger {
        if(!Files.isRegularFile(path,LinkOption.NOFOLLOW_LINKS)||Files.size(path)>262144)throw RetirementUnavailable()
        val d=RetirementLedger()
        DataInputStream(Files.newInputStream(path,LinkOption.NOFOLLOW_LINKS)).use { i ->
            require(i.readUTF()=="otpanda-retirement-v1")
            val n=i.readInt();require(n in 0..128)
            repeat(n){val b=CredentialBinding(i.readUTF(),i.readUTF(),i.readUTF());require(b.owner.isNotEmpty()&&b.device.isNotEmpty()&&b.alias.isNotEmpty());require(d.bindings.put(b.alias,b)==null)}
            val m=i.readInt();require(m in 0..128)
            repeat(m){val r=DeviceRetirement(i.readUTF(),i.readUTF(),i.readUTF());require(r.intent.isNotEmpty());require(d.retired.put(r.owner to r.device,r)==null);require(d.bindings.values.any { it.owner==r.owner&&it.device==r.device })}
            require(i.read()==-1)
        }
        return d
    }
}

class NativeRetirementCore(private val lane: RetirementLane, private val signer: (String,ByteArray)->ByteArray) {
    fun retire(r: DeviceRetirement) = lane.transaction { d ->
        if(d.bindings.values.none { it.owner==r.owner&&it.device==r.device }) throw RetirementDenied()
        val key=r.owner to r.device
        val prior=d.retired[key]
        if(prior!=null&&prior!=r)throw RetirementConflict()
        d.retired[key]=r // insert-if-absent-or-identical under process-shared file lock
    }
    // Native-authenticated sign-in completion calls this. New device identity may
    // use only fresh alias; retired identity cannot acquire future aliases.
    fun bind(b: CredentialBinding) = lane.transaction { d ->
        if(d.retired.containsKey(b.owner to b.device))throw RetirementDenied()
        val old=d.bindings[b.alias]
        if(old!=null&&old!=b)throw RetirementDenied()
        d.bindings[b.alias]=b
    }
    // Mutation and checks execute in one native lane, not a check-then-call API.
    // Caller must enumerate ALL touched identities and aliases; host integration
    // must remove old generic mutation endpoints. That coverage is not present.
    fun <T> mutate(devices: Set<Pair<String,String>>, aliases: Set<String>, effect: ()->T): T = lane.transaction { d ->
        if(devices.any { d.retired.containsKey(it) }||aliases.any { a -> d.bindings[a]?.let { d.retired.containsKey(it.owner to it.device) }?:false })throw RetirementDenied()
        effect()
    }
    fun sign(alias: String, supplied: ByteArray): ByteArray = lane.transaction { d ->
        val b=d.bindings[alias]?:throw RetirementDenied()
        val message=supplied.copyOf()
        if(d.retired.containsKey(b.owner to b.device)&&!logoutFor(message,b.device))throw RetirementDenied()
        signer(alias,message) // lock covers signature creation AND return to this lane
    }
    private fun logoutFor(bytes:ByteArray,device:String):Boolean=NativeLogoutMessage.valid(bytes,device)
}
