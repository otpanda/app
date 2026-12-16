#!/usr/bin/env bash
# Run from a checked-out app directory. Used by the dedicated one-off and its no-key proof.
set -euo pipefail
: "${EXPECTED_SOURCE:?}" "${DIAGNOSTIC_VERSION:?}" "${DIAGNOSTIC_CODE:?}" "${STATUS_FLAG:?}" "${FLAVOR:?}"
[[ $FLAVOR == google || $FLAVOR == fdroid ]]
[[ $STATUS_FLAG == true || $STATUS_FLAG == false ]]
test "$(git rev-parse HEAD)" = "$EXPECTED_SOURCE"
flutter --disable-analytics
bash tool/bootstrap.sh
python3 tool/check_supported_native.py
flutter pub get --enforce-lockfile
# Match the published release build. --no-pub would skip Flutter's release-aware
# Android registrant generation, leaving the dev-only integration_test plugin.
flutter build apk --release --flavor "$FLAVOR" \
  --build-name "$DIAGNOSTIC_VERSION" --build-number "$DIAGNOSTIC_CODE" \
  --dart-define=APP_VERSION="$DIAGNOSTIC_VERSION" \
  --dart-define=OTPANDA_STATUS_ONLY_DIAGNOSTIC="$STATUS_FLAG"
git diff --exit-code -- pubspec.lock
