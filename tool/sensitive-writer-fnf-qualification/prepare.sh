#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=/tmp/sensitive-writer-fnf
flutter create --platforms=android --org org.otpanda.qualify --project-name sensitive_writer_fnf "$out"
rm -rf "$out/test" "$out/lib"
mkdir -p "$out/lib"
printf '%s\n' "import 'package:flutter/widgets.dart';" 'void main() => runApp(const SizedBox.shrink());' > "$out/lib/main.dart"
printf '%s\n' 'analyzer: {}' > "$out/analysis_options.yaml"
cp "$here/pubspec.yaml" "$out/pubspec.yaml"
mkdir -p "$out/integration_test"
cp "$here/writer_fnf_test.dart" "$out/integration_test/writer_fnf_test.dart"
dst="$out/android/app/src/main/kotlin/org/otpanda/qualify/sensitive_writer_fnf"
cp "$here/DriverActivity.kt" "$dst/MainActivity.kt"
mkdir -p "$out/android/app/src/main/kotlin/org/otpanda/sensitive"
# Baseline native sources, byte-identical to 486828f (isolation.py asserts this).
cp "$repo/tool/sensitive-private-qualification/native/"*.kt "$out/android/app/src/main/kotlin/org/otpanda/sensitive/"
cp "$here/WriterFnfQualification.kt" "$out/android/app/src/main/kotlin/org/otpanda/sensitive/"
cd "$out"; flutter pub get; flutter analyze
