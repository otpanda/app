#!/usr/bin/env bash
set -euo pipefail
# A failed ADB command cannot pass merely by printing the expected property.
require_emulator() {
  local qemu
  [[ ${ANDROID_SERIAL:-} =~ ^emulator-[0-9]+$ ]] || return 1
  qemu=$(timeout 15s adb shell getprop ro.boot.qemu | tr -d '\r') || return 1
  [[ $qemu == 1 ]]
}

read_first_install_time() {
  local raw stamp parsed pattern
  # Capture grep's exit status and reject duplicate or malformed records.
  raw=$(grep -E '^[[:space:]]*firstInstallTime=' "$1") || return 1
  pattern='^[[:space:]]*firstInstallTime=([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})$'
  [[ $raw =~ $pattern ]] || return 1
  stamp=${BASH_REMATCH[1]}
  parsed=$(TZ=UTC date -d "$stamp" '+%F %T') || return 1
  [[ $parsed == "$stamp" ]] || return 1
  printf '%s\n' "$stamp"
}

same_first_install_time() {
  local before after
  before=$(read_first_install_time "$1") || return 1
  after=$(read_first_install_time "$2") || return 1
  [[ -n $before && -n $after && $before == "$after" ]]
}

require_shell_v2() {
  local features status=0
  features=$(timeout 15s adb features | tr -d '\r') || return 1
  # adb versions print features as comma-separated or newline-separated names.
  printf '%s\n' "$features" | tr ',' '\n' | grep -x shell_v2 || return 1
  timeout 15s adb shell -T 'exit 37' || status=$?
  [[ $status == 37 ]]
}

capture_preserved_sentinel() {
  local proof=$1
  adb shell -T cat /data/user/0/app.otpanda/files/upgrade-proof > "$proof" || return 1
  printf '%s' otpanda-synthetic-upgrade-sentinel | cmp - "$proof"
}

