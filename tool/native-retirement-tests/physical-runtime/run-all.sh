#!/usr/bin/env bash
# One shell for environment. Run every isolated section and record independent outcomes.
set -uo pipefail
export GRADLE_LIB="$KOTLIN_LIB"
export FLUTTER_JAR=$(find "$FLUTTER_ROOT/bin/cache/artifacts/engine" -name flutter.jar -print -quit)
mkdir -p physical-helper-out
failed=0
run_section() {
  local label=$1; shift
  if "$@"; then echo "SECTION $label PASS" | tee -a physical-helper-out/sections.txt
  else local code=$?; echo "SECTION $label FAIL exit=$code" | tee -a physical-helper-out/sections.txt; failed=1; fi
}
run_section custody bash tool/offline-totp/runtime/run-fixture.sh offline-totp-runtime-out
run_section typed bash tool/typed-channel-fixture/run.sh
run_section physical bash tool/native-retirement-tests/physical-runtime/run.sh physical-helper-out
run_section closure bash tool/native-retirement-tests/physical-runtime/run-closure.sh closure-physical-out
exit "$failed"
