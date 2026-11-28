package org.otpanda.totp

import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import java.io.File

/** android.util.AtomicFile exactly as the stores used it before (its backup recovery on openRead is the platform's). */
internal object AndroidAtomicStateIo : StateAtomicIo {
    override fun openRead(file: File) = AtomicFile(file).openRead()
    override fun write(file: File, bytes: ByteArray) {
        val atomic = AtomicFile(file)
        val stream = atomic.startWrite()
        try { stream.write(bytes); atomic.finishWrite(stream) } catch (e: Exception) { atomic.failWrite(stream); throw e }
    }
}

internal object AndroidStateDirSync : StateDirSync {
    override fun sync(dir: File) {
        val fd = Os.open(dir.path, OsConstants.O_RDONLY, 0)
        try { Os.fsync(fd) } finally { Os.close(fd) }
    }
}
