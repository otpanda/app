#!/usr/bin/env bash
# Shared by the two normal Android builds and both existing installed proofs.
set -euo pipefail
run=${1:-}
if [[ $# -ne 1 || ! $run =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo 'Expected one canonical positive GitHub workflow run number.' >&2
  exit 1
fi
if (( run <= 84 )); then
  # Preserve the signed a1.16 identity (run 84) and historical replay fixtures.
  code=$((2026112600 + run))
else
  # Run 85 starts at 2026112700. Every later normal build leaves up to 99 codes
  # between consecutive run numbers, which is what keeps a later build's code
  # strictly higher without renumbering anything already distributed.
  code=$((2026112700 + 100 * (run - 85)))
fi
if (( code > 2100000000 )); then
  echo 'Android version code exceeds the supported limit.' >&2
  exit 1
fi
printf '%s\n' "$code"
