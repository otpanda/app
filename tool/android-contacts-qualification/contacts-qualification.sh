#!/usr/bin/env bash
# Contacts-suggestion runtime qualification on a disposable emulator.
# The REAL ContactSuggestionsHost runs as registered by the REAL MainActivity (extended by the debug-only
# fixture activity); contacts are seeded through the debug-only fixture channel (WRITE_CONTACTS is declared
# in the DEBUG manifest only). No network, server or real account. Evidence under OUT:
#   fixture.log (collected CNTFX logcat), ui-*.xml (uiautomator dumps of the real system dialog),
#   logcat-*.txt (full per-phase logcat), crash.log (crash buffer), build.log
# Usage (repo root, after tool/bootstrap.sh, one booted emulator): tool/android-contacts-qualification/contacts-qualification.sh OUT
# Env: EXPECT_API (34), DEVICE, PKG (app.otpanda), APK (skip the build).
# Pass/fail comes ONLY from verify-log.py. Build/install/launch failures are HARNESS failures, never evidence.
set -uo pipefail
OUT="${1:?usage: $0 OUT}"; mkdir -p "$OUT"
root=$(cd "$(dirname "$0")/../.." && pwd); fx="$root/tool/android-contacts-qualification"
EXPECT_API="${EXPECT_API:-34}"; PKG="${PKG:-app.otpanda}"
A=(adb); [ -n "${DEVICE:-}" ] && A=(adb -s "$DEVICE")
must(){ "$@" || { echo "HARNESS FAIL: $*"; exit 8; }; }
[ "$("${A[@]}" shell getprop ro.kernel.qemu | tr -d '\r\n')" = 1 ] || { echo 'HARNESS FAIL: refusing non-emulator'; exit 2; }
api=$("${A[@]}" shell getprop ro.build.version.sdk | tr -d '\r\n')
[ "$api" = "$EXPECT_API" ] || { echo "HARNESS FAIL: emulator API $api != $EXPECT_API"; exit 3; }
cd "$root"
python3 "$fx/install-fixture.py" || { echo 'HARNESS FAIL: install-fixture'; exit 4; }
if [ -z "${APK:-}" ]; then
  flutter build apk --debug --flavor google -t tool/android-contacts-qualification/contacts_fixture_main.dart > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; echo 'HARNESS FAIL: build'; exit 5; }
  APK=build/app/outputs/flutter-apk/app-google-debug.apk
fi
"${A[@]}" uninstall "$PKG" >/dev/null 2>&1 || true
must "${A[@]}" install -t -r "$APK"
"${A[@]}" shell input keyevent KEYCODE_WAKEUP; "${A[@]}" shell wm dismiss-keyguard; sleep 1
hostact="$PKG/app.otpanda.fixture.ContactsFixtureActivity"
: > "$OUT/fixture.log"; : > "$OUT/crash.log"; echo "API=$api" >> "$OUT/fixture.log"
must "${A[@]}" logcat -c; must "${A[@]}" logcat -b crash -c
collect(){
  "${A[@]}" logcat -d -s CNTFX:I >> "$OUT/fixture.log" 2>&1
  "${A[@]}" logcat -d > "$OUT/logcat-$1.txt" 2>&1 || true
  "${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
  "${A[@]}" logcat -c; "${A[@]}" logcat -b crash -c
}
dump_ui(){ "${A[@]}" shell uiautomator dump /sdcard/cntfx-ui.xml >/dev/null 2>&1; "${A[@]}" pull /sdcard/cntfx-ui.xml "$OUT/ui-$1.xml" >/dev/null 2>&1 || : > "$OUT/ui-$1.xml"; }
start(){ must "${A[@]}" shell am force-stop "$PKG"; sleep 1; must "${A[@]}" shell am start -n "$hostact" --es scenario "$1" --es query dana; sleep "${2:-2}"; }

