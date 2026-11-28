package app.otpanda

import android.content.Context
import org.otpanda.totp.*
import org.otpanda.wrappingkey.*

/** Concrete prospective composition. No channel registration and no legacy
 * host fallback. Must be owned by one worker spanning all three key/custody/
 * admission channels and all native session operations before activation.
 * Constructing this reads no credentials and performs no capture or deletion.
 * Missing staged-vault and custody-only protocols keep effects unavailable.
 */
internal class NativeLifecycleAssembly(context:Context) {
    private val app=context.applicationContext
    val custody=NativeSeedCustodyCore(AndroidSeedVault(),OwnerStateFileStore(app))
    val installIds=NoBackupInstallIdStore(app)
    val sync=SeedSyncKeyCore(AndroidSyncKeyVault(),SeedSyncStateFileStore(app),custody)
    val admission=androidWorkspaceAdmissionCore(app,installIds,custody::readOwnerState) // digest anchor is mandatory, no null fallback
    val fence=NativeRetirementFence(app.noBackupFilesDir.toPath())
    val outer=NativeOuterIntentFile(app.noBackupFilesDir.toPath().resolve("otpanda-native-retirement-v1"))
    val lifecycle=NativeRotationCore(RotationWal(app.noBackupFilesDir.toPath().resolve("otpanda-native-lifecycle-v1")),AndroidRotationKeys(),{fence.allowed()&&outer.read()?.completed!=false},fence::allowed)
    init{
        val prior=outer.read()
        if(prior?.completed==true){
            // Recover death between durable terminal mark and fence release.
            fence.releaseAfterTerminal(prior.id,outer)
        }
        lifecycle.refreshCaptureEligibility()
        if(prior?.completed==true&&lifecycle.active()==null)lifecycle.markCaptureCompleted()
    }
    // Canonical staged vault + sign-out journal on the ONE admission core above. Recovers RESERVED creations and the choice journal here, before any dispatcher below exists; a failure
    // fails the whole assembly (nothing is reachable). Not registered.
    val staged=nativeStagedCompositionAndroid(app,lifecycle,admission)
    val bearer=NativeBearerGate(lifecycle)
    val session=NativeTypedSessionChannel(lifecycle,bearer)
    val wrapping=androidWrappingKeyCore(app)
    val workspace=NativeLifecycleDispatcher(lifecycle,NativeCustodyChannelHandler(custody),SeedSyncChannelHandler(sync,custody,System::currentTimeMillis,installIds=installIds),WorkspaceAdmissionChannelHandler(admission))
    val workspaceKeys=NativeWorkspaceKeyDispatcher(lifecycle,admission,wrapping,::freshWorkspaceCreationAllowed)
    val closure=NativeRetirementClosure(lifecycle,admission,outer,{owner->
        (installIds.read()?:throw RotationUnavailable()) to custody.readOwnerState(owner).epoch
    }){intent->
        sync.captureRetirement(intent.owner,intent.workspaceId?:intent.id,intent.install,intent.oldEpoch)
    }
    val physical=AndroidWorkspaceRetirement(app,wrapping,closure)
    // Effects stay unavailable (capable=false) until concrete custody/key/file adapters exist; only the staged preflight is answered, by the canonical journal bound to the exact capture.
    val retirementDriver=WorkspaceRetirementDriver(admission,staged.retirementEffects(UnavailableRetirementEffects){closure.captured()})
    val terminal=NativeTerminalRetirement(closure,outer,lifecycle,fence,AndroidTerminalEffects(lifecycle,retirementDriver,outer))
    val retirement=NativeRetirementChannel(closure,retirementDriver,terminal)
    private fun freshWorkspaceCreationAllowed(scope:WorkspaceScope):Boolean {
        val root=app.noBackupFilesDir.toPath().resolve("otpanda-workspace-v1")
        val file=java.nio.file.Paths.get(scope.path)
        if(file.parent!=root||java.nio.file.Files.isSymbolicLink(root)||!java.nio.file.Files.isDirectory(root,java.nio.file.LinkOption.NOFOLLOW_LINKS))return false
        for(suffix in listOf("","-wal","-shm","-journal")){
            if(!java.nio.file.Files.notExists(java.nio.file.Paths.get(file.toString()+suffix),java.nio.file.LinkOption.NOFOLLOW_LINKS))return false
        }
        val store=java.security.KeyStore.getInstance("AndroidKeyStore").apply{load(null)}
        return !store.containsAlias("otpanda.wrapkey.v1.${scope.namespace}")
    }
    fun detachEngine(){closure.detach();bearer.forgetAll()}
}
