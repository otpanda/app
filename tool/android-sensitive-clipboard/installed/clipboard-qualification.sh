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
"${A[@]}" shell input keyevent KEYCODE_WAKEUP; "${A[@]}" shell wm dismiss-keyguard; sleep 1
: > "$OUT/fixture.log"; : > "$OUT/crash.log"
echo "API=$api" >> "$OUT/fixture.log"; echo "FLAVOR=$FLAVOR" >> "$OUT/fixture.log"
must "${A[@]}" logcat -c; must "${A[@]}" logcat -b crash -c
must "${A[@]}" shell am force-stop "$PKG"; sleep 1
must "${A[@]}" shell am start -n "$PKG/app.otpanda.fixture.ClipboardFixtureActivity"
for i in $(seq 1 40); do
  "${A[@]}" logcat -d -s CLPFX:I 2>"$OUT/logcat-poll-errors.txt" | grep -q 'name=done' && break
  sleep 2
done
"${A[@]}" logcat -d -s CLPFX:I >> "$OUT/fixture.log" 2>&1
"${A[@]}" logcat -d > "$OUT/logcat-run.txt" 2>&1 || true
"${A[@]}" logcat -d -b crash >> "$OUT/crash.log" 2>&1 || true
python3 "$fx/verify-log.py" "$OUT/fixture.log" "$EXPECT_API" "$FLAVOR" "$OUT" && echo PASS || { echo FAIL; exit 7; }
