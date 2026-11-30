# Writer FNF qualification (label W1), prepared for review, NOT run

Purpose: record what the unchanged baseline NoBackupSensitivePendingStore (486828f) actually does on Android API 35
when the ledger path exists but is unreadable (mode 0) or is a directory, using a fresh disposable noBackup directory
of a generated synthetic package org.otpanda.qualify.sensitive_writer_fnf. Cases: A absent, B unreadable valid read,
C unreadable valid write(next), C2 unreadable valid write(different id/challenge/alias), R1/R2 readable-original controls (different record, valid successor), D directory base (read, observer control, write). Permissions are restored before
hashing. The test logs WRITER_FNF_CASE lines and asserts only harness invariants, not a verdict on the risk.
Sources under tool/sensitive-private-qualification/native are copied unchanged by prepare.sh.
Not compiled or run when this was written.
