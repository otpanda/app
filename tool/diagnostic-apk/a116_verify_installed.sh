#!/usr/bin/env bash
# Test-only signed-package continuity. Run independently for Google/no-Google.
# No sign in/enrollment, no uninstall, and no production network access.
set -euo pipefail
[[ $# == 5 ]] || { echo 'usage: verify serial flavor published-a116 status-apk clean-apk' >&2; exit 2; }
serial=$1 flavor=$2 baseline=$3 status_apk=$4 clean_apk=$5
[[ $serial =~ ^emulator-[0-9]+$ && ( $flavor == google || $flavor == fdroid ) ]]
: "${ANDROID_HOME:?}" "${APK_CONTROLS:?}"
bt=$ANDROID_HOME/build-tools/36.0.0
pin=$APK_CONTROLS/a116-public-signer.sha256
adb_call() { timeout 90 adb -s "$serial" "$@"; }
require_offline() {
  local connectivity
  [[ $(adb_call shell getprop ro.boot.qemu | tr -d '\r') == 1 ]]
  [[ $(adb_call shell am get-current-user | tr -d '\r') == 0 ]]
  [[ $(adb_call shell settings get global airplane_mode_on | tr -d '\r') == 1 ]]
  connectivity=$(adb_call shell dumpsys connectivity | tr -d '\r')
  grep -Eiq '^[[:space:]]*Active default network: (none|null)[[:space:]]*$' <<<"$connectivity"
}
# Fail closed before any install if the test environment is not a clean offline emulator.
require_offline
if adb_call shell pm path app.otpanda | grep -q '^package:'; then
  echo 'Use a fresh isolated emulator for each flavor; will not uninstall.' >&2; exit 1
fi
case "$flavor" in
  google) baseline_sha=3e459f3fa33845e7a2979269b5f0ad0fbb7bcf0583b029911e6c6e7c807ddccb;;
  fdroid) baseline_sha=6347eb8fc65faee1636ac348e5bcbb3137df60956e2cb7d884750fa914a9929d;;
esac
[[ $(sha256sum "$baseline" | cut -d ' ' -f1) == "$baseline_sha" ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
inspect() {
  python3 "$APK_CONTROLS/check_pinned_cert.py" --pin "$pin" --apksigner "$bt/apksigner" --apk "$1"
  python3 "$APK_CONTROLS/check_apk.py" --aapt "$bt/aapt" --apk "$1" --name "$2" --code "$3"
}
install_and_read() {
  local apk=$1 mode=$2 name=$3 code=$4 response info installed_path
  require_offline
  if [[ $mode == baseline ]]; then response=$(adb_call install "$apk"); else response=$(adb_call install -r "$apk"); fi
  grep -Fxq Success <<<"$response"
  info=$(adb_call shell dumpsys package app.otpanda | tr -d '\r')
  grep -Eq "^[[:space:]]*versionCode=$code([[:space:]]|$)" <<<"$info"
  grep -Fxq "versionName=$name" <<<"$(sed 's/^[[:space:]]*//' <<<"$info")"
  sed -n -E 's/^[[:space:]]*(firstInstallTime=|userId=|appId=)(.*)$/\1\2/p' <<<"$info" | sort -u > "$work/$mode-identity"
  grep -Eq '^firstInstallTime=[0-9]{4}-[0-9]{2}-[0-9]{2} ' "$work/$mode-identity"
  grep -Eq '^(userId|appId)=[0-9]+$' "$work/$mode-identity"
  if [[ $mode != baseline ]]; then cmp -- "$work/baseline-identity" "$work/$mode-identity"; fi
  installed_path=$(adb_call shell pm path app.otpanda | tr -d '\r')
  [[ $installed_path =~ ^package:/data/app/[^[:space:]]+/base[.]apk$ ]]
  adb_call pull "${installed_path#package:}" "$work/$mode-installed.apk"
  cmp -- "$apk" "$work/$mode-installed.apk"
  printf 'PASS %s %s %s %s: exact installed bytes\n' "$flavor" "$mode" "$name" "$code"
}
case ${A116_PAIR:-original} in
  original) status_name=1.0.0a1.16.1; status_code=2026112685; clean_name=1.0.0a1.16.2; clean_code=2026112686;;
  fresh) status_name=1.0.0a1.16.3; status_code=2026112687; clean_name=1.0.0a1.16.4; clean_code=2026112688;;
  narrow-google) [[ $flavor == google ]]; status_name=1.0.0a1.16.5; status_code=2026112689; clean_name=1.0.0a1.16.6; clean_code=2026112690;;
  *) exit 1;;
esac
inspect "$baseline" 1.0.0a1.16 2026112684
inspect "$status_apk" "$status_name" "$status_code"
inspect "$clean_apk" "$clean_name" "$clean_code"
install_and_read "$baseline" baseline 1.0.0a1.16 2026112684
install_and_read "$status_apk" status "$status_name" "$status_code"
install_and_read "$clean_apk" clean "$clean_name" "$clean_code"
