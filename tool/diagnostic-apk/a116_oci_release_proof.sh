#!/usr/bin/env bash
# Host controller. Exact no-secret test identities, no uploads, no candidate logs forwarded.
set -euo pipefail
umask 077
: "${PREFLIGHT_RUN:?}" "${RUNNER_TEMP:?}" "${JAVA_HOME:?}" "${ANDROID_HOME:?}" "${FLUTTER_ROOT:?}" "${PUB_CACHE:?}"
control=$(pwd -P)
# These actual GitHub checkouts are siblings; no runner-wide or home mounts.
status_root=$(realpath "$control/../app")
clean_root=$(realpath "$control/../app-clean")
[[ $(git -C "$status_root" rev-parse HEAD) == e5e29829385e0c5e68c8e994cc40ca7bd165fe2a ]]
[[ $(git -C "$clean_root" rev-parse HEAD) == 1d7fd37c2ad6c737d40034c9e2f20ff8f2526c95 ]]
cmp "$status_root/pubspec.lock" "$clean_root/pubspec.lock"
for repo in "$status_root" "$clean_root" "$control"; do
  if git -C "$repo" config --local --name-only --get-regexp 'extraheader|credential'; then exit 1; fi
done
[[ $(git -C "$FLUTTER_ROOT" rev-parse HEAD) == ae9b586f34a8443573f82ef57c3bf914a908cbf7 ]]
[[ -d $PUB_CACHE/hosted && -d $PUB_CACHE/hosted-hashes ]]
gcache=${GRADLE_USER_HOME:-$HOME/.gradle}
[[ -d $gcache/wrapper/dists && -d $gcache/caches/modules-2 ]]
uid=$(id -u); gid=$(id -g)
[[ $uid != 0 ]]
host_net=$(readlink /proc/self/ns/net); host_pid=$(readlink /proc/self/ns/pid); host_mnt=$(readlink /proc/self/ns/mnt)
work=$(mktemp -d "$RUNNER_TEMP/a116-oci-proof.XXXXXXXX")
image=otpanda-a116-fixture-oci:one-run
cleanup() { docker image rm "$image" >/dev/null || true; rm -rf -- "$work"; }
trap cleanup EXIT
mkdir -m 700 -- "$work/docker-context" "$work/handoff"
# No repo contents in the Docker build context. The same base digest passed the inert run.
docker build --platform linux/amd64 --pull --tag "$image" --file - "$work/docker-context" <<'DOCKERFILE'
FROM docker.io/library/ubuntu@sha256:2cdbdced2e493da98397988c0b9d4da21e8d4e4294a9bda51ee17d2df95e246a
# Use Ubuntu's signed point-in-time archive. The live archive advertised
# the Python 3.12 packages before every serving node had them.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates \
    && DEBIAN_FRONTEND=noninteractive apt install --update --snapshot 20261216T163000Z -y --no-install-recommends bash binutils file git libglu1-mesa openssl python3 unzip xz-utils zip \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE

run_oci() {
  local phase=$1
  local -a mounts
  if [[ $phase == build ]]; then
    mounts=(--mount "type=bind,src=$leg,dst=/work")
  else
    # A fresh no-secret container validates the APK; build code is not executed here.
    mounts=(--mount "type=bind,src=$leg/app,dst=/work/app,readonly" --mount "type=bind,src=$inbox,dst=/out")
  fi
  docker run --rm --pull never --platform linux/amd64 --network none --read-only \
    --security-opt no-new-privileges=true --cap-drop ALL --user "$uid:$gid" --pids-limit 1024 \
    --tmpfs /tmp:rw,nosuid,nodev,size=512m,mode=1777 \
    --mount "type=bind,src=$control/tool,dst=/control/tool,readonly" \
    --mount "type=bind,src=$JAVA_HOME,dst=/jdk,readonly" \
    --mount "type=bind,src=$ANDROID_HOME,dst=/sdk,readonly" "${mounts[@]}" \
    --env "CASE_MODE=$mode" --env "FLAVOR=$flavor" --env "HOST_NET=$host_net" --env "HOST_PID=$host_pid" --env "HOST_MNT=$host_mnt" \
    --env JAVA_HOME=/jdk --env ANDROID_HOME=/sdk --env ANDROID_SDK_ROOT=/sdk --env HOME=/work/home \
    --env GRADLE_USER_HOME=/work/gradle --env PUB_CACHE=/work/pub --env RUNNER_TEMP=/tmp \
    --env CI=true --env FLUTTER_SUPPRESS_ANALYTICS=true --env PATH=/jdk/bin:/usr/bin:/bin \
    "$image" /bin/bash /control/tool/diagnostic-apk/a116_oci_release_worker.sh "$phase"
}

