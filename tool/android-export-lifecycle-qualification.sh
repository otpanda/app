#!/usr/bin/env bash
# Runtime qualification of the export lifecycle fix against the REAL Credential Manager sheet (UNRUN until a booted API 34 emulator executes it).
# Debug-only, disposable emulator only. The real MainActivity + real PasskeyHost + real ExportCodesPage run; the entry source, the saver and the credential provider are
# FIXTURES (see tool/android-export-lifecycle/README.md). No account, key, seed, server or SAF chooser is involved.
# Usage (repo root, after tool/bootstrap.sh, one booted emulator): tool/android-export-lifecycle-qualification.sh OUT
# Env: EXPECT_API (34), DEVICE, PKG (app.otpanda), APK (skip the build), EXPECT_COMPLETION (1 default; 0 gates safety only).
# Pass/fail comes ONLY from tool/android-export-lifecycle/verify-export-log.py. Build/install/enable/launch failures are HARNESS failures, never evidence.
set -uo pipefail
OUT="${1:?usage: $0 OUT}"; mkdir -p "$OUT/shots"
root=$(cd "$(dirname "$0")/.." && pwd); fx="$root/tool/android-export-lifecycle"; lk="$root/tool/android-lock-prompt"
EXPECT_API="${EXPECT_API:-34}"; PKG="${PKG:-app.otpanda}"
A=(adb); [ -n "${DEVICE:-}" ] && A=(adb -s "$DEVICE")
[ "$("${A[@]}" shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS FAIL: refusing non-emulator'; exit 2; }
api=$("${A[@]}" shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$api" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $api != $EXPECT_API"; exit 3; }
cd "$root"
python3 "$lk/check.py" || { echo 'HARNESS FAIL: lock fixture source guard'; exit 4; }
python3 "$fx/check.py" || { echo 'HARNESS FAIL: export fixture source guard'; exit 4; }
python3 "$lk/install-fixture.py" || exit 4
if [ -z "${APK:-}" ]; then
  flutter build apk --debug --flavor google -t tool/android-export-lifecycle/export_fixture_main.dart > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; echo 'HARNESS FAIL: build'; exit 5; }
  APK=build/app/outputs/flutter-apk/app-google-debug.apk
