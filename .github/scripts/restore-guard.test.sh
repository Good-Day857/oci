#!/usr/bin/env bash
# Offline regression for the restore safety net and the network bounds.
#
# The restore implementation moved from inline bash in restore-env.sh to
# snapshot/*.py.  The behavioural matrix therefore runs as Python unit tests
# (no network, no gh): freshness decisions, stale-release refusal, bridge
# version guard, SQLite install/recovery and corrupt-archive diagnostics.
# The remaining static checks below pin the shell/network contracts that did
# not move: bounded downloads, restore heartbeats, immutable long-lived
# scripts, and the workflow-level ceiling.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

checks=0
fail=0
ck() {
  local name="$1" cond="$2"
  checks=$((checks + 1))
  if [ "$cond" = 1 ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

run_py() {
  local name="$1"; shift
  checks=$((checks + 1))
  if ( cd "$HERE" && PYTHONPATH="$HERE" python3 -m unittest -v "$@" ); then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

# Behavioural guards (offline).
run_py "python: freshness/absence/bridge guards" snapshot.tests.test_guards
run_py "python: SQLite install/recovery + archive diagnostics" snapshot.tests.test_pack
run_py "python: immutable generation publish/restore" snapshot.tests.test_snapshot
run_py "python: R2943 save/restore perf contract" snapshot.tests.test_perf_contract

# Static safety checks: every network leg must stay bounded.
ck "restore-workspace streams live task output" \
  "$(grep -Fq 'stream_filter' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "restore-workspace has a hard ceiling per restore" \
  "$(grep -Fq 'RESTORE_ENV_DEADLINE' "$HERE/restore-workspace.sh" && grep -Fq 'RESTORE_TARGETS_DEADLINE' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "env-sync clone has a timeout and a retry" \
  "$(grep -Fq 'ENV_SYNC_CLONE_TIMEOUT' "$HERE/snapshot/config.py" && grep -Fq 'ENV_SYNC_CLONE_ATTEMPTS' "$HERE/snapshot/config.py" && echo 1 || echo 0)"
ck "fetch-asset bounds each range request" \
  "$(grep -Fq 'FETCH_ASSET_MAX_TIME' "$HERE/fetch-asset.sh" && grep -Fq 'timeout --signal=TERM --kill-after=5' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "fetch-asset has an overall deadline" \
  "$(grep -Fq 'FETCH_ASSET_DEADLINE' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "target slim rebuild bounds every git fetch" \
  "$(grep -Fq 'git(target, "fetch", "-q", "--depth=1", "origin", commit, timeout=60)' "$HERE/snapshot/restore.py" && echo 1 || echo 0)"
ck "restore step has a workflow-level timeout" \
  "$(grep -Fq 'timeout-minutes: 15' "$HERE/../workflows/iterate.yml" && echo 1 || echo 0)"
ck "fetch-asset reports interval/range progress" \
  "$(grep -Fq 'progress $((got / 1048576))' "$HERE/fetch-asset.sh" && grep -Fq 'range $((i + 1))/$NCHUNKS done' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "fetch-asset aborts a stalled range quickly" \
  "$(grep -Fq -- '--speed-limit 10240 --speed-time 20' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "restore heartbeat includes the task's last progress line" \
  "$(grep -Fq '${last:+ · last: $last}' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "restore failure annotation names task/rc/elapsed/last line" \
  "$(grep -Fq 'failed rc=$rc after ${elapsed}s${last:+ · last: $last}' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "long-lived scripts still execute from immutable snapshots" \
  "$(grep -Fq 'RUN_OPENCODE_SNAPSHOT' "$HERE/run-opencode.sh" && grep -Fq 'EGRESS_WATCH_SNAPSHOT' "$HERE/egress-watch.sh" && echo 1 || echo 0)"

# The new publication order is what makes a torn generation unreadable.
ck "manifest is uploaded last" \
  "$(grep -Fq '# Manifest last.' "$HERE/snapshot/store.py" && grep -Fq 'self._upload_batch([manifest_path])' "$HERE/snapshot/store.py" && echo 1 || echo 0)"
ck "readers ignore manifests without every referenced object" \
  "$(grep -Fq 'def valid_manifests' "$HERE/snapshot/store.py" && echo 1 || echo 0)"

for s in restore-workspace.sh restore-env.sh restore-targets.sh save-workspace-snapshots.sh \
         snapshot-environment.sh restore-env-bootstrap.sh fetch-asset.sh restore-guard.test.sh; do
  ck "bash -n $s" "$(bash -n "$HERE/$s" >/dev/null 2>&1 && echo 1 || echo 0)"
done

ck "python modules compile" \
  "$(cd "$HERE" && python3 -m py_compile snapshot/*.py snapshotctl.py >/dev/null 2>&1 && echo 1 || echo 0)"

echo "restore-guard: ${checks} checks, $([ "$fail" = 0 ] && echo PASS || echo FAIL)"
exit "$fail"
