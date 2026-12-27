#!/usr/bin/env bash
# JVM model and source checks only, not Android Keystore or durability proof.
set -euo pipefail
: "${KOTLIN_LIB:?Set KOTLIN_LIB to the compiler library directory}"
: "${KOTLIN_STDLIB:?Set KOTLIN_STDLIB to the stdlib jar path}"
root=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
java -cp "$KOTLIN_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect \
    -classpath "$KOTLIN_STDLIB" -d "$out" \
    "$root/../android-native/main/AndroidRegistrationRetirement.kt" \
    "$root/../android-native/main/AndroidLogoutProcessLease.kt" "$root/RegistrationRetirementTest.kt"
java -cp "$out:$KOTLIN_STDLIB" app.otpanda.RegistrationRetirementTestKt
python3 "$root/check.py"
