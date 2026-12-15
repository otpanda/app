#!/usr/bin/env bash
set -euo pipefail
: "${ANDROID_SERIAL:?}" "${ANDROID_HOME:?}"
[[ $ANDROID_SERIAL =~ ^emulator-[0-9]+$ ]]
[[ $(timeout 15s adb shell getprop ro.boot.qemu | tr -d '\r') == 1 ]]
[[ $(timeout 15s adb shell getprop ro.build.version.sdk | tr -d '\r') == 34 ]]
[[ $(timeout 15s adb shell getprop sys.boot_completed | tr -d '\r') == 1 ]]
work=$(mktemp -d)
trap 'timeout 15s adb uninstall org.otpanda.totp.fixture || true; rm -rf "$work"' EXIT
curl -fsSL --max-time 45 -o "$work/kotlin.zip" https://github.com/JetBrains/kotlin/releases/download/v2.0.20/kotlin-compiler-2.0.20.zip
printf '%s  %s\n' 5f5d2a8ad6a718a002acd0775b67a9e27035872fdbd4b0791e3cb3ea00095931 "$work/kotlin.zip" | sha256sum -c
unzip -q "$work/kotlin.zip" -d "$work"
lib="$work/kotlinc/lib"
jar="$ANDROID_HOME/platforms/android-35/android.jar"
bt="$ANDROID_HOME/build-tools/36.0.0"
root=tool/offline-totp
fx=tool/tmp-display-lease-567
java -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -classpath "$lib/kotlin-stdlib.jar:$jar" -d "$work/classes.jar" "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/AndroidSeedVault.kt" "$root/OwnerStateFileStore.kt" "$root/NativeCustody.kt" "$root/NativeCustodyChannel.kt" "$fx/DisplayLeaseFixture.kt"
mkdir "$work/dex"
"$bt/d8" --lib "$jar" --min-api 30 --output "$work/dex" "$work/classes.jar" "$lib/kotlin-stdlib.jar"
"$bt/aapt2" link -o "$work/base.apk" -I "$jar" --manifest "$fx/AndroidManifest.xml" --min-sdk-version 30 --target-sdk-version 34
(cd "$work/dex" && zip -q -j "$work/base.apk" classes*.dex)
"$bt/zipalign" -f 4 "$work/base.apk" "$work/aligned.apk"
keytool -genkeypair -keystore "$work/debug.jks" -storepass android -keypass android -alias fx -dname 'CN=OTPanda disposable fixture' -keyalg RSA -keysize 2048 -validity 2
"$bt/apksigner" sign --ks "$work/debug.jks" --ks-pass pass:android --key-pass pass:android --out "$work/fixture.apk" "$work/aligned.apk"
timeout 30s adb install -t "$work/fixture.apk"
timeout 90s adb shell am instrument -w org.otpanda.totp.fixture/.DisplayLeaseFixture | tr -d '\r' | tee "$work/run.log"
[[ $(sed 's/^INSTRUMENTATION_STATUS: stream=//' "$work/run.log" | grep -c '^DISPLAY_FIXTURE passed_keystore_controls$') == 1 ]]
grep -qx 'INSTRUMENTATION_CODE: -1' "$work/run.log"
python3 - "$work/run.log" <<'PY'
from pathlib import Path
import re, sys
text = Path(sys.argv[1]).read_text().replace("INSTRUMENTATION_STATUS: stream=", "")
rows = re.findall(r'^DISPLAY_FIXTURE timings_ms baseline=(\d+) first=(\d+) renew=(\d+) rollover=(\d+) entries=30$', text, re.M)
if len(rows) != 1:
    raise SystemExit('Missing timing sample for the 30-entry control.')
baseline, first, renew, rollover = map(int, rows[0])
if min(baseline, first, renew, rollover) <= 0 or max(first, renew, rollover) >= 2000:
    raise SystemExit('Native work alone leaves no room in the existing two-second UI read deadline.')
print('PASS synthetic real Keystore controls and native-only timing floor; app admission/UI latency not measured.')
PY
