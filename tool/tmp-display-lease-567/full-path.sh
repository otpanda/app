#!/usr/bin/env bash
set -euo pipefail
[[ ${ANDROID_SERIAL:-} =~ ^emulator-[0-9]+$ ]]
[[ $(timeout 15s adb shell getprop ro.boot.qemu | tr -d '\r') == 1 ]]
work=$(mktemp -d)
trap 'timeout 15s adb uninstall app.otpanda || true; rm -rf "$work"' EXIT
timeout 1050s flutter test --no-pub integration_test/display_lease_timing_test.dart --flavor google -d "$ANDROID_SERIAL" -r expanded | tee "$work/app.log"
[[ $(grep -c 'DISPLAY_APP_TIMING first_read_ms=' "$work/app.log") == 1 ]]
grep -q 'All tests passed!' "$work/app.log"
