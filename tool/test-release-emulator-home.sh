#!/usr/bin/env bash
set -euo pipefail
source tool/release-emulator-home.sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export ANDROID_SERIAL=emulator-5554 count="$scratch/count"
cat > "$scratch/adb" <<'ADB'
#!/usr/bin/env bash
if [[ $* == 'shell getprop ro.boot.qemu' ]]; then printf '%s\r\n' "${QEMU:-1}"; exit 0; fi
[[ $* == 'shell cmd package resolve-activity --components --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME' ]] || exit 100
n=0; if [[ -f $count ]]; then n=$(cat "$count"); fi; n=$((n + 1)); printf '%s' "$n" > "$count"
case $MODE in
  transition) if ((n < 3)); then printf '%s\r\n' com.google.android.googlesdksetup/.DefaultActivity; else printf '%s\r\n' com.google.android.apps.nexuslauncher/.NexusLauncherActivity; fi ;;
  ready) printf '%s\n' com.android.launcher3/.Launcher ;;
  persistent) printf '%s\n' com.google.android.googlesdksetup/.DefaultActivity ;;
  unknown) printf '%s\n' com.example.notlauncher/.Home ;;
  failed) printf '%s\n' com.android.launcher3/.Launcher; exit 1 ;;
  empty) : ;;
  *) exit 101 ;;
esac
ADB
chmod +x "$scratch/adb"
export PATH="$scratch:$PATH"
sleep() { [[ $1 == 5 ]]; printf 'wait\n' >> "$scratch/waits"; }
fail() { if "$@"; then printf 'unexpected success: %s\n' "$*" >&2; exit 1; fi; }
for scenario in ready transition persistent unknown failed empty; do
  rm -f "$count" "$scratch/waits" "$scratch/observed"
  export MODE=$scenario
  case $scenario in
    ready) [[ $(resolve_release_home "$scratch/observed") == com.android.launcher3/.Launcher ]]; expected=1; waits=0 ;;
    transition) [[ $(resolve_release_home "$scratch/observed") == com.google.android.apps.nexuslauncher/.NexusLauncherActivity ]]; expected=3; waits=2 ;;
    persistent) fail resolve_release_home "$scratch/observed"; expected=12; waits=11 ;;
    *) fail resolve_release_home "$scratch/observed"; expected=1; waits=0 ;;
  esac
  [[ $(cat "$count") == "$expected" ]]
  if ((waits)); then [[ $(wc -l < "$scratch/waits") == "$waits" ]]; else [[ ! -f "$scratch/waits" ]]; fi
done
rm "$count"
ANDROID_SERIAL=usb-device fail resolve_release_home "$scratch/observed"
QEMU=0 fail resolve_release_home "$scratch/observed"
[[ ! -f $count ]]
printf 'PASS bounded HOME wait and all refusal controls\n'
