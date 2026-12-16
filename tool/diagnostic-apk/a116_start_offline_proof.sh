#!/usr/bin/env bash
# Offline for the entire install sequence; never launch the app or sign in.
set -euo pipefail
[[ $# == 1 && ( $1 == google || $1 == fdroid ) ]]
flavor=$1
case ${A116_PAIR:-original} in
  original) status_suffix=1; clean_suffix=2;;
  fresh) status_suffix=3; clean_suffix=4;;
  narrow-google) [[ $flavor == google ]]; status_suffix=5; clean_suffix=6;;
  *) exit 1;;
esac
[[ ${ANDROID_SERIAL:-} =~ ^emulator-[0-9]+$ ]]
adb_call() { timeout 45 adb -s "$ANDROID_SERIAL" "$@"; }
[[ $(adb_call shell getprop ro.boot.qemu | tr -d '\r') == 1 ]]
[[ $(adb_call shell getprop sys.boot_completed | tr -d '\r') == 1 ]]
# Android's UI state can lag the commands; wait briefly for ConnectivityService.
adb_call shell svc wifi disable
adb_call shell svc data disable
adb_call shell cmd connectivity airplane-mode enable
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  connectivity=$(adb_call shell dumpsys connectivity | tr -d '\r')
  if grep -Eiq '^[[:space:]]*Active default network: (none|null)[[:space:]]*$' <<<"$connectivity"; then
    exec bash tool/diagnostic-apk/a116_verify_installed.sh "$ANDROID_SERIAL" "$flavor" baseline.apk \
      "artifacts/status/otpanda-android-1.0.0a1.16.$status_suffix-$flavor.apk" \
      "artifacts/clean/otpanda-android-1.0.0a1.16.$clean_suffix-$flavor.apk"
  fi
  sleep 2
done
echo 'No verified offline state; no APK was installed.' >&2
exit 1
