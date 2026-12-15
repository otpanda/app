#!/usr/bin/env bash
set -euo pipefail
source tool/verify-release-immediate-upgrade.sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
fail() {
  if "$@"; then
    printf 'Unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}
printf '    firstInstallTime=2026-12-14 12:34:56\n' > "$scratch/valid"
printf '    firstInstallTime=2026-12-14 12:34:57\n' > "$scratch/different"
printf '    firstInstallTime=\n' > "$scratch/empty"
printf '    firstInstallTime=2026-02-30 12:34:56\n' > "$scratch/invalid"
cat "$scratch/valid" "$scratch/valid" > "$scratch/duplicate"
same_first_install_time "$scratch/valid" "$scratch/valid"
fail same_first_install_time "$scratch/missing" "$scratch/missing"
fail same_first_install_time "$scratch/empty" "$scratch/empty"
fail same_first_install_time "$scratch/valid" "$scratch/different"
fail same_first_install_time "$scratch/invalid" "$scratch/invalid"
fail same_first_install_time "$scratch/duplicate" "$scratch/duplicate"
cat > "$scratch/adb" <<'ADB'
#!/usr/bin/env bash
if [[ $1 == features ]]; then
  printf '%s\n' "${ADB_FEATURES:-cmd,shell_v2,stat_v2}"
  exit "$ADB_STATUS"
fi
if [[ ${1:-} == shell && ${2:-} == -T && ${3:-} == 'exit 37' ]]; then
  exit "${ADB_PROBE_STATUS:-37}"
fi
if [[ ${1:-} == shell && ${2:-} == -T && ${3:-} == cat && ${4:-} == /data/user/0/app.otpanda/files/upgrade-proof ]]; then
  printf '%s' otpanda-synthetic-upgrade-sentinel
  if [[ ${ADB_EXTRA:-0} == 1 ]]; then printf '\n'; fi
elif [[ $* == 'shell getprop ro.boot.qemu' ]]; then
  printf '1\r\n'
else
  exit 100
fi
exit "$ADB_STATUS"
ADB
chmod +x "$scratch/adb"
export PATH="$scratch:$PATH" ANDROID_SERIAL=emulator-5554
export ADB_STATUS=0
require_emulator
require_shell_v2
export ADB_FEATURES=cmd,stat_v2
fail require_shell_v2
unset ADB_FEATURES
export ADB_PROBE_STATUS=0
fail require_shell_v2
unset ADB_PROBE_STATUS
capture_preserved_sentinel "$scratch/proof"
export ADB_EXTRA=1
fail capture_preserved_sentinel "$scratch/proof"
unset ADB_EXTRA
fail capture_preserved_sentinel "$scratch/missing-directory/proof"
ADB_STATUS=1
fail require_shell_v2
fail capture_preserved_sentinel "$scratch/proof"
printf '%s' otpanda-synthetic-upgrade-sentinel | cmp - "$scratch/proof"
fail require_emulator
ADB_STATUS=0 ANDROID_SERIAL=device-1
fail require_emulator
printf 'PASS first-install, emulator, shell and exact sentinel controls\n'
