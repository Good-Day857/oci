#!/usr/bin/env bash
# Restore records (state/tasks/sessions/workspace index) and target worktrees.
# Verification, staging and atomic swaps live in snapshotctl.py.
set +e
: "${SESSIONS_DIR:?SESSIONS_DIR must be set}" "${TARGETS_DIR:?TARGETS_DIR must be set}"
HERE="$(cd "$(dirname "$0")" && pwd)"
python3 "$HERE/snapshotctl.py" restore-targets
rc=$?
exit "$rc"
