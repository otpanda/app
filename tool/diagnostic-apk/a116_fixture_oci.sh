#!/usr/bin/env bash
# Inert fixture only. The container sees a disposable output dir, no host credentials.
set -euo pipefail
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd)
: "${PREFLIGHT_RUN:?}"
image=docker.io/library/ubuntu@sha256:2cdbdced2e493da98397988c0b9d4da21e8d4e4294a9bda51ee17d2df95e246a
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/otpanda-oci-private.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -m 700 -- "$work/handoff"
printf 'inert sentinel\n' > "$work/signer-side-only"
export INERT_SIGNER_SENTINEL=not-for-candidate-workers
host_net=$(readlink /proc/self/ns/net)
host_pid=$(readlink /proc/self/ns/pid)
host_mnt=$(readlink /proc/self/ns/mnt)
uid=$(id -u); gid=$(id -g)
[[ $uid != 0 ]]
docker pull --platform linux/amd64 "$image"
for mode in status clean; do
  for flavor in google fdroid; do
    inbox=$(mktemp -d "$work/inbox.XXXXXXXX")
    docker run --rm --pull never --platform linux/amd64 --network none --read-only \
      --security-opt no-new-privileges=true --cap-drop ALL --user "$uid:$gid" --pids-limit 128 \
      --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m --mount "type=bind,src=$inbox,dst=/out" \
      --workdir /tmp "$image" /bin/bash -eu -c '
        [[ $(id -u) -ne 0 && ! -v INERT_SIGNER_SENTINEL && ! -v GITHUB_TOKEN && ! -v GITHUB_ENV && ! -v GITHUB_OUTPUT ]]
        [[ ! -e $1 && ! -e $2 && ! -e /var/run/docker.sock && ! -e /run/user ]]
        [[ $(readlink /proc/self/ns/net) != "$5" && $(readlink /proc/self/ns/pid) != "$6" && $(readlink /proc/self/ns/mnt) != "$7" ]]
        [[ $(wc -l < /proc/net/route) -eq 1 ]]
        grep -Eq "^NoNewPrivs:[[:space:]]+1$" /proc/self/status
        grep -Eq "^CapEff:[[:space:]]+0+$" /proc/self/status
        grep -Eq "^Seccomp:[[:space:]]+2$" /proc/self/status
        awk '\''$5 == "/" && $6 ~ /^ro(,|$)/ { found=1 } END { exit !found }'\'' /proc/self/mountinfo
        printf "inert OCI transport fixture %s %s\n" "$3" "$4" > /out/candidate.bin
      ' _ "$work/signer-side-only" "$work/handoff" "$mode" "$flavor" "$host_net" "$host_pid" "$host_mnt"
    python3 -I "$here/a116_private_gate.py" stage --inbox "$inbox" --handoff "$work/handoff" \
      --run "$PREFLIGHT_RUN" --mode "$mode" --flavor "$flavor"
    rm -rf -- "$inbox"
  done
done
python3 -I "$here/a116_private_gate.py" gate --handoff "$work/handoff" --run "$PREFLIGHT_RUN"
