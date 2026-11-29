#!/usr/bin/env bash
# Secure-lock runtime qualification of the AUTOMATIC device unlock (UNRUN until a booted API 34 emulator executes it). Debug only, disposable emulator only.
# Sets a throwaway screen-lock PIN on the emulator so the REAL AppLockHost shows the REAL BiometricPrompt, then watches what the real NativeAppLock widget does:
#   secure_cancel          : prompt appears by itself; BACK -> explicit choices, NO automatic passkey start, still exactly one prompt.
#   secure_success_resume  : prompt appears by itself; the PIN is entered on the real OS prompt -> unlocked with no second prompt; HOME and return -> a NEW lock entry gets ONE new prompt (BACK).
# The PIN is a fixed synthetic value on a throwaway emulator and is cleared on exit. No real user device. The passkey provider is NOT involved (a passkey start here is a failure).
# Usage (repo root, after tool/bootstrap.sh, one booted API 34 emulator): tool/android-lock-secure-qualification.sh OUT
# Env: EXPECT_API (34), DEVICE, PKG (app.otpanda), APK (skip the build). Pass/fail only from tool/android-lock-prompt/verify-secure.py. Harness errors are never a pass.
set -uo pipefail
OUT="${1:?usage: $0 OUT}"; mkdir -p "$OUT/shots"
root=$(cd "$(dirname "$0")/.." && pwd); fx="$root/tool/android-lock-prompt"
EXPECT_API="${EXPECT_API:-34}"; PKG="${PKG:-app.otpanda}"; PIN=2468
A=(adb); [ -n "${DEVICE:-}" ] && A=(adb -s "$DEVICE")
[ "$("${A[@]}" shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS FAIL: refusing non-emulator'; exit 2; }
api=$("${A[@]}" shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$api" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $api != $EXPECT_API"; exit 3; }
cd "$root"
python3 "$fx/check.py" || { echo 'HARNESS FAIL: source guard'; exit 4; }
python3 "$fx/install-fixture.py" || exit 4
if [ -z "${APK:-}" ]; then
  flutter build apk --debug --flavor google -t tool/android-lock-prompt/lock_fixture_main.dart > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; echo 'HARNESS FAIL: build'; exit 5; }
  APK=build/app/outputs/flutter-apk/app-google-debug.apk
