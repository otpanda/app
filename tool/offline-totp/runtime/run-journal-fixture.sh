#!/usr/bin/env bash
# UNRUN until a CI emulator executes it. Same build and install as run-staged-fixture.sh, then the sign-out choice journal SIGKILL/restart sequence (NativeSignOutAssembly over the real Keystore, AtomicFile staged vault, real WAL and admission) on the REAL Android Keystore and AtomicFile.
# Kill phases end their own process (SIGKILL) at a named point; the next phase is a fresh process. Pass/fail comes ONLY from verify-journal-log.py. A build, install or
# instrumentation failure is a HARNESS problem, not evidence. Needs the same environment as run-fixture.sh (adb, EXPECT_API, ANDROID_HOME, keytool, python3, KOTLIN_LIB, ANDROID_JAR).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-offline-totp-journal-out}; mkdir -p "$out"
: "${EXPECT_API:?Set EXPECT_API to the emulator API level}"
bt=$(ls -d "$ANDROID_HOME"/build-tools/*/ | sort -V | tail -1)
work=$(mktemp -d)
java -cp "$KOTLIN_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect \
  -classpath "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar:$ANDROID_JAR" -d "$work/classes.jar" \
  "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/NoBackupSeedRecordStore.kt" \
  "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/OwnerStateFileStore.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/AndroidInstallIdStore.kt" "$root/AndroidSyncKeyVault.kt" "$root/SeedSyncStateFileStore.kt" \
  "$root/StagedSeeds.kt" "$root/AndroidStagedSeeds.kt" "$root/StagedFakes.kt" \
  "$root/runtime/RuntimeFixture.kt" "$root/runtime/RuntimeFixtureV2.kt" "$root/runtime/RuntimeFixtureV3.kt" "$root/runtime/RuntimeFixtureStaged.kt" "$root/runtime/RuntimeFixtureJournal.kt" "$root/runtime/native-signout/NativeRotationCore.kt" "$root/runtime/native-signout/NativeLogoutMessage.kt" "$root/runtime/native-signout/NativeStagedLifecycleAdapter.kt" "$root/runtime/native-signout/NativeSignOutCoordinator.kt" "$root/runtime/native-signout/WorkspaceAdmission.kt" "$root/runtime/FixtureRunner.kt"
mkdir "$work/dex"; "${bt}d8" --lib "$ANDROID_JAR" --min-api 30 --output "$work/dex" "$work/classes.jar" "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar"
"${bt}aapt2" link -o "$work/base.apk" -I "$ANDROID_JAR" --manifest "$root/runtime/AndroidManifest.xml" --min-sdk-version 30 --target-sdk-version 34
(cd "$work/dex" && zip -q -j "$work/base.apk" classes*.dex)
"${bt}zipalign" -f 4 "$work/base.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.jks" -storepass android -keypass android -alias fx -dname 'CN=otpanda fixture debug' -keyalg RSA -keysize 2048 -validity 2 >/dev/null 2>&1
"${bt}apksigner" sign --ks "$work/debug.jks" --ks-pass pass:android --key-pass pass:android --out "$work/fixture.apk" "$work/aligned.apk"
cp "$work/fixture.apk" "$out/fixture.apk"
[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo "HARNESS FAIL: refusing non-emulator"; exit 2; }
actual=$(adb shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$actual" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $actual != expected $EXPECT_API" >&2; exit 3; }
adb uninstall org.otpanda.totp.fixture >/dev/null 2>&1 || true
adb install -t -r "$work/fixture.apk" > "$out/install.txt" 2>&1 || { cat "$out/install.txt" >&2; echo "HARNESS FAIL: install" >&2; exit 4; }
: > "$out/fixture.log"
phases=$(python3 "$root/runtime/verify-journal-log.py" --phases)
for entry in $phases; do
  kind=${entry%%:*}; phase=${entry#*:}
  echo "== phase $phase" >> "$out/fixture.log"
  extractor=extract-instrument.py; [ "$kind" = kill ] && extractor=extract-instrument-kill.py
  adb shell am instrument -w -e phase "$phase" org.otpanda.totp.fixture/.FixtureRunner 2>&1 \
    | tee "$out/instrument-$phase-$RANDOM.txt" | python3 "$root/runtime/$extractor" "$phase" "$EXPECT_API" >> "$out/fixture.log" || true
done
adb logcat -d -b crash 2>&1 | tr -d '\r' > "$out/logcat-crash.txt" || true
adb uninstall org.otpanda.totp.fixture >/dev/null 2>&1 || true
cat "$out/fixture.log"
python3 "$root/runtime/verify-journal-log.py" "$out/fixture.log" "$EXPECT_API"
