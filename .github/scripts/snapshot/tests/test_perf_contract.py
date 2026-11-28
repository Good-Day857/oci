"""Offline regressions for R2943 save/restore speedups.

Optimizations must not move the integrity boundary: a reused freshness probe
must not be repeated, and parallel SHA-256 checks must report bad parts in
manifest order with exactly the same verdicts as the serial implementation.
"""

from __future__ import annotations

import hashlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import envsync  # noqa: E402
from snapshot.envsync import BranchInfo  # noqa: E402
from snapshot.manifest import Part, Section  # noqa: E402
from snapshot.store import ReleaseStore  # noqa: E402
from snapshot.util import SnapshotError  # noqa: E402


class PerfContractTest(unittest.TestCase):
    def test_prepare_reuses_known_probe(self) -> None:
        cfg = mock.Mock()
        known = BranchInfo(reason="definitely unavailable")
        with mock.patch.object(envsync, "probe", side_effect=AssertionError("probe called twice")) as probe:
            with self.assertRaises(SnapshotError):
                envsync.prepare(cfg, known)
        probe.assert_not_called()

    def test_prepare_without_known_still_probes(self) -> None:
        cfg = mock.Mock()
        known = BranchInfo(reason="definitely unavailable")
        with mock.patch.object(envsync, "probe", return_value=known) as probe:
            with self.assertRaises(SnapshotError):
                envsync.prepare(cfg)
        probe.assert_called_once_with(cfg)

    def test_parallel_check_reports_in_manifest_order(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            dest = Path(td)
            parts: list[Part] = []
            for i in range(4):
                body = f"part-{i}".encode()
                (dest / f"g1.env.{i:03d}.tar").write_bytes(body)
                parts.append(Part(name=f"g1.env.{i:03d}.tar", bytes=len(body), sha256=hashlib.sha256(body).hexdigest()))
            # Two independent failures: wrong size and wrong digest.
            (dest / parts[1].name).write_bytes(b"short")
            (dest / parts[2].name).write_bytes(b"part-X")
            section = Section(label="env", state="complete", format="tar", parts=parts)
            bad = ReleaseStore._check_section(object(), section, dest)
            self.assertEqual([name for name, _ in bad], [parts[1].name, parts[2].name])
            self.assertIn("size", bad[0][1])
            self.assertIn("sha256", bad[1][1])

    def test_parallel_check_passes_clean_section(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            dest = Path(td)
            body = b"clean"
            (dest / "g1.env.000.tar").write_bytes(body)
            section = Section(
                label="env",
                state="complete",
                format="tar",
                parts=[Part(name="g1.env.000.tar", bytes=len(body), sha256=hashlib.sha256(body).hexdigest())],
            )
            self.assertEqual(ReleaseStore._check_section(object(), section, dest), [])


if __name__ == "__main__":
    unittest.main()
