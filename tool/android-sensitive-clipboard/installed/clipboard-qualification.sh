#!/usr/bin/env bash
# Installed sensitive-clipboard qualification on a disposable emulator.
# The REAL SensitiveClipboardHost runs as registered by the REAL MainActivity (extended by the
# debug-only fixture activity). Synthetic strings only; no network, server or account.
# Evidence under OUT: fixture.log (CLPFX logcat), logcat-run.txt, crash.log, build.log.
# Usage (repo root, after tool/bootstrap.sh, one booted emulator): clipboard-qualification.sh OUT
# Env: EXPECT_API (required), FLAVOR (google|fdroid, default google), DEVICE, PKG (app.otpanda), APK.
# Pass/fail comes ONLY from verify-log.py. Build/install/launch failures are HARNESS failures.
set -uo pipefail
OUT="${1:?usage: $0 OUT}"; mkdir -p "$OUT"
root=$(cd "$(dirname "$0")/../../.." && pwd); fx="$root/tool/android-sensitive-clipboard/installed"
EXPECT_API="${EXPECT_API:?set EXPECT_API}"; PKG="${PKG:-app.otpanda}"; FLAVOR="${FLAVOR:-google}"
A=(adb); [ -n "${DEVICE:-}" ] && A=(adb -s "$DEVICE")
must(){ "$@" || { echo "HARNESS FAIL: $*"; exit 8; }; }
[ "$("${A[@]}" shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS FAIL: refusing non-emulator'; exit 2; }
api=$("${A[@]}" shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$api" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $api != $EXPECT_API"; exit 3; }
cd "$root"
python3 "$fx/install-fixture.py" || { echo 'HARNESS FAIL: install-fixture'; exit 4; }
if [ -z "${APK:-}" ]; then
  flutter build apk --debug --flavor "$FLAVOR" -t tool/android-sensitive-clipboard/installed/clipboard_fixture_main.dart > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; echo 'HARNESS FAIL: build'; exit 5; }
  APK="build/app/outputs/flutter-apk/app-$FLAVOR-debug.apk"
