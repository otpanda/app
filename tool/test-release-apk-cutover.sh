#!/usr/bin/env bash
# Synthetic tests for the signer-aware fixture matrix in
# tool/release-apk-acceptance.sh. No emulator, device or release assets: adb and
# apksigner are shimmed, and the fake adb enforces Android's own rule that a
# build cannot be installed over one with a different signer.
# Run from anywhere: bash tool/test-release-apk-cutover.sh
set -uo pipefail
cd "$(dirname "$0")/.."
REPO=$(pwd)
RETIRED=05c62f2d61fbdc150fddda58e7fbc836650a65743ab53f1393ae08d55ca85999
PINNED=0e9fae5941141346c28cebff7acecbb5b28f05703b093a6bd81ed456664918d6
export GITHUB_REF_NAME=v1.0.0a1.42
export ANDROID_HOME="$REPO/repair-out-test-sdk"
CANDIDATE_CODE=2026115100
FIXTURE_CODE=2026112612

fail(){ echo "FAIL: $*" >&2; exit 1; }
pass(){ echo "PASS: $*"; }

make_shims(){
 local d="$1"
 mkdir -p "$d/shims" "$d/sdk/build-tools/36.0.0" "$d/repair-out" "$d/apks"
 cat > "$d/sdk/build-tools/36.0.0/apksigner" <<'SH'
#!/usr/bin/env bash
# Signer identity comes from the file name: "pinned" fixtures and every
# candidate carry the pinned key, everything else the retired one.
case "$*" in
 *pinned*|*candidate*) echo 'Signer #1 certificate SHA-256 digest: 0e9fae5941141346c28cebff7acecbb5b28f05703b093a6bd81ed456664918d6' ;;
 *) echo 'Signer #1 certificate SHA-256 digest: 05c62f2d61fbdc150fddda58e7fbc836650a65743ab53f1393ae08d55ca85999' ;;
esac
SH
 cat > "$d/shims/adb" <<'SH'
#!/usr/bin/env bash
set -eu
dir=$FAKE_ADB_DIR
state=$dir/installed
sentinel=$dir/sentinel
code_of(){ case "$1" in *candidate*) echo "$CANDIDATE_CODE" ;; *) echo "$FIXTURE_CODE" ;; esac; }
name_of(){ case "$1" in *candidate*) echo "${GITHUB_REF_NAME#v}" ;; *) echo 1.0.0a1.12 ;; esac; }
signer_of(){ case "$1" in *pinned*|*candidate*) echo pinned ;; *) echo retired ;; esac; }
case "${1:-}" in
 uninstall)
  [ -f "$state" ] || { echo 'Failure [DELETE_FAILED_INTERNAL_ERROR]'; exit 1; }
  rm -f "$state"
  [ -f "$dir/keep-data" ] || rm -f "$sentinel"
  echo Success ;;
 install)
  shift
  replace=0
  if [ "${1:-}" = "-r" ];then replace=1; shift; fi
  apk=$1
  if [ -f "$state" ];then
   prev=$(cat "$state")
   if [ "$(signer_of "$prev")" != "$(signer_of "$apk")" ] && [ ! -f "$dir/allow-signer-change" ];then
    echo "adb: failed to install $apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Existing package app.otpanda signatures do not match newer version; ignoring!]"
    exit 1
   fi
   [ "$replace" = 1 ] || { echo "adb: failed to install $apk: Failure [INSTALL_FAILED_ALREADY_EXISTS]"; exit 1; }
  fi
  echo "$apk" > "$state"
  printf 'Performing Streamed Install\nSuccess\n' ;;
 shell)
  shift
  case "$*" in
   'mkdir -p /data/user/0/app.otpanda/files; echo otpanda-synthetic-upgrade-sentinel > /data/user/0/app.otpanda/files/upgrade-proof')
    echo otpanda-synthetic-upgrade-sentinel > "$sentinel" ;;
   'cat /data/user/0/app.otpanda/files/upgrade-proof')
    # A device that cannot answer is not the same as a file that is gone.
    if [ -f "$dir/cat-offline" ];then
     echo 'error: device offline' >&2
     exit 1
    fi
    if [ ! -f "$sentinel" ];then
     echo 'cat: /data/user/0/app.otpanda/files/upgrade-proof: No such file or directory' >&2
     exit 1
    fi
    cat "$sentinel" ;;
   dumpsys*)
    apk=$(cat "$state" 2>/dev/null || echo '')
    printf ' versionName=%s\n versionCode=%s\n firstInstallTime=2026-12-14 13:10:%s\n' \
      "$(name_of "$apk")" "$(code_of "$apk")" "$(cat "$dir/install-time" 2>/dev/null || echo 29)" ;;
   *) : ;;
  esac ;;
 *) : ;;
