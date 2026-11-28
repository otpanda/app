# Physical retirement helper fixture

This is a disposable synthetic APK, package app.otpanda.physicalfixture. It does not mount product lifecycle or change the product alias format. It uses a nested fixture-only noBackup directory through ContextWrapper, exact synthetic owner/install identities, and only the matching Keystore aliases in this separate APK UID.

Run run.sh with a booted API34 emulator and JAVA_HOME, GRADLE_LIB, ANDROID_HOME, ANDROID_JAR, FLUTTER_JAR and EXPECT_API=34. Source compilation and APK packaging have passed locally. Execution is not yet proven: the local host has no attached emulator, no emulator executable and no /dev/kvm. No installed claim is made.

Each phase runs in a fresh instrumentation process. Exact assertions:
- ph-provision3: synthetic database/sidecars, real wrapping blob+alias and newer-scope sentinel.
- ph-restart3: keys and files survive a fresh process.
- ph-denied5: test closure gate blocks effects without acknowledgment; namespace mismatch leaves newer alias alone.
- ph-faults5: target directory/symlink refusal, prevalidation preserves earlier files and symlink target.
- ph-path-faults7: symlinked root blocks both key/file effects, restores root, rejects cross-scope path without touching either scope.
- ph-delete5: exact key/file receipts, fresh Keystore absence, sidecar absence, newer scope untouched.
- ph-replay5: absence survives process restart; fresh process gate still refuses; acknowledged idempotent exact cleanup.
- ph-cleanup1: all fixture files and exact aliases removed.

Limits: closure is a TEST gate implementing the real helper interface, not the real native challenge/root acknowledgment. Files contain synthetic text, not a live SQLCipher database. This cannot prove DB-handle drainage, network terminal behavior, custody completeness, staged-vault initialization, power-loss durability, hardware backing or full installed lifecycle enforcement. It exercises actual AndroidWorkspaceRetirement, actual wrapping core, Android Keystore and directory fsync only when run on an emulator/device.

verify.py has exact phase/order/API/assertion/end checks. Seven synthetic negative cases were tested; synthetic logs are verifier tests, never installed evidence.


Closure-object extension (not installed yet): run-all.sh invokes run-closure.sh
strictly after the physical section, in the same foreground shell. It rebuilds
and reinstalls the same disposable package only after physical run.sh exits.
No concurrent adb/device/APK use. Its output is closure-physical-out and must be
uploaded separately by any future workflow. Actual NativeRetirementClosure
acknowledgment lifetime is under test, not the Flutter/root handshake. Binding
and custody state are synthetic, captureSync is a no-op, files are non-SQLite.
No SQLCipher drain, driver, terminal, or whole-owner proof is claimed.
