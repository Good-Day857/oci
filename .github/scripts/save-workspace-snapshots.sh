#!/usr/bin/env bash
# Index target worktrees and compute their fingerprints.  `--refresh-fp` only
# re-hashes existing entries (the pre-pack pass from snapshot-environment).
set +e
: "${SESSIONS_DIR:?SESSIONS_DIR must be set}" "${TARGETS_DIR:?TARGETS_DIR must be set}"
HERE="$(cd "$(dirname "$0")" && pwd)"
python3 "$HERE/snapshotctl.py" save-workspace "$@"
