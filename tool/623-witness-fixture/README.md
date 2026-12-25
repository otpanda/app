# Temporary #623 Android x86_64 smoke fixture

Run only on `probe/623-android-opened-node` with an isolated GitHub Actions emulator. This branch is for a temporary test and must not be merged. No API fixture or user account is needed. The database contains only a fixed synthetic owner/install/epoch and an empty record table, encrypted with the public fixture value in `make_fixture.py`. `build.sh` checks the exact stock and private SQLCipher ELF SHA-256 values before building with a disposable debug key. The app ID is `app.otpanda.witness623`, distinct from the product. It exercises the real `NativeWorkspaceUnlockSession` from main using a generated disposable overlay that removes the application write route and hard-pins its DB open to read-only.

The native bridge synchronously calls JNI from the owning Dart thread and sees the exact Dart handle, never a second connection. It checks that the actual Dart opener and file-control addresses equal the JNI imports and map to the installed APK's audited slot. The runner checks the installed APK digest matches the build result. The bridge brackets the operation with readonly/no-transaction checks. Either the exact live node is returned and the other inode does not match, or the official stock opcode is unsupported and no witness is accepted. Fixture bytes and SQL sidecar absence are checked after close.

Private `candidate-x86_64.so` is the stripped standalone carrier ELF from SQLCipher v4.20.0 with only `sqlcipher-open-node-v4200.patch` applied in the Unix VFS. It links OpenSSL 4.1.0; source license copies and source URLs are included. The local build used Android NDK 28.2.13676358 and LLVM 19.0.1. It is not an official compiler match, release asset, production signing proof, or installed-upgrade qualification.

- SQLCipher source: https://github.com/sqlcipher/sqlcipher/tree/v4.20.0
- OpenSSL source: https://github.com/openssl/openssl/releases/tag/openssl-4.1.0
- Pinned upstream Android asset: https://github.com/simolus3/sqlite3.dart/releases/tag/sqlite3-3.9.2
