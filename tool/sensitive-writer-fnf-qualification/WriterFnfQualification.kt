package org.otpanda.sensitive

import android.content.Context
import android.system.Os
import java.io.File

/**
 * Disposable qualification app only. Exercises the UNCHANGED baseline NoBackupSensitivePendingStore
 * (and the baseline SensitiveLedgerObserver as a control) against an existing-but-unreadable and a
 * non-regular ledger path, and LOGS what actually happens. It asserts only harness invariants
 * (fresh dir, permissions restored, original bytes intact after permission restore). It does not
 * assert whether the store overwrites; the outcome is whatever the device shows.
 */
internal object WriterFnfQualification {
 private fun mode(f:File):String=try{Integer.toOctalString(Os.lstat(f.path).st_mode and 0xfff)}catch(e:Exception){"lstat-failed"}
 private fun restore(dir:File){ // permissions only, no deletion
  dir.walkTopDown().forEach{ if(it.isDirectory) Os.chmod(it.path,448) else Os.chmod(it.path,384) }
 }
 private fun image(dir:File,hashes:Boolean):List<String> = dir.listFiles()!!.sortedBy{it.name}.map {
  it.name+":dir="+it.isDirectory+":mode="+mode(it)+":len="+it.length()+":"+
   if(it.isFile&&hashes) try{sha256(it.readBytes())}catch(_:java.io.IOException){"unreadable-content"} else if(it.isDirectory)"directory" else "not-hashed"
 }
 private fun wipe(dir:File){dir.listFiles()?.forEach{restore(dir);it.deleteRecursively()}}
 private fun classify(base:File,valid:ByteArray,next:ByteArray,otherBytes:ByteArray):String{
  if(base.isDirectory)return "directory"
  if(!base.exists())return "missing"
  val h=sha256(base.readBytes())
  return when(h){sha256(valid)->"original";sha256(next)->"next";sha256(otherBytes)->"different-record";else->"other"}
 }
 private inline fun <T> outcome(f:()->T):String=try{val v=f();"returned:"+(v?.toString()?.take(60)?:"null")}catch(e:Throwable){"threw:"+e.javaClass.name+":"+(e.message?:"")}
 fun run(context:Context):Map<String,Any>{
  check(context.packageName=="org.otpanda.qualify.sensitive_writer_fnf")
  val dir=context.noBackupFilesDir
  check(dir.listFiles()!!.isEmpty()){"fresh disposable noBackup context required"}
  val base=File(dir,SensitiveLedgerFiles.NAME)
  val session=EnrollmentSession("owner","device",0,99,99)
  val issue=EnrollmentIssue("original","ab".repeat(32),9000)
  val alias="otpanda.sensitive.v1.fixture-writer-fnf"
  val evidence=CandidateEvidence("abcd",listOf("YQ==","Yg==","Yw=="))
  val active=PendingEnrollment(session,issue,alias,EnrollmentPhase.FINISH_ATTEMPTED,evidence)
  val next=PendingEnrollment(session,issue,alias,EnrollmentPhase.CONFIRMED,evidence)
  // Different exact id, challenge and alias: a healthy readable original must refuse this (identity check).
  val other=PendingEnrollment(session,EnrollmentIssue("different","cd".repeat(32),9000),"otpanda.sensitive.v1.fixture-writer-fnf-other",EnrollmentPhase.RESERVED)
  val valid=EnrollmentLedgerCodec.encode(EnrollmentLedger(active,emptyList()))
  val nextBytes=EnrollmentLedgerCodec.encode(EnrollmentLedger(next,emptyList()))
  val otherBytes=EnrollmentLedgerCodec.encode(EnrollmentLedger(other,emptyList()))
  val cases=mutableListOf<Map<String,Any>>()
  val store=NoBackupSensitivePendingStore(context)
  val observer=SensitiveLedgerObserver(context)
  fun readStore()=outcome{val a=store.read();if(a==null)"null-active" else if(a==active)"active-equals-original" else "active-other"}
  fun readObserver()=outcome{val l=observer.read();if(l==null)"null-ledger" else if(l.active==active)"active-equals-original" else "active-other"}

  // A: absent base, baseline write allowed.
  wipe(dir)
  val aPre=image(dir,true);val aRead=readStore();val aWrite=outcome{store.write(PendingEnrollment(session,issue,alias,EnrollmentPhase.RESERVED))}
  cases.add(mapOf("case" to "A-absent","preImage" to aPre,"storeRead" to aRead,"storeWrite" to aWrite,"postImage" to image(dir,true)))

  // B: valid base, mode 0, read only (no write).
  wipe(dir);base.writeBytes(valid);val bHash=sha256(valid)
  Os.chmod(base.path,0)
  val canRead=base.canRead()
  val bPreModes=image(dir,false)
  val directFnf=outcome{java.io.FileInputStream(base).use{it.read()}}
  val bStore=readStore();val bObs=readObserver()
  val bAfterModes=image(dir,false)
  restore(dir)
  val bRestoredHash=sha256(base.readBytes());check(bRestoredHash==bHash){"B bytes changed by read"}
  cases.add(mapOf("case" to "B-unreadable-valid-read","ownerCanReadAtMode0" to canRead,"exercised" to !canRead,"directFileInputStream" to directFnf,"preModes" to bPreModes,"storeRead" to bStore,"observerRead" to bObs,"afterModes" to bAfterModes,"postRestoreImage" to image(dir,true),"bytesEqualOriginalAfterRestore" to true))

  // C: valid base, mode 0, store.write(next). Whatever happens is recorded.
  wipe(dir);base.writeBytes(valid);Os.chmod(base.path,0)
  val cCanRead=base.canRead();val cPre=image(dir,false)
  val cWrite=outcome{store.write(next)}
  val cPostModes=image(dir,false)
  restore(dir)
  cases.add(mapOf("case" to "C-unreadable-valid-write","exercised" to !cCanRead,"preModes" to cPre,"storeWrite" to cWrite,"postModes" to cPostModes,"postRestoreImage" to image(dir,true),"baseClassification" to classify(base,valid,nextBytes,otherBytes),"validSha" to sha256(valid),"nextSha" to sha256(nextBytes)))

  // C2: valid base, mode 0, store.write(different id/challenge/alias). Recorded only.
  wipe(dir);base.writeBytes(valid);Os.chmod(base.path,0)
  val c2CanRead=base.canRead();val c2Pre=image(dir,false)
  val c2Write=outcome{store.write(other)}
  val c2PostModes=image(dir,false)
  restore(dir)
  cases.add(mapOf("case" to "C2-unreadable-valid-write-different-record","exercised" to !c2CanRead,"preModes" to c2Pre,"storeWrite" to c2Write,"postModes" to c2PostModes,"postRestoreImage" to image(dir,true),"baseClassification" to classify(base,valid,nextBytes,otherBytes),"validSha" to sha256(valid),"differentSha" to sha256(otherBytes)))

  // R1 control: READABLE valid base, same different-record write. Baseline identity check should refuse; recorded, not asserted.
  wipe(dir);base.writeBytes(valid)
  val r1Write=outcome{store.write(other)}
  cases.add(mapOf("case" to "R1-readable-valid-write-different-record","storeWrite" to r1Write,"postImage" to image(dir,true),"baseClassification" to classify(base,valid,nextBytes,otherBytes)))

  // R2 control: READABLE valid base, valid successor write. Shows a legitimate successor is accepted when readable.
  wipe(dir);base.writeBytes(valid)
  val r2Write=outcome{store.write(next)}
  cases.add(mapOf("case" to "R2-readable-valid-write-successor","storeWrite" to r2Write,"postImage" to image(dir,true),"baseClassification" to classify(base,valid,nextBytes,otherBytes)))

  // D: base path is a directory.
  wipe(dir);check(base.mkdir())
  val dPre=image(dir,false);val dStore=readStore();val dObs=readObserver()
  val dWrite=outcome{store.write(next)}
  cases.add(mapOf("case" to "D-directory-base","preImage" to dPre,"storeRead" to dStore,"observerRead" to dObs,"storeWrite" to dWrite,"postImage" to image(dir,false),"baseClassification" to classify(base,valid,nextBytes,otherBytes)))

  wipe(dir)
  return mapOf("cases" to cases,"api" to android.os.Build.VERSION.SDK_INT,"uid" to Os.getuid(),"harnessOk" to true)
 }
}
