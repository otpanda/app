#!/usr/bin/env bash
# JVM-only deterministic test of the sign-out retirement bridge (preflight receipts, exact remote ack, full retirement with a KEPT vault).
# Fake physical effects; NOT device or Keystore evidence. Needs KOTLIN_LIB (kotlin stdlib + compiler jars) and ANDROID_JAR.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$here/../.."; out="$(mktemp -d)"
java -cp "$KOTLIN_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -nowarn -no-stdlib -no-reflect -classpath "$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar:$ANDROID_JAR" -d "$out" \
  "$root/TotpCalculator.kt" "$root/SeedCustody.kt" "$root/NativeCustody.kt" "$root/InstallId.kt" "$root/WorkspaceAdmission.kt" "$root/WorkspaceRetirement.kt" "$root/StagedSeeds.kt" "$root/StagedFakes.kt" "$root/../android-native/main/NativeRotationCore.kt" "$root/../android-native/main/NativeLogoutMessage.kt" "$root/../android-native/main/NativeSignOutCoordinator.kt" "$root/../android-native/main/NativeStagedLifecycleAdapter.kt" "$root/../android-native/main/NativeSignOutRetirementBridge.kt" "$root/../android-native/main/NativeStagedComposition.kt" "$root/../android-native/main/NativeOwedLogoutDrain.kt" "$root/../android-native/main/NativeRetirementClosure.kt" "$root/../android-native/main/NativeOuterRetirement.kt" "$here"/*.kt
java -cp "$out:$KOTLIN_LIB/kotlin-stdlib-2.0.20.jar:$ANDROID_JAR" app.otpanda.NativeSignOutBridgeTestKt
