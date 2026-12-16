#!/usr/bin/env bash
# Consume a release-mode unsigned APK only. The proof keystore and APK are ephemeral.
set -euo pipefail
umask 077
: "${ANDROID_HOME:?}" "${FLAVOR:?}" "${DIAGNOSTIC_VERSION:?}" "${DIAGNOSTIC_CODE:?}" "${RUNNER_TEMP:?}"
[[ $FLAVOR == google || $FLAVOR == fdroid ]]
[[ $DIAGNOSTIC_VERSION == 9.0.0-fixture-status && $DIAGNOSTIC_CODE == 99001 || $DIAGNOSTIC_VERSION == 9.0.0-fixture-clean && $DIAGNOSTIC_CODE == 99002 ]]
control=$(cd "$(dirname "$0")" && pwd)
bt=$ANDROID_HOME/build-tools/36.0.0
apk=app/build/app/outputs/flutter-apk/app-$FLAVOR-release.apk
[[ -f $apk && ! -L $apk ]]
work=$(mktemp -d "$RUNNER_TEMP/a116-disposable.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$apk" --name "$DIAGNOSTIC_VERSION" --code "$DIAGNOSTIC_CODE"
if "$bt/apksigner" verify "$apk" > "$work/input.log" 2>&1; then
  echo 'Release-mode build already has a signer; no disposable proof.' >&2
  exit 1
fi
export FIXTURE_ONLY_PASS=$(openssl rand -hex 24)
keytool -genkeypair -storetype PKCS12 -keystore "$work/proof.p12" -alias proof -keyalg RSA -keysize 2048 -validity 2 \
  -dname 'CN=Disposable a1.16 build proof NOT AN UPDATE' -storepass:env FIXTURE_ONLY_PASS
keytool -exportcert -keystore "$work/proof.p12" -alias proof -storepass:env FIXTURE_ONLY_PASS > "$work/proof.der"
sha256sum "$work/proof.der" | cut -d' ' -f1 > "$work/proof.sha256"
"$bt/zipalign" -f -P 16 4 "$apk" "$work/aligned.apk"
"$bt/apksigner" sign --ks "$work/proof.p12" --ks-type PKCS12 --ks-key-alias proof --ks-pass env:FIXTURE_ONLY_PASS \
  --key-pass env:FIXTURE_ONLY_PASS --v1-signing-enabled false --v2-signing-enabled true \
  --v3-signing-enabled false --v4-signing-enabled false --out "$work/proof.apk" "$work/aligned.apk"
unset FIXTURE_ONLY_PASS
python3 "$control/check_pinned_cert.py" --pin "$work/proof.sha256" --apksigner "$bt/apksigner" --apk "$work/proof.apk"
python3 "$control/check_apk.py" --aapt "$bt/aapt" --apk "$work/proof.apk" --name "$DIAGNOSTIC_VERSION" --code "$DIAGNOSTIC_CODE"
python3 -B - "$control/../verify-release-apk-flavors.py" "$work/proof.apk" "$FLAVOR" <<'PY'
from pathlib import Path
import runpy
import sys
runpy.run_path(sys.argv[1])['inspect_apk'](Path(sys.argv[2]), sys.argv[3] == 'google')
PY
registrant=app/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java
[[ -s $registrant ]]
if grep -Fq dev.flutter.plugins.integration_test "$registrant"; then
  echo 'Dev-only integration_test is still in the release registrant.' >&2
  exit 1
fi
printf 'PASS: exact app source, normal shrinking, non-debuggable %s %s APK, disposable v2 signer, flavor proof; no APK uploaded.\n' "$FLAVOR" "$DIAGNOSTIC_VERSION"
