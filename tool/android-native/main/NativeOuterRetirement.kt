package app.otpanda

import java.io.*
import java.nio.channels.FileChannel
import java.nio.file.*
import java.security.MessageDigest

/** Secret-free exact capture, including owners who never opened a DB. The
 * installation and epoch are captured once, never substituted on replay. */
internal data class NativeOuterIntent(
    val id:String,val owner:String,val device:String,val selectedRow:String,
    val generation:Long,val install:String,val oldEpoch:Long,val workspaceId:String?,val completed:Boolean=false,val localRetired:Boolean=false,val remoteConfirmed:Boolean=false,val logoutNonce:String?=null,val logoutExpiresAt:Long?=null,
)
internal interface NativeOuterIntents {
    fun read():NativeOuterIntent?
    fun write(intent:NativeOuterIntent)
    fun complete(id:String)
    fun recordLocal(id:String)
    fun recordChallenge(id:String,nonce:String,expiresAt:Long)
    fun recordRemote(id:String)
}

/** One pending outer intent, replaceable only after exact terminal completion.
 * Completion must be called by the native receipt coordinator, never Dart.
 * Shared WAL lane supplies process + OS serialization for every access. */
internal class NativeOuterIntentFile(private val root:Path):NativeOuterIntents {
    private val file get()=root.resolve("retirement")
    override fun read():NativeOuterIntent? {
        val bytes=try{
            if(Files.notExists(root,LinkOption.NOFOLLOW_LINKS))return null
            if(Files.isSymbolicLink(root)||!Files.isDirectory(root,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
            if(!Files.isRegularFile(file,LinkOption.NOFOLLOW_LINKS)){
                if(Files.notExists(file,LinkOption.NOFOLLOW_LINKS))return null
                throw RotationUnavailable()
            }
            Files.newInputStream(file,LinkOption.NOFOLLOW_LINKS).use{input->
                val b=ByteArray(8193);var n=0
                while(n<b.size){val k=input.read(b,n,b.size-n);if(k<0)break;n+=k}
                if(n>8192)throw RotationUnavailable()
                b.copyOf(n)
            }
        }catch(_:NoSuchFileException){return null}
        try{return DataInputStream(ByteArrayInputStream(bytes)).use{d->
            require(d.readUTF()=="otpanda.outer-retire.v3")
            val i=NativeOuterIntent(d.readUTF(),d.readUTF(),d.readUTF(),d.readUTF(),d.readLong(),d.readUTF(),d.readLong(),d.readUTF().ifEmpty{null},d.readBoolean(),d.readBoolean(),d.readBoolean(),d.readUTF().ifEmpty{null},d.readLong().takeUnless{it<0})
            require(d.read()==-1);validate(i);i
        }}catch(e:Exception){throw RotationUnavailable(e)}
    }
    override fun write(intent:NativeOuterIntent){
        validate(intent)
        read()?.let{
            if(it==intent)return
            if(!it.completed||intent.generation<=it.generation||intent.completed)throw RotationStale()
        }
        publish(intent)
    }
    override fun complete(id:String){
        val old=read()?:throw RotationUnavailable()
        if(old.id!=id)throw RotationStale()
        if(!old.localRetired||!old.remoteConfirmed)throw RotationUnavailable()
        if(!old.completed)publish(old.copy(completed=true))
    }
    override fun recordLocal(id:String){
        val old=read()?:throw RotationUnavailable();if(old.id!=id)throw RotationStale()
        if(!old.localRetired)publish(old.copy(localRetired=true))
    }
    override fun recordChallenge(id:String,nonce:String,expiresAt:Long){
        val old=read()?:throw RotationUnavailable();if(old.id!=id)throw RotationStale()
        if(old.logoutNonce!=null){if(old.logoutNonce!=nonce||old.logoutExpiresAt!=expiresAt)throw RotationStale();return}
        publish(old.copy(logoutNonce=nonce,logoutExpiresAt=expiresAt))
    }
    override fun recordRemote(id:String){
        val old=read()?:throw RotationUnavailable();if(old.id!=id)throw RotationStale()
        if(!old.remoteConfirmed)publish(old.copy(remoteConfirmed=true))
    }
    private fun publish(intent:NativeOuterIntent){
        if(Files.notExists(root,LinkOption.NOFOLLOW_LINKS)){
            try{Files.createDirectory(root)}catch(_:FileAlreadyExistsException){}
        }
        if(!Files.isDirectory(root,LinkOption.NOFOLLOW_LINKS)||Files.isSymbolicLink(root))throw RotationUnavailable()
        val tmp=Files.createTempFile(root,"retirement-",".part")
        try {
            DataOutputStream(Files.newOutputStream(tmp)).use{d->
                d.writeUTF("otpanda.outer-retire.v3");d.writeUTF(intent.id);d.writeUTF(intent.owner);d.writeUTF(intent.device);d.writeUTF(intent.selectedRow);d.writeLong(intent.generation);d.writeUTF(intent.install);d.writeLong(intent.oldEpoch);d.writeUTF(intent.workspaceId?:"");d.writeBoolean(intent.completed);d.writeBoolean(intent.localRetired);d.writeBoolean(intent.remoteConfirmed);d.writeUTF(intent.logoutNonce?:"");d.writeLong(intent.logoutExpiresAt?:-1)
            }
            FileChannel.open(tmp,StandardOpenOption.WRITE).use{it.force(true)}
            Files.move(tmp,file,StandardCopyOption.ATOMIC_MOVE)
            FileChannel.open(root,StandardOpenOption.READ).use{it.force(true)}
            FileChannel.open(root.parent,StandardOpenOption.READ).use{it.force(true)}
            if(read()!=intent)throw RotationUnavailable()
        }finally{Files.deleteIfExists(tmp)}
    }
    private fun validate(i:NativeOuterIntent){
        require((i.logoutNonce==null)==(i.logoutExpiresAt==null))
        if(i.logoutNonce!=null)require(Regex("otpda_[A-Za-z0-9_-]{55}").matches(i.logoutNonce)&&i.logoutExpiresAt!! in 0..9007199254740991L)
        require(!i.completed||(i.localRetired&&i.remoteConfirmed))
        require(i.id==outerIntentId(i.owner,i.device,i.selectedRow,i.generation,i.install,i.oldEpoch,i.workspaceId))
        require(i.owner.isNotEmpty()&&i.device.isNotEmpty()&&i.owner.length<=512&&i.device.length<=512)
        require(i.selectedRow.matches(Regex("[a-f0-9-]{36}"))&&i.install.matches(Regex("[A-Za-z0-9_-]{22,64}")))
        require(i.generation>0&&i.oldEpoch>=0&&i.oldEpoch<9007199254740991L)
        require(i.workspaceId==null||i.workspaceId.matches(Regex("[a-f0-9]{64}")))
    }
}
internal fun outerIntentId(owner:String,device:String,row:String,generation:Long,install:String,epoch:Long,workspace:String?):String {
    val hash=MessageDigest.getInstance("SHA-256")
    for(s in listOf("otpanda.outer-retire.v1",owner,device,row,generation.toString(),install,epoch.toString(),workspace?:"none")){
        val b=s.toByteArray(Charsets.UTF_8)
        hash.update(java.nio.ByteBuffer.allocate(4).putInt(b.size).array());hash.update(b)
    }
    return hash.digest().joinToString(""){"%02x".format(it)}
}
