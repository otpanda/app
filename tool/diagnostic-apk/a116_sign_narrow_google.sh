#!/usr/bin/env bash
# Sign only the exact checkout's Google diagnostic. No build commands or external input.
set -euo pipefail
umask 077
[[ $GITHUB_REPOSITORY == otpanda/app && $GITHUB_REF == refs/heads/main && $GITHUB_EVENT_NAME == workflow_dispatch && $GITHUB_RUN_NUMBER == 1 && $GITHUB_RUN_ATTEMPT == 1 && $FLAVOR == google ]]
: "${OLD_KEYSTORE_B64:?}" "${OLD_STORE_PASSWORD:?}" "${OLD_KEY_ALIAS:?}" "${OLD_KEY_PASSWORD:?}" "${RUNNER_TEMP:?}" "${ANDROID_HOME:?}"
control=$(cd "$(dirname "$0")" && pwd)
bt=$ANDROID_HOME/build-tools/36.0.0
pin=$control/a116-public-signer.sha256
work=$(mktemp -d "$RUNNER_TEMP/a116-google-sign.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
check() {
  python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$1" --name 1.0.0a1.16.5 --code 2026112689
  python3 -B - "$control/../verify-release-apk-flavors.py" "$1" <<'PY'
from pathlib import Path
import runpy, sys
runpy.run_path(sys.argv[1])['inspect_apk'](Path(sys.argv[2]), True)
PY
}
unsigned=app/build/app/outputs/flutter-apk/app-google-release.apk
[[ ! -e diagnostic-out && -f $unsigned && ! -L $unsigned ]]
[[ $(git -C app rev-parse HEAD) == e5e29829385e0c5e68c8e994cc40ca7bd165fe2a ]]
check "$unsigned"
if "$bt/apksigner" verify "$unsigned" > "$work/unsigned.log" 2>&1; then exit 1; fi
grep -Fq 'DOES NOT VERIFY' "$work/unsigned.log"
python3 "$control/check_pinned_cert.py" --pin "$pin" --apksigner "$bt/apksigner" --apk baseline.apk
printf '%s' "$OLD_KEYSTORE_B64" | base64 -d > "$work/keystore"
unset OLD_KEYSTORE_B64
keytool -exportcert -keystore "$work/keystore" -alias "$OLD_KEY_ALIAS" -storepass:env OLD_STORE_PASSWORD > "$work/certificate.der"
python3 "$control/check_pinned_cert.py" --pin "$pin" --der "$work/certificate.der"
"$bt/zipalign" -f -P 16 4 "$unsigned" "$work/aligned.apk"
"$bt/apksigner" sign --ks "$work/keystore" --ks-key-alias "$OLD_KEY_ALIAS" \
  --ks-pass env:OLD_STORE_PASSWORD --key-pass env:OLD_KEY_PASSWORD \
  --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled false --v4-signing-enabled false \
  --out "$work/verified.apk" "$work/aligned.apk"
unset OLD_STORE_PASSWORD OLD_KEY_ALIAS OLD_KEY_PASSWORD
rm -- "$work/keystore"
python3 "$control/check_pinned_cert.py" --pin "$pin" --apksigner "$bt/apksigner" --apk "$work/verified.apk"
check "$work/verified.apk"
[[ $(stat -c %s "$work/verified.apk") -le 96000000 ]]
mkdir diagnostic-out
file=otpanda-android-1.0.0a1.16.5-google.apk
mv "$work/verified.apk" "diagnostic-out/$file"
(cd diagnostic-out; sha256sum "$file" > "$file.sha256")
