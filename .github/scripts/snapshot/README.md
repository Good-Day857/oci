# snapshot v3

Immutable, checksum-verified environment/workspace generations for the CI loop.

Full documentation: [`docs/snapshot.md`](../../../docs/snapshot.md).

## Quick map

| Module | Responsibility |
| --- | --- |
| `config.py` | environment variables, paths, deadlines |
| `manifest.py` | schema + invariants (generation-scoped object names) |
| `capture.py` | build `env`/`env_db`/`records`/`targets` sections |
| `pack.py` | tar/split, SQLite backup + atomic install, rsync apply |
| `store.py` | GitHub Release transport; manifest uploaded last |
| `restore.py` | source selection, freshness guards, staged/atomic apply |
| `envsync.py` | live env-sync branch + optional seed cache |
| `targets_index.py` | target index and historical fingerprint formula |
| `util.py` | bounded process runner, atomic writes, safe deletion |

Entry points are the historical shell scripts in `.github/scripts`; they only
delegate to `snapshotctl.py`.

## Non-negotiable invariants

1. Objects are immutable and generation-scoped; the manifest is uploaded last.
2. Every object is size/SHA-256 verified before use.
3. The live SQLite DB is never written by `rsync`; use `install_sqlite_file`.
4. Target/records swaps are rename-based with rollback.
5. Integrity failures fail closed; transient availability failures may fall back
   to the repository baseline.
6. `HOME_EXCLUDES` must stay aligned with `opencode/config/scripts/env-sync.sh`.
7. Seed quarantines live *beside* the seed worktree, never inside it: the
   bridge commits top-level worktree files with `git add -A`.

## Tests

```bash
cd .github/scripts
python3 -m unittest discover -s snapshot/tests -p 'test_*.py'
bash restore-guard.test.sh
bash env-sync-seed.test.sh
```

All tests are offline (fake `gh`, local bare git remote).
