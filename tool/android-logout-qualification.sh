#!/usr/bin/env bash
# Same disposable emulator and same loopback D1 for both phases. Never a handset.
set -euo pipefail
# QUAL_TRACE=1 traces every command: a silent `set -e` exit gives no line number,
# which has cost several runs already.
[[ "${QUAL_TRACE:-0}" == 1 ]] && set -x
API_DIR="${API_DIR:?local pinned fixture API checkout required}"
OUT="${1:-native-logout-out}"
DEVICE="${DEVICE:-emulator-5554}"
PORT="${PORT:-8787}"
[[ "$DEVICE" =~ ^emulator-[0-9]+$ ]] || { echo 'Refusing a non-emulator target'; exit 2; }
adb_target() { adb -s "$DEVICE" "$@"; }
[[ "$(adb_target shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]] || { echo 'Refusing a non-emulator target'; exit 2; }
mkdir -p "$OUT"
# Apply the egress deny in the emulator guest, not the GitHub runner. The
# disposable google_apis emulator provides root ADB. If it cannot install and
# independently positively read back both rules, do not build or launch the app.
adb_target root > "$OUT/guest-isolation.log" 2>&1
adb_target wait-for-device
[[ "$(adb_target shell id -u | tr -d '\r\n')" == 0 ]] || { echo 'Guest isolation needs root'; exit 2; }
CHECKER="$(cd "$(dirname "$0")" && pwd)/android-logout-guest-check.sh"
check_guest_isolation() { bash "$CHECKER" "$DEVICE"; }
adb_target shell iptables -I OUTPUT 1 '!' -o lo -j REJECT >> "$OUT/guest-isolation.log" 2>&1
adb_target shell ip6tables -I OUTPUT 1 '!' -o lo -j REJECT >> "$OUT/guest-isolation.log" 2>&1
check_guest_isolation >> "$OUT/guest-isolation.log" 2>&1
printf '%s\n' 'Verified top-priority IPv4/IPv6 guest egress rules; loopback only' >> "$OUT/guest-isolation.log"
( cd "$API_DIR" && npm ci --no-audit --no-fund )
( cd "$API_DIR" && OTPANDA_LOGOUT_CHECKER="$CHECKER" OTPANDA_LOGOUT_DEVICE="$DEVICE" exec node tool/native-roundtrip-harness.mjs --logout-qualification --port "$PORT" ) > "$OUT/harness.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; adb_target reverse --remove "tcp:$PORT" 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do
  grep -q '^READY' "$OUT/harness.log" && break
  kill -0 "$pid" || { cat "$OUT/harness.log"; exit 1; }
  sleep 2
done
grep -q '^READY' "$OUT/harness.log"
# A fresh emulator can drop off adb for a moment right after boot; retry the
# reverse tunnel instead of failing the whole qualification silently.
for attempt in $(seq 1 10); do
  adb wait-for-device
  if adb_target reverse "tcp:$PORT" "tcp:$PORT"; then
    break
  fi
  if [[ "$attempt" == 10 ]]; then
    echo "adb reverse failed after $attempt attempts; emulator not reachable"
    exit 1
  fi
  sleep 3
done
adb_target uninstall app.otpanda > "$OUT/initial-package-reset.txt" 2>&1 || true
origin="http://127.0.0.1:$PORT"
mode="${MODE:-ordinary}"
case "$mode" in
  ordinary) interrupted=false; phases=(cleanup restart) ;;
  fresh) interrupted=false; phases=(fresh) ;;
  interrupted) interrupted=true; phases=(cleanup recover restart resume) ;;
  *) echo 'Unrecognized qualification fixture mode'; exit 2 ;;
