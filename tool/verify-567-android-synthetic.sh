#!/usr/bin/env bash
set -uo pipefail
mkdir -p verify-567-out
# Build and dependency downloads use the host network, but the fixture's
# APK needs no network. Disconnect the emulator before app launch.
adb -s emulator-5554 shell svc wifi disable || exit 1
adb -s emulator-5554 shell svc data disable || exit 1
flutter test --no-pub integration_test/android_local_refresh_567_test.dart --flavor google -d emulator-5554 -r expanded 2>&1 | tee verify-567-out/test.log
result=${PIPESTATUS[0]}
python3 tool/extract-shots.py verify-567-out/test.log verify-567-out/shots || exit 1
if (( result != 0 )); then exit "$result"; fi
for name in success-pending success-copied deadline-pending deadline-cleared deadline-new-proof-no-copy timeout-pending timeout-cleared copy-timeout-pending copy-timeout-cleared scope-pending; do
  test -s "verify-567-out/shots/$name.png" || exit 1
done
