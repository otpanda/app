#!/usr/bin/env bash
# Import-from-file acceptance on a device/emulator against the joined harness
# (same setup as tool/android-roundtrip.sh), driving the REAL system document
# picker from the host with uiautomator dumps while the integration test runs
# inside the app. Regression guard for #362 (picked file silently dropped on
# Android). Dumps land in OUT/ui-*.xml; the test log in OUT/test.log.
#
#   API_DIR=../api tool/android-import-file-qualification.sh [out-dir]
set -euo pipefail
API_DIR="${API_DIR:?path to the api repo checkout}"
OUT="${1:-import-file-out}"
PORT="${PORT:-8787}"
DEVICE="${DEVICE:-emulator-5554}"
FIXTURE="tool/android-import-file/otpanda-import-smoke.txt"
REMOTE="/sdcard/Download/otpanda-import-smoke.txt"
A=(adb -s "$DEVICE")
mkdir -p "$OUT"
( cd "$API_DIR" && npm ci --no-audit --no-fund )
( cd "$API_DIR" && node tool/native-roundtrip-harness.mjs --port "$PORT" ) > "$OUT/harness.log" 2>&1 &
H=$!
trap 'kill $H 2>/dev/null || true; adb reverse --remove "tcp:$PORT" 2>/dev/null || true' EXIT
for i in $(seq 1 60); do
  grep -q '^READY' "$OUT/harness.log" 2>/dev/null && break
  kill -0 "$H" 2>/dev/null || { echo "harness exited"; cat "$OUT/harness.log"; exit 1; }
  sleep 2
done
grep -q '^READY' "$OUT/harness.log" || { echo "harness not ready"; exit 1; }
adb reverse "tcp:$PORT" "tcp:$PORT"

"${A[@]}" push "$FIXTURE" "$REMOTE" >/dev/null
# Ask MediaStore to index it so DocumentsUI's Recent/Downloads lists it.
"${A[@]}" shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file://$REMOTE" >/dev/null 2>&1 || true

set +e
flutter test integration_test/native_import_file_test.dart --flavor google -d "$DEVICE" \
  --dart-define="HARNESS=http://127.0.0.1:$PORT" > "$OUT/test.log" 2>&1 &
T=$!
set -e

# Drive the system picker: once DocumentsUI shows the fixture, tap its row.
# The picker is a separate activity, unreachable from the in-process test.
picked=""
for i in $(seq 1 75); do
  kill -0 "$T" 2>/dev/null || break
  "${A[@]}" shell uiautomator dump /sdcard/ifq-ui.xml >/dev/null 2>&1 || true
  "${A[@]}" pull /sdcard/ifq-ui.xml "$OUT/ui-$i.xml" >/dev/null 2>&1 || : > "$OUT/ui-$i.xml"
  xy=$(python3 - "$OUT/ui-$i.xml" <<'PY'
import re, sys
try:
    xml = open(sys.argv[1], encoding='utf-8', errors='replace').read()
except OSError:
    sys.exit(0)
if 'documentsui' not in xml:
    sys.exit(0)
for m in re.finditer(r'text="([^"]*otpanda-import-smoke\.txt)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', xml):
    x = (int(m.group(2)) + int(m.group(4))) // 2
    y = (int(m.group(3)) + int(m.group(5))) // 2
    print(x, y)
    break
PY
)
  if [ -n "$xy" ]; then
    "${A[@]}" shell input tap $xy
    picked=1
    break
  fi
  sleep 2
done
[ -n "$picked" ] || echo "WARNING: fixture never found in the system picker"

wait "$T"
result=$?
tail -5 "$OUT/test.log" || true
exit "$result"
