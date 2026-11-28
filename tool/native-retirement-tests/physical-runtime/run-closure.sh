#!/usr/bin/env bash
# Disposable actual closure-object qualification, synthetic session/files only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
export PHYSICAL_PHASES='cl-provision cl-capture cl-acknowledge cl-restart-delete cl-replay cl-cleanup'
export PHYSICAL_VERIFIER="$here/closure-verify.py"
bash "$here/run.sh" "${1:-closure-physical-out}"
