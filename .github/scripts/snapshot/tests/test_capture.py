"""Guards for the environment capture exclude list.

The release fallback and the env-sync branch must describe the *same*
environment.  Two tests protect that contract:

  * a static drift test reads the bridge's env-sync.sh (when the sibling
    checkout is available) and proves every exclude there is covered by
    HOME_EXCLUDES;
  * a behavioural test packs a synthetic $HOME containing every excluded path
    and checks the resulting tar, so GNU tar wildcard semantics are verified,
    not assumed.
"""

from __future__ import annotations

import fnmatch
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.capture import HOME_EXCLUDES  # noqa: E402
from snapshot import pack as pack_mod  # noqa: E402
from snapshot.pack import Codec, tar_create, tar_list  # noqa: E402
from snapshot.util import SnapshotError  # noqa: E402
from snapshot.targets_index import fingerprint  # noqa: E402


def _env_sync_script() -> Path | None:
    candidates = []
    override = os.environ.get("ENV_SYNC_SH")
    if override:
        candidates.append(Path(override))
    repo_root = SCRIPTS.parents[1]
    candidates.extend(
        [
            repo_root.parent / "opencode-sessions/opencode/config/scripts/env-sync.sh",
            Path.home() / "work/sessions/opencode/config/scripts/env-sync.sh",
            Path.home() / "opencode-sessions/opencode/config/scripts/env-sync.sh",
        ]
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def _samples(pattern: str) -> list[str]:
    """Turn one env-sync rsync exclude into representative tar member names."""
    anchored = pattern.startswith("/")
    body = pattern.strip()
    if body.startswith("./"):
        body = body[2:]
    elif body.startswith("/"):
        body = body[1:]
    body = body.rstrip("/")
    out = [("./" + body).replace("*", "X")]
    if not anchored:
        out.append(("./probe/" + body).replace("*", "X"))
    return out


class HomeExcludesTest(unittest.TestCase):
    def test_env_sync_excludes_are_covered_by_home_excludes(self) -> None:
        script = _env_sync_script()
        if script is None:
            self.skipTest("sibling opencode-sessions env-sync.sh is unavailable")
        text = script.read_text(encoding="utf-8")
        patterns = re.findall(r"--exclude='([^']+)'", text)
        self.assertGreater(len(patterns), 20, "env-sync exclude parser found too few entries")
        uncovered = []
        for pattern in patterns:
            for sample in _samples(pattern):
                if not any(fnmatch.fnmatch(sample, home) for home in HOME_EXCLUDES):
                    uncovered.append((pattern, sample))
        self.assertFalse(uncovered, f"env-sync excludes missing from HOME_EXCLUDES: {uncovered}")

    def test_tar_really_omits_every_excluded_path(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="snap-excludes-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home = tmp / "home"
        excluded = [
            "work/file.txt",
            ".cache/file",
            ".opencode/bin/opencode",
            ".ssh/id_ed25519",
            ".config/gh/hosts.yml",
            ".gitconfig",
            ".git-credentials",
            ".local/share/opencode/log/log.txt",
            ".local/share/opencode/opencode.db",
            ".local/share/opencode/opencode.db-wal",
            ".local/share/opencode/opencode.db-shm",
            ".local/share/opencode/opencode.db.zst",
            ".local/share/opencode/opencode.db.00.part",
            ".npm/_cacache/x",
            ".npm/_npx/x",
            ".bun/bin/bun",
            "actions-runner/run.sh",
            ".rustup/toolchains/x",
            ".dotnet/x",
            ".opencode/.v2lib-live/live.ts",
            "go/pkg/mod/m",
            "go/pkg/sumdb/s",
            "cleanip_probe/profiles/p/Default/Cache/c",
            "cleanip_probe/profiles/p/Default/Code Cache/c",
            "cleanip_probe/profiles/p/Default/GPUCache/g",
            "cleanip_probe/profiles/p/Default/DawnGraphiteCache/d",
            "cleanip_probe/profiles/p/Default/DawnWebGPUCache/d",
            "cleanip_probe/profiles/p/Default/ShaderCache/s",
            "cleanip_probe/profiles/p/Default/GrShaderCache/g",
            "nested/cleanip_probe/profiles/q/Default/Cache/c",
            "nested/optimization_guide_model_store/model",
            "nested/__pycache__/mod.pyc",
            ".local/state/opencode/service.json",
            ".local/state/opencode/locks/lock",
            ".local/state/opencode/pty/sock",
            ".config/opencode/service.json",
            "cnwatch/china_after_1.json",
            "r72/mihomo",
        ]
        kept = [
            ".config/opencode/keep.json",
            "cnwatch/china_latest.json",
            "r72/notes.txt",
            "notes.txt",
        ]
        for rel in excluded + kept:
            path = home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x\n")
        archive = tmp / "home.tar"
        tar_create(home, ["."], archive, Codec("tar", "", "tar"), excludes=HOME_EXCLUDES)
        names = set(tar_list([archive], "tar"))
        def norm(name: str) -> str:
            return name[2:] if name.startswith("./") else name

        leaked = [rel for rel in excluded if any(norm(n) == rel for n in names)]
        self.assertFalse(leaked, f"excluded files leaked into the env archive: {leaked}")
        for rel in kept:
            self.assertIn("./" + rel, names, f"needed file missing from the env archive: {rel}")


class FingerprintCompatibilityTest(unittest.TestCase):
    def test_fingerprint_matches_the_historical_shell_formula(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="snap-fp-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        repo = tmp / "repo"
        subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
        for name in ("plain.txt", "has space.txt", "back\\slash.txt", "line\nbreak.txt"):
            (repo / name).write_text("x\n")
        (repo / "sub").mkdir()
        (repo / "sub/item").write_text("y\n")
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-qm", "init"], check=True)

        formula = (
            'printf "head=%s\\nbranch=%s\\nworktree=%s\\n" '
            '"$(git rev-parse HEAD)" "$(git symbolic-ref --short HEAD)" '
            '"$(cd "$1" && find . -name .git -prune -o -type f -print0 2>/dev/null | '
            'sort -z | xargs -0 -r sha256sum 2>/dev/null | sha256sum | cut -d" " -f1)" '
            "| sha256sum | cut -d' ' -f1"
        )
        # The old implementation ran this formula with the target as cwd; the
        # git invocations in it are not -C qualified.  Run it the same way.
        old = subprocess.run(
            ["bash", "-c", formula, "_", str(repo)],
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        self.assertEqual(fingerprint(repo), old)


class TarCreateExitCodeTest(unittest.TestCase):
    """R2959（D6）：tar rc=1 只接受「文件读取期间被改动」这一白名单诊断。"""

    def _pack_with(self, rc: int, stderr: str) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = subprocess.CompletedProcess(["tar"], rc, b"", stderr.encode())
            with patch.object(pack_mod, "run", return_value=fake):
                tar_create(root, ["."], root / "out.tar", Codec("tar", "", "tar"))

    def test_benign_file_changed_rc1_is_accepted(self) -> None:
        self._pack_with(
            1,
            "tar: ./a: file changed as we read it\n"
            "tar: Exiting with failure status due to previous errors\n",
        )

    def test_read_error_rc1_fails_closed(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(1, "tar: ./a: Cannot open: Permission denied\n")

    def test_mixed_diagnostics_rc1_fails_closed(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(
                1,
                "tar: ./a: file changed as we read it\n"
                "tar: ./b: File shrank by 10 bytes\n",
            )

    def test_rc2_never_whitelisted(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(2, "tar: ./a: file changed as we read it\n")


if __name__ == "__main__":
    unittest.main(verbosity=2)