# Environment gate, not evidence: if the foreground is a system ANR dialog ("<app> isn't responding",
# android:id/aerr_*), one bounded recovery tap on "Wait" is allowed for an UNRELATED app (observed:
# slow CI emulator raises "Pixel Launcher isn't responding" over the real permission prompt). An ANR
# naming our own package, or one surviving the single Wait, fails the run as environment/app failure -
# it is never retried into a pass and stays in the ui-*.xml evidence.
check_screen(){
  dump_ui "$1"
  grep -q 'android:id/aerr_' "$OUT/ui-$1.xml" 2>/dev/null || return 0
  if grep -q 'OTPanda\|app.otpanda' "$OUT/ui-$1.xml"; then
    echo "FAIL: ANR dialog on the app under test at $1 (see ui-$1.xml)"; exit 12
  fi
  cp "$OUT/ui-$1.xml" "$OUT/ui-$1-anr-before.xml"
  if ! grep -q "Pixel Launcher" "$OUT/ui-$1.xml"; then
    echo "ENV FAIL: unrecognized app ANR at $1; no recovery attempted"; exit 12
  fi
  local xy x y rest
  if xy=$(python3 "$fx/tap-entry.py" "$OUT/ui-$1.xml" 'android:id/aerr_wait' 'Wait' 'android'); then
    x=${xy%% *}; rest=${xy#* }; y=${rest%% *}
    must "${A[@]}" shell input tap "$x" "$y"
    echo "ev=mark scenario=$1 name=anr_recovery value=wait" >> "$OUT/fixture.log"
    sleep 5
  fi
  dump_ui "$1-after-wait"
  if grep -q 'android:id/aerr_' "$OUT/ui-$1-after-wait.xml" 2>/dev/null; then
    echo "ENV FAIL: persistent system ANR dialog at $1 (see ui-$1*.xml)"; exit 13
  fi
}

# Phase gate: the scenario must actually start (surviving system dialogs can swallow the launch);
# never cascade later phases over an incomplete one - stop and keep the decisive evidence.
await_scenario(){
  local i
  for i in $(seq 1 12); do
    if "${A[@]}" logcat -d -s CNTFX:I 2>/dev/null | grep -q "ev=log name=scenario_start scenario=$1 recreated=${2:-false}"; then return 0; fi
    sleep 2
  done
  collect "$1"
  echo "FAIL: scenario $1 (recreated=${2:-false}) never started; stopping, evidence retained in $OUT"
  exit 14
}
# Taps a permission-dialog button matched ONLY by exact permissioncontroller resource-ids (comma list),
# falling back to clickable Button nodes with exact text. Retries the dump: the dialog is asynchronous.
# The matched node id goes into the mark; the full ui-*.xml dump is kept as evidence.
tap_button(){
  local label="$1" mark="$2" ids="$3" texts="$4" i out x y node rest
  for i in 1 2 3 4 5; do
    dump_ui "$label"
    if out=$(python3 "$fx/tap-entry.py" "$OUT/ui-$label.xml" "$ids" "$texts"); then
      x=${out%% *}; rest=${out#* }; y=${rest%% *}; node=${rest#* }
      must "${A[@]}" shell input tap "$x" "$y"
      echo "ev=mark scenario=$label name=$mark value=yes node=$node" >> "$OUT/fixture.log"
      sleep 4
      return 0
    fi
    sleep 3
  done
  echo "ev=mark scenario=$label name=$mark value=no" >> "$OUT/fixture.log"
  return 1
}
ALLOW_IDS='com.android.permissioncontroller:id/permission_allow_button,com.android.permissioncontroller:id/permission_allow_one_time_button'
ALLOW_TEXTS='While using the app,Only this time'
DENY_IDS='com.android.permissioncontroller:id/permission_deny_button,com.android.permissioncontroller:id/permission_deny_and_dont_ask_again_button'
DENY_TEXTS="Don't allow,Don’t allow"

# Boot precheck: clear any pre-existing system ANR dialog before the first phase.
check_screen boot

# seed_granted: permission pre-granted, real query path returns the seeded contact.
must "${A[@]}" shell pm grant "$PKG" android.permission.READ_CONTACTS
must "${A[@]}" shell pm grant "$PKG" android.permission.WRITE_CONTACTS
start seed_granted
collect seed_granted
dump_ui seed_granted

# prompt_allow: BOTH CONTACTS-group permissions revoked (WRITE_CONTACTS held -> silent auto-grant,
# no dialog: observed failure mode), the real system dialog appears, tap Allow, query returns the contact.
must "${A[@]}" shell pm reset-permissions
must "${A[@]}" shell pm revoke "$PKG" android.permission.READ_CONTACTS
must "${A[@]}" shell pm revoke "$PKG" android.permission.WRITE_CONTACTS
start prompt_allow
await_scenario prompt_allow
check_screen prompt_allow
tap_button prompt_allow tap_allow "$ALLOW_IDS" "$ALLOW_TEXTS" || { collect prompt_allow; echo 'FAIL: allow tap missed; stopping, evidence retained'; exit 15; }
collect prompt_allow

# prompt_deny: flags reset + both revoked, tap the deny button (this image offers only
# deny-and-don't-ask-again; the next phase resets the user-fixed flag), future completes empty.
must "${A[@]}" shell pm reset-permissions
must "${A[@]}" shell pm revoke "$PKG" android.permission.READ_CONTACTS
must "${A[@]}" shell pm revoke "$PKG" android.permission.WRITE_CONTACTS
start prompt_deny
await_scenario prompt_deny
check_screen prompt_deny
tap_button prompt_deny tap_deny "$DENY_IDS" "$DENY_TEXTS" || { collect prompt_deny; echo 'FAIL: deny tap missed; stopping, evidence retained'; exit 16; }
collect prompt_deny

# prompt_destroy: prompt pending, activity recreated mid-prompt with the permission STILL revoked. The
# pre-recreate prompt can SURVIVE the destroy (PermissionController activity) and stays answerable; the
# fresh instance's early duplicate suggest is cancelled empty by the platform (asserted answered, any
# content). The harness allows the surviving prompt, the fixture waits for the grant to take effect and
# a subsequent query must return the contact - the not-wedged proof. Longer post-tap window lets the
# poll + follow-up query land before collection.
must "${A[@]}" shell pm reset-permissions
must "${A[@]}" shell pm revoke "$PKG" android.permission.READ_CONTACTS
must "${A[@]}" shell pm revoke "$PKG" android.permission.WRITE_CONTACTS
start prompt_destroy
await_scenario prompt_destroy false
await_scenario prompt_destroy true
check_screen prompt_destroy
tap_button prompt_destroy tap_destroy_allow "$ALLOW_IDS" "$ALLOW_TEXTS" || { collect prompt_destroy; echo 'FAIL: destroy-allow tap missed; stopping, evidence retained'; exit 17; }
sleep 8
collect prompt_destroy

python3 "$fx/verify-log.py" "$OUT/fixture.log" "$EXPECT_API" "$OUT" && echo PASS || { echo FAIL; exit 7; }
