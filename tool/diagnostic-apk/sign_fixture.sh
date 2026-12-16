#!/usr/bin/env bash
# Disposable signer only. Never call the repository release signer here.
set -euo pipefail
: "${ANDROID_TOOLS:?}" "${DIAGNOSTIC_NAME:?}" "${DIAGNOSTIC_CODE:?}"
input=$1
output=$2
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
check() {
  python3 "$here/check_apk.py" --aapt "$ANDROID_TOOLS/aapt" --apk "$1" \
    --name "$DIAGNOSTIC_NAME" --code "$DIAGNOSTIC_CODE"
}
check "$input"
if "$ANDROID_TOOLS/apksigner" verify "$input" >"$work/input-verification.log" 2>&1; then
  echo 'Refused an already signed diagnostic input.' >&2
  exit 1
fi
"$ANDROID_TOOLS/zipalign" -f -P 16 4 "$input" "$work/aligned.apk"
python3 - <<'PY' > "$work/password"
import secrets
print(secrets.token_hex(24))
PY
keytool -genkeypair -alias fixture -keyalg RSA -keysize 2048 -validity 2 \
  -dname 'CN=OTPanda disposable diagnostic fixture' -storetype PKCS12 \
  -keystore "$work/disposable.p12" -storepass:file "$work/password" \
  -keypass:file "$work/password" > "$work/keytool.log" 2>&1
"$ANDROID_TOOLS/apksigner" sign --ks "$work/disposable.p12" --ks-key-alias fixture \
  --ks-pass "file:$work/password" \
  --out "$output" "$work/aligned.apk"
check "$output"
keytool -exportcert -keystore "$work/disposable.p12" -storepass:file "$work/password" \
  -alias fixture > "$work/public-cert.der"
expected=$(sha256sum "$work/public-cert.der" | cut -d ' ' -f1)
actual=$("$ANDROID_TOOLS/apksigner" verify --print-certs "$output" |
  awk -F ': ' '/^Signer #1 certificate SHA-256 digest:/ {print $2}')
[[ "$actual" == "$expected" ]] || { echo 'Unexpected fixture signer.' >&2; exit 1; }
"$ANDROID_TOOLS/zipalign" -c -P 16 4 "$output" > "$work/zipalign.log"