for mode in status clean; do
  for flavor in google fdroid; do
    leg=$(mktemp -d "$work/leg.XXXXXXXX")
    inbox=$(mktemp -d "$work/inbox.XXXXXXXX")
    repo=$status_root; [[ $mode != clean ]] || repo=$clean_root
    mkdir -m 700 -- "$leg/app" "$leg/home" "$leg/gradle" "$leg/pub"
    printf 'Start %s/%s: %s KiB free\n' "$mode" "$flavor" "$(df -Pk "$work" | awk 'END {print $4}')"
    begin=$SECONDS
    cp -a --reflink=auto -- "$repo/." "$leg/app/"
    cp -a --reflink=auto -- "$FLUTTER_ROOT" "$leg/flutter"
    cp -a --reflink=auto -- "$gcache/wrapper" "$gcache/caches" "$leg/gradle/"
    cp -a --reflink=auto -- "$PUB_CACHE/hosted" "$PUB_CACHE/hosted-hashes" "$leg/pub/"
    install -D -m 0644 "$control/tool/diagnostic-apk/a116_gradle_offline.init.gradle" "$leg/gradle/init.d/a116-offline.gradle"
    if ! run_oci build > "$work/build.log" 2>&1; then
      printf 'FAIL %s/%s OCI build. Checkpoint flags: isolation=%s gradle_offline=%s pub_cache_error=%s other_cache_error=%s no_disk=%s\n' \
        "$mode" "$flavor" \
        "$(grep -Fc 'OCI checks active' "$work/build.log" || true)" \
        "$(grep -Fc 'OTPanda fixture: Gradle dependency resolution offline before settings' "$work/build.log" || true)" \
        "$(grep -Ec 'cache in offline mode|could not find package.*in cache' "$work/build.log" || true)" \
        "$(grep -Eic 'cache.*not available|no cached version|network is unreachable|could not resolve host' "$work/build.log" || true)" \
        "$(grep -Fic 'no space left on device' "$work/build.log" || true)"
      exit 1
    fi
    grep -Fxq 'OCI checks active' "$work/build.log"
    grep -Fq 'OTPanda fixture: Gradle dependency resolution offline before settings' "$work/build.log"
    grep -Fq "Built build/app/outputs/flutter-apk/app-$flavor-release.apk" "$work/build.log"
    run_oci verify > "$work/verify.log" 2>&1 || { printf 'FAIL %s/%s isolated disposable APK checks\n' "$mode" "$flavor"; exit 1; }
    grep -Fxq 'OCI checks active' "$work/verify.log"
    grep -Fq 'PASS: exact app source, normal shrinking, non-debuggable ' "$work/verify.log"
    python3 -I "$control/tool/diagnostic-apk/a116_private_gate.py" stage --inbox "$inbox" --handoff "$work/handoff" \
      --run "$PREFLIGHT_RUN" --mode "$mode" --flavor "$flavor"
    printf 'PASS %s/%s: offline Gradle normal-shrink release, unsigned source APK and disposable signer/flavor verified; %s bytes; %ss including private copies; %s KiB free\n' \
      "$mode" "$flavor" "$(stat -c %s "$work/handoff/$mode-$flavor.bin")" "$((SECONDS-begin))" "$(df -Pk "$work" | awk 'END {print $4}')"
    rm -rf -- "$leg" "$inbox" "$work/build.log" "$work/verify.log"
  done
done
python3 -I "$control/tool/diagnostic-apk/a116_private_gate.py" gate --handoff "$work/handoff" --run "$PREFLIGHT_RUN"
printf 'Four exact fixture candidates passed; no upload and local cleanup on exit.\n'
