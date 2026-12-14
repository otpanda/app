#!/usr/bin/env bash
set -euo pipefail
source_root=$(pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export GITHUB_REF_NAME=v1.0.0a1.15 GITHUB_RUN_NUMBER=83 ANDROID_SERIAL=emulator-5554
for mode in success sentinel data-time wrong-installed behavior; do
  (
    mkdir -p "$scratch/$mode"; cd "$scratch/$mode"
    mkdir tool immediate-base candidate repair-out bin
    cp "$source_root/tool/verify-release-immediate-upgrade.sh" tool/
    export MODE=$mode START="$PWD" PATH="$PWD/bin:$PATH"
    printf 'v1.0.0a1.13\n' > immediate-base/tag.txt
    for suffix in '' -nogoogle; do
      printf 'old:%s' "$suffix" > "immediate-base/otpanda-android${suffix}-v1.0.0a1.13.apk"
      printf 'new:%s' "$suffix" > "candidate/otpanda-android${suffix}-v1.0.0a1.15.apk"
    done
    cat > tool/release-apk-acceptance.sh <<'SHIM'
sign_in() {
  [[ "$MODE" != behavior ]] || return 1
  printf 'Continue with Google' > "repair-out/$1-signin.xml"
}
SHIM
    cat > bin/adb <<'ADB'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'shell getprop ro.boot.qemu') echo 1 ;;
  root|wait-for-device|'shell settings put global anr_show_background 0'|'uninstall app.otpanda') : ;;
  features) echo 'shell_v2,cmd' ;;
  'shell -T exit 37') exit 37 ;;
  install\ *)
    if [[ "$2" == '-r' ]]; then
      prev=$(cat "$START/installed"); [[ $prev == immediate-base/* ]] || exit 19
      old_name=${prev##*/}; new_name=${3##*/}
      [[ ${old_name%-v1.0.0a1.13.apk} == "${new_name%-v1.0.0a1.15.apk}" ]] || exit 19
    fi
    printf '%s' "${@: -1}" > "$START/installed"; echo Success ;;
  'shell dumpsys package app.otpanda')
    if [[ $(cat "$START/installed") == immediate-base/* ]]; then
      printf ' versionName=1.0.0a1.13\n versionCode=2026112681\n firstInstallTime=2026-12-14 13:10:29\n'
    else
      printf ' versionName=1.0.0a1.15\n versionCode=2026112683\n'
      if [[ $MODE == data-time ]]; then stamp=30; else stamp=29; fi
      printf ' firstInstallTime=2026-12-14 13:10:%s\n' "$stamp"
    fi ;;
  'shell mkdir -p /data/user/0/app.otpanda/files; printf %s otpanda-synthetic-upgrade-sentinel > /data/user/0/app.otpanda/files/upgrade-proof') : ;;
  'shell -T cat /data/user/0/app.otpanda/files/upgrade-proof')
    printf '%s' otpanda-synthetic-upgrade-sentinel
    if [[ $MODE == sentinel ]]; then echo wrong; fi ;;
  'shell pm path app.otpanda') echo package:/data/app/test/base.apk ;;
  'pull /data/app/test/base.apk '*)
    if [[ $MODE == wrong-installed ]]; then printf wrong > "$3"; else cp -- "$(cat "$START/installed")" "$3"; fi ;;
  *) printf 'unexpected fake adb call: %s\n' "$*" >&2; exit 99 ;;
esac
ADB
    chmod +x bin/adb
    if [[ $mode == success ]]; then
      bash tool/verify-release-immediate-upgrade.sh
      [[ $(wc -l < repair-out/immediate-installed-apk-sha256.txt) == 2 ]]
    elif bash tool/verify-release-immediate-upgrade.sh; then
      printf 'unexpected success: %s\n' "$mode" >&2; exit 1
    else
      [[ ! -s repair-out/immediate-installed-apk-sha256.txt ]]
    fi
  )
done
printf 'PASS same-flavor sequence and hard refusal for sentinel, stamp, installed bytes and app behavior\n'
