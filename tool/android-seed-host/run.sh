#!/usr/bin/env bash
# Disposable emulator only. Real Flutter engine, production composition, synthetic owner.
set -euo pipefail
out=${1:-seed-host-out}; mkdir -p "$out"
flavor=${2:-google}; [[ $flavor == google || $flavor == fdroid ]]
apk="build/app/outputs/flutter-apk/app-$flavor-debug.apk"
[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS non-emulator'; exit 2; }
python3 tool/android-seed-host/install.py
flutter build apk --debug --flavor "$flavor" -t tool/android-seed-host/fixture_main.dart > "$out/build.log" 2>&1
adb uninstall app.otpanda > "$out/uninstall-before.txt" 2>&1 || true
adb install -t "$apk" > "$out/install.txt" 2>&1
installed=$(adb shell pm path app.otpanda | tr -d '\r')
[[ $installed == package:/data/app/*/base.apk && $installed != *$'\n'* ]]
adb pull "${installed#package:}" "$out/installed.apk" > "$out/pull-installed.txt" 2>&1
cmp -s "$apk" "$out/installed.apk"
git rev-parse HEAD > "$out/commit.txt"
printf '%s\n' "$flavor" > "$out/flavor.txt"
sha256sum "$apk" "$out/installed.apk" > "$out/apk-sha256.txt"
rm "$out/installed.apk"
trap 'adb uninstall app.otpanda > "$out/uninstall-after.txt" 2>&1 || true' EXIT
# Disposable launcher can ANR during first Google services startup. Reset only
# this test emulator launcher before collecting any app proof.
adb shell am force-stop com.google.android.apps.nexuslauncher
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
adb shell input keyevent KEYCODE_HOME
sleep 5
for phase in create restart atomic-reopen receipt-create receipt-recover receipt-final empty-complete empty-reopen empty-fresh; do
  if [[ $phase == receipt-create || $phase == empty-fresh ]]; then
    adb shell pm clear app.otpanda > "$out/clear-for-$phase.txt"
    tr -d '\r' < "$out/clear-for-$phase.txt" | grep -qx 'Success'
  fi
  adb shell am force-stop app.otpanda
  test -z "$(adb shell pidof app.otpanda | tr -d '\r\n')"
  adb logcat -c
  # A cleared install can drop its first start while the package is still being
  # reconciled. Retry the launch and require a confirmed start before polling.
  started=0
  for launch in 1 2 3 4; do
    adb shell am start -W -n app.otpanda/app.otpanda.seedfixture.SeedHostActivity --es phase "$phase" > "$out/start-$phase.txt" 2>&1 || true
    if tr -d '\r' < "$out/start-$phase.txt" | grep -qx 'Status: ok'; then started=1; break; fi
    sleep 3
  done
  test "$started" = 1 || { echo "HARNESS $phase did not start"; exit 3; }
  for i in $(seq 1 40); do
    adb logcat -d -s SEEDFX:I '*:S' > "$out/$phase.log"
    if grep -q 'CHECK phase_complete true' "$out/$phase.log"; then break; fi
    if grep -q 'CHECK .* false' "$out/$phase.log"; then break; fi
    sleep 1
  done
  adb shell pidof app.otpanda | tr -d '\r' > "$out/pid-$phase.txt"
  sleep 2
  grep -q 'CHECK ' "$out/$phase.log" || { echo "HARNESS $phase produced no checks"; exit 4; }
  adb shell uiautomator dump /sdcard/seedfx-ui.xml > "$out/ui-dump-$phase.txt"
  adb pull /sdcard/seedfx-ui.xml "$out/ui-$phase.xml" > "$out/ui-pull-$phase.txt" 2>&1
  adb exec-out screencap -p > "$out/$phase.png"
  adb logcat -d -b crash > "$out/crash-$phase.txt"
done
python3 tool/android-seed-host/verify.py "$out" "${GITHUB_SHA:-$(git rev-parse HEAD)}" "$flavor"