fi
python3 "$fx/check-release-artifact.py" --expect-present "$APK" > "$OUT/debug-apk-contains-fixture.txt" 2>&1 || { cat "$OUT/debug-apk-contains-fixture.txt"; echo 'HARNESS FAIL: debug APK lacks the fixture classes'; exit 5; }
"${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true
"${A[@]}" install -t -r "$APK" > "$OUT/install.txt" 2>&1 || { cat "$OUT/install.txt"; echo 'HARNESS FAIL: install'; exit 6; }
cleanup(){ "${A[@]}" shell locksettings clear --old "$PIN" > "$OUT/clear-pin.txt" 2>&1; "${A[@]}" shell svc power stayon false >/dev/null 2>&1; "${A[@]}" shell am force-stop "$PKG"; "${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true; }
trap cleanup EXIT
"${A[@]}" shell input keyevent KEYCODE_WAKEUP; "${A[@]}" shell wm dismiss-keyguard; "${A[@]}" shell svc power stayon true; sleep 1
"${A[@]}" shell locksettings set-pin "$PIN" > "$OUT/set-pin.txt" 2>&1
"${A[@]}" shell locksettings get-disabled > "$OUT/lock-disabled.txt" 2>&1
# Readback: the device must really be secure now, else the prompt path is not what this run claims.
"${A[@]}" shell dumpsys trust 2>/dev/null | tr -d '\r' > "$OUT/trust.txt"
sec=$("${A[@]}" shell locksettings verify --old "$PIN" 2>&1 | tr -d '\r')
echo "$sec" > "$OUT/verify-pin.txt"
case "$sec" in *"successfully"*|*"Lock credential verified"*) PINSET=OK;; *) PINSET=FAIL;; esac
"${A[@]}" shell am force-stop com.google.android.apps.nexuslauncher; "${A[@]}" shell input keyevent KEYCODE_HOME; sleep 4
"${A[@]}" logcat -b crash -c; : > "$OUT/fixture.log"; echo "API=$api" >> "$OUT/fixture.log"; echo "PINSET=$PINSET" >> "$OUT/fixture.log"
hostact="$PKG/app.otpanda.fixture.LockPromptHostActivity"
mark(){ "${A[@]}" shell log -t LOCKFX "ev=mark scenario=$1 name=$2 $3"; }
focus_of(){ "${A[@]}" shell dumpsys window displays 2>&1 | tr -d '\r' | grep -m1 mCurrentFocus | sed 's/.*{[^ ]* [^ ]* //; s/}.*//' | tr -c 'A-Za-z0-9._/\n' '_'; }
prompt_check(){ # scenario label: the REAL OS prompt carries our title text
  local s="$1" l="$2"
  "${A[@]}" shell uiautomator dump /sdcard/lockfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/lockfx-ui.xml "$OUT/ui-$s-$l.xml" >/dev/null 2>&1 || : > "$OUT/ui-$s-$l.xml"
  mark "$s" FOCUS_$l "value=$(focus_of)"
  if grep -q 'Unlock OTPanda' "$OUT/ui-$s-$l.xml"; then mark "$s" PROMPT_$l value=yes; else mark "$s" PROMPT_$l value=no; fi
  local p="$OUT/shots/$s-$l.png"; "${A[@]}" exec-out screencap -p > "$p"
  [ "$(head -c4 "$p" | tail -c3)" = PNG ] && [ "$(stat -c%s "$p")" -gt 2000 ] && mark "$s" SHOT_OK "file=$s-$l.png"
}
run(){ # scenario steps...
  local s="$1"; shift
  "${A[@]}" shell am force-stop "$PKG"; "${A[@]}" shell run-as "$PKG" rm -f no_backup/local-app-lock-v1; "${A[@]}" logcat -b all -c; sleep 1
  mark "$s" BEGIN ""
  "${A[@]}" shell am start -W -f 0x10008000 -n "$hostact" --es scenario "$s" --es action auto_secure --es mode dart --ei cancel_ms 0 > "$OUT/start-$s.txt" 2>&1
  if ! grep -q 'Status: ok' "$OUT/start-$s.txt" || grep -qi 'Exception\|Error:' "$OUT/start-$s.txt"; then cat "$OUT/start-$s.txt"; echo 'HARNESS FAIL: launch'; exit 8; fi
  for step in "$@"; do
    case "$step" in
      wait*) sleep "${step#wait}";;
      p1) prompt_check "$s" P1;;
      p2) prompt_check "$s" P2;;
      back) mark "$s" BACK ""; "${A[@]}" shell input keyevent KEYCODE_BACK;;
      pin) mark "$s" PIN_ENTERED ""; "${A[@]}" shell input text "$PIN"; sleep 1; "${A[@]}" shell input keyevent KEYCODE_ENTER;;
      home) mark "$s" HOME ""; "${A[@]}" shell input keyevent KEYCODE_HOME;;
      return) mark "$s" RETURN ""; "${A[@]}" shell am start -W -f 0x20000000 -n "$hostact" >> "$OUT/start-$s.txt" 2>&1;;
    esac
  done
  echo "== scenario $s" >> "$OUT/fixture.log"
  "${A[@]}" logcat -d -b all -v threadtime | tr -d '\r' > "$OUT/logcat-$s.txt"
  grep 'LOCKFX' "$OUT/logcat-$s.txt" | grep 'ev=' >> "$OUT/fixture.log"
}
run secure_cancel wait10 p1 back wait8
run secure_success_resume wait10 p1 pin wait8 home wait3 return wait8 p2 back wait8
"${A[@]}" logcat -d -b crash 2>&1 | tr -d '\r' > "$OUT/logcat-crash.txt"
grep -qi 'FATAL\|ANR\|not responding' "$OUT/logcat-crash.txt" && echo 'CRASH=yes' >> "$OUT/fixture.log"
python3 "$fx/verify-secure.py" "$OUT/fixture.log" "$EXPECT_API"
