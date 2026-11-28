#!/usr/bin/env bash
# UNRUN until a CI emulator executes it. Builds a tiny debug-only fixture APK (real app UID, application context) and runs one instrumentation
# process per phase. Needs: adb with one booted emulator, EXPECT_API, ANDROID_HOME (build-tools: aapt2, d8, zipalign, apksigner), keytool, python3,
# KOTLIN_LIB, ANDROID_JAR. Pass/fail comes ONLY from verify-log.py. adb exit codes are ignored; a build, install or instrumentation failure shows up as
# a verifier failure and is a HARNESS problem, not custody evidence. Never ships in the app: the APK has its own package.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-offline-totp-runtime-out}; mkdir -p "$out"
: "${EXPECT_API:?Set EXPECT_API to the emulator API level}"
bt=$(ls -d "$ANDROID_HOME"/build-tools/*/ | sort -V | tail -1)
work=$(mktemp -d)
java -cp "$KOTLIN_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect \
  -classpath "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar:$ANDROID_JAR" -d "$work/classes.jar" \
  "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/NoBackupSeedRecordStore.kt" \
  "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/OwnerStateFileStore.kt" "$root/StrictStateDir.kt" "$root/AndroidStateIo.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/AndroidInstallIdStore.kt" "$root/AndroidSyncKeyVault.kt" "$root/SeedSyncStateFileStore.kt" "$root/runtime/RuntimeFixture.kt" "$root/runtime/RuntimeFixtureV2.kt" "$root/runtime/RuntimeFixtureV3.kt" "$root/runtime/RuntimeFixtureV4.kt" "$root/runtime/FixtureRunner.kt" "$root/runtime/RuntimeFixtureV5.kt" "$root/WorkspaceAdmission.kt" "$root/WorkspaceRetirement.kt" "$root/../android-native/main/NativeStagedVault.kt" "$root/../android-native/main/NativeStagedVaultAndroid.kt" "$root/runtime/RuntimeFixtureStagedVault.kt" "$root/runtime/RuntimeFixtureCustodyRetire.kt" "$root/runtime/RuntimeFixtureAliasFeasibility.kt" "$root/../android-native/main/NativeRotationCore.kt" "$root/../android-native/main/AndroidRotationKeys.kt" "$root/../android-native/main/NativeLogoutMessage.kt" "$root/../android-native/main/NativeTypedSessionChannel.kt" "$root/../android-native/main/NativeBearerGate.kt" "$root/../android-native/main/NativeSessionBindingReader.kt" "$root/../android-native/main/StrictNativeJson.kt" "$root/../android-native/main/AndroidLifecycleSigning.kt"
mkdir "$work/dex"; "${bt}d8" --lib "$ANDROID_JAR" --min-api 30 --output "$work/dex" "$work/classes.jar" "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar"
"${bt}aapt2" link -o "$work/base.apk" -I "$ANDROID_JAR" --manifest "$root/runtime/AndroidManifest.xml" --min-sdk-version 30 --target-sdk-version 34
(cd "$work/dex" && zip -q -j "$work/base.apk" classes*.dex)
"${bt}zipalign" -f 4 "$work/base.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.jks" -storepass android -keypass android -alias fx -dname 'CN=otpanda fixture debug' -keyalg RSA -keysize 2048 -validity 2 >/dev/null 2>&1
"${bt}apksigner" sign --ks "$work/debug.jks" --ks-pass pass:android --key-pass pass:android --out "$work/fixture.apk" "$work/aligned.apk"
cp "$work/fixture.apk" "$out/fixture.apk"
actual=$(adb shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$actual" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $actual != expected $EXPECT_API" >&2; exit 3; }
adb uninstall org.otpanda.totp.fixture >/dev/null 2>&1 || true
adb install -t -r "$work/fixture.apk" > "$out/install.txt" 2>&1 || { cat "$out/install.txt" >&2; echo "HARNESS FAIL: install" >&2; exit 4; }
: > "$out/fixture.log"
for phase in env secure-default seam-provision seam-restart seam-loss seam-orphan size cleanup v2-capability v2-provision v2-restart v2-rotate v2-pending v2-pending-retry v2-metadata v2-keylen v2-cleanup v3-vault v3-enroll v3-restart v3-status v3-missing v3-pending v3-pending-retry v3-install v3-cleanup v4-store v4-restart v4-faults v4-cleanup v5-typed sv-uninit sv-init sv-stage sv-restart sv-tamper sv-keyloss sv-cleanup cr-provision cr-capture cr-restart cr-replay cr-orphan cr-cleanup fa-length fa-enum fa-restart fa-floor fa-cleanup; do
  echo "== phase $phase" >> "$out/fixture.log"
  adb shell am instrument -w -e phase "$phase" org.otpanda.totp.fixture/.FixtureRunner 2>&1 \
    | tee "$out/instrument-$phase.txt" | python3 "$root/runtime/extract-instrument.py" "$phase" "$EXPECT_API" >> "$out/fixture.log" || true
done
adb logcat -d -b crash 2>&1 | tr -d '\r' > "$out/logcat-crash.txt" || true
adb uninstall org.otpanda.totp.fixture >/dev/null 2>&1 || true
cat "$out/fixture.log"
python3 "$root/runtime/verify-log.py" "$out/fixture.log" "$EXPECT_API"
