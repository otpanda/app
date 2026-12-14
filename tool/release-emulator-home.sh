#!/usr/bin/env bash
# Ref #492: a completed boot can still have Google SDK setup as HOME briefly.
# Only probe this disposable, booted emulator. Never mutate the setup app.
set -euo pipefail
resolve_release_home() {
  local observed_file=$1 home attempt
  [[ ${ANDROID_SERIAL:-} =~ ^emulator-[0-9]+$ ]] || return 1
  local qemu
  qemu=$(timeout 4s adb shell getprop ro.boot.qemu | tr -d '\r') || return 1
  [[ $qemu == 1 ]] || return 1
  for ((attempt = 1; attempt <= 12; attempt++)); do
    if ! home=$(timeout 4s adb shell cmd package resolve-activity --components --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME | tr -d '\r'); then
      printf 'HOME probe failed on attempt %s\n' "$attempt" >&2
      return 1
    fi
    printf 'attempt %s: %s\n' "$attempt" "$home" >> "$observed_file" || return 1
    case "$home" in
      com.google.android.apps.nexuslauncher/*|com.android.launcher3/*)
        printf '%s\n' "$home"
        return 0 ;;
      com.google.android.googlesdksetup/.DefaultActivity)
        if ((attempt < 12)); then sleep 5 || return 1; fi ;;
      *) printf 'Unexpected Home component: %s\n' "$home" >&2; return 1 ;;
    esac
  done
  printf 'Android SDK setup still owns HOME after 12 probes\n' >&2
  return 1
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  resolve_release_home "$@"
fi
