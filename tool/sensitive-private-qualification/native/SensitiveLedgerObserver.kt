package org.otpanda.sensitive

import android.content.Context
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.IOException

/** Shared only by this sensitive-ledger implementation. Not a device-proof store. */
internal object SensitiveLedgerFiles {
 const val NAME="otpanda-sensitive-ledger-v1"
 val lock=Any()
}
internal class SensitiveLedgerReadFailure(val kind:String,cause:Throwable?=null):IOException(kind,cause)

/** Non-mutating observer, NOT AtomicFile startup recovery. Ambiguous .new/.bak
 * blocks without repair. Single process only; shares the existing writer lock.
 * Fixed no-backup name, no caller path. Absence is no local journal, not closed.
 */
internal class SensitiveLedgerObserver(context:Context) {
 private val base=File(context.noBackupFilesDir,SensitiveLedgerFiles.NAME)
 private fun stat(file:File):android.system.StructStat?=try{Os.lstat(file.path)}catch(e:ErrnoException){
  if(e.errno==OsConstants.ENOENT)null else throw SensitiveLedgerReadFailure("io",e)
 }
 private fun noSidecars(){
  if(stat(File(base.path+".bak"))!=null||stat(File(base.path+".new"))!=null)throw SensitiveLedgerReadFailure("ambiguous")
 }
 fun read():EnrollmentLedger?=synchronized(SensitiveLedgerFiles.lock){
  noSidecars()
  val before=stat(base)?:return@synchronized null
  if(!OsConstants.S_ISREG(before.st_mode))throw SensitiveLedgerReadFailure("io")
  if(before.st_size>EnrollmentLedgerCodec.MAX_BYTES)throw SensitiveLedgerReadFailure("oversize")
  val bytes=try {FileInputStream(base).use {stream->
   val buffer=ByteArray(EnrollmentLedgerCodec.MAX_BYTES+1);var n=0
   while(n<buffer.size){val got=stream.read(buffer,n,buffer.size-n);if(got<0)break;if(got==0)throw IOException("zero read");n+=got}
   if(n>EnrollmentLedgerCodec.MAX_BYTES)throw SensitiveLedgerReadFailure("oversize")
   buffer.copyOf(n)
  }}catch(e:SensitiveLedgerReadFailure){throw e}catch(e:IOException){throw SensitiveLedgerReadFailure("io",e)}
  noSidecars();val after=stat(base)?:throw SensitiveLedgerReadFailure("changed")
  if(before.st_dev!=after.st_dev||before.st_ino!=after.st_ino||before.st_size!=after.st_size||(before.st_mtim.tv_sec!=after.st_mtim.tv_sec||before.st_mtim.tv_nsec!=after.st_mtim.tv_nsec)||bytes.size.toLong()!=after.st_size)throw SensitiveLedgerReadFailure("changed")
  try{EnrollmentLedgerCodec.decode(bytes)}catch(e:EOFException){throw SensitiveLedgerReadFailure("truncated",e)}catch(e:Exception){throw SensitiveLedgerReadFailure("corrupt",e)}
 }
}
