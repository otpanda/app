#!/usr/bin/env bash
set -uo pipefail
: "${EXPECTED_CANDIDATE:?Set exact candidate SHA}"
test "$(git rev-parse HEAD)" = "$EXPECTED_CANDIDATE" || exit 1
git diff --exit-code HEAD || exit 1
mkdir -p verify-android-candidate-out
# Build and dependency downloads use the host network, but the fixture's
# APK needs no network. Disconnect the emulator before app launch.
adb -s emulator-5554 shell svc wifi disable || exit 1
adb -s emulator-5554 shell svc data disable || exit 1
adb -s emulator-5554 shell input keyevent KEYCODE_WAKEUP || exit 1
adb -s emulator-5554 shell wm dismiss-keyguard || exit 1
# Reuse the installed clipboard fixture's native window-focus predicate,
# patched into the generated host for this disposable debug build only.
python3 - <<'PY2' || exit 1
from pathlib import Path
probe = Path('tool/android-sensitive-clipboard/installed/debug/ClipboardFixtureActivity.kt').read_text()
focus = next(line.strip() for line in probe.splitlines() if '"hasFocus" ->' in line)
p = Path('android/app/src/main/kotlin/app/otpanda/MainActivity.kt')
s = p.read_text()
marker = '        super.configureFlutterEngine(flutterEngine)'
assert s.count(marker) == 1 and 'otpanda/fixture567' not in s
method = '\n'.join([
    marker,
    '        if ((applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {',
    '            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "otpanda/fixture567").setMethodCallHandler { call, result ->',
    '                when (call.method) {',
    '                    ' + focus,
    '                    else -> result.notImplemented()',
    '                }',
    '            }',
    '        }',
])
p.write_text(s.replace(marker, method, 1))
PY2
flutter test --no-pub integration_test/android_candidate_567_568_569_test.dart --flavor google -d emulator-5554 -r expanded 2>&1 | tee verify-android-candidate-out/test.log
result=${PIPESTATUS[0]}
adb -s emulator-5554 shell dumpsys window | grep -E 'mCurrentFocus|mFocusedApp|isKeyguardShowing' > verify-android-candidate-out/focus.txt || true
python3 tool/extract-shots.py verify-android-candidate-out/test.log verify-android-candidate-out/shots || exit 1
if (( result != 0 )); then exit "$result"; fi
for gate in android-natural-expiry android-native-clipboard android-tile-bounds android-cached-pins; do
  test "$(grep -c "OTP_GATE:$gate:pass" verify-android-candidate-out/test.log)" -eq 1 || exit 1
done
grep -q "ANDROID_TILE_BOUNDS" verify-android-candidate-out/test.log || exit 1
for name in render-pending render-expired layout-code layout-dashes layout-loading paused-cached-pin; do
  test -s "verify-android-candidate-out/shots/$name.png" || exit 1
done

git diff --exit-code HEAD || exit 1