esac
# A fresh emulator can still be settling when the loop starts.
adb wait-for-device
evidence_extractor="$(cd "$(dirname "$0")" && pwd)/extract-shots.py"
sealed_journal_hash() {
  local result
  result=$(adb_target shell run-as app.otpanda sha256sum no_backup/otpanda-native-logout-journal-v1/pending | tr -d '\r')
  [[ "$result" =~ ^([0-9a-f]{64})[[:space:]] ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}
interrupted_hash=''
terminal_hash=''
for phase in "${phases[@]}"; do
  check_guest_isolation >> "$OUT/guest-isolation.log" 2>&1
  # 'fresh' is a first phase on a cleared install, exactly like cleanup: it must
  # not inherit anything from a preceding phase.
  if [[ "$phase" != cleanup && "$phase" != fresh ]]; then
    package=$(adb_target shell pm path app.otpanda | tr -d '\r' || true)
    [[ "$package" == package:* ]] || { echo 'Fixture package did not survive preceding phase'; exit 1; }
    adb_target shell am force-stop app.otpanda
    if [[ "$phase" == recover ]]; then
      [[ -n "$interrupted_hash" && "$(sealed_journal_hash)" == "$interrupted_hash" ]] || {
        echo 'The same sealed journal did not survive force-stop'; exit 1;
      }
      printf '%s\n' 'Same sealed journal file verified after force-stop' > "$OUT/storage-continuity.txt"
    elif [[ "$phase" == restart || "$phase" == resume ]]; then
      [[ -n "$terminal_hash" && "$(sealed_journal_hash)" == "$terminal_hash" ]] || {
        echo 'The completed sealed journal did not survive force-stop'; exit 1;
      }
    fi
    stopped=$(adb_target shell 'pidof app.otpanda || true' | tr -d '\r\n')
    [[ -z "$stopped" ]] || { echo 'Previous app process still exists'; exit 1; }
    printf '%s\n' 'Previous app process stopped; app storage and loopback D1 retained' > "$OUT/$phase-boundary.txt"
  fi
  { date -u '+host epoch=%s'; adb_target shell date -u '+emulator epoch=%s'; } > "$OUT/$phase-clock.txt"
  if ! flutter test --no-pub --no-uninstall integration_test/android_logout_qualification_test.dart --flavor google -d "$DEVICE" \
    --dart-define="OTPANDA_API_ORIGIN=$origin" --dart-define="HARNESS=$origin" \
    --dart-define=OTPANDA_LOGOUT_NETWORK_ISOLATED=true --dart-define=OTPANDA_LOGOUT_QUALIFICATION=true --dart-define="OTPANDA_LOGOUT_PHASE=$phase" \
    --dart-define="OTPANDA_LOGOUT_TEST_INTERRUPT=$interrupted" \
    --reporter expanded 2>&1 | tee "$OUT/$phase.log"; then
    printf '%s\n' 'Fixture test failed; rechecking guest egress' >> "$OUT/guest-isolation.log"
    if ! check_guest_isolation >> "$OUT/guest-isolation.log" 2>&1; then
      printf '%s\n' 'Guest isolation could not be verified after failure' >> "$OUT/guest-isolation.log"
    fi
    python3 "$evidence_extractor" "$OUT/$phase.log" "$OUT/shots" || true
    exit 1
  fi
  check_guest_isolation >> "$OUT/guest-isolation.log" 2>&1
  if [[ "$phase" != cleanup ]] && grep -Fq 'Uninstalling old version...' "$OUT/$phase.log"; then
    echo 'Flutter uninstalled a previously installed fixture; result rejected'; exit 1
  fi
  grep -q "LOGOUT_FIXTURE launch isolation verified: $phase" "$OUT/harness.log"
  # 'fresh' is a first phase that ends inside the app: it signs in and sets up,
  # and never hands the process over, so it has a launch witness and no finish.
  if [[ "$phase" != fresh ]]; then
    grep -q "LOGOUT_FIXTURE finish isolation verified: $phase" "$OUT/harness.log"
  fi
  grep -q "LOGOUT_QUALIFICATION $phase complete" "$OUT/$phase.log"
  if [[ "$phase" == restart && "$interrupted" == true ]]; then
    grep -q 'LOGOUT_QUALIFICATION fresh grant confirmed, successor admission deliberately held' "$OUT/$phase.log"
  fi
  python3 "$evidence_extractor" "$OUT/$phase.log" "$OUT/shots"
  if [[ "$phase" == cleanup && "$interrupted" == true ]]; then
    interrupted_hash=$(sealed_journal_hash)
    printf '%s\n' 'Sealed journal file present after the first app process ended' > "$OUT/storage-before-restart.txt"
  elif [[ "$phase" == restart || "$phase" == resume ]]; then
    [[ "$(sealed_journal_hash)" == "$terminal_hash" ]] || {
      echo 'The completed sealed journal did not survive actual relaunch'; exit 1;
    }
    printf '%s\n' 'Completed sealed journal survived force-stop and actual relaunch' > "$OUT/terminal-continuity.txt"
  elif [[ "$phase" != fresh ]]; then
    # 'fresh' leaves no sealed pending journal: it is a first phase that ends
    # with the app still running, so there is nothing for the later phases to
    # compare against. Every phase that hands over still records its terminal.
    terminal_hash=$(sealed_journal_hash)
    if [[ "$phase" == recover && "$terminal_hash" == "$interrupted_hash" ]]; then
      echo 'Restart recovery did not change the confirmed journal to a terminal cell'; exit 1
    fi
  fi
done
