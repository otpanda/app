#!/usr/bin/env bash
set -euo pipefail
[[ ${GITHUB_REF_NAME:-} =~ ^v[0-9]+\.[0-9]+\.[0-9]+([+._-]?[A-Za-z][A-Za-z0-9+._-]*)?$ ]]
google="otpanda-android-${GITHUB_REF_NAME}.apk"
nogoogle="otpanda-android-nogoogle-${GITHUB_REF_NAME}.apk"
proof=installed-proof/immediate-installed-apk-sha256.txt
[[ $(wc -l < "$proof") == 2 ]]
printf '%s\n' "candidate/$google" "candidate/$nogoogle" | LC_ALL=C sort > expected-paths
sed -n 's/^[0-9a-f]\{64\}  \(candidate\/.*\)$/\1/p' "$proof" | LC_ALL=C sort > witnessed-paths
cmp expected-paths witnessed-paths
# The very next step uploads dist/*. Refuse all unexpected files before it.
mapfile -t files < <(find dist -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort)
[[ ${#files[@]} == 2 && ${files[0]} == "$nogoogle" && ${files[1]} == "$google" ]]
[[ -f dist/$google && ! -L dist/$google && -f dist/$nogoogle && ! -L dist/$nogoogle ]]
mkdir candidate
cp -- "dist/$google" "dist/$nogoogle" candidate/
sha256sum --strict -c "$proof"
