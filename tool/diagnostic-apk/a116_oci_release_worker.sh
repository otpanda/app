#!/usr/bin/env bash
# Runs only inside the test-only OCI build/check container. Never uses a real key.
set -euo pipefail
umask 077
: "${CASE_MODE:?}" "${FLAVOR:?}" "${HOST_NET:?}" "${HOST_PID:?}" "${HOST_MNT:?}"
[[ $FLAVOR == google || $FLAVOR == fdroid ]]
[[ $(id -u) -ne 0 && ! -v GITHUB_TOKEN && ! -v GITHUB_ENV && ! -v GITHUB_OUTPUT ]]
[[ ! -e /var/run/docker.sock && ! -e /run/user ]]
[[ $(readlink /proc/self/ns/net) != "$HOST_NET" && $(readlink /proc/self/ns/pid) != "$HOST_PID" && $(readlink /proc/self/ns/mnt) != "$HOST_MNT" ]]
[[ $(wc -l < /proc/net/route) -eq 1 ]]
grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/self/status
grep -Eq '^CapEff:[[:space:]]+0+$' /proc/self/status
grep -Eq '^Seccomp:[[:space:]]+2$' /proc/self/status
awk '$5 == "/" && $6 ~ /^ro(,|$)/ { found=1 } END { exit !found }' /proc/self/mountinfo
printf 'OCI checks active\n'
case "$CASE_MODE" in
  status) EXPECTED_SOURCE=e5e29829385e0c5e68c8e994cc40ca7bd165fe2a; DIAGNOSTIC_VERSION=9.0.0-fixture-status; DIAGNOSTIC_CODE=99001; STATUS_FLAG=true;;
  clean) EXPECTED_SOURCE=1d7fd37c2ad6c737d40034c9e2f20ff8f2526c95; DIAGNOSTIC_VERSION=9.0.0-fixture-clean; DIAGNOSTIC_CODE=99002; STATUS_FLAG=false;;
  *) exit 1;;
esac
export EXPECTED_SOURCE DIAGNOSTIC_CODE DIAGNOSTIC_VERSION STATUS_FLAG
control=/control/tool/diagnostic-apk
case "${1:?}" in
  build)
    cd /work/app
    export PATH=/work/flutter/bin:/jdk/bin:/usr/bin:/bin
    # Use the checked-in release helper unchanged. Only alter the offline package
    # bootstrap: create a throwaway scaffold without Pub, then explicitly use the
    # prewarmed project Pub cache. Keep Flutter's release-aware registration step.
    flutter() {
      case "${1:-}:${2:-}" in
        create:*) shift; command flutter create --no-pub "$@";;
        pub:get) shift 2; command flutter pub get --offline "$@";;
        *) command flutter "$@";;
      esac
    }
    export -f flutter
    bash "$control/a116_build_release.sh"
    ;;
  verify)
    export HOME=/tmp/checker-home
    mkdir -m 700 "$HOME"
    cd /work
    bash "$control/a116_prove_disposable_release.sh"
    cp -- "app/build/app/outputs/flutter-apk/app-$FLAVOR-release.apk" /out/candidate.bin
    ;;
  *) exit 1;;
esac
