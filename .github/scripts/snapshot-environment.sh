#!/usr/bin/env bash
# Create and publish one immutable snapshot generation.
#
# The implementation lives in snapshotctl.py / snapshot/*.py.  This wrapper
# keeps the historical entry point (the workflow calls this file, sometimes in
# the background and sometimes synchronously) and the historical contract:
#
#   * rc=0 when the run-end env-sync branch became durable, even if release
#     upload later failed (the branch already holds the final state);
#   * rc=1 when nothing durable was saved (packaging failed before the branch
#     push), so the workflow surfaces the failure instead of pretending;
#   * $RUNNER_TEMP/snapshot-env.durable is written as soon as the branch push
#     succeeds, which is what the rollover relay waits for;
#   * the 30s advisory and the non-opencode 60s budget are printed here.
#
# Environment knobs (all optional):
#   SPLIT_SIZE / SNAPSHOT_SPLIT_SIZE      object size limit (default 256m)
#   SNAPSHOT_KEEP_GENERATIONS             generations retained (default 2)
#   SNAPSHOT_ENV_FULL_CAPTURE             auto (default) | always | never
#   SNAPSHOT_ENV_PACK_INTERVAL_HOURS      carry window for the env package
#   SNAPSHOT_DISABLE_ENV_SYNC=1           skip the branch push (debug only)
#   ENV_ALLOW_STALE_RELEASE               restore-side break-glass (not used here)
set +e

HERE="$(cd "$(dirname "$0")" && pwd)"
: "${SESSIONS_DIR:?SESSIONS_DIR must be set}"
: "${TARGETS_DIR:?TARGETS_DIR must be set}"
: "${SESSIONS_REPO:?SESSIONS_REPO must be set}"

# R2766: the relay waits for this marker.  A stale marker from a previous step
# would make a failed push look durable, so remove it before doing any work.
rm -f "${RUNNER_TEMP:-/tmp}/snapshot-env.durable" 2>/dev/null || true

python3 "$HERE/snapshotctl.py" snapshot "$@"
rc=$?
if [ "$rc" != 0 ]; then
  echo "::error::snapshot generation was not published (rc=$rc); the previous generation remains authoritative"
fi
exit "$rc"
