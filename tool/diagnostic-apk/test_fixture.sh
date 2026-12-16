#!/usr/bin/env bash
set -euo pipefail
: "${ANDROID_TOOLS:?}" "${ANDROID_PLATFORM_JAR:?}"
cd "$(dirname "$0")"
export DIAGNOSTIC_NAME=1.0.0a1.16.1 DIAGNOSTIC_CODE=2026112685
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
make_apk() {
  local dir=$1 package=$2 attributes=$3 code=${4:-$DIAGNOSTIC_CODE}
  mkdir "$work/$dir"
  cat > "$work/$dir/AndroidManifest.xml" <<MANIFEST
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="$package" android:versionCode="$code" android:versionName="$DIAGNOSTIC_NAME">
  <uses-sdk android:minSdkVersion="24" android:targetSdkVersion="36"/>
  <application android:label="Fixture" $attributes/>
</manifest>
MANIFEST
  "$ANDROID_TOOLS/aapt" package -f -M "$work/$dir/AndroidManifest.xml" \
    -I "$ANDROID_PLATFORM_JAR" -F "$work/$dir/unsigned.apk"
}
make_apk approved app.otpanda 'android:debuggable="false" android:testOnly="false"'
make_apk debug app.otpanda 'android:debuggable="true"'
make_apk test app.otpanda 'android:testOnly="true"'
make_apk wrong dev.fixture ''
make_apk version app.otpanda '' 2026112684
./sign_fixture.sh "$work/approved/unsigned.apk" "$work/fixture-signed.apk"
echo 'Disposable positive signing and verification passed.'
for kind in debug test wrong version; do
  if ./sign_fixture.sh "$work/$kind/unsigned.apk" "$work/$kind-signed.apk"; then
    echo 'Accepted a disallowed fixture APK.' >&2
    exit 1
  fi
  test ! -e "$work/$kind-signed.apk"
  echo "Negative APK control passed: $kind."
done
if ./sign_fixture.sh "$work/fixture-signed.apk" "$work/resigned.apk"; then
  echo 'Accepted an already signed APK.' >&2
  exit 1
fi
test ! -e "$work/resigned.apk"
echo 'Negative APK control passed: already signed.'