fi
"${A[@]}" uninstall "$PKG" > "$OUT/uninstall.txt" 2>&1 || true
must "${A[@]}" install -t -r "$APK"
# Evidence snapshot of what the system thinks is focused: window focus, resumed activity, a screenshot
# and a uiautomator dump. Taken before launch, after launch and at the end, so a focus failure is
# diagnosable from the artifact. Evidence only: it never decides pass/fail.
snap(){
  { echo "== $1 $(date -u +%T)"; "${A[@]}" shell dumpsys window 2>>"$OUT/harness-errors.log" | grep -E 'mCurrentFocus|mFocusedApp|mFocusedWindow|isKeyguardShowing|mDreamingLockscreen|mShowingDream' ;
    "${A[@]}" shell dumpsys activity activities 2>>"$OUT/harness-errors.log" | grep -E 'topResumedActivity|ResumedActivity' ; } >> "$OUT/focus-$1.txt" 2>&1
  "${A[@]}" shell screencap -p "/sdcard/clpfx-$1.png" >>"$OUT/harness-commands.log" 2>&1 && "${A[@]}" pull "/sdcard/clpfx-$1.png" "$OUT/screen-$1.png" >>"$OUT/harness-commands.log" 2>&1 || true
  "${A[@]}" shell uiautomator dump "/sdcard/clpfx-$1.xml" >>"$OUT/harness-commands.log" 2>&1 && "${A[@]}" pull "/sdcard/clpfx-$1.xml" "$OUT/ui-$1.xml" >>"$OUT/harness-commands.log" 2>&1 || : > "$OUT/ui-$1.xml"
}
app_focused(){ "${A[@]}" shell dumpsys window 2>>"$OUT/harness-errors.log" | grep -E 'mCurrentFocus' | grep -q "$PKG/app.otpanda.fixture.ClipboardFixtureActivity"; }
# Environment bring-up, not evidence: screen on and kept on, keyguard dismissed, shade collapsed, back on the
# launcher. A system ANR dialog over the app is recovered with one bounded tap on "Wait" for an UNRELATED
# package only (same rule as the contacts harness); an ANR naming our own package fails the run.
bring_up(){
  must "${A[@]}" shell svc power stayon true
  "${A[@]}" shell input keyevent KEYCODE_WAKEUP; sleep 1
  "${A[@]}" shell wm dismiss-keyguard; sleep 1
  "${A[@]}" shell input keyevent 82; sleep 1
  "${A[@]}" shell cmd statusbar collapse >>"$OUT/harness-commands.log" 2>&1 || true
  "${A[@]}" shell input keyevent KEYCODE_HOME; sleep 2
}
clear_anr(){
  "${A[@]}" shell uiautomator dump /sdcard/clpfx-anr.xml >>"$OUT/harness-commands.log" 2>&1; "${A[@]}" pull /sdcard/clpfx-anr.xml "$OUT/ui-anrcheck-$1.xml" >>"$OUT/harness-commands.log" 2>&1 || return 0
  grep -q 'android:id/aerr_' "$OUT/ui-anrcheck-$1.xml" 2>>"$OUT/harness-errors.log" || return 0
  if grep -q 'OTPanda\|app.otpanda' "$OUT/ui-anrcheck-$1.xml"; then echo "FAIL: ANR dialog on the app under test ($1)"; exit 12; fi
  local xy x y rest
  if xy=$(python3 "$root/tool/android-contacts-qualification/tap-entry.py" "$OUT/ui-anrcheck-$1.xml" 'android:id/aerr_wait' 'Wait' 'android'); then
    x=${xy%% *}; rest=${xy#* }; y=${rest%% *}
    must "${A[@]}" shell input tap "$x" "$y"; echo "anr_recovery=wait at=$1" >> "$OUT/focus-$1.txt"; sleep 5
  fi
}
bring_up; clear_anr before; snap before
: > "$OUT/fixture.log"; : > "$OUT/crash.log"
echo "API=$api" >> "$OUT/fixture.log"; echo "FLAVOR=$FLAVOR" >> "$OUT/fixture.log"
must "${A[@]}" logcat -c; must "${A[@]}" logcat -b crash -c
# Launch, then require the SYSTEM to report the fixture activity as the focused window (up to 3 launches,
# 30s each) before trusting the run. The fixture itself still waits for real window focus and fails
# closed when the clipboard stays unreadable; nothing here pretends the app is focused.
focused=no
for attempt in 1 2 3; do
  "${A[@]}" logcat -d > "$OUT/logcat-before-attempt$attempt.txt" 2>&1 || true
  "${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
  "${A[@]}" logcat -c; "${A[@]}" logcat -b crash -c
  must "${A[@]}" shell am force-stop "$PKG"; sleep 1
  must "${A[@]}" shell am start -W -n "$PKG/app.otpanda.fixture.ClipboardFixtureActivity"
  for i in $(seq 1 15); do app_focused && { focused=yes; break; }; sleep 2; done
  snap "launch$attempt"
  [ "$focused" = yes ] && break
  clear_anr "launch$attempt"; bring_up
done
echo "system_focus=$focused attempts=$attempt" >> "$OUT/fixture.log"
if [ "$focused" != yes ]; then
  echo "FAIL: system never reported $PKG fixture as the focused window (see focus-*.txt, screen-*.png, ui-*.xml)"
  "${A[@]}" logcat -d > "$OUT/logcat-run.txt" 2>&1 || true; "${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
  exit 15
fi
for i in $(seq 1 40); do
  "${A[@]}" logcat -d -s CLPFX:I 2>"$OUT/logcat-poll-errors.txt" | grep -q 'name=done' && break
  sleep 2
done
snap end
"${A[@]}" logcat -d -s CLPFX:I >> "$OUT/fixture.log" 2>&1
"${A[@]}" logcat -d > "$OUT/logcat-run.txt" 2>&1 || true
"${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
python3 "$fx/verify-log.py" "$OUT/fixture.log" "$EXPECT_API" "$FLAVOR" "$OUT" && echo PASS || { echo FAIL; exit 7; }
