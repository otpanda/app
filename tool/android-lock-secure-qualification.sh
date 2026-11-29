#!/usr/bin/env bash
# Secure-lock runtime qualification of the AUTOMATIC device unlock (UNRUN until a booted API 34 emulator executes it). Debug only, disposable emulator only.
# Sets a throwaway screen-lock PIN on the emulator so the REAL AppLockHost shows the REAL BiometricPrompt, then watches what the real NativeAppLock widget does:
#   secure_cancel          : prompt appears by itself; the OS prompt's own cancel scrim is tapped (found in the uiautomator dump, never blind BACK) -> explicit choices, NO automatic passkey start, still exactly one prompt.
#   secure_grace_quick     : prompt appears by itself; the PIN is entered on the real OS prompt -> unlocked; HOME, 5 s away, return -> still unlocked, NO new prompt (one-minute grace).
#   secure_grace_expired   : same unlock; HOME, 66 s away, return -> a NEW lock entry gets exactly ONE new prompt (cancelled by tapping its scrim).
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
take_shot(){ # scenario label: positive-length PNG or an explicit SHOT_FAIL with the reason
  local s="$1" l="$2" p="$OUT/shots/$1-$2.png"
  "${A[@]}" exec-out screencap -p > "$p" 2> "$OUT/shots/$s-$l.stderr"
  if [ "$(head -c4 "$p" | tail -c3)" = PNG ] && [ "$(stat -c%s "$p")" -gt 2000 ]; then mark "$s" SHOT_OK "file=$s-$l.png bytes=$(stat -c%s "$p")"
  else mark "$s" SHOT_FAIL "file=$s-$l.png bytes=$(stat -c%s "$p") stderr=$(head -c120 "$OUT/shots/$s-$l.stderr" | tr -c 'A-Za-z0-9._:=-\n' '_')"; fi
}
prompt_check(){ # scenario label: the REAL OS prompt carries our title text. The prompt is a secure system window: the OS blanks screencap while it shows (a 0-byte PNG in the a6e artifact), so no shot is attempted then.
  local s="$1" l="$2" shown=no
  "${A[@]}" shell uiautomator dump /sdcard/lockfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/lockfx-ui.xml "$OUT/ui-$s-$l.xml" >/dev/null 2>&1 || : > "$OUT/ui-$s-$l.xml"
  mark "$s" FOCUS_$l "value=$(focus_of)"
  grep -q 'Unlock OTPanda' "$OUT/ui-$s-$l.xml" && shown=yes
  mark "$s" PROMPT_$l value=$shown
  if [ "$shown" = yes ]; then mark "$s" SHOT_SKIPPED_OS_PROMPT "label=$l"; else take_shot "$s" "$l"; fi
}
shot_after(){ # scenario label: app window with no OS prompt on top; also records whether the explicit choices are in the UI tree
  local s="$1" l="$2"
  "${A[@]}" shell uiautomator dump /sdcard/lockfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/lockfx-ui.xml "$OUT/ui-$s-$l.xml" >/dev/null 2>&1 || : > "$OUT/ui-$s-$l.xml"
  if grep -q 'Unlock OTPanda' "$OUT/ui-$s-$l.xml"; then mark "$s" PROMPT_STILL_SHOWN "label=$l"; fi
  if grep -q 'Try again' "$OUT/ui-$s-$l.xml" && grep -q 'Use passkey' "$OUT/ui-$s-$l.xml"; then mark "$s" CHOICES_IN_UI "label=$l"; fi
  take_shot "$s" "$l"
}
wait_ev(){ # scenario event-name: wait (max 40s) for the REAL callback event in logcat, not a timer
  local s="$1" ev="$2"
  for _ in $(seq 1 40); do "${A[@]}" logcat -d -b all 2>/dev/null | grep LOCKFX | grep "scenario=$s" | grep -q "ev=$ev " && { mark "$s" SEEN_$ev ""; return 0; }; sleep 1; done
  mark "$s" TIMEOUT_$ev ""; return 0
}
ime_shown(){ "${A[@]}" shell dumpsys input_method 2>/dev/null | tr -d '\r' | grep -Eq 'mInputShown=true|mImeWindowVis=0x[1-9a-f]|isInputViewShown=true'; }
prompt_gone(){ # fresh uiautomator dump no longer has the OS prompt title
  "${A[@]}" shell uiautomator dump /sdcard/lockfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/lockfx-ui.xml "$OUT/ui-$1-cancel$2.xml" >/dev/null 2>&1 || : > "$OUT/ui-$1-cancel$2.xml"
  test -s "$OUT/ui-$1-cancel$2.xml" && grep -q '<hierarchy' "$OUT/ui-$1-cancel$2.xml" && ! grep -q 'Unlock OTPanda' "$OUT/ui-$1-cancel$2.xml"
}
cancel_prompt(){ # a6e artifact: the scrim tap at y=2016 landed on the soft keyboard (input log: Interaction with InputMethod) and nothing cancelled. So: hide the keyboard first, tap the OS scrim, verify the prompt really went, else the OS back gesture. Every action and result is marked; the pass still needs the real not_verified callback.
  local s="$1" l="$2" n xy
  for n in 1 2 3; do
    if ime_shown; then mark "$s" IME_HIDE "n=$n"; "${A[@]}" shell input keyevent KEYCODE_BACK; sleep 2; fi
    if xy=$(python3 "$fx/tap-cancel.py" "$OUT/ui-$s-cancel$l.xml" 2>/dev/null || python3 "$fx/tap-cancel.py" "$OUT/ui-$s-P$l.xml"); then
      mark "$s" TAP_CANCEL "n=$n xy=${xy// /,}"; "${A[@]}" shell input tap $xy; sleep 3
    else mark "$s" CANCEL_CONTROL_MISSING "n=$n"; fi
    if prompt_gone "$s" "$l"; then mark "$s" CANCEL_GONE "n=$n"; return 0; fi
    mark "$s" TAP_NO_EFFECT "n=$n"
    mark "$s" BACK_CANCEL "n=$n"; "${A[@]}" shell input keyevent KEYCODE_BACK; sleep 3
    if prompt_gone "$s" "$l"; then mark "$s" CANCEL_GONE "n=$n"; return 0; fi
  done
  mark "$s" CANCEL_FAILED ""
}
run(){ # scenario steps...
  local s="$1"; shift
  "${A[@]}" shell am force-stop "$PKG"; "${A[@]}" shell run-as "$PKG" rm -f no_backup/local-app-lock-v1; "${A[@]}" logcat -b all -c; sleep 1
  mark "$s" BEGIN ""
  "${A[@]}" shell am start -W -f 0x10008000 -n "$hostact" --es scenario "$s" --es action auto_secure --es mode dart --ei cancel_ms 0 --ez capture true > "$OUT/start-$s.txt" 2>&1
  if ! grep -q 'Status: ok' "$OUT/start-$s.txt" || grep -qi 'Exception\|Error:' "$OUT/start-$s.txt"; then cat "$OUT/start-$s.txt"; echo 'HARNESS FAIL: launch'; exit 8; fi
  for step in "$@"; do
    case "$step" in
      wait*) sleep "${step#wait}";;
      p1) prompt_check "$s" P1;;
      p2) prompt_check "$s" P2;;
      shotC) shot_after "$s" C;;
      cancel1) cancel_prompt "$s" 1;;
      cancel2) cancel_prompt "$s" 2;;
      waitev:*) wait_ev "$s" "${step#waitev:}";;
      pin) mark "$s" PIN_ENTERED ""; "${A[@]}" shell input text "$PIN"; sleep 1; "${A[@]}" shell input keyevent KEYCODE_ENTER;;
      home) mark "$s" HOME ""; "${A[@]}" shell input keyevent KEYCODE_HOME;;
      return) mark "$s" RETURN ""; "${A[@]}" shell am start -W -f 0x20000000 -n "$hostact" >> "$OUT/start-$s.txt" 2>&1;;
    esac
  done
  echo "== scenario $s" >> "$OUT/fixture.log"
  "${A[@]}" logcat -d -b all -v threadtime | tr -d '\r' > "$OUT/logcat-$s.txt"
  grep 'LOCKFX' "$OUT/logcat-$s.txt" | grep 'ev=' >> "$OUT/fixture.log"
}
run secure_cancel wait10 p1 cancel1 waitev:dart_auto_done wait2 shotC wait2
run secure_grace_quick wait10 p1 pin waitev:dart_auto_done wait3 home wait5 return wait8 p2 waitev:dart_auto_done2 wait4
run secure_grace_expired wait10 p1 pin waitev:dart_auto_done wait3 home wait66 return wait6 p2 cancel2 waitev:dart_auto_done2 wait2 shotC wait2
"${A[@]}" logcat -d -b crash 2>&1 | tr -d '\r' > "$OUT/logcat-crash.txt"
grep -qi 'FATAL\|ANR\|not responding' "$OUT/logcat-crash.txt" && echo 'CRASH=yes' >> "$OUT/fixture.log"
python3 "$fx/verify-secure.py" "$OUT/fixture.log" "$EXPECT_API"
