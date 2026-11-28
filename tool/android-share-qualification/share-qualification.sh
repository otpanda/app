#!/usr/bin/env bash
# Android share-sheet runtime qualification on a disposable emulator.
# The REAL SharingPage with its REAL default share function (share_plus) runs from the debug-only fixture
# entry. The fixture presses the real Share button; the real Android chooser opens; this script observes it
# (resumed activity via dumpsys + uiautomator dump of the chooser) and closes it with BACK. It NEVER taps,
# swipes or types inside the chooser, so no recipient is ever selected and nothing is sent. Then it waits for
# the app to report no clipboard write / no fallback notice / Share usable again, and repeats once (retry).
# No network, server or real account: synthetic invite data only.
# Evidence under OUT: fixture.log (SHAREFX lines + HARNESS marks), ui-chooser-N.xml, activity-N.txt,
# logcat-*.txt, crash.log, build.log.
# Usage (repo root, after tool/bootstrap.sh, one booted emulator): tool/android-share-qualification/share-qualification.sh OUT
# Env: EXPECT_API (34), DEVICE, PKG (app.otpanda), APK (skip the build).
# Pass/fail comes ONLY from verify-log.py. Build/install/launch failures are HARNESS failures, never evidence.
set -uo pipefail
OUT="${1:?usage: $0 OUT}"; mkdir -p "$OUT"
root=$(cd "$(dirname "$0")/../.." && pwd); fx="$root/tool/android-share-qualification"
EXPECT_API="${EXPECT_API:-34}"; PKG="${PKG:-app.otpanda}"
A=(adb); [ -n "${DEVICE:-}" ] && A=(adb -s "$DEVICE")
must(){ "$@" || { echo "HARNESS FAIL: $*"; exit 8; }; }
[ "$("${A[@]}" shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS FAIL: refusing non-emulator'; exit 2; }
api=$("${A[@]}" shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$api" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $api != $EXPECT_API"; exit 3; }
cd "$root"
if [ -z "${APK:-}" ]; then
  flutter build apk --debug --flavor google -t tool/android-share-qualification/share_fixture_main.dart > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; echo 'HARNESS FAIL: build'; exit 5; }
  APK=build/app/outputs/flutter-apk/app-google-debug.apk
fi
"${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true
must "${A[@]}" install -t -r "$APK"
"${A[@]}" shell input keyevent KEYCODE_WAKEUP; "${A[@]}" shell wm dismiss-keyguard; sleep 1
: > "$OUT/fixture.log"; : > "$OUT/crash.log"; echo "API=$api" >> "$OUT/fixture.log"
must "${A[@]}" logcat -c; must "${A[@]}" logcat -b crash -c
mark(){ echo "HARNESS ev=mark name=$1 n=$2 value=$3" >> "$OUT/fixture.log"; }
fxlog(){ "${A[@]}" logcat -d -s flutter:I 2>/dev/null | grep 'SHAREFX' ; }
collect(){
  fxlog >> "$OUT/fixture.log"
  "${A[@]}" logcat -d > "$OUT/logcat-$1.txt" 2>&1 || true
  "${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
  "${A[@]}" logcat -c; "${A[@]}" logcat -b crash -c
}
# Waits for a fixture log line matching $1 (grep -E), up to $2 seconds.
await_log(){
  local i
  for i in $(seq 1 "$(( $2 / 2 ))"); do
    fxlog | grep -Eq "$1" && return 0
    sleep 2
  done
  return 1
}
# ANR on OUR package is a failure. Any other system dialog is reported, never tapped (no input in this harness
# except the keyevents below).
check_screen(){
  "${A[@]}" shell uiautomator dump /sdcard/sharefx-ui.xml >/dev/null 2>&1
  "${A[@]}" pull /sdcard/sharefx-ui.xml "$OUT/ui-$1.xml" >/dev/null 2>&1 || : > "$OUT/ui-$1.xml"
  "${A[@]}" shell screencap -p /sdcard/sharefx.png; "${A[@]}" pull /sdcard/sharefx.png "$OUT/screen-$1.png"
  if grep -q 'android:id/aerr_' "$OUT/ui-$1.xml" 2>/dev/null; then
    if grep -q 'OTPanda\|app.otpanda' "$OUT/ui-$1.xml"; then collect "anr-$1"; echo "FAIL: ANR dialog on the app under test at $1"; exit 12; fi
    collect "env-$1"
    echo "ENV FAIL: system ANR dialog at $1 (see ui-$1.xml); no recovery attempted"; exit 13
  fi
}
check_screen boot
must "${A[@]}" shell am start -n "$PKG/app.otpanda.MainActivity"
await_log 'name=dialog_open' 90 || { collect launch; echo 'FAIL: invite dialog never opened; evidence retained'; exit 14; }

for n in 1 2; do
  await_log "name=share_tap n=$n " 60 || { collect "share$n"; echo "FAIL: share tap $n never happened"; exit 15; }
  # Wait for a chooser/resolver activity to be the resumed one. Observation only.
  seen=no
  for i in $(seq 1 15); do
    "${A[@]}" shell dumpsys activity activities > "$OUT/activity-$n.txt" 2>&1
    if grep -E 'topResumedActivity|mResumedActivity|ResumedActivity' "$OUT/activity-$n.txt" | grep -Eq 'ChooserActivity|ResolverActivity'; then seen=yes; break; fi
    sleep 1
  done
  mark chooser_foreground "$n" "$seen"
  [ "$seen" = yes ] || { collect "chooser$n"; echo "FAIL: chooser $n never reached the foreground"; exit 16; }
  check_screen "chooser-$n"
  # Close with BACK only. This is the cancel path. No recipient is selected.
  must "${A[@]}" shell input keyevent KEYCODE_BACK
  mark back_pressed "$n" yes
  await_log "name=after_share n=$n " 60 || { collect "after$n"; echo "FAIL: app did not report after chooser $n"; exit 17; }
  sleep 2
  check_screen "after-$n"
  if [ "$n" = 1 ]; then must "${A[@]}" shell run-as "$PKG" touch files/sharefx-next; fi
done
await_log 'name=done' 30 || true
mark tap_in_chooser 0 none
collect run
python3 "$fx/verify-log.py" "$OUT/fixture.log" "$EXPECT_API" "$OUT" && echo PASS || { echo FAIL; exit 7; }
