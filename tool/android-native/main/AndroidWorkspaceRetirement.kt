package app.otpanda

import android.content.Context
import android.system.Os
import android.system.OsConstants
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*
import java.nio.file.*
import java.nio.file.attribute.BasicFileAttributes
import java.security.KeyStore

/** Low-level retirement effects, UNREGISTERED. Native coordinator must hold the
 * same lifecycle lane as wrapping read/create/delete throughout these calls.
 * No MethodChannel caller can supply an intent, a path or a closed proof.
 * Normal-app closure requires the exact captured intent handshake. Default
 * closure adapter refuses. No protection against compromised Dart/FFI or RAM wipe.
 */
internal class AndroidWorkspaceRetirement(
    context:Context,
    private val wrapping:WrappingKeyCore,
    private val closure:NativeWorkspaceClosure=UnavailableWorkspaceClosure,
) {
    private val app=context.applicationContext
    private val root=app.noBackupFilesDir.toPath().resolve("otpanda-workspace-v1")
    private fun verify(intent:RetirementIntent):Path {
        require(intent.id.matches(Regex("[a-f0-9]{64}")))
        val s=intent.oldScope
        require(s.owner==intent.owner&&s.install==intent.install&&s.epoch==intent.oldEpoch)
        val v1=workspaceScopeKey(s.owner,s.install)
        val v2=workspaceScopeKeyV2(s.owner,s.install,s.epoch)
        val file=Paths.get(s.path)
        val key=file.fileName.toString().removeSuffix(".db")
        require(key==v1||key==v2)
        require(file==root.resolve("$key.db")&&s.namespace==workspaceNamespace(key))
        if(Files.isSymbolicLink(root)||!Files.isDirectory(root,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
        closure.requireClosed(intent)
        return file
    }
    fun workspaceKeyAbsent(intent:RetirementIntent):WorkspaceKeyAbsentReceipt {
        verify(intent)
        val ns=intent.oldScope.namespace
        wrapping.delete(ns) // blob and backing alias, current core error contract
        val read=wrapping.read(ns)
        if(read!=null){read.fill(0);throw RotationUnavailable()}
        val store=KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        if(store.containsAlias("otpanda.wrapkey.v1.$ns"))throw RotationUnavailable()
        return WorkspaceKeyAbsentReceipt(intent.id,intent.owner,intent.install,ns)
    }
    fun filesCleaned(intent:RetirementIntent):FilesCleanedReceipt {
        val file=verify(intent)
        val exact=listOf(file,Paths.get(file.toString()+"-wal"),Paths.get(file.toString()+"-shm"),Paths.get(file.toString()+"-journal"))
        // Inspect every target BEFORE deleting any. No links/directories or
        // unknown file names followed. Fresh read after delete is mandatory.
        for(p in exact){
            val attrs=try{Files.readAttributes(p,BasicFileAttributes::class.java,LinkOption.NOFOLLOW_LINKS)}catch(_:NoSuchFileException){null}
            if(attrs!=null&&!attrs.isRegularFile)throw RotationUnavailable()
        }
        for(p in exact)Files.deleteIfExists(p)
        val fd=Os.open(root.toString(),OsConstants.O_RDONLY,0)
        try{Os.fsync(fd)}finally{Os.close(fd)}
        for(p in exact)if(!Files.notExists(p,LinkOption.NOFOLLOW_LINKS))throw RotationUnavailable()
        return FilesCleanedReceipt(intent.id,file.toString())
    }
}
