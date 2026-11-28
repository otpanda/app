package app.otpanda

import java.nio.channels.FileChannel
import java.nio.file.*

/** Small global deny-before-drain marker. No owner inferred and no deletion
 * API. It survives death while a platform effect is stalled. Existing admitted
 * effect may finish; exact capture queues AFTER it and includes that state.
 * Every new admission and every publication refuses while marker exists. */
internal class NativeRetirementFence(private val base:Path) {
    private val target get()=base.resolve("otpanda-retirement-requested-v1")
    fun allowed():Boolean {
        if(Files.notExists(target,LinkOption.NOFOLLOW_LINKS))return true
        if(!Files.isRegularFile(target,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
        return false
    }
    /** Called only after exact terminal receipt state is durable. */
    @Synchronized fun releaseAfterTerminal(id:String,outer:NativeOuterIntents){
        val done=outer.read()?:throw RotationUnavailable()
        if(done.id!=id||!done.completed)throw RotationStale()
        if(!allowed()){
            Files.delete(target)
            FileChannel.open(base,StandardOpenOption.READ).use{it.force(true)}
        }
        if(!allowed())throw RotationUnavailable()
    }
    @Synchronized fun deny(){
        if(!allowed())return
        try{Files.createFile(target)}catch(_:FileAlreadyExistsException){}
        if(!Files.isRegularFile(target,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
        FileChannel.open(target,StandardOpenOption.WRITE,LinkOption.NOFOLLOW_LINKS).use{it.force(true)}
        FileChannel.open(base,StandardOpenOption.READ).use{it.force(true)}
        if(allowed())throw RotationUnavailable()
    }
}
