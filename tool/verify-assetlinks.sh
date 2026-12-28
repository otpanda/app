#!/usr/bin/env bash
set -euo pipefail
# The installed acceptance never performs a passkey sign-in, so the two files
# that decide whether one can work are checked directly: each must name this
# app and the pinned release signer. The Pages file is the one passkeys depend
# on (the RP ID is otpanda.github.io); the API's file covers app links.
pinned='0E:9F:AE:59:41:14:13:46:C2:8C:EB:FF:7A:CE:CB:B5:B2:8F:05:70:3B:09:3A:6B:D8:1E:D4:56:66:49:18:D6'
for url in \
  'https://otpanda.github.io/.well-known/assetlinks.json' \
  'https://otpanda-api.abrahammurciano.workers.dev/.well-known/assetlinks.json'; do
  body=$(curl -fsS --max-time 20 --retry 3 --retry-delay 2 "$url") || {
    printf 'cannot read %s\n' "$url" >&2
    exit 1
  }
  compact=$(tr -d '[:space:]' <<<"$body")
  grep -Fq '"package_name":"app.otpanda"' <<<"$compact" || {
    printf '%s does not name app.otpanda\n' "$url" >&2
    exit 1
  }
  grep -Fq "\"$pinned\"" <<<"$compact" || {
    printf '%s does not list the pinned signer %s\n' "$url" "$pinned" >&2
    exit 1
  }
  printf 'assetlinks ok: %s lists app.otpanda with %s\n' "$url" "$pinned"
done
