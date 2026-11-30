package org.otpanda.sensitive

import android.content.Context
import android.util.AtomicFile
import java.io.File

/** Disposable qualification app only. Setup deliberately writes synthetic bytes.
 * Those setup writes are not observer effects and are outside the measured read.
 */
internal object LedgerDiskQualification {
 private fun image(dir:File):List<String> = dir.listFiles()!!.sortedBy{it.name}.map {
  it.name+":"+it.isDirectory+":"+it.length()+":"+it.lastModified()+":"+if(it.isFile)try{sha256(it.readBytes())}catch(_:java.io.IOException){"unreadable-content"} else "directory"
 }
 fun run(context:Context):Map<String,Any>{
  check(context.packageName=="org.otpanda.qualify.sensitive_private_engine")
  val dir=context.noBackupFilesDir
  check(dir.listFiles()!!.isEmpty()){"fresh disposable noBackup context required"}
  val base=File(dir,SensitiveLedgerFiles.NAME)
  val record=PendingEnrollment(EnrollmentSession("owner","device",0,99,99),EnrollmentIssue("original","ab".repeat(32),9000),"otpanda.sensitive.v1.fixture-disk",EnrollmentPhase.FINISH_ATTEMPTED,CandidateEvidence("abcd",listOf("YQ==","Yg==","Yw==")))
  val valid=EnrollmentLedgerCodec.encode(EnrollmentLedger(record,emptyList()))
  val results=mutableListOf<Map<String,Any>>()
  fun reset(){dir.listFiles()!!.forEach{check(it.delete())}}
  fun observe(mode:String,expected:String):String{
   val before=image(dir);var outcome="absent"
   try{val ledger=SensitiveLedgerObserver(context).read();if(ledger!=null){check(ledger.active==record);outcome="valid"}}
   catch(e:SensitiveLedgerReadFailure){outcome=e.kind}
   check(expected=="io-or-valid"&&outcome in setOf("io","valid")||outcome==expected){"$mode expected $expected got $outcome"};val after=image(dir);check(before==after)
   results.add(mapOf("mode" to mode,"outcome" to outcome,"before" to before,"after" to after,"unchanged" to true));return outcome
  }
  observe("absent","absent")
  base.writeBytes(valid);observe("base","valid");observe("reconstructed-reader","valid")
  File(base.path+".bak").writeBytes(valid);observe("base-backup","ambiguous")
  reset();File(base.path+".new").writeBytes(valid);observe("new-only","ambiguous")
  reset();base.writeBytes(valid);File(base.path+".new").writeBytes(valid);observe("base-new","ambiguous")
  reset();File(base.path+".bak").writeBytes(valid);observe("backup-only","ambiguous")
  reset();base.writeBytes(byteArrayOf(0,0,0,99));observe("corrupt","corrupt")
  base.writeBytes(valid.copyOf(valid.size-1));observe("truncated","truncated")
  base.writeBytes(ByteArray(EnrollmentLedgerCodec.MAX_BYTES+1));observe("oversize","oversize")
  reset();check(base.mkdir());observe("directory-not-file","io")
  reset();base.writeBytes(valid);val beforeChmodHash=sha256(base.readBytes());android.system.Os.chmod(base.path,0)
  val unreadable=try{if(observe("unreadable","io-or-valid")=="io")"exercised" else "not-exercised-owner-could-read"}finally{android.system.Os.chmod(base.path,384)}
  check(sha256(base.readBytes())==beforeChmodHash)
  // Explicit mutating AtomicFile baseline, kept separate from observer assertions.
  reset();base.writeBytes(byteArrayOf(1));File(base.path+".bak").writeBytes(byteArrayOf(2));File(base.path+".new").writeBytes(byteArrayOf(3))
  val atomicBefore=image(dir);AtomicFile(base).openRead().use{check(it.read()==2)};val atomicAfter=image(dir)
  check(atomicBefore!=atomicAfter&&dir.listFiles()!!.size==1)
  reset();base.writeBytes(valid)
  return mapOf("cases" to results,"unreadable" to unreadable,"atomicBefore" to atomicBefore,"atomicAfter" to atomicAfter,"atomicMutated" to true,"validBytes" to valid.size)
 }
}
