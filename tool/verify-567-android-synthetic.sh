#!/usr/bin/env bash
set -uo pipefail
mkdir -p verify-567-out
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
flutter test --no-pub integration_test/android_local_refresh_567_test.dart --flavor google -d emulator-5554 -r expanded 2>&1 | tee verify-567-out/test.log
result=${PIPESTATUS[0]}
adb -s emulator-5554 shell dumpsys window | grep -E 'mCurrentFocus|mFocusedApp|isKeyguardShowing' > verify-567-out/focus.txt || true
python3 tool/extract-shots.py verify-567-out/test.log verify-567-out/shots || exit 1
if (( result != 0 )); then exit "$result"; fi
for name in render-pending render-expired; do
  test -s "verify-567-out/shots/$name.png" || exit 1
done
