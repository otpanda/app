#!/usr/bin/env bash
# No build commands or arbitrary input paths run in this two-candidate signer step.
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
  python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$1" --name "$2" --code "$3"
  python3 -B - "$control/../verify-release-apk-flavors.py" "$1" <<'PY'
from pathlib import Path
import runpy, sys
runpy.run_path(sys.argv[1])['inspect_apk'](Path(sys.argv[2]), True)
PY
}
status=app/build/app/outputs/flutter-apk/app-google-release.apk
clean=clean/build/app/outputs/flutter-apk/app-google-release.apk
[[ ! -e artifacts && -f $status && ! -L $status && -f $clean && ! -L $clean ]]
check "$status" 1.0.0a1.16.5 2026112689
check "$clean" 1.0.0a1.16.6 2026112690
for unsigned in "$status" "$clean"; do
  if "$bt/apksigner" verify "$unsigned" > "$work/unsigned.log" 2>&1; then exit 1; fi
  grep -Fq 'DOES NOT VERIFY' "$work/unsigned.log"
done
printf '%s' "$OLD_KEYSTORE_B64" | base64 -d > "$work/keystore"
unset OLD_KEYSTORE_B64
keytool -exportcert -keystore "$work/keystore" -alias "$OLD_KEY_ALIAS" -storepass:env OLD_STORE_PASSWORD > "$work/certificate.der"
python3 "$control/check_pinned_cert.py" --pin "$pin" --der "$work/certificate.der"
sign_one() {
  local lane=$1 unsigned=$2 version=$3 code=$4 file=otpanda-android-$3-google.apk
  mkdir -p "$work/artifacts/$lane"
  "$bt/zipalign" -f -P 16 4 "$unsigned" "$work/aligned.apk"
  "$bt/apksigner" sign --ks "$work/keystore" --ks-key-alias "$OLD_KEY_ALIAS" \
    --ks-pass env:OLD_STORE_PASSWORD --key-pass env:OLD_KEY_PASSWORD \
    --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled false --v4-signing-enabled false \
    --out "$work/artifacts/$lane/$file" "$work/aligned.apk"
  (cd "$work/artifacts/$lane"; sha256sum "$file" > "$file.sha256")
}
sign_one status "$status" 1.0.0a1.16.5 2026112689
sign_one clean "$clean" 1.0.0a1.16.6 2026112690
unset OLD_STORE_PASSWORD OLD_KEY_ALIAS OLD_KEY_PASSWORD
rm -- "$work/keystore"
for spec in 'status 1.0.0a1.16.5 2026112689' 'clean 1.0.0a1.16.6 2026112690'; do
  read -r lane version code <<< "$spec"
  apk="$work/artifacts/$lane/otpanda-android-$version-google.apk"
  python3 "$control/check_pinned_cert.py" --pin "$pin" --apksigner "$bt/apksigner" --apk "$apk"
  check "$apk" "$version" "$code"
done
mv "$work/artifacts" artifacts
