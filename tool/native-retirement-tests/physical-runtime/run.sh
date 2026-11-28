#!/usr/bin/env bash
# Disposable physical helper APK only, synthetic data. No production installation.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
: "${EXPECT_API:?}" "${ANDROID_HOME:?}" "${GRADLE_LIB:?}" "${FLUTTER_JAR:?}" "${ANDROID_JAR:?}" "${JAVA_HOME:?}"
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$PATH"
out=${1:-physical-helper-out}; mkdir -p "$out"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
export FIXTURE_CLASSES="$work/classes"
bash "$here/compile.sh"
bt=$(ls -d "$ANDROID_HOME"/build-tools/*/ | sort -V | tail -1)
(cd "$work/classes" && jar cf "$work/classes.jar" .)
mkdir "$work/dex"
"${bt}d8" --lib "$ANDROID_JAR" --lib "$FLUTTER_JAR" --min-api 30 --output "$work/dex" "$work/classes.jar" "$GRADLE_LIB/kotlin-stdlib-2.0.20.jar"
"${bt}aapt2" link -o "$work/base.apk" -I "$ANDROID_JAR" --manifest "$here/AndroidManifest.xml" --min-sdk-version 30 --target-sdk-version 34
(cd "$work/dex" && zip -q -j "$work/base.apk" classes*.dex)
"${bt}zipalign" -f 4 "$work/base.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.jks" -storepass android -keypass android -alias fx -dname 'CN=OTPanda synthetic helper fixture' -keyalg RSA -keysize 2048 -validity 2 > "$out/keytool.txt" 2>&1
"${bt}apksigner" sign --ks "$work/debug.jks" --ks-pass pass:android --key-pass pass:android --out "$out/physical-helper.apk" "$work/aligned.apk"
actual=$(adb shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$actual" = "$EXPECT_API" ] || { echo 'Wrong emulator API'; exit 1; }
adb uninstall app.otpanda.physicalfixture > "$out/uninstall.txt" 2>&1 || true
adb install -t "$out/physical-helper.apk" > "$out/install.txt" 2>&1
: > "$out/fixture.log"
for phase in ${PHYSICAL_PHASES:-ph-provision ph-restart ph-denied ph-faults ph-path-faults ph-delete ph-replay ph-cleanup}; do
  echo "== phase $phase" >> "$out/fixture.log"
  adb shell am force-stop app.otpanda.physicalfixture
  adb shell am instrument -w -e phase "$phase" app.otpanda.physicalfixture/.PhysicalFixtureRunner > "$out/instrument-$phase.txt" 2>&1 || true
  python3 "$root/tool/offline-totp/runtime/extract-instrument.py" "$phase" "$EXPECT_API" < "$out/instrument-$phase.txt" >> "$out/fixture.log"
done
python3 "${PHYSICAL_VERIFIER:-$here/verify.py}" "$out/fixture.log" "$EXPECT_API"
