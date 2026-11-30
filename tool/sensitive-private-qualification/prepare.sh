#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=/tmp/sensitive-private-engine
flutter create --platforms=android --org org.otpanda.qualify --project-name sensitive_private_engine "$out"
rm -rf "$out/test"
printf '%s\n' 'analyzer: {}' > "$out/analysis_options.yaml"
cp "$here/pubspec.yaml" "$out/pubspec.yaml"
cp -r "$here/lib/." "$out/lib/"
mkdir -p "$out/integration_test"
cp "$here/engine_test.dart" "$out/integration_test/engine_test.dart"
dst="$out/android/app/src/main/kotlin/org/otpanda/qualify/sensitive_private_engine"
cp "$here/DriverActivity.kt" "$dst/MainActivity.kt"
mkdir -p "$out/android/app/src/main/kotlin/org/otpanda/sensitive"
cp "$here/native/"*.kt "$out/android/app/src/main/kotlin/org/otpanda/sensitive/"
cd "$out";flutter pub get;flutter analyze
