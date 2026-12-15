#!/usr/bin/env bash
set -euo pipefail
script="$(pwd)/tool/release-android-publish-proof.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export GITHUB_REF_NAME=v1.0.0a1.15
google="otpanda-android-$GITHUB_REF_NAME.apk"
nogoogle="otpanda-android-nogoogle-$GITHUB_REF_NAME.apk"
for mode in good extra mismatched duplicate no-proof; do
  (
    mkdir -p "$root/$mode"; cd "$root/$mode"
    mkdir dist installed-proof candidate
    printf '%s' google > "candidate/$google"; printf '%s' nogoogle > "candidate/$nogoogle"
    cp -- candidate/*.apk dist/
    sha256sum -- "candidate/$google" "candidate/$nogoogle" > installed-proof/immediate-installed-apk-sha256.txt
    rm -r candidate
    case $mode in
      extra) touch dist/unexpected ;;
      mismatched) printf extra >> "dist/$google" ;;
      duplicate) sha256sum "dist/$google" | sed 's@  dist/@  candidate/@' | tee installed-proof/immediate-installed-apk-sha256.txt >> repeated; cat repeated >> installed-proof/immediate-installed-apk-sha256.txt ;;
      no-proof) rm installed-proof/immediate-installed-apk-sha256.txt ;;
    esac
    if [[ $mode == good ]]; then bash "$script"; elif bash "$script"; then printf 'unexpected success: %s\n' "$mode" >&2; exit 1; fi
  )
done
printf 'PASS exact publication byte binding and all refusal controls\n'
