#!/usr/bin/env bash
set -euo pipefail
# Explicitly opt-in. The shared exit handler verifies ownership before deletion.
source "${BASH_SOURCE[0]%/*}/live_guard.sh"
: "${OCDEV_TEST_TASK:?Set OCDEV_TEST_TASK to a harmless declared smoke task}"
start_live
owned task run "$name" "$OCDEV_TEST_TASK" --json
if [[ ${OCDEV_TEST_SERVICES:-} == 1 ]]; then
  owned services list "$name" --json
fi
owned delete "$name" --dry-run --json
