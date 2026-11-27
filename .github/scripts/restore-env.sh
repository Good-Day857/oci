#!/usr/bin/env bash
# Restore $HOME from (in preference order):
#   1. the fresh env-sync branch,
#   2. an immutable v3 release generation,
#   3. the legacy env / stage-env / env-safe release packages,
#   4. the repository baseline (bootstrap).
#
# The transport/verification lives in snapshotctl.py.  The bootstrap below is
# intentionally unchanged: git main stays authoritative for live bridge code,
# and its registry/token logic is independent of how the environment arrived.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${SESSIONS_DIR:?SESSIONS_DIR must be set}"

if [ "${RESTORE_ENV_LIB_ONLY:-0}" = "1" ]; then
  # Kept for old local harnesses; the new tests import snapshot/*.py directly.
  exit 0
fi

python3 "$HERE/snapshotctl.py" restore-env
bash -e "$HERE/restore-env-bootstrap.sh"
