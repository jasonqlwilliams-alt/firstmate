#!/usr/bin/env bash
# Protected Bearings request, exact confirmation, writer barrier and delivery receipts.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-bearings-assignment)
command -v tasks-axi >/dev/null || { printf 'skip: tasks-axi is required\n'; exit 0; }
fm_test_prepend_lavish_fixture "$TMP_ROOT/lavish-codec" || fail "could not set up the Lavish codec fixture"
PYTHONPATH="$ROOT/bin" python3 -B "$ROOT/tests/fm-bearings-assignment-fixtures.py" "$TMP_ROOT" "$ROOT"
if command -v unshare >/dev/null && command -v setpriv >/dev/null &&
    unshare --map-root-user --map-users=auto --map-groups=auto \
      setpriv --reuid=3 --regid=3 --clear-groups true 2>/dev/null; then
  PRINCIPAL_ROOT=$(fm_test_tmproot fm-bearings-principals)
  FM_BEARINGS_PRINCIPAL_FIXTURE=1 PYTHONPATH="$ROOT/bin" \
    unshare --map-root-user --map-users=auto --map-groups=auto \
      python3 -B "$ROOT/tests/fm-bearings-assignment-fixtures.py" "$PRINCIPAL_ROOT" "$ROOT"
else
  printf 'info: distinct-principal fixture requires mapped Linux user namespaces\n'
fi
