#!/usr/bin/env bash
# Old release signer is passed only to this job step; no key or inputs are published.
set -euo pipefail
umask 077
: "${OLD_KEYSTORE_B64:?}" "${OLD_STORE_PASSWORD:?}" "${OLD_KEY_ALIAS:?}" "${OLD_KEY_PASSWORD:?}"
: "${DIAGNOSTIC_VERSION:?}" "${DIAGNOSTIC_CODE:?}" "${FLAVOR:?}" "${RUNNER_TEMP:?}" "${ANDROID_HOME:?}"
[[ $FLAVOR == google || $FLAVOR == fdroid ]]
[[ $DIAGNOSTIC_VERSION == 1.0.0a1.16.1 && $DIAGNOSTIC_CODE == 2026112685 || $DIAGNOSTIC_VERSION == 1.0.0a1.16.2 && $DIAGNOSTIC_CODE == 2026112686 ]]
control=$(cd "$(dirname "$0")" && pwd)
bt=$ANDROID_HOME/build-tools/36.0.0
unsigned=app/build/app/outputs/flutter-apk/app-$FLAVOR-release.apk
[[ -f $unsigned && ! -L $unsigned ]]
work=$(mktemp -d "$RUNNER_TEMP/a116-sign.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$unsigned" --name "$DIAGNOSTIC_VERSION" --code "$DIAGNOSTIC_CODE"
if "$bt/apksigner" verify "$unsigned" > "$work/input.log" 2>&1; then
  echo 'Expected the unsigned release-mode APK from this build.' >&2
  exit 1
fi
pin=$control/a116-public-signer.sha256
printf '%s' "$OLD_KEYSTORE_B64" | base64 -d > "$work/keystore"
unset OLD_KEYSTORE_B64
keytool -exportcert -keystore "$work/keystore" -alias "$OLD_KEY_ALIAS" -storepass:env OLD_STORE_PASSWORD > "$work/certificate.der"
python3 "$control/check_pinned_cert.py" --pin "$pin" --der "$work/certificate.der"
"$bt/zipalign" -f -P 16 4 "$unsigned" "$work/aligned.apk"
"$bt/apksigner" sign --ks "$work/keystore" --ks-key-alias "$OLD_KEY_ALIAS" \
  --ks-pass env:OLD_STORE_PASSWORD --key-pass env:OLD_KEY_PASSWORD \
  --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled false --v4-signing-enabled false \
  --out "$work/verified.apk" "$work/aligned.apk"
unset OLD_STORE_PASSWORD OLD_KEY_PASSWORD OLD_KEY_ALIAS
python3 "$control/check_pinned_cert.py" --pin "$pin" --apksigner "$bt/apksigner" --apk "$work/verified.apk"
python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$work/verified.apk" --name "$DIAGNOSTIC_VERSION" --code "$DIAGNOSTIC_CODE"
mkdir diagnostic-out
file=otpanda-android-$DIAGNOSTIC_VERSION-$FLAVOR.apk
mv "$work/verified.apk" "diagnostic-out/$file"
(cd diagnostic-out && sha256sum "$file" > "$file.sha256")
