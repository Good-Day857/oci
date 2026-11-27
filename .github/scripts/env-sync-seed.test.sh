#!/usr/bin/env bash
# Offline regression for the env-sync freshness probe and the optional seed
# cache.
#
# R2897 cached /tmp/opencode/env-sync-repo/.git to fetch only the delta.  The
# cache grew to 9GB, the delta fetch still timed out, and the release was
# usually newer, so R2904 removed the workflow cache and added a cheap
# release-vs-branch probe before any transfer.  The implementation now lives in
# snapshot/envsync.py and snapshot/restore.py; the matrix below runs as Python
# unit tests against a local bare remote (no network, no gh).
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

run_py "python: env-sync probe/apply/seed" snapshot.tests.test_envsync
run_py "python: archive excludes + historical fingerprint" snapshot.tests.test_capture

# ── static safety checks ────────────────────────────────────────────────────
ck "restore-env delegates to the Python transport" \
  "$(grep -Fq 'snapshotctl.py" restore-env' "$HERE/restore-env.sh" && echo 1 || echo 0)"
ck "seed cache is optional (ENV_SYNC_SEED=0 still works)" \
  "$(grep -Fq 'ENV_SYNC_SEED' "$HERE/snapshot/config.py" && echo 1 || echo 0)"
ck "seed origin/timeouts keep their historical names" \
  "$(grep -Fq 'ENV_SYNC_SEED_ORIGIN' "$HERE/snapshot/config.py" && grep -Fq 'ENV_SYNC_SEED_FETCH_TIMEOUT' "$HERE/snapshot/config.py" && grep -Fq 'ENV_SYNC_SEED_CLONE_TIMEOUT' "$HERE/snapshot/config.py" && echo 1 || echo 0)"
ck "seed fetch and clone are bounded" \
  "$(grep -Fq 'seed_fetch_timeout' "$HERE/snapshot/envsync.py" && grep -Fq 'clone_attempts' "$HERE/snapshot/envsync.py" && echo 1 || echo 0)"
ck "seed quarantine moves only .git" \
  "$(grep -Fq 'os.replace(seed / ".git", bad)' "$HERE/snapshot/envsync.py" && echo 1 || echo 0)"
ck "seed hardlink copy is used instead of a second checkout" \
  "$(grep -Fq '"-al"' "$HERE/snapshot/envsync.py" && echo 1 || echo 0)"
ck "R2904: release-vs-branch probe runs before any transfer" \
  "$(grep -Fq 'branch_is_preferred' "$HERE/snapshot/restore.py" && echo 1 || echo 0)"
ck "unknown branch freshness still attempts env-sync" \
  "$(grep -Fq 'if not branch.epoch:' "$HERE/snapshot/restore.py" && echo 1 || echo 0)"
ck "R2904: workflow no longer restores the 9GB seed cache" \
  "$(! grep -Fq 'actions/cache/restore@v4' "$HERE/../workflows/iterate.yml" && echo 1 || echo 0)"
ck "R2904: workflow no longer saves the 9GB seed cache" \
  "$(! grep -Fq 'actions/cache/save@v4' "$HERE/../workflows/iterate.yml" && echo 1 || echo 0)"

for s in restore-env.sh env-sync-seed.test.sh; do
  ck "bash -n $s" "$(bash -n "$HERE/$s" >/dev/null 2>&1 && echo 1 || echo 0)"
done

echo "env-sync-seed: ${checks} checks, $([ "$fail" = 0 ] && echo PASS || echo FAIL)"
exit "$fail"
