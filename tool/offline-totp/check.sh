#!/usr/bin/env bash
set -euo pipefail
: "${KOTLIN_LIB:?Set KOTLIN_LIB to Kotlin2.0.20 compiler jars}"
root=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
compile(){ java -cp "$KOTLIN_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -classpath "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar${1:+:$1}" -d "$2" "${@:3}"; }
compile '' "$out/classes" "$root/TotpCalculator.kt" "$root/TotpCalculatorTest.kt"
java -cp "$out/classes:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.TotpCalculatorTestKt
# Local seed custody logic against an in-memory SOFTWARE fake vault (not Keystore evidence).
compile '' "$out/custody" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/SeedCustodyTest.kt"
java -cp "$out/custody:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.SeedCustodyTestKt
# Native custody v2 (owner/version/epoch contract) against in-memory fakes (not Keystore evidence).
compile '' "$out/custody2" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/NativeCustodyTest.kt"
java -cp "$out/custody2:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.NativeCustodyTestKt
# Seed-sync key lifecycle: deny-first erase state machine, JVM fakes, synthetic keys (not Keystore evidence).
compile '' "$out/seedsync" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/SeedSyncKeyTest.kt" "$root/InstallIdTest.kt" "$root/InstallIdChild.kt"
SEED_STATUS_FIXTURE_OUT="$out/native-status.json" java -cp "$out/seedsync:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.SeedSyncKeyTestKt
java -cp "$out/seedsync:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.InstallIdTestKt
cmp "$out/native-status.json" "$root/../../test/fixtures/seed_status_native_v10.json" || { echo 'FAIL native/Dart status fixture drift' >&2; exit 1; }
echo 'PASS actual native status fixture matches committed Dart contract input'
bash "$root/release-guard.sh" "$root/../.."
# Guard self-test: a production file using the seam must make the guard fail.
tmp=$(mktemp -d); mkdir -p "$tmp/tool/offline-totp" "$tmp/lib"
cp "$root/SeedCustody.kt" "$tmp/tool/offline-totp/"; echo 'val x = LocalSeedCustody(v, s, allowSoftwareKeysForTests = true)' > "$tmp/lib/Wiring.kt"
if bash "$root/release-guard.sh" "$tmp" >/dev/null 2>&1; then echo 'FAIL guard self-test did not trip' >&2; exit 1; fi
rm -rf "$tmp/lib"; mkdir "$tmp/lib"
echo 'val x = LocalSeedCustody(v, s, true)' > "$tmp/lib/Wiring.kt"
if bash "$root/release-guard.sh" "$tmp" >/dev/null 2>&1; then echo 'FAIL positional-constructor self-test did not trip' >&2; exit 1; fi
rm -rf "$tmp"; echo 'PASS release guard self-test trips on named and positional production use'
# Unregistered-host guard negative control.
mkdir -p "$tmp/lib" "$tmp/tool/offline-totp"
cp "$root/SeedCustody.kt" "$tmp/tool/offline-totp/"
bash "$root/release-guard.sh" "$tmp"
echo 'SeedCustodyHost.register(context, messenger)' > "$tmp/lib/UnexpectedHost.kt"
if bash "$root/release-guard.sh" "$tmp" >/dev/null 2>&1; then echo 'FAIL host-reference self-test did not trip' >&2; exit 1; fi
rm -rf "$tmp"
# Seed-sync wiring guard negative controls: named core and file store constructions in a production file must trip it.
tmp=$(mktemp -d); mkdir -p "$tmp/tool/offline-totp" "$tmp/lib"; cp "$root/SeedCustody.kt" "$tmp/tool/offline-totp/"
bash "$root/release-guard.sh" "$tmp"
for ctor in 'val x = core.signRawForTests(o, bytes)' 'val x = core.signBuilt(o) { m }' 'val x = SeedSyncWire.signProof(c, o, p, f, 1)' 'val x = SeedSyncKeyCore(v, s, c)' 'val x = SeedSyncStateFileStore(context)' 'val x = SeedSyncKeyCore (v, s, c)'; do
  echo "$ctor" > "$tmp/lib/Wiring.kt"
  if bash "$root/release-guard.sh" "$tmp" >/dev/null 2>&1; then echo "FAIL seed-sync guard did not trip: $ctor" >&2; exit 1; fi
done
rm -rf "$tmp"; echo 'PASS release guard trips on production construction of the seed-sync core and store'
python3 "$root/runtime/verify-log-test.py"
python3 "$root/runtime/verify-staged-log-test.py"
python3 "$root/runtime/verify-journal-log-test.py"
python3 "$root/runtime/extract-instrument-test.py"

# Android adapters compile against the platform jar when one is provided; compiling is not device behavior.
if [ -n "${ANDROID_JAR:-}" ]; then
  compile "$ANDROID_JAR" "$out/android" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/NoBackupSeedRecordStore.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/OwnerStateFileStore.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/AndroidInstallIdStore.kt" "$root/AndroidSyncKeyVault.kt" "$root/SeedSyncStateFileStore.kt"
  printf '%s\n' 'PASS inactive Android seed vault and record store compile; Keystore, hardware level, uninstall and backup behavior remain unverified'
  compile "$ANDROID_JAR" "$out/fixture" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/NoBackupSeedRecordStore.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/OwnerStateFileStore.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/AndroidInstallIdStore.kt" "$root/AndroidSyncKeyVault.kt" "$root/SeedSyncStateFileStore.kt" "$root/runtime/RuntimeFixture.kt" "$root/runtime/RuntimeFixtureV2.kt" "$root/runtime/RuntimeFixtureV3.kt" "$root/StagedSeeds.kt" "$root/AndroidStagedSeeds.kt" "$root/StagedFakes.kt" "$root/runtime/RuntimeFixtureStaged.kt" "$root/runtime/RuntimeFixtureJournal.kt" "$root/runtime/native-signout/NativeRotationCore.kt" "$root/runtime/native-signout/NativeLogoutMessage.kt" "$root/runtime/native-signout/NativeStagedLifecycleAdapter.kt" "$root/runtime/native-signout/NativeSignOutCoordinator.kt" "$root/runtime/native-signout/WorkspaceAdmission.kt" "$root/runtime/FixtureRunner.kt"
  printf '%s\n' 'PASS fixture APK sources (instrumentation) compile (UNRUN: executes only in the manual emulator workflow)'
  # Also compile against API 30 (minimum supported) when provided, to catch newer-API use such as readNBytes (API 33) or KeyInfo.securityLevel (API 31).
  if [ -n "${ANDROID_JAR_API30:-}" ]; then
    compile "$ANDROID_JAR_API30" "$out/android30" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/NoBackupSeedRecordStore.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/OwnerStateFileStore.kt" "$root/SeedSyncKey.kt" "$root/SeedSyncWire.kt" "$root/SeedSyncHandle.kt" "$root/SeedSyncChannel.kt" "$root/InstallId.kt" "$root/AndroidInstallIdStore.kt" "$root/AndroidSyncKeyVault.kt" "$root/SeedSyncStateFileStore.kt"
    printf '%s\n' 'PASS adapters compile against API 30 android.jar (compile-time API surface only, not runtime on API 30-32 devices)'
  fi
fi

# Staged-seed vault (unsynced keys at sign-out): logic plus child-process SIGKILL tests over real files and fake keyring. Not Keystore evidence.
compile '' "$out/staged" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/StagedSeeds.kt" "$root/StagedFakes.kt" "$root/StagedChild.kt" "$root/StagedSeedsTest.kt"
java -cp "$out/staged:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar" org.otpanda.totp.StagedSeedsTestKt
if [ -n "${ANDROID_JAR:-}" ]; then
  compile "$ANDROID_JAR" "$out/staged-android" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$root/StagedSeeds.kt" "$root/AndroidStagedSeeds.kt"
  printf '%s\n' 'PASS inactive Android staged sealer and doc store compile (UNRUN: Keystore AES-GCM, noBackup and lock behavior unverified on a device)'
fi