fi
python3 "$lk/check-release-artifact.py" --expect-present "$APK" > "$OUT/debug-apk-contains-fixture.txt" 2>&1 || { cat "$OUT/debug-apk-contains-fixture.txt"; echo 'HARNESS FAIL: debug APK lacks the fixture classes'; exit 5; }
"${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true
"${A[@]}" install -t -r "$APK" > "$OUT/install.txt" 2>&1 || { cat "$OUT/install.txt"; echo 'HARNESS FAIL: install'; exit 6; }
"${A[@]}" shell input keyevent KEYCODE_WAKEUP; "${A[@]}" shell wm dismiss-keyguard; sleep 1
comp="$PKG/app.otpanda.fixture.SyntheticProviderService"
cur=$("${A[@]}" shell settings get secure credential_service | tr -d '\r\n')
case "$cur" in null|"") new="$comp";; *"$comp"*) new="$cur";; *) new="$cur:$comp";; esac
"${A[@]}" shell settings put secure credential_service "$new"
back=$("${A[@]}" shell settings get secure credential_service | tr -d '\r\n')
{ echo "before=$cur"; echo "after=$back"; echo "primary=$("${A[@]}" shell settings get secure credential_service_primary | tr -d '\r\n')"; } > "$OUT/credential_service.txt"
case "$back" in *"$comp"*) ;; *) echo 'HARNESS FAIL: provider enablement readback does not contain the synthetic provider'; cat "$OUT/credential_service.txt"; exit 7;; esac
"${A[@]}" shell am force-stop com.google.android.apps.nexuslauncher
"${A[@]}" shell input keyevent KEYCODE_HOME; sleep 5
"${A[@]}" logcat -b crash -c; : > "$OUT/fixture.log"; echo "API=$api" >> "$OUT/fixture.log"; echo 'ENABLE=OK' >> "$OUT/fixture.log"
hostact="$PKG/app.otpanda.fixture.LockPromptHostActivity"
mark(){ "${A[@]}" shell log -t LOCKFX "ev=mark scenario=$1 name=$2 $3"; }
focus_of(){ tr -d '\r' < "$1" | grep -m1 mCurrentFocus | sed 's/.*{[^ ]* [^ ]* //; s/}.*//' | tr -c 'A-Za-z0-9._/\n' '_'; }
dump_ui(){ "${A[@]}" shell uiautomator dump /sdcard/exfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/exfx-ui.xml "$OUT/ui-$1-$2.xml" >/dev/null 2>&1 || : > "$OUT/ui-$1-$2.xml"; }
idle(){
  local s="$1" f="$OUT/window-$1-idle.txt"
  "${A[@]}" shell dumpsys window displays 2>&1 | tr -d '\r' > "$f"
  local v; v=$(focus_of "$f")
  [ -n "$v" ] && mark "$s" FOCUS_IDLE "value=$v" || mark "$s" FOCUS_ERROR ""
  dump_ui "$s" idle
  python3 "$lk/tap-entry.py" "$OUT/ui-$s-idle.xml" 'Synthetic fixture passkey' 'synthetic-fixture-user' >/dev/null && mark "$s" ENTRY_VISIBLE value=yes || mark "$s" ENTRY_VISIBLE value=no
  local p="$OUT/shots/$s-idle.png"; "${A[@]}" exec-out screencap -p > "$p"
  [ "$(head -c4 "$p" | tail -c3)" = PNG ] && [ "$(stat -c%s "$p")" -gt 2000 ] && mark "$s" SHOT_OK "file=$s-idle.png"
}
select_entry(){
  local s="$1" xy
  xy=$(python3 "$lk/tap-entry.py" "$OUT/ui-$s-idle.xml" 'Synthetic fixture passkey' 'synthetic-fixture-user') || return 0
  mark "$s" TAP_ENTRY ""; "${A[@]}" shell input tap $xy; sleep 3
  dump_ui "$s" after1
  if xy=$(python3 "$lk/tap-entry.py" --exact-clickable "$OUT/ui-$s-after1.xml" 'Continue' 'Sign in'); then mark "$s" TAP_CONFIRM "xy=${xy// /,}"; "${A[@]}" shell input tap $xy; sleep 3; fi
  "${A[@]}" exec-out screencap -p > "$OUT/shots/$s-after.png"
}
run(){ # scenario tile steps...   (tile: aegis | qr)
  local s="$1" tile="$2"; shift 2
  "${A[@]}" shell am force-stop com.android.credentialmanager
  "${A[@]}" shell am force-stop "$PKG"; "${A[@]}" logcat -b all -c; sleep 1
  mark "$s" BEGIN ""
  "${A[@]}" shell am start -W -f 0x10008000 -n "$hostact" --es scenario "$s" --es action "$tile" --es mode export --ei cancel_ms 0 > "$OUT/start-$s.txt" 2>&1
  if ! grep -q 'Status: ok' "$OUT/start-$s.txt" || grep -qi 'Exception\|Error:' "$OUT/start-$s.txt"; then cat "$OUT/start-$s.txt"; echo 'HARNESS FAIL: scenario launch did not succeed'; exit 8; fi
  for step in "$@"; do
    case "$step" in
      wait*) sleep "${step#wait}";;
      idle) idle "$s";;
      select) select_entry "$s";;
      back) mark "$s" BACK ""; "${A[@]}" shell input keyevent KEYCODE_BACK;;
      home) mark "$s" HOME ""; "${A[@]}" shell input keyevent KEYCODE_HOME;;
      return) mark "$s" RETURN ""; "${A[@]}" shell am start -W -f 0x20000000 -n "$hostact" >> "$OUT/start-$s.txt" 2>&1
        sleep 2; "${A[@]}" shell dumpsys window displays 2>&1 | tr -d '\r' > "$OUT/window-$s-return.txt"
        rf=$(focus_of "$OUT/window-$s-return.txt"); mark "$s" RETURN_FOCUS "value=$rf"
        case "$rf" in com.android.credentialmanager*|com.google.android.gms*) mark "$s" BACK_AFTER_RETURN ""; "${A[@]}" shell input keyevent KEYCODE_BACK;; esac
        for _ in $(seq 1 20); do "${A[@]}" logcat -d -b all 2>/dev/null | grep LOCKFX | awk -v sc="scenario=$s" 'index($0,sc) && /name=RETURN / {seen=1;next} seen && index($0,sc)' | grep -q 'ev=dart_lifecycle.*state=resumed' && break; sleep 1; done
        "${A[@]}" exec-out screencap -p > "$OUT/shots/$s-resumed.png"; sleep 3;;
    esac
  done
  "${A[@]}" exec-out screencap -p > "$OUT/shots/$s-end.png"
  echo "== scenario $s" >> "$OUT/fixture.log"
  "${A[@]}" logcat -d -b all -v threadtime | tr -d '\r' > "$OUT/logcat-$s.txt"
  grep 'LOCKFX' "$OUT/logcat-$s.txt" | grep 'ev=' >> "$OUT/fixture.log"
  if grep -q 'does not have the required capabilities' "$OUT/logcat-$s.txt" && ! grep -q 'ev=provider_begin_get' "$OUT/logcat-$s.txt"; then echo "PROVIDER_REJECTED=yes scenario=$s" >> "$OUT/fixture.log"; fi
}
run export_file_select aegis wait12 idle select wait8
run export_qr_select qr wait12 idle select wait8
run export_file_home aegis wait12 idle home wait4 return wait3
run export_file_back aegis wait12 idle back wait4
"${A[@]}" logcat -d -b crash 2>&1 | tr -d '\r' > "$OUT/logcat-crash.txt"
grep -qi 'FATAL\|ANR\|not responding' "$OUT/logcat-crash.txt" && echo 'CRASH=yes' >> "$OUT/fixture.log"
if [ "$cur" = null ] || [ -z "$cur" ]; then "${A[@]}" shell settings delete secure credential_service >/dev/null 2>&1; else "${A[@]}" shell settings put secure credential_service "$cur" >/dev/null 2>&1; fi
"${A[@]}" shell am force-stop "$PKG"; "${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true
python3 "$fx/verify-export-log.py" "$OUT/fixture.log" "$EXPECT_API"
