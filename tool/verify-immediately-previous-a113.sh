#!/usr/bin/env bash
set -euo pipefail
# A failed ADB command cannot pass merely by printing the expected property.
require_emulator() {
  local qemu
  [[ ${ANDROID_SERIAL:-} =~ ^emulator-[0-9]+$ ]] || return 1
  qemu=$(timeout 15s adb shell getprop ro.boot.qemu | tr -d '\r') || return 1
  [[ $qemu == 1 ]]
}

# Fresh Google APIs emulators can report boot-complete while their setup
# activity still owns HOME. Wait for it to finish; never mutate that package.
resolve_home() {
  local home attempt
  require_emulator || return 1
  for (( attempt=1; attempt<=12; attempt++ )); do
    home=$(timeout 4s adb shell cmd package resolve-activity --components --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME | tr -d '\r') || return 1
    printf 'attempt %s: %s\n' "$attempt" "$home" >> repair-out/emulator-home-observed.txt || return 1
    case "$home" in
      com.google.android.apps.nexuslauncher/*|com.android.launcher3/*)
        printf '%s\n' "$home"
        return 0 ;;
      com.google.android.googlesdksetup/.DefaultActivity)
        if (( attempt < 12 )); then sleep 5 || return 1; fi ;;
      *) printf 'Unexpected Home component: %s\n' "$home" >&2; return 1 ;;
    esac
  done
  printf 'Android SDK setup still owns HOME after 12 checks\n' >&2
  return 1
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
  # Run only in the disposable emulator prepared by the branch-only workflow.
  require_emulator

  source tool/release-apk-acceptance.sh
  adb root
  adb wait-for-device
  require_shell_v2 | tee repair-out/adb-shell-v2.txt
  adb shell settings put global anr_show_background 0
  for suffix in '' -nogoogle; do
    flavor=${suffix#-}
    flavor=${flavor:-google}
    before="both/otpanda-android${suffix}-v1.0.0a1.12.apk"
    after="both/otpanda-android${suffix}-v1.0.0a1.13.apk"
    adb uninstall app.otpanda || true
    adb install "$before" | tee "repair-out/$flavor-initial.txt"
    grep -qx Success "repair-out/$flavor-initial.txt"
    adb shell dumpsys package app.otpanda > "repair-out/$flavor-before.txt"
    grep -Eq '^[[:space:]]*versionName=1[.]0[.]0a1[.]12$' "repair-out/$flavor-before.txt"
    adb shell 'mkdir -p /data/user/0/app.otpanda/files; printf %s otpanda-synthetic-upgrade-sentinel > /data/user/0/app.otpanda/files/upgrade-proof'
    adb install -r "$after" | tee "repair-out/$flavor-upgrade.txt"
    grep -qx Success "repair-out/$flavor-upgrade.txt"
    adb shell dumpsys package app.otpanda > "repair-out/$flavor-after.txt"
    grep -Eq '^[[:space:]]*versionName=1[.]0[.]0a1[.]13$' "repair-out/$flavor-after.txt"
    old=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/$flavor-before.txt" | head -1)
    new=$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "repair-out/$flavor-after.txt" | head -1)
    [[ $old =~ ^[0-9]+$ && $new =~ ^[0-9]+$ && $new -gt $old ]]
    same_first_install_time "repair-out/$flavor-before.txt" "repair-out/$flavor-after.txt"
    read_first_install_time "repair-out/$flavor-after.txt" > "repair-out/$flavor-first-install-time.txt"
    capture_preserved_sentinel "repair-out/$flavor-preserved-data.txt"
    sign_in "$flavor-a112-to-a113"
    # Both flavors share the sign-in shell; the No-Google action can use a
    # browser. Keep the Google positive UI control, but do not interpret the
    # same button in No-Google as proof of a packaged native provider.
    if [[ $flavor == google ]]; then
      grep -Fq 'Continue with Google' repair-out/google-a112-to-a113-signin.xml
    fi
    printf 'PASS %s installed upgrade %s -> %s\n' "$flavor" "$old" "$new" | tee -a repair-out/result.txt
  done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  if [[ ${1:-} == resolve-home ]]; then
    resolve_home
  else
    main "$@"
  fi
fi
