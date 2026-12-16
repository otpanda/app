#!/usr/bin/env bash
set -euo pipefail
script=tool/android-release-version-code.sh
check() { [[ $(bash "$script" "$1") == "$2" ]]; }
check 83 2026112683
check 84 2026112684
check 85 2026112700
check 86 2026112800
check 90 2026113200
[[ $(bash "$script" 84) -lt 2026112685 && 2026112685 -lt $(bash "$script" 85) ]]
[[ 2026112799 -lt $(bash "$script" 86) ]]
last_run=$((85 + (2100000000 - 2026112700) / 100))
check "$last_run" 2100000000
for invalid in '' 0 085 85x '85+1' -85 1234567890 "$((last_run+1))"; do
  if bash "$script" "$invalid"; then
    echo 'Invalid release run number or out-of-range code accepted.' >&2
    exit 1
  fi
done
printf '%s\n' 'PASS historical code, first gap, next windows, skipped runs, malformed inputs and cap.'
