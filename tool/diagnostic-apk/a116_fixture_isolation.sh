#!/usr/bin/env bash
# A topology test only; this runs a fixed inert command, not APK builds or signing.
set -euo pipefail
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd)
: "${PREFLIGHT_RUN:?}"
bwrap=$(command -v bwrap)
python=$(command -v python3)
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/otpanda-private.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -m 700 -- "$work/handoff"
# A harmless sentinel simulates a signer-side file and variable. Both must be absent inside.
printf 'inert sentinel\n' > "$work/signer-side-only"
export INERT_SIGNER_SENTINEL=not-for-candidate-workers
host_net=$(readlink /proc/self/ns/net)
host_pid=$(readlink /proc/self/ns/pid)
host_user=$(readlink /proc/self/ns/user)
host_mnt=$(readlink /proc/self/ns/mnt)
for mode in status clean; do
  for flavor in google fdroid; do
    inbox=$(mktemp -d "$work/inbox.XXXXXXXX")
    "$bwrap" --unshare-all --unshare-user --unshare-pid --unshare-net --die-with-parent --new-session \
      --cap-drop ALL --clearenv --setenv PATH /usr/bin:/bin --setenv HOME /tmp \
      --ro-bind /usr /usr --ro-bind /bin /bin --ro-bind /lib /lib --ro-bind /lib64 /lib64 \
      --proc /proc --dev /dev --tmpfs /tmp --bind "$inbox" /out --chdir /tmp -- \
      /bin/bash -eu -c '
        [[ ! -v INERT_SIGNER_SENTINEL && ! -v GITHUB_TOKEN && ! -v GITHUB_ENV && ! -v GITHUB_OUTPUT ]]
        [[ ! -e $1 && ! -e $2 && ! -e /var/run/docker.sock && ! -e /run/user ]]
        [[ $(readlink /proc/self/ns/net) != "$5" && $(readlink /proc/self/ns/pid) != "$6" ]]
        [[ $(readlink /proc/self/ns/user) != "$7" && $(readlink /proc/self/ns/mnt) != "$8" ]]
        [[ $(wc -l < /proc/net/route) -eq 1 ]]
        grep -Eq "^CapEff:[[:space:]]+0+$" /proc/self/status
        printf "inert transport fixture %s %s\n" "$3" "$4" > /out/candidate.bin
      ' _ "$work/signer-side-only" "$work/handoff" "$mode" "$flavor" "$host_net" "$host_pid" "$host_user" "$host_mnt"
    "$python" -I "$here/a116_private_gate.py" stage --inbox "$inbox" --handoff "$work/handoff" \
      --run "$PREFLIGHT_RUN" --mode "$mode" --flavor "$flavor"
    rm -rf -- "$inbox"
  done
done
"$python" -I "$here/a116_private_gate.py" gate --handoff "$work/handoff" --run "$PREFLIGHT_RUN"