esac
SH
 chmod +x "$d/sdk/build-tools/36.0.0/apksigner" "$d/shims/adb"
 printf 'fixture' > "$d/apks/retired-fixture.apk"
 printf 'fixture' > "$d/apks/pinned-fixture.apk"
 printf 'candidate' > "$d/apks/candidate.apk"
 printf '%s' "$d"
}

# Runs install_fixture_then_candidate exactly as main() calls it: a plain command
# in a shell with the CI's errexit semantics.
run_case(){
 local d="$1" source="$2" rc=0
 PATH="$d/shims:$PATH" FAKE_ADB_DIR="$d" ANDROID_HOME="$d/sdk" \
  CANDIDATE_CODE="$CANDIDATE_CODE" FIXTURE_CODE="$FIXTURE_CODE" \
  bash --noprofile --norc -c '
   set -euo pipefail
   cd "$1"
   source "$2"
   install_fixture_then_candidate case "$3" "$1/apks/candidate.apk"
  ' _ "$d" "$REPO/tool/release-apk-acceptance.sh" "$source" >"$d/case.log" 2>&1 || rc=$?
 printf '%s' "$rc"
}

# 0. Sourcing defines the new function without running the gate.
out=$(bash --noprofile --norc -c 'source "$1"; type install_fixture_then_candidate signer_of' _ "$REPO/tool/release-apk-acceptance.sh" 2>&1) || fail "sourcing: exited nonzero ($out)"
printf '%s' "$out" | grep -q 'install_fixture_then_candidate is a function' || fail "sourcing: function missing"
pass "sourcing defines the signer-aware matrix without running the gate"

# 1. A fixture on the candidate's own signer keeps the in-place upgrade proof.
d=$(make_shims "$(mktemp -d)")
rc=$(run_case "$d" "$d/apks/pinned-fixture.apk")
[ "$rc" = 0 ] || fail "same signer: exited $rc ($(tail -3 "$d/case.log"))"
grep -q 'Performing Streamed Install' "$d/repair-out/case-upgrade.txt" || fail "same signer: no in-place install attempted"
grep -q 'PASS case in-place upgrade' "$d/repair-out/case-proof.txt" || fail "same signer: proof line missing"
grep -q 'otpanda-synthetic-upgrade-sentinel' "$d/repair-out/case-preserved-data.txt" || fail "same signer: data not proven preserved"
pass "a fixture on the candidate's signer still proves an in-place upgrade with its data"

# 2. A fixture on the retired signer proves the refusal and the cutover.
d=$(make_shims "$(mktemp -d)")
rc=$(run_case "$d" "$d/apks/retired-fixture.apk")
[ "$rc" = 0 ] || fail "signer change: exited $rc ($(tail -3 "$d/case.log"))"
grep -q 'INSTALL_FAILED_UPDATE_INCOMPATIBLE' "$d/repair-out/case-upgrade.txt" || fail "signer change: refusal not recorded"
grep -q '^Success' "$d/repair-out/case-cutover-install.txt" || fail "signer change: no clean install"
grep -q 'PASS case cutover' "$d/repair-out/case-proof.txt" || fail "signer change: cutover proof line missing"
[ ! -f "$d/sentinel" ] || fail "signer change: the old build's data survived"
pass "a fixture on the retired signer proves the refusal and a clean cutover"

# 3. An in-place install that succeeds across a signer change is a failure: the
#    acceptance must never accept a cutover that quietly upgraded.
d=$(make_shims "$(mktemp -d)")
: > "$d/allow-signer-change"
rc=$(run_case "$d" "$d/apks/retired-fixture.apk")
[ "$rc" != 0 ] || fail "silent cross-signer upgrade: accepted"
grep -q 'upgraded across a signer change' "$d/case.log" || fail "silent cross-signer upgrade: no explicit error"
pass "a cross-signer upgrade that succeeds is refused"

# 4. A cutover that keeps the old build's data is a failure.
d=$(make_shims "$(mktemp -d)")
: > "$d/keep-data"
rc=$(run_case "$d" "$d/apks/retired-fixture.apk")
[ "$rc" != 0 ] || fail "carried data: accepted"
grep -q "kept the previous build's data" "$d/case.log" || fail "carried data: no explicit error"
pass "a cutover that keeps the previous build's data is refused"

# 5. A cutover whose data check cannot reach the device proves nothing and must
#    not pass on the missing-file path by accident.
d=$(make_shims "$(mktemp -d)")
: > "$d/cat-offline"
rc=$(run_case "$d" "$d/apks/retired-fixture.apk")
[ "$rc" != 0 ] || fail "transport failure: accepted"
grep -q 'absence is unproven' "$d/case.log" || fail "transport failure: no explicit error"
pass "a cutover whose data read fails for any other reason is refused"

printf 'PASS the fixture matrix proves an upgrade or a cutover according to the signer\n'
