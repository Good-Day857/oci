"""R3023（D6）：nested slim 重建循环的生产行为测试。

restore._rebuild_slim() 的 nested 分支此前没有行为测试：restore-guard 的静态
锁只命中顶层 `git(target, "fetch", ...)`，shell nested-git 测试自己复刻了重建
循环而不调用生产函数。删掉 nested fetch/update-ref 循环后全量仍绿，但恢复出的
嵌套仓库会缺 .git / HEAD 错，随后非 strict fp 刷新把错误状态写回索引。
这里直接调用生产 _rebuild_slim()，断言嵌套 .git、HEAD、depth-1 与工作树保留。
"""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import restore  # noqa: E402
from snapshot.config import Config  # noqa: E402


def _git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if check and proc.returncode != 0:
        raise AssertionError(f"git {args} failed in {repo}: {proc.stderr[-2000:]}")
    return proc


class NestedSlimRebuildTest(unittest.TestCase):
    maxDiff = None

    def test_nested_slim_rebuild_uses_production_fetch_and_update_ref(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="nested-slim-"))
        self.addCleanup(shutil.rmtree, tmp, True)

        origin = tmp / "nested-origin.git"
        work = tmp / "seed"
        _git(tmp, "init", "-q", "--bare", str(origin))
        _git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
        _git(tmp, "clone", "-q", str(origin), str(work))
        (work / "base.txt").write_text("base\n", encoding="utf-8")
        ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
        _git(work, *ident, "add", ".")
        _git(work, *ident, "commit", "-qm", "init")
        _git(work, "branch", "-M", "main")
        _git(work, "push", "-qu", "origin", "main")
        commit = _git(work, "rev-parse", "HEAD").stdout.strip()

        sub = tmp / "targets" / "top" / "nested"
        sub.mkdir(parents=True)
        (sub / "base.txt").write_text("changed\n", encoding="utf-8")
        (sub / ".probe").write_text("probe\n", encoding="utf-8")

        cfg = Config.from_env(targets_dir=str(tmp / "targets"))
        restore._rebuild_slim(
            cfg,
            {
                "dir": "top",
                "nested": [
                    {
                        "dir": "nested",
                        "repo": str(origin),
                        "branch": "main",
                        "commit": commit,
                    }
                ],
            },
        )

        self.assertTrue((sub / ".git").exists(), "nested .git must be rebuilt")
        self.assertEqual(_git(sub, "rev-parse", "HEAD").stdout.strip(), commit)
        self.assertEqual(_git(sub, "rev-list", "--count", "HEAD").stdout.strip(), "1")
        status = _git(sub, "status", "--short").stdout
        self.assertIn(" M base.txt", status)
        self.assertIn("?? .probe", status)


if __name__ == "__main__":
    unittest.main()
