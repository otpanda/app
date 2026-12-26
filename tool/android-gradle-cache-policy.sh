#!/usr/bin/env bash
# Single ordinary Android CI build. Each job opts in with its exact Java cache result.
set -euo pipefail
: "${RUNNER_TEMP:?}"
case "${OTPANDA_GRADLE_CACHE_HIT:-false}" in true|false) ;; *) exit 2;; esac
(( $# >= 1 )) || exit 2
work=$(mktemp -d "$RUNNER_TEMP/otpanda-gradle-policy.XXXXXXXX")
init=''
cleanup() { [[ -z $init ]] || rm -f -- "$init"; rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
home=${GRADLE_USER_HOME:-$HOME/.gradle}

run_logged() {
  local logfile=$1; shift
  local -a codes
  set +e
  "$@" 2>&1 | tee "$logfile"
  codes=("${PIPESTATUS[@]}")
  set -e
  (( codes[1] == 0 )) || return 125
  return "${codes[0]}"
}

# A warm model cache does not ensure the repo's actual Gradle wrapper distribution was saved.
wrapper_props=android/gradle/wrapper/gradle-wrapper.properties
wrapper_url=''
if [[ -f $wrapper_props ]]; then
  wrapper_url=$(sed -n 's/^distributionUrl=//p' "$wrapper_props")
fi
wrapper_dist=${wrapper_url##*/}; wrapper_dist=${wrapper_dist%.zip}
if [[ ${OTPANDA_GRADLE_CACHE_HIT:-false} == true && $wrapper_dist =~ ^gradle-[0-9.]+-(bin|all)$ ]] &&
   [[ -d $home/wrapper/dists/$wrapper_dist ]] &&
   [[ -n $(find "$home/wrapper/dists/$wrapper_dist" -name "${wrapper_dist}.zip.ok" -type f -print -quit) ]]; then
  mkdir -p -- "$home/init.d"
  init=$(mktemp "$home/init.d/otpanda-ordinary-XXXXXXXX.gradle")
  cat > "$init" <<'INIT'
gradle.startParameter.setOffline(true)
gradle.beforeSettings {
    if (!gradle.startParameter.isOffline()) throw new GradleException('Offline dependency policy not active')
    println('OTPanda ordinary CI: Gradle dependency resolution offline before settings')
}
INIT
  code=0; run_logged "$work/offline.log" "$@" || code=$?
  rm -f -- "$init"; init=''
  if (( code == 0 )); then exit 0; fi
  # Gradle also reports an artifact-level miss after naming the missing JAR
  # and its coordinates. Match that diagnostic, not the bare offline phrase.
  if ! grep -Eiq 'No cached version of .+ available for offline mode|No cached version listing for .+ available for offline mode|No cached resource .+ available for offline mode|not available in offline mode' "$work/offline.log" &&
     ! grep -Eq '^[[:space:]>]*Could not download [^[:space:]()]+[.]jar \([^[:space:]():]+:[^[:space:]():]+:[^[:space:]():]+\): No cached version available for offline mode[[:space:]]*$' "$work/offline.log"; then
    exit "$code"
  fi
  echo 'Restored Gradle cache is incomplete for this flavor; one bounded online fallback is allowed.'
else
  echo 'No exact usable Gradle cache and wrapper pair; ordinary CI will use the configured upstream once.'
fi

code=0; run_logged "$work/online.log" "$@" || code=$?
if (( code == 0 )); then exit 0; fi
if ! grep -Ei 'repo\.maven\.apache\.org/maven2(/|[^[:space:]]*)' "$work/online.log" | grep -Eiq 'status code 429|429 Too Many Requests|HTTP 429'; then
  exit "$code"
fi
# Flutter already retries within its Gradle invocation. Add at most one slower CI retry.
echo 'Maven Central returned 429 on the online path; waiting 30 seconds before one final attempt.'
sleep 30
code=0; run_logged "$work/final.log" "$@" || code=$?
exit "$code"