main() {
  # Run only in the disposable emulator prepared by the release acceptance job.
  require_emulator

  source tool/release-apk-acceptance.sh
  adb root
  adb wait-for-device
  require_shell_v2 | tee repair-out/adb-shell-v2.txt
  adb shell settings put global anr_show_background 0
  local previous_tag current_tag expected_code suffix flavor before after old new installed old_sha new_sha transition
  # The identities step always records whether this release changes the signing
  # key. A missing record is an unproven release, never a silent "no change".
  [[ -f repair-out/signer-transition.txt ]] || {
    printf 'repair-out/signer-transition.txt is missing: the signer identities step did not record whether this release changes the signing key\n' >&2
    return 1
  }
  transition=$(sed -n 's/^transition=//p' repair-out/signer-transition.txt)
  [[ $transition == yes || $transition == no ]] || {
    printf 'repair-out/signer-transition.txt does not say transition=yes or transition=no\n' >&2
    return 1
  }
  previous_tag=$(cat immediate-base/tag.txt)
  current_tag=${GITHUB_REF_NAME:?}
  [[ $previous_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ && $current_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ ]]
  expected_code=$(bash tool/android-release-version-code.sh "${GITHUB_RUN_NUMBER:-}")
  : > repair-out/immediate-installed-apk-sha256.txt
  for suffix in '' -nogoogle; do
    flavor=${suffix#-}
    flavor=${flavor:-google}
    before="immediate-base/otpanda-android${suffix}-${previous_tag}.apk"
    after="candidate/otpanda-android${suffix}-${current_tag}.apk"
    adb uninstall app.otpanda || true
    adb install "$before" | tee "repair-out/immediate-$flavor-initial.txt"
    grep -qx Success "repair-out/immediate-$flavor-initial.txt"
    adb shell dumpsys package app.otpanda > "repair-out/immediate-$flavor-before.txt"
    grep -Fx "versionName=${previous_tag#v}" < <(sed 's/^[[:space:]]*//' "repair-out/immediate-$flavor-before.txt")
    old_sha=$(sha256sum "$before"); printf "prior %s\n" "$old_sha"
    adb shell 'mkdir -p /data/user/0/app.otpanda/files; printf %s otpanda-synthetic-upgrade-sentinel > /data/user/0/app.otpanda/files/upgrade-proof'
    if [[ $transition == yes ]]; then
      # The one release that changes the signing key cannot be installed over
      # its predecessor: Android refuses a different signer. Prove that cutover
      # instead - the previous build is removed deliberately, the candidate
      # installs fresh, and it starts with no data from the old build.
      adb uninstall app.otpanda | tee "repair-out/immediate-$flavor-cutover-uninstall.txt"
      grep -qx Success "repair-out/immediate-$flavor-cutover-uninstall.txt"
      adb install "$after" | tee "repair-out/immediate-$flavor-cutover-install.txt"
      grep -qx Success "repair-out/immediate-$flavor-cutover-install.txt"
      adb shell dumpsys package app.otpanda > "repair-out/immediate-$flavor-after.txt"
      grep -Fx "versionName=${current_tag#v}" < <(sed 's/^[[:space:]]*//' "repair-out/immediate-$flavor-after.txt")
      old=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/immediate-$flavor-before.txt" | head -1)
      new=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/immediate-$flavor-after.txt" | head -1)
      [[ $old =~ ^[1-9][0-9]{0,9}$ && $new == "$expected_code" && $new -gt $old ]]
      ! capture_preserved_sentinel "repair-out/immediate-$flavor-cutover-data.txt"
      read_first_install_time "repair-out/immediate-$flavor-after.txt" > "repair-out/immediate-$flavor-first-install-time.txt"
      printf 'cutover: signer change, fresh install required and confirmed\n' | tee "repair-out/immediate-$flavor-cutover.txt"
    else
      adb install -r "$after" | tee "repair-out/immediate-$flavor-upgrade.txt"
      grep -qx Success "repair-out/immediate-$flavor-upgrade.txt"
      adb shell dumpsys package app.otpanda > "repair-out/immediate-$flavor-after.txt"
      grep -Fx "versionName=${current_tag#v}" < <(sed 's/^[[:space:]]*//' "repair-out/immediate-$flavor-after.txt")
      old=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/immediate-$flavor-before.txt" | head -1)
      new=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/immediate-$flavor-after.txt" | head -1)
      [[ $old =~ ^[1-9][0-9]{0,9}$ && $new == "$expected_code" && $new -gt $old ]]
      same_first_install_time "repair-out/immediate-$flavor-before.txt" "repair-out/immediate-$flavor-after.txt"
      read_first_install_time "repair-out/immediate-$flavor-after.txt" > "repair-out/immediate-$flavor-first-install-time.txt"
      capture_preserved_sentinel "repair-out/immediate-$flavor-preserved-data.txt"
    fi
    sign_in "immediate-$flavor"
    # Both flavors share the sign-in shell; the No-Google action can use a
    # browser. Keep the Google positive UI control, but do not interpret the
    # same button in No-Google as proof of a packaged native provider.
    if [[ $flavor == google ]]; then
      grep -Fq 'Continue with Google' repair-out/immediate-google-signin.xml
    fi
    # A hash of the uploaded input is not proof of which bytes PackageManager installed.
    installed=$(adb shell pm path app.otpanda | tr -d '\r')
    [[ $installed =~ ^package:/data/app/[^[:space:]]+/base[.]apk$ ]]
    adb pull "${installed#package:}" "repair-out/immediate-$flavor-installed.apk"
    cmp -- "$after" "repair-out/immediate-$flavor-installed.apk"
    rm -- "repair-out/immediate-$flavor-installed.apk"
    new_sha=$(sha256sum "$after"); printf "%s\n" "$new_sha" >> repair-out/immediate-installed-apk-sha256.txt
    if [[ $transition == yes ]]; then
      printf 'PASS %s cutover install %s -> %s (fresh, no carried data)\n' "$flavor" "$old" "$new" | tee -a repair-out/result.txt
    else
      printf 'PASS %s installed upgrade %s -> %s\n' "$flavor" "$old" "$new" | tee -a repair-out/result.txt
    fi
  done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
