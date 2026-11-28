#!/usr/bin/env bash
# Isolated source qualification only. No app host, device, credentials or network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${JAVA_HOME:?JDK home}"
: "${GRADLE_LIB:?Gradle lib directory containing Kotlin compiler jars}"
: "${ANDROID_JAR:?Android30+ android.jar}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
cd "$ROOT"
"$JAVA_HOME/bin/java" -cp "$GRADLE_LIB/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -nowarn -no-stdlib -no-reflect \
 -classpath "$GRADLE_LIB/kotlin-stdlib-2.0.20.jar:$ANDROID_JAR:${FLUTTER_JAR:?Flutter engine jar}" -d "$OUT" \
 tool/android-native/main/{NativeRotationCore,NativeLogoutMessage,StrictNativeJson,NativeSessionBindingReader,AndroidRotationKeys,AndroidLegacySessionBootstrap,NativeFixedOriginJson,NativeRequestDeadline,AndroidLifecycleSigning,NativeBearerGate,NativeLifecycleWorkspaceLane,NativeLifecycleDispatcher,NativeWorkspaceKeyDispatcher,NativeRetirementClosure,NativeRetirementFence,NativeOuterRetirement,NativeTerminalRetirement,AndroidTerminalEffects,NativeRetirementChannel,NativeLifecycleAssembly,NativeTypedSessionChannel,NativeLifecycleHost,AndroidWorkspaceRetirement,NativeSignOutCoordinator,NativeStagedLifecycleAdapter,NativeSignOutRetirementBridge,NativeStagedComposition,NativeStagedCompositionAndroid,NativeOwedLogoutDrain,AndroidOwedLogoutTransport,SeedCustodyHost}.kt \
 tool/offline-totp/{TotpCalculator,NativeCustody,NativeCustodyChannel,SeedCustody,SeedSyncKey,SeedSyncWire,SeedSyncHandle,SeedSyncChannel,WorkspaceAdmission,WorkspaceAdmissionChannel,WorkspaceRetirement,InstallId,NativeCustodyRetirementTest,NativeCustodyTest}.kt \
 tool/offline-totp/{StagedSeeds,StagedFakes,AndroidStagedSeeds,AndroidSeedVault,AndroidSyncKeyVault,OwnerStateFileStore,SeedSyncStateFileStore,StrictStateDir,AndroidStateIo,AndroidInstallIdStore,AndroidWorkspaceAdmissionStore,NoBackupSeedRecordStore}.kt \
 tool/android-wrapping-key/{WrappingKey,WrappingKeyChannel,WrappingKeyAndroid}.kt \
 tool/native-retirement-tests/{NativeRotationCoreTest,NativeLifecycleWorkspaceLaneTest,NativeRequestDeadlineTest,../offline-totp/runtime/native-signout/NativeSignOutBridgeTest}.kt
CP="$OUT:$GRADLE_LIB/kotlin-stdlib-2.0.20.jar"
"$JAVA_HOME/bin/java" -cp "$CP" app.otpanda.NativeRotationCoreTestKt
"$JAVA_HOME/bin/java" -cp "$CP" app.otpanda.NativeLifecycleWorkspaceLaneTestKt
"$JAVA_HOME/bin/java" -cp "$CP" app.otpanda.NativeRequestDeadlineTestKt
"$JAVA_HOME/bin/java" -cp "$CP" app.otpanda.NativeSignOutBridgeTestKt
"$JAVA_HOME/bin/java" -cp "$CP" org.otpanda.totp.NativeCustodyRetirementTestKt
"$JAVA_HOME/bin/java" -cp "$CP" org.otpanda.totp.NativeCustodyTestKt
if [ "${BENCHMARK:-0}" = 1 ]; then
 "$JAVA_HOME/bin/java" -cp "$CP" app.otpanda.NativeRotationCoreTestKt capacity-benchmark
fi
