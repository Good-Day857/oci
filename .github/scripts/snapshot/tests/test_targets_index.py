"""R2960（D6）：pre-pack 索引必须与 tar 里的目标工作树同源。"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.config import Config  # noqa: E402
from snapshot.targets_index import (  # noqa: E402
    entries_for_capture,
    fingerprint,
    git_text,
    index_targets,
    load_index,
    refresh_fingerprints,
    save_index,
)


def git(repo: Path, *args: str) -> None:
    env = os.environ.copy()
    env.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, env=env)


class RefreshFingerprintsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        root = Path(self.td.name)
        sessions, targets = root / "sessions", root / "targets"
        sessions.mkdir()
        targets.mkdir()
        self.cfg = Config.from_env(
            home=root, sessions_dir=sessions, targets_dir=targets, workspace=root / "ws"
        )
        self.repo = targets / "demo"
        self.repo.mkdir()
        git(self.repo, "init", "-q")
        git(self.repo, "checkout", "-q", "-b", "main")
        (self.repo / "f.txt").write_text("one\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        git(self.repo, "commit", "-q", "-m", "one")
        self.commit_a = git_text(self.repo, "rev-parse", "HEAD")
        index_targets(self.cfg)
        self.assertEqual(load_index(self.cfg)["snapshots"][0]["commit"], self.commit_a)

    def test_head_drift_before_pack_reindexes(self) -> None:
        (self.repo / "f.txt").write_text("two\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        git(self.repo, "commit", "-q", "-m", "two")
        commit_b = git_text(self.repo, "rev-parse", "HEAD")
        self.assertNotEqual(commit_b, self.commit_a)

        idx = refresh_fingerprints(self.cfg)
        entry = idx["snapshots"][0]
        self.assertEqual(entry["commit"], commit_b, "pre-pack 必须以当前 HEAD 重建，不能用旧 commit")
        self.assertEqual(entry["fp"], fingerprint(self.repo))
        self.assertEqual(load_index(self.cfg)["snapshots"][0]["commit"], commit_b)

    def test_branch_remote_nested_drift_reindexes(self) -> None:
        """R2972（D6）：HEAD 之外的重建元数据漂移也必须触发整表重建。"""
        # branch / remote 漂移：index 必须刷新到当前值，不能写回旧值。
        for field, mutate, probe in (
            ("branch", lambda r: git(r, "checkout", "-q", "-b", "drift"),
             lambda r: git_text(r, "symbolic-ref", "--short", "HEAD")),
            ("repo", lambda r: git(r, "remote", "add", "origin", "https://example.invalid/drift.git"),
             lambda r: git_text(r, "remote", "get-url", "origin")),
        ):
            with self.subTest(field=field):
                save_index(self.cfg, {"version": 3, "snapshots": []})
                index_targets(self.cfg)
                before = dict(load_index(self.cfg)["snapshots"][0])
                mutate(self.repo)
                expected = probe(self.repo)
                self.assertNotEqual(before[field], expected)
                got = refresh_fingerprints(self.cfg)
                self.assertEqual(got["snapshots"][0][field], expected)
                self.assertEqual(load_index(self.cfg)["snapshots"][0][field], expected,
                                 f"{field} 旧元数据不得写回磁盘")

        # nested 漂移：索引声称 slim 且携带一个不存在的嵌套仓，refresh 必须
        # 重新发现并把 nested 归正（不得保留哨兵值）。
        save_index(self.cfg, {"version": 3, "snapshots": []})
        index_targets(self.cfg)
        before = dict(load_index(self.cfg)["snapshots"][0])
        sentinel = [{"path": "ghost", "commit": "0" * 40}]
        after = dict(before, mode="dirtar-slim", nested=sentinel)
        save_index(self.cfg, {"version": 3, "snapshots": [after]})
        got = refresh_fingerprints(self.cfg)
        self.assertNotEqual(got["snapshots"][0].get("nested"), sentinel)
        self.assertNotEqual(load_index(self.cfg)["snapshots"][0].get("nested"), sentinel,
                            "nested 哨兵值不得写回磁盘")

    def test_existing_non_git_target_is_dropped_from_index(self) -> None:
        """R3093（D6）：目录还在但 .git 被删，旧 slim 元数据必须丢弃。"""
        entry = dict(load_index(self.cfg)["snapshots"][0])
        shutil.rmtree(self.repo / ".git")

        # refresh 必须把「.git 消失」当漂移并回退 index_targets，而不是把
        # fp 刷成 head="" 后继续保留旧 commit/mode。
        idx = refresh_fingerprints(self.cfg)
        self.assertEqual(idx["snapshots"], [], "refresh 不得保留丢失 .git 的旧条目")
        self.assertEqual(load_index(self.cfg)["snapshots"], [])

        # 直接 index_targets 同样要丢弃；缺失目录仍按旧约定保留。
        save_index(self.cfg, {"version": 3, "snapshots": [entry]})
        idx = index_targets(self.cfg)
        self.assertEqual(idx["snapshots"], [], "index_targets 不得保留现有非 git 目录")

        shutil.rmtree(self.repo)
        save_index(self.cfg, {"version": 3, "snapshots": [entry]})
        idx = index_targets(self.cfg)
        self.assertEqual(
            [e["dir"] for e in idx["snapshots"]], ["demo"],
            "缺失目录仍保留以便后续恢复",
        )

    def test_slim_target_losing_git_is_dropped_before_pack(self) -> None:
        """R3093（D6）：slim 条目丢失 .git 后不得在恢复时复活旧 commit。"""
        remote = Path(self.td.name) / "demo-origin.git"
        subprocess.run(
            ["git", "clone", "-q", "--bare", str(self.repo), str(remote)],
            check=True,
            capture_output=True,
        )
        git(self.repo, "remote", "add", "origin", str(remote))
        index_targets(self.cfg)
        entry = load_index(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", entry)
        shutil.rmtree(self.repo / ".git")

        idx = refresh_fingerprints(self.cfg)
        self.assertEqual(idx["snapshots"], [], "slim 条目丢失 .git 后必须被移除")

    def test_entries_for_capture_skips_non_git_target(self) -> None:
        """R3093（D6）：即使索引陈旧，capture 也不能打包无法重建的目录。"""
        entry = dict(load_index(self.cfg)["snapshots"][0])
        shutil.rmtree(self.repo / ".git")
        idx = {"version": 3, "snapshots": [entry]}
        self.assertEqual(entries_for_capture(self.cfg, idx), [])

    def test_empty_index_is_not_treated_as_indexed(self) -> None:
        save_index(self.cfg, {"version": 3, "snapshots": []})
        idx = refresh_fingerprints(self.cfg)
        self.assertTrue(idx["snapshots"], "空 index 必须触发重新发现目标，不能静默丢 targets 段")
        self.assertEqual(idx["snapshots"][0]["dir"], "demo")


if __name__ == "__main__":
    unittest.main(verbosity=2)
